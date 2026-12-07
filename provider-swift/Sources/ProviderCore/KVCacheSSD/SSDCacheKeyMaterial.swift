// Copyright © 2026 Eigen Labs.

import CryptoKit
import os

/// Which key this process's SSD caches use. Network serving caches other
/// people's prompts, and a persistent key's storage and wrapping depend on
/// system services outside this process, so it keeps no persistent cache key:
/// its caches use a random key held only in this process's memory and are not
/// reused after a restart. Serving only this Mac's owner keeps the persistent
/// key.
public enum SSDCacheKeyScope {
    /// Called by the network-serving entry point before any slot is built;
    /// from then on, for the life of the process, every SSD cache key is the
    /// process key. It cannot be undone.
    public static func useProcessKeyForNetworkServing() {
        networkServingLatch.withLock { $0 = true }
    }

    static var networkServing: Bool { networkServingLatch.withLock { $0 } }

    private static let networkServingLatch = os.OSAllocatedUnfairLock(initialState: false)
}

/// Shared key hierarchy for both encrypted SSD payload layouts. A test-only
/// ephemeral key is never persisted and cannot supply restart warmth; neither
/// can network serving's process key (`SSDCacheKeyScope`).
struct SSDCacheKeyMaterial {
    let key: SymmetricKey
    let ephemeral: Bool

    enum Failure: Error, CustomStringConvertible {
        case persistentKeyUnavailable(any Error)
        case ephemeralKeyUnavailable

        var description: String {
            switch self {
            case .persistentKeyUnavailable(let error): "persistent key unavailable: \(error)"
            case .ephemeralKeyUnavailable: "ephemeral key unavailable"
            }
        }
    }

    typealias PersistentLoader = @Sendable (SSDPersistentTestKeyNamespace?) async throws -> SymmetricKey

    /// Network serving's key: random, created once per process, never written.
    /// One key for the process keeps a slot's cache across its own rebuilds.
    static let processKey = SymmetricKey(size: .bits256)

    /// `networkServing`: no persistent key is opened, created or retired; the
    /// key is `processKey` (`SSDCacheKeyScope`).
    static func load(
        environment: [String: String],
        persistentTestNamespace: SSDPersistentTestKeyNamespace? = nil,
        persistentLoader: PersistentLoader? = nil,
        retireEarlierGenerations: (() -> Void)? = nil,
        networkServing: Bool = SSDCacheKeyScope.networkServing
    ) async throws -> Self {
        try persistentTestNamespace?.validate(environment: environment)
        if networkServing { return Self(key: processKey, ephemeral: true) }
        let allowEphemeral = SSDPrefixCacheFactory.ephemeralAllowed(environment: environment)
        let forceEphemeral = SSDPrefixCacheFactory.forceEphemeralKey(environment: environment)
        if !forceEphemeral {
            // Before the production key is opened or created, on every path
            // (including the DEBUG key file): earlier generations are deleted,
            // retried at every load, and never read. A test that supplies its
            // own loader supplies its own retirement, so it never reaches the
            // Keychain.
            if persistentTestNamespace == nil {
                if let retireEarlierGenerations {
                    retireEarlierGenerations()
                } else if persistentLoader == nil {
                    KeychainWrappedKEKStorage.retireEarlierGenerations()
                }
            }
            do {
                let loadPersistent = persistentLoader ?? defaultPersistentLoader(environment: environment)
                let key = try await loadPersistent(persistentTestNamespace)
                return Self(key: key, ephemeral: false)
            } catch {
                guard allowEphemeral, persistentTestNamespace == nil else {
                    throw Failure.persistentKeyUnavailable(error)
                }
            }
        }
        let kek = KVCacheKEK(
            wrapper: InMemoryKeyWrappingService(),
            storage: InMemoryWrappedKEKStorage(identifier: "ephemeral-ssd"))
        guard let key = try? await kek.loadOrCreate() else { throw Failure.ephemeralKeyUnavailable }
        return Self(key: key, ephemeral: true)
    }

    private static func defaultPersistentLoader(environment: [String: String]) -> PersistentLoader {
        #if DEBUG
        // Qualification builds without a keychain access group read an
        // operator-created key file instead. An explicit test namespace keeps
        // its own isolated enclave hierarchy.
        if let path = SSDDebugCacheKeyFile.selectedPath(environment: environment) {
            return { namespace in
                if let namespace { return try await loadPersistentKey(namespace) }
                return try SSDDebugCacheKeyFile.load(path: path)
            }
        }
        #endif
        return loadPersistentKey
    }

    private static func loadPersistentKey(_ namespace: SSDPersistentTestKeyNamespace?) async throws -> SymmetricKey {
        // Plain find-or-create under the test namespace's label. Do not use
        // the verified-load repair path, which may delete/recreate a key.
        let enclave = try PersistentEnclaveKey.loadOrCreate(
            accessGroup: namespace?.accessGroup, label: namespace?.enclaveLabel)
        let kek = KVCacheKEK(
            wrapper: SecureEnclaveKeyWrappingService(enclaveKey: enclave),
            storage: KeychainWrappedKEKStorage(
                service: namespace?.wrappedKEKService ?? KeychainWrappedKEKStorage.defaultService,
                account: namespace?.wrappedKEKAccount ?? KeychainWrappedKEKStorage.defaultAccount,
                accessGroup: namespace?.accessGroup ?? KeychainAccessGroup.ownKeys()))
        return try await kek.loadOrCreate()
    }
}
