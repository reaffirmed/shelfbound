import Foundation
import Security

/// Small secrets in the Keychain: server API keys and passwords, tracker tokens. One item
/// per owner and name, readable after the first unlock so background checks work.
enum SecretStore {
    private static let service = "app.shelfbound.secrets"

    private static func account(_ name: String, _ owner: String) -> String { owner + "/" + name }

    static func save(_ value: String, _ name: String, for owner: String) {
        delete(name, for: owner)
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(name, owner),
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(item as CFDictionary, nil)
    }

    static func load(_ name: String, for owner: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(name, owner),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ name: String, for owner: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(name, owner),
        ]
        SecItemDelete(query as CFDictionary)
    }
}
