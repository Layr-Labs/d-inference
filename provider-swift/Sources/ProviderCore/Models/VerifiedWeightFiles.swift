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
/// A file is verified under its path below the snapshot directory and read
/// only by that name, from that snapshot's read: a name the read did not
/// include (a hidden file, a file added later) is refused, and another
/// snapshot's verified bytes are never served for it.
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
        let entry: Entry
    }

    /// A verified file's SHA-256 (lowercase hex) and size.
    struct Entry: Equatable, Sendable {
        let sha256: String
        let byteCount: Int
    }

    /// The combined SHA-256, as `WeightHasher.computeHash(snapshotDir:)` gives it.
    let digest: String
    /// Each file by its path below the snapshot directory. A loader reads a
    /// file only by this name; its link target is never a name of its own.
    private let files: [String: File]
    /// The snapshot directory as given and as its symbolic links resolve.
    private let roots: [String]
    fileprivate let failures: ReadFailures
    private let readers: [ChunkVerifiedWeightFile]

    /// The first read these files refused: bytes that changed since they
    /// were verified, or a file that was not among them.
    var readFailure: String? { failures.first }

    /// Each verified file's digest and size, by its path below the snapshot directory.
    var entries: [String: Entry] { files.mapValues(\.entry) }

    private init(digest: String, files: [String: File], roots: [String], failures: ReadFailures,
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
        let roots = rootForms(of: snapshotDir)
        let named = urls.compactMap { url in name(of: lexicalPath(url), under: roots).map { (url, $0) } }
        guard named.count == urls.count else { return nil }
        // `WeightHasher` combines the digests in path order.
        let sorted = named.sorted { $0.0.path < $1.0.path }
        // Taken from the headers before the read; a header changed in between
        // leaves rows without block digests, and they are then read through
        // the chunk-checked reader.
        let tableRanges = (try? Qwen4ExpPLETableRanges.byteRanges(inSnapshot: snapshotDir)) ?? [:]
        let results = MeasuredFiles(count: sorted.count)
        let count = min(max(1, workers), sorted.count)
        DispatchQueue.concurrentPerform(iterations: count) { worker in
            for index in stride(from: worker, to: sorted.count, by: count) {
                let (url, name) = sorted[index]
                results.store(index: index, try? measure(url, blockRanges: tableRanges[name] ?? []))
            }
        }
        let measured = results.all.compactMap { $0 }
        guard measured.count == sorted.count else { return nil }
        var combined = SHA256()
        var files: [String: File] = [:]
        let failures = ReadFailures()
        for ((_, name), file) in zip(sorted, measured) {
            file.sha256.withUnsafeBytes { combined.update(bufferPointer: $0) }
            files[name] = File(
                reader: RecordingReader(reader: file.reader, failures: failures),
                entry: Entry(sha256: hex(file.sha256), byteCount: file.reader.byteCount))
        }
        return VerifiedWeightFiles(
            digest: hex(combined.finalize()), files: files, roots: roots, failures: failures,
            readers: measured.map(\.reader))
    }

    /// The load reads each file through the descriptor it was measured with.
    private static func measure(_ url: URL, blockRanges: [Range<Int>]) throws -> MeasuredFile {
        let measured = try ChunkVerifiedWeightFile.measuring(url: url, blockRanges: blockRanges)
        return MeasuredFile(sha256: measured.sha256, reader: measured.file)
    }

    /// The file verified under `name`.
    fileprivate func file(named name: String) -> File? { files[name] }

    /// `path` below the root of this snapshot that contains it.
    fileprivate func name(of path: String) -> String? {
        Self.name(of: path, under: roots)
    }

    private static func name(of path: String, under roots: [String]) -> String? {
        for root in roots where path.hasPrefix(root + "/") && path.count > root.count + 1 {
            return String(path.dropFirst(root.count + 1))
        }
        return nil
    }

    /// `url`'s absolute path with `.` and `..` removed by name. Foundation's
    /// standardizing follows symbolic links when it removes `..`, which would
    /// move a path out of its snapshot to wherever a link points.
    static func lexicalPath(_ url: URL) -> String {
        var parts: [Substring] = []
        for part in url.absoluteURL.path.split(separator: "/") {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// The directory as given, as `realpath` resolves it, and as Foundation
    /// resolves it (without `/private` where it can), so a loader that
    /// resolves the directory still names its files below a root.
    private static func rootForms(of directory: URL) -> [String] {
        let lexical = lexicalPath(directory)
        let forms: [String?] = [
            lexical, canonicalPath(lexical), directory.resolvingSymlinksInPath().standardizedFileURL.path,
        ]
        var unique: [String] = []
        for case let form? in forms where !unique.contains(form) { unique.append(form) }
        return unique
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
    /// A file in a registered snapshot that its verified read did not include
    /// under that name.
    case unverified(path: String)

    var description: String {
        switch self {
        case .unverified(let path):
            "\(path) is in a verified model snapshot but was not among its verified files"
        }
    }
}

/// The registered snapshots of serving models. Installed as MLX's weight file
/// opener the first time a snapshot is registered, so every `loadArrays` and
/// every loader read through `WeightFileSources` consults it.
///
/// A path belongs to the registered snapshot whose directory contains it, and
/// is read only as the file that snapshot verified under the same name below
/// its directory. Where a symbolic link points never selects a reader, so a
/// link into another snapshot (or a name its read skipped, such as a hidden
/// file) is not served from that other snapshot's verified bytes.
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

    /// The verified reader for `url`; nil for a path outside every registered
    /// snapshot. A path inside one is refused unless that snapshot verified a
    /// file under its name; a name with no directory entry reads as missing.
    func source(for url: URL) throws -> (any WeightFileSource)? {
        try owner(of: url)?.verifiedFile().reader
    }

    /// The bytes of `url` when a registered snapshot owns it: what its read
    /// verified under that name, or nil when the snapshot has no such file.
    /// `.unregistered` when no registered snapshot contains `url`.
    func contents(of url: URL) throws -> RegisteredContents {
        guard let owner = owner(of: url) else { return .unregistered }
        let file: VerifiedWeightFiles.File
        do { file = try owner.verifiedFile() } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .verified(nil)
        }
        var bytes = Data(count: file.reader.byteCount)
        try bytes.withUnsafeMutableBytes { try file.reader.read(into: $0, at: 0) }
        return .verified(bytes)
    }

    enum RegisteredContents: Equatable {
        case unregistered
        case verified(Data?)
    }

    private func owner(of url: URL) -> Owner? {
        let registered = lock.withLock { snapshots }
        guard !registered.isEmpty else { return nil }
        let path = VerifiedWeightFiles.lexicalPath(url)
        let located = registered.compactMap { files in files.name(of: path).map { (files: files, name: $0) } }
        // The snapshot whose directory most closely contains the path leaves
        // the shortest name; a reload or a second model on that directory shares it.
        guard let name = located.map(\.name).min(by: { $0.count < $1.count }) else { return nil }
        return Owner(snapshots: located.filter { $0.name == name }.map(\.files), name: name, path: path)
    }
}

