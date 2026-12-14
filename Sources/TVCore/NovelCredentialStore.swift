import Foundation
import Security

/// Book-source sign-in values live in the device Keychain, outside source JSON and backups.
struct NovelCredentialStore: Sendable {
    private let service = "com.jo32.yingxia.novel-logins"

    func values(for source: String) -> [String: String] {
        var query = base(source)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    func set(_ values: [String: String], for source: String) {
        let query = base(source)
        if values.isEmpty { SecItemDelete(query as CFDictionary); return }
        guard let data = try? JSONEncoder().encode(values) else { return }
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes, uniquingKeysWith: { _, new in new }) as CFDictionary, nil)
        }
        if status != errSecSuccess { Diagnostics.shared.record(.warning, "novel.login", "keychain save failed status=\(status)") }
    }

    private func base(_ source: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: source]
    }
}
