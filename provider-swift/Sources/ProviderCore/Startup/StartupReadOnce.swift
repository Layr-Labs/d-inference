// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLLM
import ProviderCoreFoundation

/// One full read instead of two for a model its owner chose and this start
/// loads (`DARKBLOOM_START_READ_ONCE`).
///
/// A start that serves Darkbloom reads every chosen model in full for its
/// registration and each one it loads in full again. With the switch the first
/// read is made as the load's is (`VerifiedWeightFiles`), and the load takes
/// its digests instead of reading everything a second time. They are kept only
/// in this process, and the load still checks every chunk against them before
/// it uses a byte. Weights are kept for one model at most (`keepWeights`), in
/// the memory they were hashed in and shut until its load accepts the digest.
///
/// A load may take a read once, while every file is still the one that was
/// read, and only when the catalog's manifest names its digest. In every other
/// case it reads in full itself, as without the switch
/// (`ProviderLoop.weightReaderFromDisk`), and that read comes from the disk: the
/// first one leaves its files in the file cache for the load that takes it,
/// and a second read that got them from there would only agree with itself.
/// While another program holds a file there, such a read counts only if the
/// catalog's manifest names its digest and every file.
public final class StartupReadOnce: @unchecked Sendable {
    /// Off unless exactly `1`, the default on an M5 Ultra
    /// (`SDKFeatureDefaults.startupReadsOnce`).
    public static let environmentKey = "DARKBLOOM_START_READ_ONCE"

    public static func isOn(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[environmentKey] == "1"
    }

    /// What tests stand in for.
    struct Hooks: Sendable {
        var read: @Sendable (_ snapshotDir: URL, _ mode: VerifiedReadMode) -> VerifiedWeightFiles? = {
            VerifiedWeightFiles.read(snapshotDir: $0, mode: $1)
        }
        /// Takes a file out of the file cache; false when some of it may still
        /// be there. macOS also reports success for a file another program has
        /// locked in memory, so only one with nothing left there counts.
        var drop: @Sendable (_ file: URL) -> Bool = {
            // A file that is gone is in nobody's way.
            (PageCache.drop(fileAt: $0) && PageCache.residentBytes(fileAt: $0) == 0)
                || !FileManager.default.fileExists(atPath: $0.path)
        }
        /// Between two tries to take files out.
        var pause: @Sendable () -> Void = { usleep(100_000) }
        /// Tables read by rows carry a digest for every 4 KiB, a few hundred MB.
        var hasTables: @Sendable (_ snapshotDir: URL) -> Bool = {
            (try? Qwen4ExpPLETableRanges.byteRanges(inSnapshot: $0))?.isEmpty == false
        }
        /// The tensors the load of a model takes; nil where that isn't known.
        var weightsTaken: @Sendable (_ modelID: String, _ snapshotDir: URL) -> HeldWeightNames.Filter? = {
            HeldWeightNames.taken(byLoadOf: $0, in: $1)
        }
        var physicalMemory = ProcessInfo.processInfo.physicalMemory
    }

    struct KeptRead: Sendable {
        let files: VerifiedWeightFiles
        let directory: URL
        /// The identity of each file, taken before it was read.
        let identities: [VerifiedWeightHashStore.FileIdentity]

        /// Whether the snapshot still has exactly the files that were read. It
        /// only ever causes one more read: a file that was merely touched has
        /// changed here, and equal identities stand in for no check.
        var isUnchanged: Bool {
            VerifiedWeightHashStore.fileIdentities(snapshotDir: directory) == identities
        }
    }

    private struct Entry {
        let read: KeptRead
        let hasTables: Bool
    }

    private let mode: VerifiedReadMode
    private let hooks: Hooks
    private let lock = NSLock()
    private var kept: [String: Entry] = [:]
    private var modelKeepingWeights: String?
    /// The files each read may have left in the file cache, until they are
    /// cleared or a load goes on with the read. They outlive `end`.
    private var leftovers: [String: [URL]] = [:]
    private var hasEnded = false
    /// Files of thrown away reads leave the file cache here, one model after
    /// the other; a load about to read in full waits for it.
    private let clearing = DispatchQueue(label: "dev.darkbloom.read-once-clearing", qos: .utility)

