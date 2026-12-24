import Foundation
import Security

final class KeychainStore: @unchecked Sendable {
    static let shared = KeychainStore()

    private let service = "com.may.saoluuanh.google-tokens"

    private init() {}

    func saveRefreshToken(_ token: String, for accountId: String) {
        saveString(token, account: "refresh:\(accountId)")
    }

    func loadRefreshToken(for accountId: String) -> String? {
        loadString(account: "refresh:\(accountId)")
    }

    func deleteRefreshToken(for accountId: String) {
        deleteItem(account: "refresh:\(accountId)")
    }

    func saveGrant(_ grant: AccessGrant) {
        guard let data = try? JSONEncoder().encode(grant) else { return }
        saveData(data, account: "grant:\(grant.accountId)")
    }

    func loadGrant(for accountId: String) -> AccessGrant? {
        guard let data = loadData(account: "grant:\(accountId)") else { return nil }
        return try? JSONDecoder().decode(AccessGrant.self, from: data)
    }

    func deleteGrant(for accountId: String) {
        deleteItem(account: "grant:\(accountId)")
    }

    func clearAccount(_ accountId: String) {
        deleteRefreshToken(for: accountId)
        deleteGrant(for: accountId)
    }

    private func saveString(_ value: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        saveData(data, account: account)
    }

    private func loadString(account: String) -> String? {
        guard let data = loadData(account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func saveData(_ data: Data, account: String) {
        deleteItem(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    private func loadData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func deleteItem(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
