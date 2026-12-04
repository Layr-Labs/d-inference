// Copyright © 2026 Eigen Labs.

import CryptoKit

/// Shared key hierarchy for both encrypted SSD payload layouts. A test-only
/// ephemeral key is never persisted and cannot supply restart warmth.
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

    static func load(
        environment: [String: String],
        persistentTestNamespace: SSDPersistentTestKeyNamespace? = nil,
        persistentLoader: PersistentLoader? = nil,
        retireEarlierGenerations: (() -> Void)? = nil
    ) async throws -> Self {
        try persistentTestNamespace?.validate(environment: environment)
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
