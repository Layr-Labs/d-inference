import Foundation

/// The keychain access groups of the provider's keys: the Secure Enclave key,
/// the SSD cache key and the pairing's link keys (`PersistentEnclaveKey`,
/// `KeychainWrappedKEKStorage`, `ClusterKeychainEdgeSecretVault.install`).
///
/// A signed build holds these groups (`keychain-access-groups`, which
/// `scripts/prepare-app-attest-entitlements.py` writes at signing):
///
/// - `shared`, the app identifier, which every Darkbloom-signed build holds
///   however old it is. Builds before key epochs kept their keys here, so any
///   of them could open the others'. Items without an explicit group (the App
///   Attest key record, the local router's account key) stay here.
/// - `currentKeys`, the group of this build's key epoch and environment, where
///   the keys live. The provisioning profile grants `TEAMID.*`, and no build of
///   an earlier epoch names a later epoch's group, so securityd refuses such a
///   build every key in it.
/// - From epoch 3 on, the previous epoch's group as well, only so that its
///   keys can be deleted (`retired(environment:)`).
///
/// Only a debug build (tests, development) reads `environmentKey`.
public enum KeychainAccessGroup {
    public static let shared = "SLDQ2GJ6TL.io.darkbloom.provider"
    public static let environmentKey = "DARKBLOOM_KEYCHAIN_ACCESS_GROUP"

    /// The key epoch. Raise it in the release that closes a way to run code in,
    /// or read the keychain or memory of, a Darkbloom-signed provider: no build
    /// of an earlier epoch can then open the keys, and every Mac makes new ones
    /// (docs/operations/provider-release.md, "Key epoch"). Epoch 1 was the
    /// shared group. `scripts/prepare-app-attest-entitlements.py` reads this line.
    public static let keyEpoch = 2

    /// The group of `environment`'s keys in `epoch` (2 or later): `shared`, then
    /// the environment for a dev or staging build, then `.keys.e<epoch>`.
    public static func keyGroup(environment: BuildEnvironment, epoch: Int = keyEpoch) -> String {
        precondition(epoch >= 2, "key epoch 1 is the shared group")
        let scope = environment == .prod ? "" : "." + environment.rawValue
        return shared + scope + ".keys.e" + String(epoch)
    }

    /// The groups where earlier epochs kept `environment`'s keys: the shared
    /// group and, from epoch 3 on, the previous epoch's.
    public static func retired(environment: BuildEnvironment, epoch: Int = keyEpoch) -> [String] {
        epoch > 2 ? [shared, keyGroup(environment: environment, epoch: epoch - 1)] : [shared]
    }

    /// This build's key group.
    public static let currentKeys = keyGroup(environment: .current)

    /// The group this process keeps its keys in: `override`; else, where
    /// `readsEnvironment` (a debug build), a non-empty `environmentKey`; else
    /// `currentKeys`, the group the signature grants.
    public static func ownKeys(override: String? = nil,
                               environment: [String: String] = ProcessInfo.processInfo.environment,
                               readsEnvironment: Bool = readsEnvironmentInThisBuild) -> String {
        if let override { return override }
        if readsEnvironment, let group = environment[environmentKey], !group.isEmpty { return group }
        return currentKeys
    }

    /// Whether this build reads `environmentKey`.
    public static var readsEnvironmentInThisBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
}
