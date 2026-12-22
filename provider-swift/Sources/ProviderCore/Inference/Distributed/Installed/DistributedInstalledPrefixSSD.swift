import Foundation

/// The SSD tier of the native rank's prompt-prefix cache, as this owner
/// configures it in the rank's environment. On by default, with the prefix
/// cache, under the product's cache settings (`ClusterPrefixCacheSettings`:
/// the saved cache directory or this user's caches, the product's prefix
/// cache gate, disk budget rule, daily write cap and TTL): records go under
/// `<cache base>/<namespace>/cluster-prefix-v1` (`darkbloom` in production; beside the product's own
/// `kv3` tier, which it never touches) and are encrypted and named with this
/// owner's key: a random key of this owner process, held only in its memory and
/// never written. No owner opens or derives from the product's Secure
/// Enclave-rooted key (as single-Mac network serving, `SSDCacheKeyScope`): a
/// pair may serve other people's prompts, and a persistent key's storage and
/// unwrapping depend on system services outside this process. An owner serves
/// one session (`cluster worker-owner --stdio`), so the records last that
/// session; the next rank that loads the plan deletes what it cannot read, and
/// the TTL removes the rest. Each Mac's rank seals only its own Mac's records,
/// so the two owners' keys need not agree and no key crosses the link. No key
/// is ever kept in a file: a key file an earlier build wrote
/// (`cluster-device/prefix-ssd-v1.key`) is deleted, never read.
///
/// The rank receives the key bytes only as a line of its input, bound to its
/// epoch and rank (`ClusterWorkerPrefixSSDKey`, sent with the data-plane
/// credential), never in its environment or on its command line: an
/// environment is readable by every process of the same user for the
/// process's whole life. A worker built before this delivery is refused
/// (`DistributedInstalledWorkerFeatures.acceptsPrefixSSDKeyInput`), and a
/// current worker refuses a key in its environment.
///
/// The rank expires records after 30 minutes without use, the product SSD
/// tier's ceiling, and deletes every record a different key wrote.
///
/// `DARKBLOOM_CLUSTER_PREFIX_SSD=off` in this owner's environment turns the
/// tier off for diagnosis (the rank deletes what it kept);
/// `DARKBLOOM_CLUSTER_PREFIX_SSD_DIR` (absolute) moves the root; the rank's
/// budget switches (`..._MAX_GB`, `..._MAX_RECORDS`, `..._TTL_SECONDS`,
/// `..._STRIDE`, `..._MIN_TOKENS`, `..._MAX_WRITE_GB_PER_DAY`,
/// `..._MIN_FREE_GB`) pass through unchanged; the rank bounds each. The plan's
/// stop margin reaches the rank (`..._STOP_MARGIN_MS`) so the tier's close
/// before the model's release fits in the time this owner gives the release.
enum DistributedInstalledPrefixSSD {
    static let switchName = "DARKBLOOM_CLUSTER_PREFIX_SSD"
    static let directoryName = DeveloperSwitch.clusterPrefixSSDDirectory.environmentKey
    static let stopMarginName = "DARKBLOOM_CLUSTER_PREFIX_SSD_STOP_MARGIN_MS"
    static let passedThrough = ["MAX_GB", "MAX_RECORDS", "TTL_SECONDS", "STRIDE", "MIN_TOKENS",
                                "MAX_WRITE_GB_PER_DAY", "MIN_FREE_GB"].map { "DARKBLOOM_CLUSTER_PREFIX_SSD_" + $0 }

    /// This owner process's key: random, held only in memory, never written.
    static let processKey: Data = {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }()

    /// The key file earlier builds wrote in the device directory.
    static let earlierKeyFileName = "prefix-ssd-v1.key"

    /// Deletes the key file an earlier build wrote, without following a link
    /// (a missing directory or file is fine; a directory that is not the
    /// user's own, or is reached through a link, is left as it is).
    static func deleteEarlierKeyFile(deviceDirectory: URL) {
        guard let directory = try? ClusterConfigurationFiles.directory(deviceDirectory) else { return }
        defer { Darwin.close(directory.descriptor) }
        _ = unlinkat(directory.descriptor, earlierKeyFileName, 0)
    }

