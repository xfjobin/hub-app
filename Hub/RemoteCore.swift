import CryptoKit
import Foundation
import Security
import UIKit

// PC Remote, part 1: pairing, keys and the sealed connection to Xavier's PC. Version 2, post-quantum.
// The PC side is remote_link.py (in the PC connector; Tests/remote_link.py is the same file), and its
// first lines explain the whole exchange. In short:
//
// - Every key comes from X25519 and ML-KEM-768 together, so an attacker has to break both.
// - Pairing: the PC shows a one-time QR code on its own screen, PCR2|<code and fingerprint of the PC's
//   keys>|https://<pc>, and only the scanner in this app reads it (RemoteScan.swift). No link or web page
//   can start a pairing. The phone checks the fingerprint, both sides prove themselves, and each keeps the
//   same root key (here: Keychain, this device only).
// - Each connection: fresh keys on both sides, proved with the root key, dropped once the session keys
//   are made. New ones every hour. Recorded traffic stays closed even if the root key leaks later.
// - Requests: POST <pc>/remote/v2/api, header X-Session, body = 8-byte number + ChaCha20-Poly1305 sealed
//   JSON {op, args, n, t}; t is when he tapped, in milliseconds after the hello, so one held back on
//   the way is refused. Replies are sealed [4-byte header length][header JSON][bytes].
//
// There is only this version: no older one to fall back to, and nothing is negotiated.

struct RemotePairing: Codable, Equatable {
    var base: String      // https://xavier-pc-mcp.fly.dev
    var device: String    // id the PC gave this phone
    var root: String      // the root key only this phone and the PC have (base64url)
    var pcName: String
}

enum RemoteError: LocalizedError {
    case notPaired, badCode, refused, expired, pairingFailed, server(String), badReply, wrongPC, oldIOS, oldPC
    var errorDescription: String? {
        switch self {
        case .notPaired: return "This iPhone isn't paired with your PC yet."
        case .badCode: return "That isn't a pairing code from your PC."
        case .pairingFailed: return "Pairing didn't work. Ask Claude for a new code and scan it again."
        case .refused: return "Your PC doesn't know this iPhone anymore. If that stays, ask Claude to pair PC Remote again and scan the new code."
        case .expired: return "That pairing code expired or was already used. Ask Claude for a new one."
        case .server(let s): return s
        case .badReply: return "Your PC sent something this app couldn't read."
        case .wrongPC: return "Something that isn't your PC answered, so this app stopped."
        case .oldIOS: return "PC Remote's encryption needs iOS 26 or later. Update this iPhone in Settings > General > Software Update."
        case .oldPC: return "Your PC doesn't have PC Remote's new encryption yet. Ask Claude to switch it on."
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
    static let label = Data("pc-remote-v2".utf8)
    static let x25519 = 32, mlkemKey = 1184, mlkemBox = 1088

    /// Parts one after the other, each with its length first.
    static func lp(_ parts: [Data]) -> Data {
        parts.reduce(into: Data()) { out, p in
            withUnsafeBytes(of: UInt32(p.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(p)
        }
    }

    static func transcript(_ step: String, _ parts: Data...) -> Data {
        Data(SHA256.hash(data: lp([label, Data(step.utf8)] + parts)))
    }

    static func derive(_ secret: Data, salt: Data = Data(), _ purpose: String, bytes: Int = 32) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt,
                               info: label + Data(" \(purpose)".utf8), outputByteCount: bytes)
    }

    static func mac(_ key: SymmetricKey, _ d: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: d, using: key))
    }

    static func raw(_ k: SymmetricKey) -> Data { k.withUnsafeBytes { Data($0) } }