/// The registrations that own a path, most recent last, and its name below their directory.
private struct Owner {
    let snapshots: [VerifiedWeightFiles]
    let name: String
    let path: String

    /// The file every owning registration verified under `name`. Refused when
    /// one did not verify it, or they verified different bytes; missing when
    /// none did and the directory has no entry by that name.
    func verifiedFile() throws -> VerifiedWeightFiles.File {
        let found = snapshots.map { $0.file(named: name) }
        if let newest = found.last ?? nil, found.allSatisfy({ $0?.entry == newest.entry }) { return newest }
        var info = stat()
        if found.allSatisfy({ $0 == nil }), lstat(path, &info) != 0, errno == ENOENT {
            // Optional files (a generation config) are probed with `try?`;
            // their absence is not a refusal.
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: path])
        }
        let refusal = VerifiedWeightFileError.unverified(path: path)
        for files in snapshots { files.failures.record(refusal) }
        throw refusal
    }
}

extension VerifiedModelArtifacts {
    /// The artifacts of `directory`: when a registered read owns it, the bytes
    /// that read verified under each artifact's name; otherwise read from disk.
    static func captureVerified(from directory: URL) throws -> VerifiedModelArtifacts {
        var files: [String: Data] = [:]
        for name in artifactNames {
            switch try VerifiedWeightRegistry.shared.contents(of: directory.appendingPathComponent(name)) {
            case .unregistered: return try capture(from: directory)
            case .verified(let bytes): files[name] = bytes
            }
        }
        return try VerifiedModelArtifacts(files: files)
    }
}
