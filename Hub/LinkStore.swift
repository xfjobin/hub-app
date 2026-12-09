import Foundation
import Security

/// The Hub's private link (https://<server>/hub/<token>/), kept in the Keychain so
/// iOS never clears it the way it clears a Home Screen web app's storage.
struct HubLink: Equatable {
    let base: String   // https://xavier-calendar-mcp.fly.dev
    let token: String

    var web: URL { URL(string: "\(base)/hub/\(token)/")! }
    var host: String { URL(string: base)?.host ?? "" }

    /// Accepts the full link, with or without the trailing slash or a path after the token.
    /// https only, except a local test server (http://127.0.0.1 or localhost) for the simulator tests.
    static func parse(_ text: String) -> HubLink? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: t), let scheme = u.scheme?.lowercased(),
              let host = u.host, !host.isEmpty else { return nil }
        let local = host == "127.0.0.1" || host == "localhost"
        guard scheme == "https" || (scheme == "http" && local) else { return nil }
        let parts = u.path.split(separator: "/").map(String.init)
        guard let i = parts.firstIndex(of: "hub"), i + 1 < parts.count, parts[i + 1].count >= 16 else { return nil }
        let port = u.port.map { ":\($0)" } ?? ""
        return HubLink(base: "\(scheme)://\(host)\(port)", token: parts[i + 1])
    }
}

@MainActor
final class LinkStore: ObservableObject {
    @Published var link: HubLink? {
        didSet { Keychain.set("hub-link", link.map { $0.web.absoluteString }) }
    }
    @Published var problem: String?

    init() {
        // Simulator tests pass the link at launch: -hubLink http://127.0.0.1:8765/hub/<token>/
        if let test = UserDefaults.standard.string(forKey: "hubLink"), let l = HubLink.parse(test) {
            link = l
        } else {
            link = Keychain.get("hub-link").flatMap(HubLink.parse)
        }
    }
}

enum Keychain {
    private static let service = "com.xfjobin.hub"

    static func get(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: key,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ key: String, _ value: String?) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: key]
        SecItemDelete(q as CFDictionary)
        guard let value, let d = value.data(using: .utf8) else { return }
        var add = q
        add[kSecValueData as String] = d
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}