    static func dh(_ priv: Curve25519.KeyAgreement.PrivateKey, _ peer: Data) throws -> Data {
        let shared = try priv.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer))
        let d = shared.withUnsafeBytes { Data($0) }
        guard d.contains(where: { $0 != 0 }) else { throw RemoteError.wrongPC }
        return d
    }

    /// A base64url field of an answer, of exactly this many bytes.
    static func field(_ o: [String: Any], _ name: String, _ size: Int? = nil) throws -> Data {
        guard let s = o[name] as? String, let d = B64URL.decode(s), size == nil || d.count == size else { throw RemoteError.badReply }
        return d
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
        if let p = try? JSONDecoder().decode(RemotePairing.self, from: d) { return p }
        save(nil)   // a pairing from before version 2: its key is no use now, so it doesn't stay
        return nil
    }

    @discardableResult
    static func save(_ p: RemotePairing?) -> Bool {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: "pairing"]
        guard let p, let d = try? JSONEncoder().encode(p) else {
            SecItemDelete(q as CFDictionary)
            return p == nil
        }
        let new: [String: Any] = [kSecValueData as String: d,
                                  kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        if SecItemUpdate(q as CFDictionary, new as CFDictionary) == errSecSuccess { return true }
        return SecItemAdd(q.merging(new) { $1 } as CFDictionary, nil) == errSecSuccess
    }
}

struct RemoteReply {
    let header: [String: Any]
    let blob: Data
    var data: Any? { header["data"] }
    var dict: [String: Any] { header["data"] as? [String: Any] ?? [:] }
}

/// What the pairing code on the PC's screen says: PCR2|<one-time secret, then the fingerprint>|<address>.
struct PairLink: Equatable {
    static let pc = "xavier-pc-mcp.fly.dev"
    let code: Data          // one-time secret
    let fingerprint: Data   // of the PC's two public keys
    let base: String

    init?(_ scanned: String) {
        let parts = scanned.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "PCR2", let both = B64URL.decode(parts[1]), both.count == 64,
              let base = URL(string: parts[2]), let scheme = base.scheme?.lowercased(), let host = base.host
        else { return nil }
        #if targetEnvironment(simulator)
        guard scheme == "http", host == "127.0.0.1" else { return nil }
        #else
        guard scheme == "https", host == PairLink.pc else { return nil }     // only his own PC, whatever the code says
        #endif
        code = Data(both.prefix(32))
        fingerprint = Data(both.suffix(32))
        self.base = "\(scheme)://\(host)\(base.port.map { ":\($0)" } ?? "")"
    }

    #if targetEnvironment(simulator)
    /// Simulator test only: the same code for another PC.
    init(otherPC l: PairLink) {
        code = l.code
        fingerprint = Data(l.fingerprint.map { $0 ^ 1 })
        base = l.base
    }
    #endif
}

/// The keys of one connection. They live in memory only.
struct RemoteSession {
    let id: Data
    let toPC: SymmetricKey, fromPC: SymmetricKey
    let made = ContinuousClock.now      // keeps counting while the phone sleeps, and no one can set it

    var age: Duration { made.duration(to: .now) }

    /// Milliseconds from the hello to that moment; below 0 when it was before.
    func milliseconds(to t: ContinuousClock.Instant) -> Int64 {
        let c = made.duration(to: t).components
        return c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000
    }

    func aad(_ way: String, _ number: Data) -> Data { RemoteCrypto.label + Data("|\(way)|".utf8) + id + number }
}

/// The two exchanges that make keys: pairing (once) and hello (each connection).
@available(iOS 26.0, *)
enum RemoteHandshake {
    typealias C = RemoteCrypto
    typealias Post = (_ path: String, _ body: Data?) async throws -> (Int, [String: Any])

