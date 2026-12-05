import CryptoKit
import Foundation
import Testing
@testable import ProviderCore

/// Network serving's SSD caches use a key held only by the process; serving
/// only this Mac's owner keeps the persistent key.
@Suite struct SSDCacheKeyScopeTests {
    @Test func networkServingNeverOpensCreatesOrRetiresThePersistentKey() async throws {
        let calls = Recorder()
        let environments: [[String: String]] = [
            [:],
            ["DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL": "1"],
            ["DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL": "1",
             SSDPrefixCacheFactory.testRootEnvironmentKey: FileManager.default.temporaryDirectory.path],
        ]
        var keys: [Data] = []
        for environment in environments {
            let material = try await SSDCacheKeyMaterial.load(
                environment: environment,
                persistentLoader: { _ in calls.append("open"); return SymmetricKey(size: .bits256) },
                retireEarlierGenerations: { calls.append("retire") },
                networkServing: true)
            #expect(material.ephemeral, "no restart warmth: the key is never written")
            keys.append(bytes(material.key))
        }
        #expect(calls.events.isEmpty)
        // One key for the whole process, so a slot rebuilt in it keeps its cache.
        #expect(Set(keys) == [bytes(SSDCacheKeyMaterial.processKey)])
    }

    @Test func servingOnlyTheOwnerKeepsThePersistentKey() async throws {
        let calls = Recorder()
        let persistent = SymmetricKey(size: .bits256)
        let material = try await SSDCacheKeyMaterial.load(
            environment: [:],
            persistentLoader: { _ in calls.append("open"); return persistent },
            retireEarlierGenerations: { calls.append("retire") },
            networkServing: false)
        #expect(!material.ephemeral)
        #expect(bytes(material.key) == bytes(persistent))
        #expect(bytes(material.key) != bytes(SSDCacheKeyMaterial.processKey))
        #expect(calls.events == ["retire", "open"])
    }

    @Test func onlyTheNetworkServingEntryPointSelectsTheProcessKey() {
        // Tests never call `useProcessKeyForNetworkServing`, so every other
        // suite in this process sees the default: the persistent key.
        #expect(!SSDCacheKeyScope.networkServing)
    }

    private func bytes(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []
        func append(_ event: String) { lock.withLock { recorded.append(event) } }
        var events: [String] { lock.withLock { recorded } }
    }
}