    /// The built-in root (no pinned cache volume); `ClusterPrefixCacheSettings.root`.
    static func root(home: URL) -> URL { ClusterPrefixCacheSettings.defaultRoot(home: home) }

    /// The variables to add to the native rank's environment: the tier's
    /// directory, switch and budgets, never its key (`key`). Empty when the
    /// prefix cache itself is off (the rank then keeps nothing anywhere).
    /// The root, budget, write cap and TTL come from the product's settings
    /// (`settings`, installed once per owner by the `cluster worker-owner`
    /// command from the saved provider configuration and the product's
    /// switches; the built-in root otherwise); the cluster-only switches
    /// below are diagnosis overrides.
    static func environment(home: URL, deviceDirectory: URL, ownerEnvironment: [String: String], prefixCacheOff: Bool,
                            settings: ClusterPrefixCacheSettings? = nil,
                            stopMarginNanoseconds: UInt64? = nil) -> [String: String] {
        let product = settings ?? productSettings(home: home)
        guard !prefixCacheOff, product.prefixCacheEnabled else { return [:] }
        var directory = product.root.path
        if let value = DeveloperSwitch.clusterPrefixSSDDirectory.value(environment: ownerEnvironment), value.hasPrefix("/"),
           value.utf8.count <= 1024,
           !value.split(separator: "/").contains("..") {
            directory = value
        }
        if let value = ownerEnvironment[switchName]?.lowercased(), ["off", "0", "false", "no"].contains(value) {
            return [switchName: "off", directoryName: directory]
        }
        var result = [directoryName: directory]
        result.merge(product.rankSwitches) { current, _ in current }
        if let margin = stopMarginNanoseconds {
            result[stopMarginName] = String(min(600_000, max(1_000, margin / 1_000_000)))
        }
        for name in passedThrough {
            if let value = ownerEnvironment[name], value.utf8.count <= 12, value.allSatisfy(\.isNumber) { result[name] = value }
        }
        return result
    }

    /// The 32-byte key the native rank receives on its input, exactly when
    /// `environment` configures the tier on (a directory and no off switch);
    /// nil otherwise, and the rank is then started without `--prefix-ssd-key`.
    static func key(home: URL, deviceDirectory: URL, ownerEnvironment: [String: String], prefixCacheOff: Bool,
                    settings: ClusterPrefixCacheSettings? = nil) -> Data? {
        let configured = environment(home: home, deviceDirectory: deviceDirectory, ownerEnvironment: ownerEnvironment,
            prefixCacheOff: prefixCacheOff, settings: settings)
        guard configured[directoryName] != nil, configured[switchName] == nil else { return nil }
        return ownerKey(deviceDirectory: deviceDirectory)
    }

    // MARK: the product's settings

    /// Installed once by the `cluster worker-owner` command (and by the setup
    /// commands that need the root): the product's caching surface resolved
    /// for this Mac. Without it the built-in root with the rank's defaults.
    static func installProductSettings(_ value: ClusterPrefixCacheSettings?) {
        state.withLock { $0.product = value }
    }

    static func productSettings(home: URL) -> ClusterPrefixCacheSettings {
        state.withLock { $0.product } ?? .builtIn(home: home)
    }

    // MARK: the owner key

    /// This owner's key for ranks whose device directory is `deviceDirectory`:
    /// always `processKey`. The first call for a directory in this process
    /// deletes the key file an earlier build wrote there (see the type).
    static func ownerKey(deviceDirectory: URL) -> Data {
        let path = deviceDirectory.path
        let first = state.withLock { $0.swept.insert(path).inserted }
        if first { deleteEarlierKeyFile(deviceDirectory: deviceDirectory) }
        return processKey
    }

    private struct State {
        var swept: Set<String> = []
        var product: ClusterPrefixCacheSettings?
    }
    private static let state = DistributedInstalledPrefixSSDState(State())

    private final class DistributedInstalledPrefixSSDState: @unchecked Sendable {
        private let lock = NSLock()
        private var value: State
        init(_ value: State) { self.value = value }
        func withLock<T>(_ body: (inout State) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(&value) }
    }
}
