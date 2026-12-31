import Foundation
import Security

enum KeychainStore {
    static let service = "com.dmitriy.cpp-dictate"

    static func set(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: "KeychainStore", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Keychain save failed for \(account) (OSStatus \(status))"
            ])
        }
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

struct Credentials: Sendable {
    let endpoint: URL
    let deviceID: String
    let secret: Data

    static let configDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/cpp-dictate")
    static let configFile: URL = configDir.appendingPathComponent("credentials.json")

    static func load() -> Credentials? {
        // Primary: 0600 credentials file (avoids macOS Keychain ACL prompts on ad-hoc rebuilds)
        if let data = try? Data(contentsOf: configFile),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           let urlStr = obj["endpoint"],
           let url = URL(string: urlStr),
           let deviceID = obj["device_id"],
           let secretHex = obj["secret_hex"],
           let secret = Data(hex: secretHex),
           secret.count >= 32 {
            return Credentials(endpoint: url, deviceID: deviceID, secret: secret)
        }
        // Fallback: macOS Keychain
        guard
            let urlStr = KeychainStore.get(account: "endpoint"),
            let url = URL(string: urlStr),
            let deviceID = KeychainStore.get(account: "device_id"),
            let secretHex = KeychainStore.get(account: "secret_hex"),
            let secret = Data(hex: secretHex),
            secret.count >= 32
        else { return nil }
        return Credentials(endpoint: url, deviceID: deviceID, secret: secret)
    }

    static func save(endpoint: String, deviceID: String, secretHex: String) throws {
        guard URL(string: endpoint) != nil else {
            throw NSError(domain: "Credentials", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid endpoint URL"])
        }
        guard let raw = Data(hex: secretHex), raw.count >= 32 else {
            throw NSError(domain: "Credentials", code: 2, userInfo: [NSLocalizedDescriptionKey: "secret_hex must be >= 64 hex chars"])
        }
        let cleanURL = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let payload = try JSONSerialization.data(withJSONObject: [
            "endpoint": cleanURL,
            "device_id": deviceID,
            "secret_hex": secretHex.lowercased(),
        ], options: [.prettyPrinted, .sortedKeys])
        try payload.write(to: configFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFile.path)
    }
}

extension Data {
    init?(hex: String) {
        let s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count % 2 == 0, !s.isEmpty else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(s.count / 2)
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            guard let b = UInt8(s[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        self.init(bytes)
    }

    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
