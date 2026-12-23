import Darwin
import Foundation

/// An invocation's immutable operator settings. Installed before model loading;
/// factories, maintenance and descriptor I/O all consult the same snapshot.
public enum CacheStorage {
    /// `<encryptedCacheNamespace>/kv3`. Each build environment has its own
    /// namespace, so a dev and a production provider on the same Mac never
    /// share a payload root, an epoch record or a write-budget ledger.
    static let rootDirectoryName = directoryName(for: .current)

    static func directoryName(for environment: BuildEnvironment) -> String {
        environment.encryptedCacheNamespace + "/kv3"
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var settings = CacheSettings()
    }
    private static let state = State()

    public static func configure(_ settings: CacheSettings) throws {
        try settings.validate()
        state.lock.withLock { state.settings = settings }
    }

    static var settings: CacheSettings { state.lock.withLock { state.settings } }

    public static var defaultRoot: URL { defaultRoot(for: .current) }

    public static func defaultRoot(for environment: BuildEnvironment) -> URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent(directoryName(for: environment), isDirectory: true)
    }

    public static func root(for settings: CacheSettings) -> URL {
        root(for: settings, environment: .current)
    }

    /// A configured directory is a parent: the environment namespace is added
    /// under it too, so two environments on one volume never share a root.
    public static func root(for settings: CacheSettings, environment: BuildEnvironment) -> URL {
        guard let directory = settings.directory else { return defaultRoot(for: environment) }
        return URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent(directoryName(for: environment), isDirectory: true)
    }

    public static func dailyWriteBytes(
        settings: CacheSettings, environment: [String: String]
    ) -> Int {
        chosenDailyWriteBytes(settings: settings, environment: environment)
            ?? SSDPrefixCachePolicy.writeThroughBytesPerDay
    }

    /// The limit while new checkpoints can wait in memory, and on Macs too small for that.
    public static func waitingDailyWriteBytes(settings: CacheSettings, environment: [String: String]) -> Int {
        chosenDailyWriteBytes(settings: settings, environment: environment)
            ?? defaultDailyWriteBytes(root: root(for: settings))
    }

    /// The owner's own limit: an explicit saved choice wins over a stale
    /// launchd environment. Nil leaves the default for the cache's disk.
    static func chosenDailyWriteBytes(settings: CacheSettings, environment: [String: String]) -> Int? {
        if let gb = settings.dailyWriteGB { return Int(gb * 1_000_000_000) }
        return SSDPrefixCachePolicy.environmentMaxWriteBytesPerDay(environment: environment)
    }

    /// What a store may write: `ordinary` as through 0.11.2, `waiting` while new
    /// checkpoints can wait in memory, and on Macs too small for that. An owner's
    /// limit is the same in both and keeps its ledger; the default for the disk
    /// has its own.
    struct WriteLimits {
        let bytesPerDay: Int
        let budget: SSDWriteBudget?
        let waiting: SSDWriteRootBudget?
        let waitingApplies: @Sendable () -> Bool
    }

    static func writeLimits(
        payloadRoot: URL, isolated: Bool, repeatReserveFraction: Double, heldFiles: SSDHeldFiles?,
        environment: [String: String], physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) throws -> WriteLimits {
        let chosen = chosenDailyWriteBytes(settings: settings, environment: environment)
        let bytes = chosen ?? SSDPrefixCachePolicy.writeThroughBytesPerDay
        let budget = try makeWriteBudget(maxWriteBytesPerDay: bytes, payloadRoot: payloadRoot, isolated: isolated)
        guard let heldFiles else {
            let shared = SSDPrefixCachePolicy.sharedWriteBudget(environment: environment)
                ? SSDWriteSharedBudgetRegistry.shared.account(
                    root: payloadRoot, capBytesPerDay: bytes, repeatReserveFraction: repeatReserveFraction,
                    writeBudget: budget)
                : nil
            return .init(bytesPerDay: bytes, budget: budget, waiting: shared, waitingApplies: { true })
        }
        let waitingBytes = chosen ?? defaultDailyWriteBytes(root: payloadRoot)
        let waitingBudget = chosen == nil
            ? try makeWriteBudget(maxWriteBytesPerDay: waitingBytes, payloadRoot: payloadRoot, isolated: isolated,
                                  fileName: SSDWriteBudget.diskDefaultFileName)
            : budget
        let waiting = SSDWriteSharedBudgetRegistry.shared.account(
            root: payloadRoot, capBytesPerDay: waitingBytes, repeatReserveFraction: repeatReserveFraction,
            burstFraction: SSDPrefixCachePolicy.burstFraction(environment: environment),
            ordered: SSDPrefixCachePolicy.writeOrder(environment: environment), writeBudget: waitingBudget)
        let isSmallMac = physicalMemoryBytes < SSDHeldFilesPolicy.minimumPhysicalBytes
        return .init(bytesPerDay: bytes, budget: budget, waiting: waiting,
                     waitingApplies: { [weak heldFiles] in isSmallMac || heldFiles?.isActive == true })
    }

    static func defaultDailyWriteBytes(root: URL) -> Int {
        SSDPrefixCachePolicy.defaultMaxWriteBytesPerDay(
            diskCapacityBytes: SSDPrefixCache.volumeSpace(at: root)?.capacity)
    }

    static func validateSelection() throws {
        let value = settings
        guard let directory = value.directory else { return }
        let observed = try CacheVolume.inspect(directory: directory)
        guard observed.uuid == value.volumeUUID?.lowercased() else {
            throw CacheStorageError("Selected cache volume is missing or has changed; caching is disabled until the pinned volume returns.")
        }
    }

    /// Called after each descriptor open, and BEFORE mkdirat on a configured
    /// volume. Unplug/replacement cannot create fallback directories on the host.
    static func validateOpenedDirectory(
        _ fd: Int32, at directory: URL, configuration: CacheSettings? = nil,
        protectionReader: (Int32, String) throws -> CacheVolumeProtection = CacheVolumeProtection.inspect
    ) throws {
        let value = configuration ?? settings
        guard let rawBase = value.directory else { return }
        let base = normalizedPath(rawBase)
        let path = normalizedPath(directory.path)
        guard path == base || path.hasPrefix(base + "/") else { return }
        let uuid = try CacheVolume.validateDescriptor(fd)
        guard uuid == value.volumeUUID?.lowercased() else {
            throw CacheStorageError("Cache volume identity changed; refusing disk I/O.")
        }
        try CacheDirectoryPermissions.validate(fd)
        // Every active directory walk passes the selected base once. Recheck
        // encryption there, before any payload operation or child creation,
        // without a Disk Arbitration query for each model/fanout component.
        if path == base {
            let protection = try protectionReader(fd, uuid)
            try CacheVolume.validateEncryption(internalVolume: protection.internalVolume,
                                               encryptedVolume: protection.encryptedVolume)
        }
    }

    static func validateCreation(at directory: URL, configuration: CacheSettings? = nil) throws {
        // Never recreate the selected directory itself. It is operator-owned
        // and must already exist on the mounted, pinned volume.
        let path = normalizedPath(directory.path)
        if let base = (configuration ?? settings).directory.map(normalizedPath),
           path == base || base.hasPrefix(path + "/") {
            throw CacheStorageError("Selected cache directory is missing. Mount the pinned volume before caching.")
        }
    }

    static func canonicalPath(_ path: String) -> String {
        // Normalize only known system aliases textually. Resolving symlinks
        // before the descriptor walk would bypass its O_NOFOLLOW checks.
        if path == "/tmp" || path.hasPrefix("/tmp/")
            || path == "/var" || path.hasPrefix("/var/") { return "/private" + path }
        return path
    }

    private static func normalizedPath(_ path: String) -> String {
        // Foundation's standardization can resolve existing symlinks and
        // rewrite /private/var back to /var. Compare lexical paths only, using
        // the same known system aliases as the no-follow descriptor walk.
        "/" + canonicalPath(path).split(separator: "/").joined(separator: "/")
    }

    static func makeWriteBudget(
        maxWriteBytesPerDay: Int, payloadRoot: URL, isolated: Bool,
        fileName: String = SSDWriteBudget.defaultFileName
    ) throws -> SSDWriteBudget? {
        guard maxWriteBytesPerDay > 0 else { return nil }
        let root = try writeBudgetRoot(payloadRoot: payloadRoot, isolated: isolated)
        return try SSDWriteBudget(root: root, fileName: fileName)
    }

    static func writeBudgetRoot(
        payloadRoot: URL, isolated: Bool, defaultRoot: URL = CacheStorage.defaultRoot
    ) throws -> URL {
        // Keep endurance history off removable/untrusted media. Switching the
        // payload disk must not replenish the rolling-day allowance. Default
        // installations retain the existing ledger, including prior usage.
        let root = isolated ? payloadRoot : defaultRoot
        try SSDNoFollowIO.prepareDirectory(root)
        return root
    }
}
