import Foundation
import Security

/// Minimal generic-password wrapper. The Gemini key is a credential, so it lives
/// here rather than in UserDefaults.
public enum Keychain {
    public static let service = "com.plainsay.dictation"
    public static let geminiKeyAccount = "gemini-api-key"

    struct Backend: Sendable {
        let update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
        let add: @Sendable (CFDictionary) -> OSStatus
        let copyMatching: @Sendable (CFDictionary) -> (OSStatus, CFTypeRef?)
        let delete: @Sendable (CFDictionary) -> OSStatus

        static let live = Backend(
            update: { SecItemUpdate($0, $1) },
            add: { SecItemAdd($0, nil) },
            copyMatching: { query in
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query, &item)
                return (status, item)
            },
            delete: { SecItemDelete($0) }
        )
    }

    @discardableResult
    public static func set(_ value: String, account: String, service: String = Keychain.service) -> Bool {
        set(value, account: account, service: service, backend: .live)
    }

    @discardableResult
    static func set(
        _ value: String,
        account: String,
        service: String = Keychain.service,
        backend: Backend
    ) -> Bool {
        guard !value.isEmpty else {
            return delete(account: account, service: service, backend: backend)
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        var status = backend.update(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = backend.add(query.merging(attributes) { $1 } as CFDictionary)
            if status == errSecDuplicateItem {
                status = backend.update(query as CFDictionary, attributes as CFDictionary)
            }
        }
        if status != errSecSuccess {
            Log.pipeline.error("Keychain set failed for account \(account, privacy: .public): OSStatus \(status, privacy: .public)")
            return false
        }
        return true
    }

    public static func get(account: String, service: String = Keychain.service) -> String? {
        get(account: account, service: service, backend: .live)
    }

    static func get(
        account: String,
        service: String = Keychain.service,
        backend: Backend
    ) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        let (status, item) = backend.copyMatching(query as CFDictionary)
        guard status == errSecSuccess else {
            if status != errSecItemNotFound {
                Log.pipeline.error("Keychain get failed for account \(account, privacy: .public): OSStatus \(status, privacy: .public)")
            }
            return nil
        }
        guard let data = item as? Data,
              let string = String(data: data, encoding: .utf8),
              !string.isEmpty
        else { return nil }

        return string
    }

    @discardableResult
    public static func delete(account: String, service: String = Keychain.service) -> Bool {
        delete(account: account, service: service, backend: .live)
    }

    @discardableResult
    static func delete(
        account: String,
        service: String = Keychain.service,
        backend: Backend
    ) -> Bool {
        let status = backend.delete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            Log.pipeline.error("Keychain delete failed for account \(account, privacy: .public): OSStatus \(status, privacy: .public)")
            return false
        }
        return true
    }
}
