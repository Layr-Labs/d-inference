import DarkbloomClusterSecurity
import Foundation
import os

private let logger = Logger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "keychain-key-epoch")

/// Deletes the keys earlier key epochs kept for this environment
/// (`KeychainAccessGroup.retired(environment:)`: the shared group, which every
/// Darkbloom-signed build holds however old it is, and from epoch 3 on the
/// previous epoch's group): the Secure Enclave keys and the link keys of this
/// install's pairing store. (The SSD cache key's entries there go at each load
/// of the cache key: `KeychainWrappedKEKStorage.retireEarlierGenerations`.)
///
/// It runs before this build opens its own Secure Enclave key, at each start
/// of the provider and of a pairing (and when unenroll deletes that key,
/// `LocalDataCleanup`), so an item an earlier build creates again after a
/// rollback is removed by the next start of this one. Nothing is read.
/// An item already gone is not an error; a failure is logged and retried at the
/// next start. A process whose keys are not in its epoch's group (a debug
/// build's override) retires nothing.
enum EarlierKeyRetirement {
    enum Item: Equatable, Sendable {
        case identityKey(group: String, label: String)
        case linkKeys(group: String, service: String)
    }

    /// This environment's items in every retired group.
    static func items(environment: BuildEnvironment = .current,
                      pairingDirectory: URL = DistributedInstalledLinkSecret.installPairingDirectory) -> [Item] {
        let labels = ["v2", "v1"].map { environment.keychainServicePrefix + ".provider.attestation-signing." + $0 }
        let linkKeys = ClusterKeychainEdgeSecretVault.install(pairingDirectory: pairingDirectory, environment: environment,
                                                              readsEnvironment: false).service
        return KeychainAccessGroup.retired(environment: environment).flatMap { group in
            labels.map { Item.identityKey(group: group, label: $0) } + [.linkKeys(group: group, service: linkKeys)]
        }
    }

    /// Deletes every item (`items()` when nil) and returns the ones that could
    /// not be deleted.
    @discardableResult
    static func run(items: [Item]? = nil,
                    ownsItsEpochsKeys: Bool = KeychainAccessGroup.ownKeys() == KeychainAccessGroup.currentKeys,
                    delete: (Item) throws -> Void = deleteFromKeychain) -> [Item] {
        guard ownsItsEpochsKeys else { return [] }
        var failed: [Item] = []
        for item in items ?? Self.items() {
            do { try delete(item) } catch {
                failed.append(item)
                // A build without the Keychain access group cannot have such an item.
                if isMissingEntitlement(error) { continue }
                logger.warning("a key an earlier key epoch kept could not be removed yet (\(String(describing: error), privacy: .public)); retried at the next start")
            }
        }
        return failed
    }

    static func deleteFromKeychain(_ item: Item) throws {
        switch item {
        case .identityKey(let group, let label):
            try PersistentEnclaveKey.delete(accessGroup: group, label: label)
        case .linkKeys(let group, let service):
            if case .failed(let failure) = ClusterKeychainEdgeSecretVault(service: service, accessGroup: group).deleteAll() {
                throw failure
            }
        }
    }

    private static func isMissingEntitlement(_ error: any Error) -> Bool {
        switch error {
        case PersistentEnclaveKeyError.missingEntitlement, ClusterEdgeSecretVaultFailure.notEntitled: true
        default: false
        }
    }
}
