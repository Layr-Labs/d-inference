import CryptoKit
import Foundation
import Testing
@_spi(Benchmarking) @testable import ProviderCore

/// The SSD cache key entry is in the key epoch's keychain group; the entries
/// earlier key epochs kept (the shared group) are deleted at every load of the
/// production key, never read.
@Suite struct KVCacheKEKGenerationTests {
    static let retired = KeychainWrappedKEKStorage.retiredEntries.map(name)

    static func name(_ entry: KeychainWrappedKEKStorage.Entry) -> String { entry.accessGroup + "/" + entry.service }

    @Test func currentEntryIsNotARetiredOne() {
        let prefix = BuildEnvironment.current.keychainServicePrefix
        let retiredGroups = KeychainAccessGroup.retired(environment: .current)
        #expect(KeychainWrappedKEKStorage.retiredEntries.map(Self.name) == retiredGroups.flatMap { group in
            [prefix + ".kv.kek.v1", prefix + ".kv.kek.v2"].map { group + "/" + $0 }
        })
        #expect(retiredGroups == [KeychainAccessGroup.shared], "epoch 2 retires the shared group alone")
        let current = KeychainWrappedKEKStorage.Entry(accessGroup: KeychainAccessGroup.currentKeys,
                                                      service: KeychainWrappedKEKStorage.defaultService)
        #expect(!KeychainWrappedKEKStorage.retiredEntries.contains(current))
    }

    @Test func retirementDeletesExactlyTheEarlierEntriesAtEveryLoad() {
        let deleted = Recorder()
        #expect(KeychainWrappedKEKStorage.retireEarlierGenerations { deleted.append(Self.name($0)) }.isEmpty)
        // Not once per process: an entry created again in between (a rollback) is removed by the next load.
        #expect(KeychainWrappedKEKStorage.retireEarlierGenerations { deleted.append(Self.name($0)) }.isEmpty)
        #expect(deleted.events == Self.retired + Self.retired)
        #expect(!deleted.events.contains { $0.hasPrefix(KeychainAccessGroup.currentKeys + "/") })
    }

    @Test func aFailedDeletionIsReportedAndRetriedAtTheNextLoad() {
        struct Locked: Error {}
        let attempts = Recorder()
        let failed = KeychainWrappedKEKStorage.retireEarlierGenerations { attempts.append(Self.name($0)); throw Locked() }
        #expect(failed == KeychainWrappedKEKStorage.retiredEntries)
        #expect(KeychainWrappedKEKStorage.retireEarlierGenerations { attempts.append(Self.name($0)) }.isEmpty)
        #expect(attempts.events == Self.retired + Self.retired)
    }

    @Test func theProductionKeyRetiresEarlierGenerationsBeforeItIsOpened() async throws {
        let order = Recorder()
        let material = try await SSDCacheKeyMaterial.load(
            environment: [:],
            persistentLoader: { namespace in
                order.append(namespace == nil ? "open production key" : "open test key")
                return SymmetricKey(size: .bits256)
            },
            retireEarlierGenerations: { order.append("retire") })
        #expect(!material.ephemeral)
        #expect(order.events == ["retire", "open production key"])
    }

    @Test func aFailedRetirementDoesNotStopTheCurrentKey() async throws {
        let order = Recorder()
        let material = try await SSDCacheKeyMaterial.load(
            environment: [:],
            persistentLoader: { _ in order.append("open"); return SymmetricKey(size: .bits256) },
            retireEarlierGenerations: {
                struct Locked: Error {}
                KeychainWrappedKEKStorage.retireEarlierGenerations { _ in order.append("delete failed"); throw Locked() }
            })
        #expect(!material.ephemeral)
        #expect(order.events == KeychainWrappedKEKStorage.retiredEntries.map { _ in "delete failed" } + ["open"])
    }

    @Test func aTestNamespaceOrAForcedEphemeralKeyRetiresNothing() async throws {
        let calls = Recorder()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kek-generation-\(UUID().uuidString)")
        // Forced ephemeral: an isolated test root without the persistent-key opt-in.
        let forced = try await SSDCacheKeyMaterial.load(
            environment: ["DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL": "1", SSDPrefixCacheFactory.testRootEnvironmentKey: root.path],
            persistentLoader: { _ in calls.append("open"); return SymmetricKey(size: .bits256) },
            retireEarlierGenerations: { calls.append("retire") })
        #expect(forced.ephemeral)
        // A test namespace keeps its own key hierarchy and never touches the production generations.
        let namespace = try SSDPersistentTestKeyNamespace(identifier: UUID(), accessGroup: "TESTTEAM.io.darkbloom.test")
        let selected = try await SSDCacheKeyMaterial.load(
            environment: ["DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL": "1", "DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY": "1",
                          SSDPrefixCacheFactory.testRootEnvironmentKey: root.path],
            persistentTestNamespace: namespace,
            persistentLoader: { _ in calls.append("open test key"); return SymmetricKey(size: .bits256) },
            retireEarlierGenerations: { calls.append("retire") })
        #expect(!selected.ephemeral)
        #expect(calls.events == ["open test key"])
    }

    @Test func aMissingKeychainEntitlementIsAFailureButNotAWarning() {
        let failed = KeychainWrappedKEKStorage.retireEarlierGenerations { _ in throw WrappedKEKStorageError.missingEntitlement }
        #expect(failed == KeychainWrappedKEKStorage.retiredEntries)
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []
        func append(_ event: String) { lock.withLock { recorded.append(event) } }
        var events: [String] { lock.withLock { recorded } }
    }
}
