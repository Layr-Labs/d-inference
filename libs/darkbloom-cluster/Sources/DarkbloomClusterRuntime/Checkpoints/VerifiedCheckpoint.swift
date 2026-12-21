import CryptoKit
import Darwin
import Foundation

/// Pins verified file descriptors until loading finishes, including across path replacement.
final class VerifiedCheckpoint {
    final class File {
        let path: String
        let descriptor: Int32
        let size: Int
        private let identity: stat
        private var bypassesPayloadCache = false
        /// Chunk digests of the verifying read (`digest()`). Every later read
        /// covers whole chunks and checks them before any byte is used.
        private(set) var chunks: CheckpointChunkDigests?

        init(url: URL, path: String, expectedSize: Int) throws {
            descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
            guard descriptor >= 0 else { throw ProbeError("Cannot open checkpoint file \(path)") }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_size == expectedSize, expectedSize >= 0
            else { close(descriptor); throw ProbeError("Checkpoint file size/type mismatch: \(path)") }
            self.path = path; size = expectedSize; identity = info
        }

        deinit { close(descriptor) }

        /// The selected loader owns this descriptor until its source is released.
        /// Request descriptor-local cache bypass and disable read-ahead. Aligned
        /// payload reads reduce cache duplication; absence of caching is not proven.
        func bypassPayloadCache() throws {
            guard fcntl(descriptor, F_NOCACHE, 1) == 0 else {
                throw ProbeError("Cannot disable checkpoint payload caching: \(path)")
            }
            guard fcntl(descriptor, F_RDAHEAD, 0) == 0 else {
                throw ProbeError("Cannot disable checkpoint payload read-ahead: \(path)")
            }
            bypassesPayloadCache = true
        }

        /// Drops this file's pages from the file cache through the pinned
        /// descriptor (no path is resolved again): a read-only shared mapping
        /// invalidated with `msync(MS_INVALIDATE)`, which leaves the bytes and
        /// the identity `checkUnchanged` compares as they are. Best effort.
        func dropCachedPages() {
            guard size > 0, let mapping = mmap(nil, size, PROT_READ, MAP_SHARED, descriptor, 0),
                  mapping != MAP_FAILED else { return }
            _ = msync(mapping, size, MS_INVALIDATE)
            munmap(mapping, size)
        }

        func checkUnchanged() throws {
            var current = stat()
            guard fstat(descriptor, &current) == 0,
                current.st_ino == identity.st_ino, current.st_dev == identity.st_dev,
                current.st_size == identity.st_size,
                current.st_mtimespec.tv_sec == identity.st_mtimespec.tv_sec,
                current.st_mtimespec.tv_nsec == identity.st_mtimespec.tv_nsec,
                current.st_ctimespec.tv_sec == identity.st_ctimespec.tv_sec,
                current.st_ctimespec.tv_nsec == identity.st_ctimespec.tv_nsec
            else { throw ProbeError("Checkpoint changed during verification/loading: \(path)") }
        }

        @discardableResult
        func read(into destination: UnsafeMutableRawBufferPointer, offset: Int) throws -> CheckpointAlignedReadAccounting? {
            guard offset >= 0, offset <= size, destination.count <= size - offset else {
                throw ProbeError("Checkpoint read out of range: \(path)")
            }
            if (bypassesPayloadCache || chunks != nil) && !destination.isEmpty {
                let accounting = try CheckpointAlignedReader.read(descriptor: descriptor, fileSize: size,
                    into: destination, offset: offset, chunks: chunks, checkUnchanged: checkUnchanged)
                return bypassesPayloadCache ? accounting : nil
            }
            try readOrdinary(into: destination, offset: offset)
            return nil
        }

        /// `count` runs of `length` bytes, `stride` apart from `offset`, back to back into `destination`
        /// (`CheckpointAlignedReader.read(…stride:count:…)` once the file is verified or its cache bypassed).
        @discardableResult
        func read(into destination: UnsafeMutableRawBufferPointer, offset: Int, length: Int, stride: Int,
                  count: Int) throws -> CheckpointAlignedReadAccounting? {
            let total = length.multipliedReportingOverflow(by: count)
            let span = stride.multipliedReportingOverflow(by: max(0, count - 1))
            guard offset >= 0, length >= 0, count >= 0, stride >= length, !total.overflow, total.partialValue == destination.count,
                  !span.overflow, count == 0 || span.partialValue <= size - offset - length else {
                throw ProbeError("Checkpoint read out of range: \(path)")
            }
            if (bypassesPayloadCache || chunks != nil) && !destination.isEmpty {
                let accounting = try CheckpointAlignedReader.read(descriptor: descriptor, fileSize: size,
                    into: destination, offset: offset, length: length, stride: stride, count: count, chunks: chunks,
                    checkUnchanged: checkUnchanged)
                return bypassesPayloadCache ? accounting : nil
            }
            for run in 0..<count where length > 0 {
                try readOrdinary(into: UnsafeMutableRawBufferPointer(start: destination.baseAddress!.advanced(by: run * length),
                                                                     count: length), offset: offset + run * stride)
            }
            return nil
        }

