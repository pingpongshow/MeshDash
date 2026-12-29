import Foundation
import Security

/// Small wrapper over the login keychain for Meshpoint session tokens.
///
/// Tokens are secrets, so they never go near `UserDefaults` or the SQLite
/// database — only the account identifier is stored in the clear.
public enum KeychainStore {
    private static let service = "org.meshdash.MeshDash.meshpoint"

    /// Stores the token, replacing any existing one for the account.
    ///
    /// Returns the keychain's status so a caller can tell the user when the
    /// token could not be kept and will have to be entered again next launch.
    @discardableResult
    public static func save(_ token: String, account: String) -> OSStatus {
        let data = Data(token.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // Update in place when the item exists; deleting first would lose the
        // old token if the add then failed.
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        guard status == errSecItemNotFound else { return status }

        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    /// A sentence for the user when `save` or `delete` did not succeed.
    public static func describe(_ status: OSStatus) -> String {
        let detail = (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
        return "The keychain did not accept the change (\(detail))."
    }

    public static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Removing an item that is not there counts as success.
    @discardableResult
    public static func delete(account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecItemNotFound ? errSecSuccess : status
    }
}
