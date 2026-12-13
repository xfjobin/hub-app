import CryptoKit
import Foundation
import Security
import UIKit

// PC Remote, part 1: pairing, keys and the sealed connection to Xavier's PC.
// The PC side is remote.py in the PC connector (C:\Permanent\Dev\pc-control-mcp).
//
// Pairing: Claude's phone_remote_pair texts a one-time link
//   https://<pc>/remote/pair#c=<code>&k=<pc public key>  ->  xavierhub://pair?c=…&k=…&u=<pc>
// The app makes its own X25519 key (kept in the Keychain, this device only), posts its public
// key with the code, and checks the PC's sealed proof, so it knows it talks to that PC.
// Every request after that: POST <pc>/remote/api, header X-Device, body = ChaCha20-Poly1305
// sealed JSON {op, args, ts, n}. Replies are sealed [4-byte header length][header JSON][bytes].
// Key: HKDF-SHA256(X25519 shared secret, salt "pc-remote-v1", info "pc-remote key <device>").

struct RemotePairing: Codable, Equatable {
    var base: String      // https://xavier-pc-mcp.fly.dev
    var device: String    // id the PC gave this phone
    var priv: String      // this phone's X25519 private key (base64url)
    var pcPub: String     // the PC's X25519 public key (base64url)
    var pcName: String
}

enum RemoteError: LocalizedError {
    case notPaired, badLink, refused, expired, server(String), badReply
    var errorDescription: String? {
        switch self {
        case .notPaired: return "This iPhone isn't paired with your PC yet."
        case .badLink: return "That pairing link is incomplete. Ask Claude for a new one."
        case .refused: return "Your PC doesn't know this iPhone anymore. Ask Claude to pair PC Remote again."
        case .expired: return "That pairing link expired or was already used. Ask Claude for a new one."
        case .server(let s): return s
        case .badReply: return "Your PC sent something this app couldn't read."
        }
    }
}

enum B64URL {
    static func encode(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ s: String) -> Data? {
        var t = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }
}

enum RemoteCrypto {
    static let salt = Data("pc-remote-v1".utf8)

    static func key(priv: Curve25519.KeyAgreement.PrivateKey, peer: Data, device: String) throws -> SymmetricKey {
        let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        let shared = try priv.sharedSecretFromKeyAgreement(with: pub)
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                              sharedInfo: Data("pc-remote key \(device)".utf8), outputByteCount: 32)
    }

    static func seal(_ plain: Data, _ key: SymmetricKey, aad: Data) throws -> Data {
        try ChaChaPoly.seal(plain, using: key, authenticating: aad).combined
    }

    static func open(_ box: Data, _ key: SymmetricKey, aad: Data) throws -> Data {
        try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: box), using: key, authenticating: aad)
    }

    static func unpack(_ data: Data) throws -> ([String: Any], Data) {
        let d = Data(data)   // indices from 0
        guard d.count >= 4 else { throw RemoteError.badReply }
        let n = d.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard d.count >= 4 + n,
              let h = try JSONSerialization.jsonObject(with: d.subdata(in: 4 ..< 4 + n)) as? [String: Any]
        else { throw RemoteError.badReply }
        return (h, d.subdata(in: 4 + n ..< d.count))
    }
}

/// The pairing, in the Keychain (this device only: a restored backup on another phone isn't paired).
enum RemoteVault {
    private static let service = "com.xfjobin.hub.remote"

    static func load() -> RemotePairing? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: "pairing", kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(RemotePairing.self, from: d)
    }

    @discardableResult
    static func save(_ p: RemotePairing?) -> Bool {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: "pairing"]
        SecItemDelete(q as CFDictionary)
        guard let p, let d = try? JSONEncoder().encode(p) else { return true }
        var add = q
        add[kSecValueData as String] = d
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

struct RemoteReply {
    let header: [String: Any]
    let blob: Data
    var data: Any? { header["data"] }
    var dict: [String: Any] { header["data"] as? [String: Any] ?? [:] }
}

/// The parts of a pairing link (xavierhub://pair?c=…&k=…&u=…).
struct PairLink: Equatable {
    let code: String, pcPub: Data, base: String