        // The verifying read, and reads of a file that was never verified.
        private func readOrdinary(into destination: UnsafeMutableRawBufferPointer, offset: Int) throws {
            guard offset >= 0, offset <= size, destination.count <= size - offset else {
                throw ProbeError("Checkpoint read out of range: \(path)")
            }
            var done = 0
            while done < destination.count {
                let count = pread(descriptor, destination.baseAddress!.advanced(by: done),
                                  destination.count - done, off_t(offset + done))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ProbeError("Short checkpoint read: \(path)") }
                done += count
            }
        }

        func data(offset: Int, count: Int) throws -> Data {
            var result = Data(count: count)
            try result.withUnsafeMutableBytes { _ = try read(into: $0, offset: offset) }
            return result
        }

        func digest() throws -> SHA256.Digest {
            // This freshly opened descriptor is exclusively owned during hashing.
            // Avoid retaining newly read checksum pages; this does not evict old cache.
            guard fcntl(descriptor, F_NOCACHE, 1) == 0 else {
                throw ProbeError("Cannot disable checkpoint checksum caching: \(path)")
            }
            do {
                var hash = CheckpointChunkDigests.Builder()
                let blockSize = 4 * 1024 * 1024
                var buffer = Data(count: min(blockSize, size))
                var offset = 0
                while offset < size {
                    let count = min(blockSize, size - offset)
                    try buffer.withUnsafeMutableBytes { bytes in
                        let block = UnsafeMutableRawBufferPointer(rebasing: bytes[..<count])
                        try readOrdinary(into: block, offset: offset)
                        hash.update(UnsafeRawBufferPointer(block))
                    }
                    offset += count
                }
                try checkUnchanged()
                let (chunks, digest) = hash.finalize()
                // Ordinary callers keep cached payload reads; an explicitly
                // uncached selected loader keeps its policy even across rehashing.
                guard bypassesPayloadCache || fcntl(descriptor, F_NOCACHE, 0) == 0 else {
                    throw ProbeError("Cannot restore checkpoint read caching: \(path)")
                }
                self.chunks = chunks
                return digest
            } catch {
                // Never replace a primary read/identity error with cleanup failure.
                // Constructor failure releases this owned descriptor; no success escapes.
                if !bypassesPayloadCache { _ = fcntl(descriptor, F_NOCACHE, 0) }
                throw error
            }
        }
    }

    let aggregate: String
    /// Exact configuration bytes verified against the manifest and its open file.
    let configurationSHA256: String
    /// Non-nil only after an independently expected raw manifest matched and all files verified.
    let verifiedManifestSHA256: String?
    let files: [String: File]

    /// `hashingConcurrency` is how many files are hashed at once. The default
    /// of one is the original single pass. Each file has its own descriptor and
    /// buffer, and the digests are compared and combined in path order whatever
    /// order they finished in, so the result does not depend on the number.
    init(directory: URL, configurationData: Data,
         expectedAggregateSHA256: String? = nil, maximumPayloadBytes: Int? = nil,
         expectedManifestSHA256: String? = nil, hashingConcurrency: Int = 1) throws {
        // The whole verification, every file hashed (a record only).
        let started = DispatchTime.now().uptimeNanoseconds
        defer { ClusterLoadPhaseClock.add(.checkpointVerify, nanoseconds: DispatchTime.now().uptimeNanoseconds &- started) }
        guard (1...16).contains(hashingConcurrency) else {
            throw ProbeError("Checkpoint hashing concurrency must be 1...16")
        }
        if let expectedAggregateSHA256 {
            guard expectedAggregateSHA256.utf8.count == 64,
                  expectedAggregateSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw ProbeError("Expected aggregate must be a lowercase SHA256")
            }
        }
        if let maximumPayloadBytes, maximumPayloadBytes < 0 {
            throw ProbeError("Checkpoint payload limit must be nonnegative")
        }
        try QwenCheckpointManifestPin.validateExpected(expectedManifestSHA256)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let manifestData: Data
        if maximumPayloadBytes != nil || expectedManifestSHA256 != nil {
            // Opt-in bounded admission must bound the manifest itself before
            // decoding its claimed payload sizes. Existing callers keep their IO.
            let maximumManifestBytes = 4 * 1024 * 1024
            let handle = try FileHandle(forReadingFrom: manifestURL)
            defer { try? handle.close() }
            manifestData = try handle.read(upToCount: maximumManifestBytes + 1) ?? Data()
            guard manifestData.count <= maximumManifestBytes else {
                throw ProbeError("Checkpoint manifest exceeds the 4 MiB metadata byte limit")
            }
        } else {
            manifestData = try Data(contentsOf: manifestURL)
        }
        let matchedManifest = try QwenCheckpointManifestPin.match(manifestData, expected: expectedManifestSHA256)
        let manifest = try JSONDecoder().decode(CheckpointManifest.self, from: manifestData)
        guard manifest.file_count == manifest.files.count,
            Set(manifest.files.map(\.path)).count == manifest.files.count,
            manifest.files.allSatisfy({ $0.size_bytes >= 0 }), manifest.total_size_bytes >= 0
        else { throw ProbeError("Invalid checkpoint manifest counts") }
        var payloadBytes = 0
        for entry in manifest.files {
            let sum = payloadBytes.addingReportingOverflow(entry.size_bytes)
            guard !sum.overflow else { throw ProbeError("Checkpoint payload byte count overflow") }
            payloadBytes = sum.partialValue
        }
        guard payloadBytes == manifest.total_size_bytes else { throw ProbeError("Invalid checkpoint manifest counts") }
        if let expectedAggregateSHA256, manifest.aggregate_sha256 != expectedAggregateSHA256 {
            throw ProbeError("Checkpoint manifest differs from expected aggregate")
        }
        if let maximumPayloadBytes, payloadBytes > maximumPayloadBytes {
            throw ProbeError("Checkpoint payload exceeds the requested byte limit")
        }
        let configurationSHA256 = sha256(configurationData)
        guard let config = manifest.files.first(where: { $0.path == "config.json" }),
            configurationSHA256 == config.sha256 else {
            throw ProbeError("Loaded configuration is not the manifest's exact configuration")
        }
        var verified: [String: File] = [:]
        var aggregateHasher = SHA256()
        let ordered = manifest.files.sorted(by: { $0.path < $1.path })
        func verifiedFile(_ entry: CheckpointManifest.Entry) throws -> File {
            guard !entry.path.hasPrefix("/"),
                entry.path.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
            else { throw ProbeError("Invalid manifest relative path") }
            let url = directory.appendingPathComponent(entry.path)
            guard url.resolvingSymlinksInPath().path.hasPrefix(
                directory.resolvingSymlinksInPath().path + "/") else {
                throw ProbeError("Manifest path leaves checkpoint directory")
            }
            return try File(url: url, path: entry.path, expectedSize: entry.size_bytes)
        }
        func accept(_ file: File, _ digest: SHA256.Digest, _ entry: CheckpointManifest.Entry) throws {
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            guard hex == entry.sha256 else { throw ProbeError("Checkpoint SHA256 mismatch: \(entry.path)") }
            digest.withUnsafeBytes { aggregateHasher.update(bufferPointer: $0) }
            verified[entry.path] = file
        }
        if hashingConcurrency == 1 {
            // The original pass: each file is opened, hashed and compared before the next.
            for entry in ordered {
                let file = try verifiedFile(entry)
                try accept(file, try file.digest(), entry)
            }
        } else {
            // Every file is opened first; then that many are hashed at once.
            let opened = try ordered.map(verifiedFile)
            for (index, digest) in try Self.digests(of: opened, concurrency: hashingConcurrency).enumerated() {
                try accept(opened[index], digest, ordered[index])
            }
        }
        let aggregate = aggregateHasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard aggregate == manifest.aggregate_sha256 else { throw ProbeError("Checkpoint aggregate mismatch") }
        if let expectedAggregateSHA256, aggregate != expectedAggregateSHA256 {
            throw ProbeError("Verified checkpoint differs from expected aggregate")
        }
        self.configurationSHA256 = configurationSHA256
        self.aggregate = aggregate; files = verified
        self.verifiedManifestSHA256 = matchedManifest
    }

    /// Every file's digest, in the order given, with up to `concurrency` files
    /// hashed at once. The first failure in file order is the one reported, and
    /// no digest is used if any file failed.
    private static func digests(of files: [File], concurrency: Int) throws -> [SHA256.Digest] {
        // Each file is hashed by exactly one worker, through its own
        // descriptor and buffer; the lock guards only the cursor and the results.
        final class Work: @unchecked Sendable {
            let files: [File]
            let lock = NSLock()
            var next = 0
            var values: [Result<SHA256.Digest, Error>?]
            init(_ files: [File]) { self.files = files; values = Array(repeating: nil, count: files.count) }
        }
        let results = Work(files)
        // Largest first would finish soonest; path order keeps the work predictable and is close enough.
        DispatchQueue.concurrentPerform(iterations: min(concurrency, files.count)) { _ in
            while true {
                results.lock.lock()
                let index = results.next
                results.next += 1
                results.lock.unlock()
                guard index < results.files.count else { return }
                let value = Result { try results.files[index].digest() }
                results.lock.lock()
                results.values[index] = value
                results.lock.unlock()
            }
        }
        return try results.values.map { value in
            guard let value else { throw ProbeError("Checkpoint hashing did not finish") }
            return try value.get()
        }
    }

    /// Files hashed at once by default, from this Mac: a quarter of its
    /// active cores, at most 8 (SHA-256 of one file runs on one core at about
    /// 3 GB/s, below what the SSD reads; finding R1: one file at a time kept
    /// a 27B rank hashing for about 5 s per pass). The result never depends
    /// on it (`init`).
    static func derivedHashingConcurrency(activeProcessors: Int = ProcessInfo.processInfo.activeProcessorCount) -> Int {
        min(8, max(1, activeProcessors / 4))
    }

    /// Reuse verified descriptors only with the exact configuration already verified.
    func requireConfiguration(_ data: Data) throws {
        guard sha256(data) == configurationSHA256 else {
            throw ProbeError("Reused checkpoint configuration differs from verified configuration")
        }
    }

    func checkUnchanged() throws { for file in files.values { try file.checkUnchanged() } }

    /// Called after admission and before any selected-stage payload is read.
    /// Failure propagates before materialization; closing these owned descriptors
    /// ends the policy, with no global cache or filesystem setting to restore.
    /// The weight files' pages already in the file cache (a copy, a download, an
    /// earlier read) are dropped too: uncached reads are still served from them,
    /// and a load into a cache full of its own model makes macOS compress other
    /// memory to free it, past the load gate's guard (MiMo, 2026-11-01).
    func bypassTensorPayloadCache() throws {
        for file in files.values.sorted(by: { $0.path < $1.path })
        where file.path.hasSuffix(".safetensors") {
            try file.bypassPayloadCache()
            file.dropCachedPages()
        }
    }
}

