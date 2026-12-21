import CryptoKit
import Foundation
import ProviderBuildEnvironment
import Security

/// Only the key identifier/lifecycle state is stored here. The private key stays in Apple's service.
public struct KeychainShadowKeyStorage: ShadowKeyStorage {
    public let accessGroup: String
    private let calls: KeychainCalls

    public init() {
        self.init(accessGroup: KeychainAccessGroup.ownKeys())
    }

    public init(accessGroup: String) {
        self.init(accessGroup: accessGroup, calls: .system)
    }

    init(accessGroup: String, calls: KeychainCalls) {
        self.accessGroup = accessGroup
        self.calls = calls
    }

    private func query(_ scope: String, group: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: BuildEnvironment.current.keychainServicePrefix + ".provider.app-attest.shadow.v1",
            kSecAttrAccount as String: Data(SHA256.hash(data: Data(scope.utf8))).base64EncodedString(),
        ]
        if let group {
            query[kSecUseDataProtectionKeychain as String] = true
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }

    public func load(scope: String) throws -> ShadowKeyRecord? {
        let primary = query(scope, group: accessGroup)
        if let (record, _) = try read(primary) { return record }

        let groups: [String?] = accessGroup == KeychainAccessGroup.shared ? [nil] : [KeychainAccessGroup.shared, nil]
        for group in groups {
            let fallback = query(scope, group: group)
            let found = group == nil
                ? (try? read(fallback))
                : (try read(fallback, mayLackEntitlement: true))
            if let (record, data) = found {
                // Add only: a concurrent save in the current epoch takes precedence.
                guard accessGroup != KeychainAccessGroup.shared else { return record }
                switch calls.add(item(primary, data: data)) {
                case errSecSuccess: _ = calls.delete(fallback)
                case errSecDuplicateItem: return try read(primary)?.0
                default: break
                }
                return record
            }
        }
        return nil
    }

    private func read(_ identity: [String: Any], mayLackEntitlement: Bool = false) throws -> (ShadowKeyRecord, Data)? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = calls.copyMatching(query)
        if status == errSecItemNotFound || (mayLackEntitlement && status == errSecMissingEntitlement) { return nil }
        guard status == errSecSuccess, let data,
              let record = try? JSONDecoder().decode(ShadowKeyRecord.self, from: data)
        else { throw ShadowFailure.keychainError }
        return (record, data)
    }

    public func save(_ record: ShadowKeyRecord, scope: String) throws {
        guard accessGroup != KeychainAccessGroup.shared else { throw ShadowFailure.keychainError }
        let data = try JSONEncoder().encode(record)
        let query = query(scope, group: accessGroup)
        let attributes = [kSecValueData as String: data]
        var status = calls.update(query, attributes)
        if status == errSecItemNotFound {
            status = calls.add(item(query, data: data))
            if status == errSecDuplicateItem { status = calls.update(query, attributes) }
        }
        guard status == errSecSuccess else { throw ShadowFailure.keychainError }
    }

    private func item(_ query: [String: Any], data: Data) -> [String: Any] {
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrSynchronizable as String] = false
        return item
    }

    struct KeychainCalls: Sendable {
        var copyMatching: @Sendable ([String: Any]) -> (OSStatus, Data?)
        var add: @Sendable ([String: Any]) -> OSStatus
        var update: @Sendable ([String: Any], [String: Any]) -> OSStatus
        var delete: @Sendable ([String: Any]) -> OSStatus

        static let system = Self(
            copyMatching: { query in
                var value: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &value)
                return (status, value as? Data)
            },
            add: { SecItemAdd($0 as CFDictionary, nil) },
            update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
            delete: { SecItemDelete($0 as CFDictionary) }
        )
    }
}