    static func pair(_ link: PairLink, name: String, post: Post) async throws -> RemotePairing {
        let (st, keys) = try await post("/remote/v2/keys", nil)
        if st == 404 { throw RemoteError.oldPC }
        guard st == 200 else { throw RemoteError.server("Your PC isn't answering (\(st)). It may be asleep or restarting.") }
        let pcX = try C.field(keys, "x", C.x25519), pcM = try C.field(keys, "m", C.mlkemKey)
        guard C.transcript("pc keys", pcX, pcM) == link.fingerprint else { throw RemoteError.wrongPC }

        let x = Curve25519.KeyAgreement.PrivateKey(), m = try MLKEM768.PrivateKey()
        let px = x.publicKey.rawRepresentation, pm = m.publicKey.rawRepresentation
        let sealed = try MLKEM768.PublicKey(rawRepresentation: pcM).encapsulate()
        let id = C.raw(C.derive(link.code, "pair id")).prefix(16)
        let t1 = C.transcript("pair 1", link.fingerprint, Data(id), px, pm, sealed.encapsulated)
        let first = C.lp([link.code, C.raw(sealed.sharedSecret), try C.dh(x, pcX)])
        let box = try C.seal(JSONSerialization.data(withJSONObject: ["name": name]), C.derive(first, salt: t1, "pair phone"), aad: t1)
        let (status, o) = try await post("/remote/v2/pair", JSONSerialization.data(withJSONObject: [
            "id": B64URL.encode(Data(id)), "x": B64URL.encode(px), "m": B64URL.encode(pm),
            "ct": B64URL.encode(sealed.encapsulated), "box": B64URL.encode(box)]))
        if status == 410 { throw RemoteError.expired }
        guard status == 200 else { throw RemoteError.pairingFailed }     // only a sealed answer may put words on screen

        let fresh = try C.field(o, "x", C.x25519), ct = try C.field(o, "ct", C.mlkemBox), proof = try C.field(o, "box")
        let t2 = C.transcript("pair 2", t1, box, fresh, ct)
        let all = first + C.lp([C.raw(try m.decapsulate(ct)), try C.dh(x, fresh)])
        guard let plain = try? C.open(proof, C.derive(all, salt: t2, "pair pc"), aad: t2),
              let info = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any],
              info["ok"] as? Bool == true, info["v"] as? Int == 2, let device = info["device"] as? String
        else { throw RemoteError.wrongPC }
        return RemotePairing(base: link.base, device: device, root: B64URL.encode(C.raw(C.derive(all, salt: t2, "root"))),
                             pcName: info["pc"] as? String ?? "PC")
    }

    static func hello(_ p: RemotePairing, post: Post) async throws -> RemoteSession {
        guard let root = B64URL.decode(p.root), root.count == 32 else { throw RemoteError.notPaired }
        let x = Curve25519.KeyAgreement.PrivateKey(), m = try MLKEM768.PrivateKey()
        let px = x.publicKey.rawRepresentation, pm = m.publicKey.rawRepresentation
        let t1 = C.transcript("hello 1", Data(p.device.utf8), px, pm)
        let mine = C.mac(C.derive(root, "hello phone"), t1)
        let (status, o) = try await post("/remote/v2/hello", JSONSerialization.data(withJSONObject: [
            "d": p.device, "x": B64URL.encode(px), "m": B64URL.encode(pm), "mac": B64URL.encode(mine)]))
        switch status {
        case 200: break
        case 403: throw RemoteError.refused
        case 404: throw RemoteError.oldPC
        case 502, 503, 504: throw RemoteError.server("Your PC isn't answering (it may be asleep or restarting).")
        default: throw RemoteError.server("Your PC answered \(status).")
        }
        guard let hex = o["s"] as? String, let sid = Data(hex: hex), sid.count == 16 else { throw RemoteError.badReply }
        let fresh = try C.field(o, "x", C.x25519), ct = try C.field(o, "ct", C.mlkemBox), proof = try C.field(o, "mac", 32)
        let t2 = C.transcript("hello 2", t1, mine, sid, fresh, ct)
        let all = C.lp([root, C.raw(try m.decapsulate(ct)), try C.dh(x, fresh)])
        guard HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: t2, using: C.derive(all, salt: t2, "hello pc"))
        else { throw RemoteError.wrongPC }
        return RemoteSession(id: sid, toPC: C.derive(all, salt: t2, "phone to pc"), fromPC: C.derive(all, salt: t2, "pc to phone"))
    }
}

