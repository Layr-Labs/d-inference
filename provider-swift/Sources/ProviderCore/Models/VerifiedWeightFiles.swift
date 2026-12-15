/// Verified weight files: what a serving load reads is what it verified.
///
/// A serving load reads every integrity file of its snapshot once. The same
/// read gives each file's SHA-256 (combined exactly as `WeightHasher` combines
/// them, so the digest is the one the catalog and registration name) and the
/// SHA-256 of each 1 MiB chunk. While the model is registered, MLX and the
/// model loaders read those files only through `VerifiedWeightRegistry`: each
/// chunk is read into process memory and must match its digest before any of
/// its bytes are used, so a file changed after the read fails the load (or the
/// later lazy load) instead of reaching the model. Holding the digests costs
/// 32 bytes per MiB of weights; between loads the files hold no descriptor
/// and no chunk copies.
///
/// Tables read a few rows at a time from a mapping (the Qwen4 per-layer n-gram
/// tables) also get a SHA-256 of every 4 KiB block of their byte ranges from
/// the same read, 32 bytes per 4 KiB of table, and each gathered row is
/// checked against them.

import CryptoKit
import Darwin
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import ProviderCoreFoundation

final class VerifiedWeightFiles: Sendable {
    fileprivate struct File: Sendable {
        let reader: any WeightFileSource
        let sha256: String
    }

    /// The combined SHA-256, as `WeightHasher.computeHash(snapshotDir:)` gives it.
    let digest: String
    /// Each file under every path a loader may name it by.
    private let files: [String: File]
    /// The snapshot directory, as given and with symbolic links resolved.
    private let roots: Set<String>
    fileprivate let failures: ReadFailures
    private let readers: [ChunkVerifiedWeightFile]

    /// The first read these files refused: bytes that changed since they
    /// were verified, or a file that was not among them.
    var readFailure: String? { failures.first }

    private init(digest: String, files: [String: File], roots: Set<String>, failures: ReadFailures,
                 readers: [ChunkVerifiedWeightFile]) {
        self.digest = digest
        self.files = files
        self.roots = roots
        self.failures = failures
        self.readers = readers
    }

    /// Frees the descriptors and verified chunk copies once a load has
    /// installed its weights; a later read reopens its file and checks it again.
    func releaseUntilNextRead() {
        for reader in readers { reader.releaseUntilNextRead() }
    }

    /// Reads every integrity file of `snapshotDir` once. Nil when it has none
    /// or one cannot be read.
    static func read(snapshotDir: URL, workers: Int = 4) -> VerifiedWeightFiles? {
        let (_, urls) = ModelScanner.collectWeightFiles(in: snapshotDir)
        guard !urls.isEmpty else { return nil }
        let sorted = urls.sorted { $0.path < $1.path }
        // Taken from the headers before the read; a header changed in between
        // leaves rows without block digests, and they are then read through
        // the chunk-checked reader.
        let tableRanges = (try? Qwen4ExpPLETableRanges.byteRanges(inSnapshot: snapshotDir)) ?? [:]
        let results = MeasuredFiles(count: sorted.count)
        let count = min(max(1, workers), sorted.count)
        DispatchQueue.concurrentPerform(iterations: count) { worker in
            for index in stride(from: worker, to: sorted.count, by: count) {
                let url = sorted[index]
                let ranges = tableRanges[relativePath(url, in: snapshotDir)] ?? []
                results.store(index: index, try? measure(url, blockRanges: ranges))
            }
        }
        let measured = results.all.compactMap { $0 }
        guard measured.count == sorted.count else { return nil }
        var combined = SHA256()
        var files: [String: File] = [:]
        let failures = ReadFailures()
        for (url, file) in zip(sorted, measured) {
            file.sha256.withUnsafeBytes { combined.update(bufferPointer: $0) }
            let verified = File(
                reader: RecordingReader(reader: file.reader, failures: failures), sha256: hex(file.sha256))
            for key in pathKeys(url) { files[key] = verified }
        }
        let root = snapshotDir.standardizedFileURL.path
        return VerifiedWeightFiles(
            digest: hex(combined.finalize()), files: files,
            roots: Set([root, canonicalPath(root)].compactMap { $0 }), failures: failures,
            readers: measured.map(\.reader))
    }

    /// The load reads each file through the descriptor it was measured with.
    private static func measure(_ url: URL, blockRanges: [Range<Int>]) throws -> MeasuredFile {
        let measured = try ChunkVerifiedWeightFile.measuring(url: url, blockRanges: blockRanges)
        return MeasuredFile(sha256: measured.sha256, reader: measured.file)
    }

    /// `url`'s path below `directory`, as a safetensors index names it.
    private static func relativePath(_ url: URL, in directory: URL) -> String {
        let root = directory.standardizedFileURL.path + "/"
        let path = url.standardizedFileURL.path
        return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : url.lastPathComponent
    }

    /// The verified file at `url`, and whether `url` lies in this snapshot.
    fileprivate func lookup(_ url: URL) -> (file: File?, inSnapshot: Bool) {
        let lexical = url.standardizedFileURL.path
        if let file = files[lexical] { return (file, true) }
        let keys = Self.pathKeys(url)
        if let file = keys.lazy.compactMap({ self.files[$0] }).first { return (file, true) }
        let inSnapshot = keys.contains { path in roots.contains { path.hasPrefix($0 + "/") } }
        return (nil, inSnapshot)
    }

    fileprivate func contains(directory: URL) -> Bool {
        let lexical = directory.standardizedFileURL.path
        return roots.contains(lexical) || Self.canonicalPath(lexical).map(roots.contains) == true
    }

