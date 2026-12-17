import DarkbloomClusterSecurity
import Foundation
import Testing
@testable import ProviderCore

/// The keychain access group of the Secure Enclave key, the SSD cache key and
/// the link keys: a release build always uses its key epoch's group for its
/// environment; only a debug build reads `DARKBLOOM_KEYCHAIN_ACCESS_GROUP`. No
/// keychain item is read or written.
@Suite struct KeychainAccessGroupTests {
    static let other = "TEAMID0000.io.example"
    static let environment = [KeychainAccessGroup.environmentKey: other]

    @Test func eachEnvironmentHasItsEpochsGroupBesideTheSharedOne() {
        #expect(KeychainAccessGroup.shared == "SLDQ2GJ6TL.io.darkbloom.provider")
        #expect(KeychainAccessGroup.keyEpoch == 2, "raising it is a release decision (provider-release.md, Key epoch)")
        // The signing script names the same groups (scripts/prepare-app-attest-entitlements.py reads keyEpoch from
        // this module's source; its tests pin the same spelling).
        #expect(KeychainAccessGroup.keyGroup(environment: .prod) == "SLDQ2GJ6TL.io.darkbloom.provider.keys.e2")
        #expect(KeychainAccessGroup.keyGroup(environment: .dev) == "SLDQ2GJ6TL.io.darkbloom.provider.dev.keys.e2")
        #expect(KeychainAccessGroup.keyGroup(environment: .staging) == "SLDQ2GJ6TL.io.darkbloom.provider.staging.keys.e2")
        #expect(KeychainAccessGroup.keyGroup(environment: .pentest) == "SLDQ2GJ6TL.io.darkbloom.provider.pentest.keys.e2")
        #expect(KeychainAccessGroup.keyGroup(environment: .prod, epoch: 3) == "SLDQ2GJ6TL.io.darkbloom.provider.keys.e3")
        #expect(KeychainAccessGroup.currentKeys == KeychainAccessGroup.keyGroup(environment: .current))
        let groups = BuildEnvironment.allCases.flatMap { environment in
            [2, 3].map { KeychainAccessGroup.keyGroup(environment: environment, epoch: $0) }
        }
        #expect(Set(groups).count == groups.count, "no group is another environment's or epoch's")
        #expect(!groups.contains(KeychainAccessGroup.shared))
        // The namespace rules of a keychain group accept it.
        #expect(groups.allSatisfy { group in
            group.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 }
        })
    }

    @Test func theRetiredGroupsAreTheSharedOneAndThePreviousEpochs() {
        for environment in BuildEnvironment.allCases {
            #expect(KeychainAccessGroup.retired(environment: environment, epoch: 2) == [KeychainAccessGroup.shared])
            #expect(KeychainAccessGroup.retired(environment: environment, epoch: 3)
                    == [KeychainAccessGroup.shared, KeychainAccessGroup.keyGroup(environment: environment, epoch: 2)])
            #expect(!KeychainAccessGroup.retired(environment: environment).contains(KeychainAccessGroup.keyGroup(environment: environment)))
        }
    }

    @Test func releaseBuildsUseTheirEpochsGroupWhateverTheEnvironment() {
        #expect(KeychainAccessGroup.ownKeys(environment: Self.environment, readsEnvironment: false)
                == KeychainAccessGroup.currentKeys)
        #expect(PersistentEnclaveKey.defaultAccessGroup == KeychainAccessGroup.currentKeys)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pairing-\(UUID().uuidString)")
        #expect(ClusterKeychainEdgeSecretVault.install(pairingDirectory: directory, environment: .prod,
                                                       processEnvironment: Self.environment, readsEnvironment: false).accessGroup
                == KeychainAccessGroup.currentKeys, "the link keys use the same group")
    }

    @Test func theCacheKeyEntryNamesItsGroup() {
        #expect(KeychainWrappedKEKStorage().accessGroup == KeychainAccessGroup.ownKeys())
        #expect(KeychainWrappedKEKStorage(accessGroup: Self.other).accessGroup == Self.other)
    }

    @Test func debugBuildsReadTheEnvironment() {
        #expect(KeychainAccessGroup.ownKeys(environment: Self.environment, readsEnvironment: true) == Self.other)
        #expect(KeychainAccessGroup.ownKeys(environment: [KeychainAccessGroup.environmentKey: ""], readsEnvironment: true)
                == KeychainAccessGroup.currentKeys)
    }

    @Test func anExplicitGroupWins() {
        for reads in [false, true] {
            #expect(KeychainAccessGroup.ownKeys(override: "TEAMID0001.io.test", environment: Self.environment,
                                                readsEnvironment: reads) == "TEAMID0001.io.test")
        }
    }

    @Test func thisBuildReadsTheEnvironmentOnlyWhenItIsADebugBuild() {
        #if DEBUG
        #expect(KeychainAccessGroup.readsEnvironmentInThisBuild)
        #else
        #expect(!KeychainAccessGroup.readsEnvironmentInThisBuild)
        #endif
    }
}
