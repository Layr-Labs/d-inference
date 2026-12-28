// Copyright © 2026 Eigen Labs.

import Foundation
import ProviderCoreFoundation

/// How a serving load reads its model's files to verify them
/// (`VerifiedWeightFiles.read`). Every mode gives the same digests, and the
/// load checks every chunk against them in the buffer it keeps, wherever the
/// bytes come from.
struct VerifiedReadMode: Equatable, Sendable {
    /// Files read at once. A file's SHA-256 runs on one core.
    var workers: Int
    /// Reads each file while the bytes before are hashed.
    var readsAhead: Bool
    /// Leaves the files in the file cache, so the load that follows reads
    /// them from memory instead of from disk a second time. They are dropped
    /// when the load is done with them (`CachedWeightFiles`).
    var cached: Bool
    /// Keeps each tensor in the memory it was hashed in, so the load that
    /// follows takes it from there once the files are accepted, instead of
    /// reading them again (`HeldWeightTensors`).
    var holds = false
    /// Checks a file this build knows by its parts, on several cores
    /// (`KnownWeightFiles`).
    var knownParts = false

    /// The tensors the read under way may keep for its load; nil for a read
    /// that keeps none (`StartupWeightReading.holdsWeights`).
    @TaskLocal static var kept: HeldWeightNames.Filter?

    /// On unless exactly `0`, which reads four files at a time, without
    /// reading ahead, around the file cache and always at the lower priority.
    static let environmentKey = "DARKBLOOM_FAST_WEIGHT_READ"

    static let plain = VerifiedReadMode(workers: 4, readsAhead: false, cached: false)
    static let fast = VerifiedReadMode(workers: 8, readsAhead: true, cached: true)

    /// The mode for a read of `files` on this Mac now.
    static func current(files: [URL]) -> VerifiedReadMode {
        // The gates of a load that counts only free pages would see the cache as used memory.
        let available = SystemMemory.availabilityPolicy == .reclaimable ? SystemMemory.freeAndPageCacheBytes() : nil
        let bytes = files.reduce(into: UInt64?(0)) { sum, url in
            let size = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize
            sum = sum.flatMap { sum in size.map { sum + UInt64($0) } }
        }
        return resolve(
            fileBytes: bytes, availableBytes: available,
            physicalMemory: ProcessInfo.processInfo.physicalMemory,
            environment: ProcessInfo.processInfo.environment, mayHold: kept != nil)
    }

    /// Caches the files only where memory that macOS can hand out without
    /// compressing or swapping anything holds them, the model beside them (up
    /// to 1.5 times its files while it loads) and an eighth of the Mac's
    /// memory to spare for what already runs. A size that is unknown (nil)
    /// caches nothing.
    static func resolve(
        fileBytes: UInt64?, availableBytes: UInt64?, physicalMemory: UInt64, environment: [String: String],
        mayHold: Bool = false
    ) -> VerifiedReadMode {
        guard environment[environmentKey] != "0" else { return .plain }
        var mode = fast
        mode.knownParts = environment[KnownWeightFiles.environmentKey] == "1"
        mode.cached = if let fileBytes, let availableBytes {
            Double(availableBytes) >= 2.5 * Double(fileBytes) + Double(physicalMemory) / 8
        } else {
            false
        }
        return mayHold ? mode.holdingWeights(physicalMemory: physicalMemory) : mode
    }

    /// This mode for a read whose weights a load may take (`kept`). They are
    /// held only where the files are cached too, so that a load that can't take
    /// them reads them from memory as before, and only on a Mac with more than
    /// 128 GB: unlike the file cache, held memory can't be given back when
    /// something else needs it, and no smaller Mac was measured.
    func holdingWeights(physicalMemory: UInt64) -> VerifiedReadMode {
        var mode = self
        mode.holds = cached && physicalMemory > 128 << 30
        return mode
    }

    /// The priority of the task that reads. The read can fill every core, so
    /// while another model is loaded it stays below the tasks that send its
    /// answers.
    static func priority(
        anotherModelIsLoaded: Bool, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TaskPriority {
        anotherModelIsLoaded || environment[environmentKey] == "0" ? .utility : .userInitiated
    }
}

/// The files a read and the load after it left in the file cache. They leave
/// it once: when the load is done with them, or with this value, when the read
/// or the load failed.
final class CachedWeightFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [URL]

    init(_ files: [URL]) { self.files = files }

    /// Returns at once; the pages go in the background.
    func drop() {
        let files = lock.withLock {
            defer { self.files = [] }
            return self.files
        }
        guard !files.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for file in files { PageCache.drop(fileAt: file) }
        }
    }

    /// They leave the cache another way, or not at all.
    func forget() { lock.withLock { files = [] } }

    deinit { drop() }
}
