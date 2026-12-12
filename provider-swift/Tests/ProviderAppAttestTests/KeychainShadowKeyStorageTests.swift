import Foundation
import ProviderBuildEnvironment
import Security
import Testing
@testable import ProviderAppAttest

@Suite("App Attest shadow key storage")
struct KeychainShadowKeyStorageTests {
    private static let current = "unit-test.provider.keys.e2"
    private static let shared = KeychainAccessGroup.shared
    private static let login = "login"
    private static let record = ShadowKeyRecord(keyID: "fixture-key", attested: true, createdAt: Date(timeIntervalSince1970: 1))

    @Test func savesAndReadsOnlyTheCurrentEpoch() throws {
        let keychain = FakeShadowKeychain()
        let storage = KeychainShadowKeyStorage(accessGroup: Self.current, calls: keychain.calls)
        try storage.save(Self.record, scope: "scope")
        let loaded = try #require(try storage.load(scope: "scope"))
        #expect(loaded.keyID == Self.record.keyID && loaded.attested)
        #expect(keychain.operations == ["update \(Self.current)", "add \(Self.current)", "read \(Self.current)"])
        #expect(KeychainShadowKeyStorage().accessGroup == KeychainAccessGroup.ownKeys())
    }

    @Test(arguments: [shared, login])
    func migratesFallbackOnlyAfterTheCurrentEpochMisses(source: String) throws {
        let data = try JSONEncoder().encode(Self.record)
        let keychain = FakeShadowKeychain(items: [source: data])
        let storage = KeychainShadowKeyStorage(accessGroup: Self.current, calls: keychain.calls)
        #expect(try storage.load(scope: "scope")?.keyID == Self.record.keyID)
        let reads = ["read \(Self.current)", "read \(Self.shared)"] + (source == Self.login ? ["read login"] : [])
        #expect(keychain.operations == reads + ["add \(Self.current)", "delete \(source)"])
        #expect(keychain.items == [Self.current: data])
    }

    @Test func aFailedMigrationLeavesTheLegacyRecordAndReturnsIt() throws {
        let data = try JSONEncoder().encode(Self.record)
        let keychain = FakeShadowKeychain(items: [Self.shared: data], addStatus: errSecAuthFailed)
        let storage = KeychainShadowKeyStorage(accessGroup: Self.current, calls: keychain.calls)
        #expect(try storage.load(scope: "scope")?.keyID == Self.record.keyID)
        #expect(keychain.items == [Self.shared: data])
        #expect(keychain.operations == ["read \(Self.current)", "read \(Self.shared)", "add \(Self.current)"])
    }

    @Test func aConcurrentSaveTakesPrecedenceOverAnOlderRecord() throws {
        let encoder = JSONEncoder()
        let old = try encoder.encode(Self.record)
        var newer = Self.record
        newer.keyID = "newer-key"
        let keychain = FakeShadowKeychain(items: [Self.shared: old], competingRecord: try encoder.encode(newer))
        let storage = KeychainShadowKeyStorage(accessGroup: Self.current, calls: keychain.calls)
        #expect(try storage.load(scope: "scope")?.keyID == newer.keyID)
        #expect(keychain.items[Self.shared] == old)
        #expect(keychain.operations == ["read \(Self.current)", "read \(Self.shared)", "add \(Self.current)", "read \(Self.current)"])
    }

    @Test func missingEntitlementCannotFallBackToWritingTheLoginOrSharedKeychain() {
        let keychain = FakeShadowKeychain(updateStatus: errSecMissingEntitlement)
        let storage = KeychainShadowKeyStorage(accessGroup: Self.current, calls: keychain.calls)
        #expect(throws: ShadowFailure.keychainError) { try storage.save(Self.record, scope: "scope") }
        let shared = KeychainShadowKeyStorage(accessGroup: Self.shared, calls: keychain.calls)
        #expect(throws: ShadowFailure.keychainError) { try shared.save(Self.record, scope: "scope") }
        #expect(keychain.operations == ["update \(Self.current)"])
    }

    @Test func unreadableLegacyLoginKeychainDoesNotBlockFreshEpochLoad() throws {
        let lockedLegacy = FakeShadowKeychain(readStatuses: [Self.login: errSecInteractionNotAllowed])
        let storage = KeychainShadowKeyStorage(accessGroup: Self.current, calls: lockedLegacy.calls)
        #expect(try storage.load(scope: "scope") == nil)
        #expect(lockedLegacy.operations == ["read \(Self.current)", "read \(Self.shared)", "read login"])

        let failedPrimary = FakeShadowKeychain(readStatuses: [Self.current: errSecAuthFailed])
        let failingStorage = KeychainShadowKeyStorage(accessGroup: Self.current, calls: failedPrimary.calls)
        #expect(throws: ShadowFailure.keychainError) { try failingStorage.load(scope: "scope") }
    }
}

private final class FakeShadowKeychain: @unchecked Sendable {
    private(set) var items: [String: Data]
    private(set) var operations: [String] = []
    private let addStatus: OSStatus
    private let updateStatus: OSStatus?
    private let readStatuses: [String: OSStatus]
    private let competingRecord: Data?

    init(items: [String: Data] = [:], addStatus: OSStatus = errSecSuccess, updateStatus: OSStatus? = nil,
         readStatuses: [String: OSStatus] = [:], competingRecord: Data? = nil) {
        self.items = items
        self.addStatus = addStatus
        self.updateStatus = updateStatus
        self.readStatuses = readStatuses
        self.competingRecord = competingRecord
    }

    private func group(_ query: [String: Any]) -> String {
        let group = query[kSecAttrAccessGroup as String] as? String
        #expect((query[kSecUseDataProtectionKeychain as String] as? Bool == true) == (group != nil))
        return group ?? "login"
    }

    var calls: KeychainShadowKeyStorage.KeychainCalls {
        .init(copyMatching: { query in
            let group = self.group(query)
            self.operations.append("read \(group)")
            if let status = self.readStatuses[group] { return (status, nil) }
            guard let data = self.items[group] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }, add: { query in
            let group = self.group(query)
            self.operations.append("add \(group)")
            guard self.addStatus == errSecSuccess else { return self.addStatus }
            if let competingRecord = self.competingRecord {
                self.items[group] = competingRecord
                return errSecDuplicateItem
            }
            #expect(query[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
            #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
            self.items[group] = query[kSecValueData as String] as? Data
            return errSecSuccess
        }, update: { query, attributes in
            let group = self.group(query)
            self.operations.append("update \(group)")
            if let status = self.updateStatus { return status }
            guard self.items[group] != nil else { return errSecItemNotFound }
            self.items[group] = attributes[kSecValueData as String] as? Data
            return errSecSuccess
        }, delete: { query in
            let group = self.group(query)
            self.operations.append("delete \(group)")
            return self.items.removeValue(forKey: group) == nil ? errSecItemNotFound : errSecSuccess
        })
    }
}
