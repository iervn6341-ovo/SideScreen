import Foundation
import CryptoKit
import Security

struct PairedMac: Codable, Equatable {
    let host: String
    let port: UInt16
    let token: Data
    let name: String

    var identity: String {
        SHA256.hash(data: token).prefix(16).map { String(format: "%02x", $0) }.joined() + ":" + String(port)
    }

    static func remembering(_ mac: PairedMac, in saved: [PairedMac]) -> [PairedMac] {
        [mac] + saved.filter { !($0.token == mac.token && $0.port == mac.port) }
    }

    func usingHost(_ replacement: String) -> PairedMac {
        PairedMac(host: replacement, port: port, token: token, name: name)
    }

    init(host: String, port: UInt16, token: Data, name: String) {
        self.host = host
        self.port = port
        self.token = token
        self.name = name
    }

    init?(qrString: String) {
        guard let url = URLComponents(string: qrString),
              url.scheme == "sidescreen", let host = url.host, !host.isEmpty,
              let port = url.port, (1...65535).contains(port),
              let encoded = url.queryItems?.first(where: { $0.name == "t" })?.value else { return nil }
        var base64 = encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let token = Data(base64Encoded: base64), token.count == 32 else { return nil }
        self.host = host
        self.port = UInt16(port)
        self.token = token
        self.name = url.queryItems?.first(where: { $0.name == "name" })?.value ?? "Mac"
    }
}

enum PairingStore {
    private static let service = "com.sidescreen.ios.pairing"
    private static let account = "paired-mac"

    static func load() -> PairedMac? { loadAll().first }

    private static func loadLegacy() -> PairedMac? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ] as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(PairedMac.self, from: data)
    }

    static func loadAll() -> [PairedMac] {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: "paired-macs-v2", kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne] as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data,
           let macs = try? JSONDecoder().decode([PairedMac].self, from: data) { return macs }
        return loadLegacy().map { [$0] } ?? []
    }

    static func save(_ mac: PairedMac) throws {
        let macs = PairedMac.remembering(mac, in: loadAll())
        try store(try JSONEncoder().encode(macs), account: "paired-macs-v2")
        // The ordered history contains the active selection in one atomic
        // Keychain item. Retire the legacy single-Mac item only after saving.
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                       kSecAttrAccount: account] as CFDictionary)
    }

    private static func store(_ data: Data, account: String) throws {
        let query = [kSecClass: kSecClassGenericPassword,
                     kSecAttrService: service,
                     kSecAttrAccount: account] as CFDictionary
        let updated = SecItemUpdate(query, [kSecValueData: data] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(updated)) }
        let status = SecItemAdd([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData: data
        ] as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func remove() {
        do { try store(try JSONEncoder().encode(Array(loadAll().dropFirst())), account: "paired-macs-v2") }
        catch { return }
        SecItemDelete([kSecClass: kSecClassGenericPassword,
                       kSecAttrService: service,
                       kSecAttrAccount: account] as CFDictionary)
    }
}