    init?(_ url: URL) {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let q = Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        guard let code = q["c"], !code.isEmpty, let k = q["k"], let pub = B64URL.decode(k), pub.count == 32,
              let u = q["u"], let base = URL(string: u), let scheme = base.scheme?.lowercased(), let host = base.host
        else { return nil }
        let local = host == "127.0.0.1" || host == "localhost"
        guard scheme == "https" || (scheme == "http" && local) else { return nil }
        self.code = code
        self.pcPub = pub
        self.base = "\(scheme)://\(host)\(base.port.map { ":\($0)" } ?? "")"
    }
}

final class RemoteClient: @unchecked Sendable {
    let pairing: RemotePairing
    private let key: SymmetricKey
    private let url: URL
    private let session: URLSession
    private var clockOffset: Double = 0   // PC time minus phone time, learned from a "stale" reply

    init(_ p: RemotePairing) throws {
        guard let privData = B64URL.decode(p.priv), let pub = B64URL.decode(p.pcPub),
              let url = URL(string: p.base + "/remote/api") else { throw RemoteError.notPaired }
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privData)
        key = try RemoteCrypto.key(priv: priv, peer: pub, device: p.device)
        pairing = p
        self.url = url
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 15
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: cfg)
    }

    /// Pair with the PC from a pairing link. Returns the pairing (RemoteVault.save keeps it).
    @MainActor
    static func pair(_ link: PairLink) async throws -> RemotePairing {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        var req = URLRequest(url: URL(string: link.base + "/remote/pair")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "code": link.code, "pub": B64URL.encode(priv.publicKey.rawRepresentation), "name": UIDevice.current.name])
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if status == 410 { throw RemoteError.expired }
        guard status == 200, let device = obj["device"] as? String, let proofS = obj["proof"] as? String,
              let proof = B64URL.decode(proofS) else {
            throw RemoteError.server(obj["error"] as? String ?? "Pairing failed (\(status)).")
        }
        let key = try RemoteCrypto.key(priv: priv, peer: link.pcPub, device: device)
        let plain = try RemoteCrypto.open(proof, key, aad: Data("pair|\(device)".utf8))   // proves it's that PC
        let info = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any] ?? [:]
        guard info["ok"] as? Bool == true else { throw RemoteError.badReply }
        let p = RemotePairing(base: link.base, device: device, priv: B64URL.encode(priv.rawRepresentation),
                              pcPub: B64URL.encode(link.pcPub), pcName: info["pc"] as? String ?? "PC")
        return p
    }

    func call(_ op: String, _ args: [String: Any] = [:], timeout: Double = 12) async throws -> RemoteReply {
        do {
            return try await send(op, args, timeout: timeout)
        } catch RemoteError.server("stale") {
            return try await send(op, args, timeout: timeout)   // clock offset learned, once more
        }
    }

    private func send(_ op: String, _ args: [String: Any], timeout: Double) async throws -> RemoteReply {
        let n = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let body: [String: Any] = ["op": op, "args": args, "ts": Date().timeIntervalSince1970 + clockOffset, "n": n]
        let plain = try JSONSerialization.data(withJSONObject: body)
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue(pairing.device, forHTTPHeaderField: "X-Device")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = try RemoteCrypto.seal(plain, key, aad: Data("req|\(pairing.device)".utf8))
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 403 { throw RemoteError.refused }
        if status == 502 || status == 503 || status == 504 {
            throw RemoteError.server("Your PC isn't answering (it may be asleep or restarting).")
        }
        guard status == 200 || status == 409 else { throw RemoteError.server("Your PC answered \(status).") }
        let (header, blob) = try RemoteCrypto.unpack(RemoteCrypto.open(data, key, aad: Data("res|\(pairing.device)".utf8)))
        guard header["n"] as? String == n else { throw RemoteError.badReply }
        if status == 409, let t = header["time"] as? Double {
            clockOffset = t - Date().timeIntervalSince1970
            throw RemoteError.server("stale")
        }
        if header["ok"] as? Bool != true { throw RemoteError.server(header["error"] as? String ?? "Something went wrong on the PC.") }
        return RemoteReply(header: header, blob: blob)
    }
}