    /// The path as given, with its directory's symbolic links resolved, and
    /// fully resolved (a snapshot file is usually a link into the blob store).
    private static func pathKeys(_ url: URL) -> [String] {
        let lexical = url.standardizedFileURL
        let directory = canonicalPath(lexical.deletingLastPathComponent().path)
            .map { $0 + "/" + lexical.lastPathComponent }
        return [lexical.path, directory, canonicalPath(lexical.path)].compactMap { $0 }
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    fileprivate final class ReadFailures: @unchecked Sendable {
        private let lock = NSLock()
        private var failure: String?
        var first: String? { lock.withLock { failure } }
        func record(_ error: any Error) { lock.withLock { if failure == nil { failure = "\(error)" } } }
    }

    /// A verified reader that records the reads it refuses.
    private final class RecordingReader: WeightFileDigestSource {
        let reader: ChunkVerifiedWeightFile
        let failures: ReadFailures
        init(reader: ChunkVerifiedWeightFile, failures: ReadFailures) {
            self.reader = reader
            self.failures = failures
        }
        var byteCount: Int { reader.byteCount }
        var chunkDigests: WeightFileChunkDigests { reader.chunkDigests }
        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int) throws {
            do { try reader.read(into: buffer, at: offset) } catch {
                failures.record(error)
                throw error
            }
        }
    }

    private struct MeasuredFile: Sendable {
        let sha256: SHA256.Digest
        let reader: ChunkVerifiedWeightFile
    }

    private final class MeasuredFiles: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [MeasuredFile?]
        init(count: Int) { files = Array(repeating: nil, count: count) }
        var all: [MeasuredFile?] { lock.withLock { files } }
        func store(index: Int, _ file: MeasuredFile?) { lock.withLock { files[index] = file } }
    }
}

enum VerifiedWeightFileError: Error, Equatable, CustomStringConvertible {
    /// An integrity file of a registered snapshot that was not part of its verified read.
    case unverified(path: String)
    /// A captured model artifact differs from the bytes the verified read hashed.
    case artifactMismatch(name: String)

    var description: String {
        switch self {
        case .unverified(let path):
            "\(path) is in a verified model snapshot but was not among its verified files"
        case .artifactMismatch(let name):
            "\(name) differs from the verified bytes of its model snapshot"
        }
    }
}

/// The registered snapshots of serving models. Installed as MLX's weight file
/// opener the first time a snapshot is registered, so every `loadArrays` and
/// every loader read through `WeightFileSources` consults it.
final class VerifiedWeightRegistry: @unchecked Sendable {
    static let shared: VerifiedWeightRegistry = {
        let registry = VerifiedWeightRegistry()
        WeightFileSources.setOpener { try registry.source(for: $0) }
        return registry
    }()

    /// Keeps `files` registered until it is released.
    final class Registration: Sendable {
        let files: VerifiedWeightFiles
        private let registry: VerifiedWeightRegistry
        fileprivate init(files: VerifiedWeightFiles, registry: VerifiedWeightRegistry) {
            self.files = files
            self.registry = registry
        }
        deinit { registry.remove(files) }
    }

    private let lock = NSLock()
    /// Most recent last.
    private var snapshots: [VerifiedWeightFiles] = []

    func register(_ files: VerifiedWeightFiles) -> Registration {
        lock.withLock { snapshots.append(files) }
        return Registration(files: files, registry: self)
    }

    private func remove(_ files: VerifiedWeightFiles) {
        lock.withLock { snapshots.removeAll { $0 === files } }
    }

    /// The verified reader for `url`; nil for a file outside every registered
    /// snapshot. An integrity file inside one that its read did not include
    /// (added since) is refused; one that does not exist reads as missing.
    func source(for url: URL) throws -> (any WeightFileSource)? {
        let registered = lock.withLock { snapshots }
        guard !registered.isEmpty else { return nil }
        var containing: [VerifiedWeightFiles] = []
        for files in registered.reversed() {
            let found = files.lookup(url)
            if let file = found.file { return file.reader }
            if found.inSnapshot { containing.append(files) }
        }
        guard !containing.isEmpty, ModelScanner.isIntegrityFile(url.lastPathComponent) else { return nil }
        // Optional files (a generation config) are probed with `try?`; their
        // absence is not a refusal, and no unverified read follows either way.
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        let refusal = VerifiedWeightFileError.unverified(path: url.path)
        for files in containing { files.failures.record(refusal) }
        throw refusal
    }

    /// Requires `artifacts`, captured from `directory`, to be the bytes the
    /// registered read of `directory` hashed. No check for an unregistered directory.
    func requireVerified(_ artifacts: VerifiedModelArtifacts, capturedFrom directory: URL) throws {
        let registered = lock.withLock { snapshots }
        guard let files = registered.last(where: { $0.contains(directory: directory) }) else { return }
        for name in VerifiedModelArtifacts.artifactNames {
            let verified = files.lookup(directory.appendingPathComponent(name)).file?.sha256
            guard verified == artifacts.fileDigests[name] else {
                throw VerifiedWeightFileError.artifactMismatch(name: name)
            }
        }
    }
}

extension VerifiedModelArtifacts {
    /// `capture(from:)`, required to match the verified read of `directory`
    /// when that read is registered.
    static func captureVerified(from directory: URL) throws -> VerifiedModelArtifacts {
        let artifacts = try capture(from: directory)
        try VerifiedWeightRegistry.shared.requireVerified(artifacts, capturedFrom: directory)
        return artifacts
    }
}