    /// For a start; nil without the switch. `directories`: the snapshots of all
    /// models whose read may be kept. They stay in the file cache only if this
    /// Mac has the room for all of them.
    ///
    /// Also nil where files don't leave the file cache, tried with the smallest
    /// file of each snapshot that isn't empty: a model without a manifest could
    /// then never load.
    /// Such a start reads as without the switch.
    public static func forStart(
        directories: @autoclosure () -> [URL], environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> StartupReadOnce? {
        isOn(environment: environment) ? forStart(directories: directories(), hooks: Hooks()) : nil
    }

    static func forStart(directories: [URL], hooks: Hooks) -> StartupReadOnce? {
        for directory in directories {
            let sizes = files(of: [directory]).compactMap { file in
                (try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize).map { (file, $0) }
            }
            guard let smallest = sizes.filter({ $0.1 > 0 }).min(by: { $0.1 < $1.1 })?.0 else { continue }
            _ = try? Data(contentsOf: smallest)
            guard stillCached([smallest], hooks).isEmpty else {
                say("off for this start: files of \(directory.lastPathComponent) don't leave the file cache")
                return nil
            }
        }
        return StartupReadOnce(mode: .current(files: files(of: directories)), hooks: hooks)
    }

    init(mode: VerifiedReadMode, hooks: Hooks = Hooks()) {
        self.mode = mode
        self.hooks = hooks
    }

    static func files(of directories: [URL]) -> [URL] {
        directories.flatMap { directory in
            let (_, urls) = ModelScanner.collectWeightFiles(in: directory)
            return urls
        }
    }

    /// Before the first read: the one of `modelID` also keeps the weights its
    /// load will take, in the memory they are hashed in (`HeldWeightTensors`),
    /// so that load doesn't read them a second time. Only for the model that
    /// loads right behind its read while nobody is served
    /// (`ProviderLoop.modelKeepingWeights`). Where the read can't keep them
    /// (`VerifiedReadMode.holdingWeights`, `HeldWeightNames`), or anybody does
    /// away with it, the load reads them as without this.
    func keepWeights(of modelID: String) { lock.withLock { modelKeepingWeights = modelID } }

    /// The digest `WeightHasher.computeHash` gives, from one full read that is
    /// kept for the load of `modelID`. A snapshot that can't be read this way
    /// is hashed as without the switch, and nothing is kept.
    public func computeHash(snapshotDir: URL, modelID: String) -> String? {
        let identities = VerifiedWeightHashStore.fileIdentities(snapshotDir: snapshotDir)
        // Before the read: one that breaks off leaves files in the cache too.
        lock.withLock { leftovers[modelID] = Self.files(of: [snapshotDir]) }
        let weights = lock.withLock { modelKeepingWeights == modelID }
            ? hooks.weightsTaken(modelID, snapshotDir) : nil
        let mode = weights == nil ? mode : mode.holdingWeights(physicalMemory: hooks.physicalMemory)
        guard let identities,
            let files = VerifiedReadMode.$kept.withValue(weights, operation: { hooks.read(snapshotDir, mode) })
        else {
            _ = clearBeforeOwnRead(modelID)
            return WeightHasher.computeHash(snapshotDir: snapshotDir, modelID: modelID)
        }
        files.closeUntilNextRead()
        let read = KeptRead(files: files, directory: snapshotDir, identities: identities)
        let entry = Entry(read: read, hasTables: hooks.hasTables(snapshotDir))
        let isKept = lock.withLock {
            if !hasEnded { kept[modelID] = entry }
            return !hasEnded
        }
        if !isKept { throwAway(read, of: modelID) }
        Self.say("\(modelID) read in full for its registration (\(files.howRead)): \(files.digest.prefix(16))")
        return files.digest
    }

    /// The models this start loads, in order. Reads of any other go, and one
    /// with tables stays only for the first load, whose own read would hold
    /// their digests just as long.
    func keepOnly(_ plan: [String]) {
        throwAway { id, entry in !plan.contains(id) || (entry.hasTables && plan.first != id) }
    }

    func holds(_ modelID: String) -> Bool { lock.withLock { kept[modelID] != nil } }

    /// Whether weights kept from the read of `modelID` still wait for its load.
    func keepsWeights(of modelID: String) -> Bool {
        lock.withLock { kept[modelID]?.read.files.keepsWeights == true }
    }

    /// Why kept weights go before their load has taken them.
    enum Drop: String {
        case noRoom = "leave its load too little room: it reads its files again"
        case loadIsOver = "are freed: its first load ended without them"
    }

    /// Frees kept weights no load has taken; the digests stay. False when there
    /// are none.
    @discardableResult
    func dropKeptWeights(_ reason: Drop) -> Bool {
        let reads = lock.withLock { kept.map { ($0.key, $0.value.read) } }
        let freed = reads.filter { $0.1.files.dropHeldWeights() }
        for (modelID, _) in freed {
            Self.say("the weights kept for \(modelID) \(reason.rawValue)")
        }
        return !freed.isEmpty
    }

    /// The read of `modelID`, once; nil when there is none, or when a file or
    /// the list of files is no longer the one that was read.
    func take(_ modelID: String, directory: URL) -> KeptRead? {
        guard let read = lock.withLock({ kept.removeValue(forKey: modelID)?.read }) else { return nil }
        guard read.directory == directory, read.isUnchanged else {
            throwAway(read, of: modelID)
            Self.say("\(modelID) has changed files since that read: its load reads in full")
            return nil
        }
        return read
    }

    /// The load goes on with the read it took, and clears the files from the
    /// file cache itself when it is done with them.
    func goesOn(with modelID: String) { lock.withLock { leftovers[modelID] = nil } }

    /// A read nobody goes on with. Its files leave the file cache in the
    /// background, where `clearBeforeOwnRead` waits for them.
    func throwAway(_ read: KeptRead, of modelID: String) {
        read.files.dropHeldWeights()
        read.files.forgetFileCache()
        clearing.async { _ = self.clear(modelID) }
    }

    /// Before a load, or a read made early for one, reads `modelID` in full:
    /// returns once nothing of the first read is in the file cache any more.
    /// False when a file could not be cleared; it is tried again before the
    /// next such read.
    func clearBeforeOwnRead(_ modelID: String) -> Bool { clearing.sync { clear(modelID) } }

    /// The start is over, or doesn't go straight on to its loads: nothing is
    /// kept from here on, a read still under way included.
    public func end() {
        lock.withLock { hasEnded = true }
        throwAway { _, _ in true }
    }

    private func throwAway(where isDone: (String, Entry) -> Bool) {
        let done = lock.withLock { () -> [String: Entry] in
            let done = kept.filter { isDone($0.key, $0.value) }
            for id in done.keys { kept[id] = nil }
            return done
        }
        for (id, entry) in done { throwAway(entry.read, of: id) }
    }

    /// Only on `clearing`.
    private func clear(_ modelID: String) -> Bool {
        let left = Self.stillCached(lock.withLock { leftovers[modelID] ?? [] }, hooks)
        lock.withLock { leftovers[modelID] = left.isEmpty ? nil : left }
        return left.isEmpty
    }

    /// Those of `files` that stay in the file cache after a second of trying. A
    /// program that only reads one brings pages of it back in between. Each look
    /// at a file of 20 GB takes a few tenths of a second by itself.
    private static func stillCached(_ files: [URL], _ hooks: Hooks) -> [URL] {
        let start = ContinuousClock.now
        var left = files.filter { !hooks.drop($0) }
        for _ in 1 ..< tries where !left.isEmpty && ContinuousClock.now - start < .seconds(1) {
            hooks.pause()
            left = left.filter { !hooks.drop($0) }
        }
        return left
    }

    private static let tries = 10

    static func say(_ line: String) {
        try? FileHandle.standardError.write(contentsOf: Data("[read-once] \(line)\n".utf8))
    }
}

extension ModelInfo {
    /// Whether a load of this model may take the read of its registration
    /// (`ProviderLoop.readWeightsForLoad`). GLM's managed load, MiMo's and
    /// Nemotron Super's are their own and read in full as before.
    public var mayTakeRegistrationRead: Bool {
        !weightsVerifiedByManagedLoad && modelType != "mimo_v2"
            && !NemotronSuperServingPolicy.isServingIdentity(modelID: id, modelType: modelType)
    }
}