/// One verification of an artifact per load (finding R1). While a scope is
/// open (the decoding rank of a phase split loads the producer stage of the
/// same artifact right after its own), a second verification of the same
/// artifact under the same pins in this process takes the first one's
/// verified descriptors, after confirming that none of its files changed and
/// that the configuration bytes are the ones verified, instead of hashing
/// every file again. Outside a scope every verification hashes, as before.
enum VerifiedCheckpointReuse {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var depth = 0
    nonisolated(unsafe) private static var held: [String: VerifiedCheckpoint] = [:]
    nonisolated(unsafe) private static var hashed = 0

    /// Verifications that hashed (for tests and diagnostics).
    static var hashedVerifications: Int { lock.withLock { hashed } }

    static func begin() { lock.withLock { depth += 1 } }
    static func end() { lock.withLock { depth = max(0, depth - 1); if depth == 0 { held.removeAll() } } }

    static func scope<T>(_ body: () throws -> T) rethrows -> T {
        begin(); defer { end() }
        return try body()
    }

    /// The verified artifact at `directory` under exactly these pins.
    static func checkpoint(directory: URL, configurationData: Data, expectedAggregateSHA256: String?,
                           maximumPayloadBytes: Int?, expectedManifestSHA256: String?,
                           hashingConcurrency: Int) throws -> VerifiedCheckpoint {
        let key = [directory.standardizedFileURL.path, expectedAggregateSHA256 ?? "-", expectedManifestSHA256 ?? "-",
                   maximumPayloadBytes.map(String.init) ?? "-", sha256(configurationData)].joined(separator: "|")
        if let existing = lock.withLock({ depth > 0 ? held[key] : nil }) {
            try existing.requireConfiguration(configurationData)
            try existing.checkUnchanged()
            return existing
        }
        let made = try VerifiedCheckpoint(directory: directory, configurationData: configurationData,
            expectedAggregateSHA256: expectedAggregateSHA256, maximumPayloadBytes: maximumPayloadBytes,
            expectedManifestSHA256: expectedManifestSHA256, hashingConcurrency: hashingConcurrency)
        lock.withLock { hashed += 1; if depth > 0 { held[key] = made } }
        return made
    }
}
