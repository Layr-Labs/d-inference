import DarkbloomClusterSecurity
import Foundation
import Testing
@testable import ProviderCore

/// The keys earlier key epochs kept (the shared keychain group, and from epoch
/// 3 on the previous epoch's): this build deletes its environment's Secure
/// Enclave keys and link keys there at every start, and never reads them. A
/// recorder stands in for the Keychain (test binaries hold no keychain access
/// group).
@Suite struct EarlierKeyRetirementTests {
    @Test func theItemsAreThisEnvironmentsOwnInEveryRetiredGroup() {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("retire-home-\(UUID().uuidString)")
        for environment in BuildEnvironment.allCases {
            let directory = ClusterUserPaths.pairingDirectory(home: home, environment: environment)
            let prefix = environment.keychainServicePrefix
            let linkKeys = ClusterKeychainEdgeSecretVault.install(pairingDirectory: directory, environment: environment,
                                                                  processEnvironment: [:]).service
            let expected = KeychainAccessGroup.retired(environment: environment).flatMap { group -> [EarlierKeyRetirement.Item] in
                [.identityKey(group: group, label: prefix + ".provider.attestation-signing.v2"),
                 .identityKey(group: group, label: prefix + ".provider.attestation-signing.v1"),
                 .linkKeys(group: group, service: linkKeys)]
            }
            #expect(EarlierKeyRetirement.items(environment: environment, pairingDirectory: directory) == expected)
        }
        // Epoch 2 retires the shared group, with the label the builds before key epochs used: the group, not the
        // label, moved.
        #expect(EarlierKeyRetirement.items().first
                == .identityKey(group: KeychainAccessGroup.shared, label: PersistentEnclaveKey.defaultLabel))
        #expect(!EarlierKeyRetirement.items().contains { item in
            switch item {
            case .identityKey(let group, _), .linkKeys(let group, _): group == KeychainAccessGroup.currentKeys
            }
        }, "this epoch's own keys are never retired")
    }

    @Test func everyItemIsDeletedAtEveryStart() {
        let items = EarlierKeyRetirement.items()
        let deleted = Recorder()
        #expect(EarlierKeyRetirement.run(items: items, ownsItsEpochsKeys: true) { deleted.append($0) }.isEmpty)
        // Not once per install: an item an earlier build creates again after a rollback goes at the next start.
        #expect(EarlierKeyRetirement.run(items: items, ownsItsEpochsKeys: true) { deleted.append($0) }.isEmpty)
        #expect(deleted.items == items + items)
    }

    @Test func aFailedDeletionIsReportedAndRetried() {
        struct Locked: Error {}
        let items = EarlierKeyRetirement.items()
        let attempts = Recorder()
        let failed = EarlierKeyRetirement.run(items: items, ownsItsEpochsKeys: true) { item in
            attempts.append(item)
            if case .identityKey = item { throw Locked() }
        }
        #expect(failed == items.filter { if case .identityKey = $0 { true } else { false } })
        #expect(attempts.items == items, "one failure does not stop the others")
        #expect(EarlierKeyRetirement.run(items: items, ownsItsEpochsKeys: true) { attempts.append($0) }.isEmpty)
    }

    @Test func aBuildWithoutTheGroupReportsEachItemWithoutStopping() {
        let items = EarlierKeyRetirement.items()
        let failed = EarlierKeyRetirement.run(items: items, ownsItsEpochsKeys: true) { item in
            switch item {
            case .identityKey: throw PersistentEnclaveKeyError.missingEntitlement
            case .linkKeys: throw ClusterEdgeSecretVaultFailure.notEntitled
            }
        }
        #expect(failed == items)
    }

    @Test func aProcessWhoseKeysAreNotItsEpochsRetiresNothing() {
        let attempts = Recorder()
        #expect(EarlierKeyRetirement.run(items: EarlierKeyRetirement.items(), ownsItsEpochsKeys: false) {
            attempts.append($0)
        }.isEmpty)
        #expect(attempts.items.isEmpty)
        // A debug build's override is such a process.
        let overridden = KeychainAccessGroup.ownKeys(environment: [KeychainAccessGroup.environmentKey: "TEAMID0000.io.example"],
                                                     readsEnvironment: true)
        #expect(overridden != KeychainAccessGroup.currentKeys)
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [EarlierKeyRetirement.Item] = []
        func append(_ item: EarlierKeyRetirement.Item) { lock.withLock { recorded.append(item) } }
        var items: [EarlierKeyRetirement.Item] { lock.withLock { recorded } }
    }
}