extension Data {
    init?(hex: String) {
        let c = Array(hex.utf8)
        guard c.count % 2 == 0 else { return nil }
        var out = Data(capacity: c.count / 2)
        for i in stride(from: 0, to: c.count, by: 2) {
            guard let b = UInt8(String(decoding: c[i ..< i + 2], as: UTF8.self), radix: 16) else { return nil }
            out.append(b)
        }
        self = out
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// Hands out the current session and a number for each request; makes a new session when there is none,
/// when the PC doesn't know it anymore (it restarted), or after an hour. Callers at the same time share one.
actor RemoteSessions {
    private let start: () async throws -> RemoteSession
    private var session: RemoteSession?
    private var number: UInt64 = 0
    private var making: Task<RemoteSession, Error>?

    init(start: @escaping () async throws -> RemoteSession) { self.start = start }

    func next() async throws -> (RemoteSession, Data) {
        while true {
            if let s = session, s.age < .seconds(3600) {
                number += 1
                return (s, withUnsafeBytes(of: number.bigEndian) { Data($0) })
            }
            let task = making ?? Task { try await start() }
            making = task
            do {
                let s = try await task.value
                if making == task { (session, number, making) = (s, 0, nil) }
            } catch {
                if making == task { making = nil }
                throw error
            }
        }
    }

    func drop(_ s: RemoteSession) {
        if session?.id == s.id { session = nil }
    }
}

final class RemoteClient: @unchecked Sendable {
    let pairing: RemotePairing
    private let url: URL
    private let session: URLSession
    private let sessions: RemoteSessions

    init(_ p: RemotePairing) throws {
        guard let url = URL(string: p.base + "/remote/v2/api") else { throw RemoteError.notPaired }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 15      // silence
        cfg.timeoutIntervalForResource = 100    // the whole answer, however slowly it drips
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)
        pairing = p
        self.url = url
        self.session = session
        sessions = RemoteSessions {
            guard #available(iOS 26.0, *) else { throw RemoteError.oldIOS }
            return try await RemoteHandshake.hello(p, post: RemoteClient.poster(p.base, session))
        }
    }

    /// POST a JSON body (or GET without one) and read a JSON answer. Nothing in these is secret by itself.
    private static func poster(_ base: String, _ session: URLSession) -> (String, Data?) async throws -> (Int, [String: Any]) {
        { path, body in
            guard let u = URL(string: base + path) else { throw RemoteError.badCode }
            var req = URLRequest(url: u, timeoutInterval: 12)
            if let body {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = body
            }
            let (data, resp) = try await session.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
        }
    }

    /// Pair with the PC from the code on its screen. Returns the pairing (RemoteVault.save keeps it).
    @MainActor
    static func pair(_ link: PairLink) async throws -> RemotePairing {
        guard #available(iOS 26.0, *) else { throw RemoteError.oldIOS }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForResource = 30
        return try await RemoteHandshake.pair(link, name: UIDevice.current.name, post: poster(link.base, URLSession(configuration: cfg)))
    }

    func call(_ op: String, _ args: [String: Any] = [:], timeout: Double = 12) async throws -> RemoteReply {
        let n = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let tapped = ContinuousClock.now    // both tries carry this moment, so an old tap can't be passed off as new
        if let r = try await send(op, args, n, tapped, timeout: timeout) { return r }
        // The PC restarted or the session ended: once more in a new one. Same n, so the PC never does it twice.
        if let r = try await send(op, args, n, tapped, timeout: timeout) { return r }
        throw RemoteError.server("Your PC keeps ending the connection. Try again in a moment.")
    }

    /// nil: the PC doesn't know this session (it is dropped here).
    private func send(_ op: String, _ args: [String: Any], _ n: String, _ tapped: ContinuousClock.Instant,
                      timeout: Double) async throws -> RemoteReply? {
        let (s, number) = try await sessions.next()
        let plain = try JSONSerialization.data(withJSONObject: ["op": op, "args": args, "n": n, "t": s.milliseconds(to: tapped)])
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue(s.id.hex, forHTTPHeaderField: "X-Session")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = number + (try RemoteCrypto.seal(plain, s.toPC, aad: s.aad("req", number)))
        let (data, resp) = try await session.data(for: req)
        switch (resp as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: break
        case 401:
            await sessions.drop(s)
            return nil
        case 409: throw RemoteError.server("Your PC already got that one.")
        case 502, 503, 504: throw RemoteError.server("Your PC isn't answering (it may be asleep or restarting).")
        case let status: throw RemoteError.server("Your PC answered \(status).")
        }
        guard let open = try? RemoteCrypto.open(data, s.fromPC, aad: s.aad("res", number)) else { throw RemoteError.badReply }
        let (header, blob) = try RemoteCrypto.unpack(open)
        guard header["n"] as? String == n else { throw RemoteError.badReply }
        if header["ok"] as? Bool != true { throw RemoteError.server(header["error"] as? String ?? "Something went wrong on the PC.") }
        return RemoteReply(header: header, blob: blob)
    }
}
