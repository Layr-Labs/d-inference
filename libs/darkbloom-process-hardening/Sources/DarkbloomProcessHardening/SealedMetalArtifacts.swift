#if canImport(Darwin)
import CryptoKit
import Darwin
import Foundation

/// Release artifact verification shared by the provider and the cluster worker.
public enum SealedMetalArtifacts {
    public enum Mode: String, Sendable, Equatable, Codable {
        case off, report, enforce
    }

    public struct Manifest: Decodable, Sendable, Equatable {
        public struct File: Decodable, Sendable, Equatable {
            public let file: String
            public let sha256: String
        }

        public struct Archive: Decodable, Sendable, Equatable {
            public let architecture: String
            public let macosMajor: Int
            public let file: String
            public let sha256: String
        }

        public struct PagedAttention: Decodable, Sendable, Equatable {
            public let file: String
            public let sha256: String
            public let sourceSha256: String
        }

        public struct Coverage: Decodable, Sendable, Equatable {
            public let architecture: String
            public let macosMajor: Int
            public let models: [String]
            public let naxBinaryArchiveReplay: Bool?
        }

        public let schema: String
        public let mlxMetallibSha256: String
        public let kernelPack: File
        public let archives: [Archive]
        public let pagedAttention: PagedAttention?
        public let enforce: [Coverage]
        public let uncovered: Mode

        public static func decode(_ data: Data) throws -> Self {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let manifest = try decoder.decode(Self.self, from: data)
            guard manifest.schema == "darkbloom-sealed-pipelines/1" else {
                throw Failure.manifest("unknown schema")
            }
            guard manifest.uncovered != .off else {
                throw Failure.manifest("uncovered must be report or enforce")
            }
            return manifest
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case manifest(String)
        case unpinned
        case file(String)
        case digest(file: String)
        case mlx(String)
        case uncoveredModel(String)

        public var description: String {
            switch self {
            case .manifest(let detail): "sealed pipeline manifest: \(detail)"
            case .unpinned: "this build pins no sealed pipeline manifest"
            case .file(let name): "sealed pipeline file \(name) cannot be read or staged"
            case .digest(let file): "sealed pipeline file \(file) does not match the expected SHA-256"
            case .mlx(let detail): "MLX refused the sealed pipelines: \(detail)"
            case .uncoveredModel(let id): "sealed pipeline coverage excludes model \(id)"
            }
        }
    }

    public static let manifestName = "manifest.json"
    public static let pagedAttentionEnvironmentKey = "DARKBLOOM_SEALED_PAGED_ATTENTION_METALLIB"
    public static let maximumFileBytes = 512 << 20

    public static func publishPagedAttentionPath(_ path: String?) throws {
        let result = path.map { setenv(pagedAttentionEnvironmentKey, $0, 1) }
            ?? unsetenv(pagedAttentionEnvironmentKey)
        guard result == 0 else { throw Failure.file("pagedattention.sealedmetallib") }
    }

    public static func loadPinnedManifest(directory: URL?, pin: String) throws -> Manifest {
        guard !pin.isEmpty else { throw Failure.unpinned }
        guard let directory else { throw Failure.file(manifestName) }
        return try Manifest.decode(verifiedBytes(at: directory.appendingPathComponent(manifestName), digest: pin))
    }

    public static func isNAXArchitecture(_ architecture: String?) -> Bool {
        let prefix = "applegpu_g"
        guard let architecture, architecture.hasPrefix(prefix) else { return false }
        let suffix = architecture.dropFirst(prefix.count)
        let digits = suffix.prefix { $0.isASCII && $0.isNumber }
        let variant = suffix.dropFirst(digits.count)
        guard let generation = Int(digits), variant.count == 1,
              variant.allSatisfy({ $0.isASCII && $0.isLowercase })
        else { return false }
        return generation >= 18 || (generation == 17 && variant != "p")
    }

    public struct CoverageDecision: Sendable {
        public let mode: Mode
        public let reason: String
        public let archive: Manifest.Archive?
        public let eligibleModels: Set<String>
        public let enforcedModels: [String]
        public let uncoveredModels: [String]
    }

    public static func releaseCoverage(
        manifest: Manifest, architecture: String?, macosMajor: Int,
        metallibSHA256: String?, candidateModels: [String]
    ) -> CoverageDecision {
        let label = "\(architecture ?? "unknown GPU") on macOS \(macosMajor)"
        let candidates = Set(candidateModels)
        let nax = isNAXArchitecture(architecture)
        let archive = manifest.archives.first {
            $0.architecture == architecture && $0.macosMajor == macosMajor
        }
        func uncovered(_ reason: String, archive: Manifest.Archive? = nil) -> CoverageDecision {
            let detail = nax ? "\(reason). Enforce requires clean-cache NAX binary-archive replay" : reason
            return CoverageDecision(
                mode: nax ? .report : manifest.uncovered, reason: detail, archive: archive,
                eligibleModels: [], enforcedModels: [], uncoveredModels: candidates.sorted())
        }
        guard metallibSHA256 == manifest.mlxMetallibSha256 else {
            return uncovered("the archives were not built from the bound mlx.metallib")
        }
        guard let archive else { return uncovered("no archive for \(label)") }
        let eligible = manifest.enforce
            .filter {
                $0.architecture == architecture && $0.macosMajor == macosMajor
                    && (!nax || $0.naxBinaryArchiveReplay == true)
            }
            .reduce(into: Set<String>()) { $0.formUnion($1.models) }
        let enforced = candidates.intersection(eligible).sorted()
        let excluded = candidates.subtracting(eligible).sorted()
        guard !enforced.isEmpty else {
            let reason = candidates.isEmpty
                ? "no model to check against coverage on \(label)"
                : "coverage on \(label) does not show \(excluded.joined(separator: ", "))"
            return uncovered(reason, archive: archive)
        }
        var reason = "coverage on \(label) enforces \(enforced.joined(separator: ", "))"
        if !excluded.isEmpty {
            reason += " and excludes uncovered models \(excluded.joined(separator: ", "))"
        }
        return CoverageDecision(
            mode: .enforce, reason: reason, archive: archive, eligibleModels: eligible,
            enforcedModels: enforced, uncoveredModels: excluded)
    }

    /// Verify every listed archive in the manifest and stage only the selected
    /// archive, kernel pack, and optional paged-attention library as unlinked
    /// readback-checked descriptors.
    public static func stageLibraries<Snapshot>(
        manifest: Manifest, archive: Manifest.Archive?, directory: URL, pagedSource: URL,
        magic: Data, snapshot: (String, String, Data?) throws -> Snapshot
    ) throws -> (archive: Snapshot?, pack: Snapshot, pagedAttention: Snapshot?) {
        var selectedArchive: Snapshot?
        for entry in manifest.archives {
            if entry == archive {
                selectedArchive = try snapshot(entry.file, entry.sha256, magic)
            } else {
                let data = try verifiedBytes(at: artifactURL(in: directory, file: entry.file), digest: entry.sha256)
                guard data.starts(with: magic) else { throw Failure.file(entry.file) }
            }
        }
        let pack = try snapshot(manifest.kernelPack.file, manifest.kernelPack.sha256, nil)
        let pagedAttention = try manifest.pagedAttention.map { paged in
            _ = try verifiedBytes(at: pagedSource, digest: paged.sourceSha256)
            return try snapshot(paged.file, paged.sha256, magic)
        }
        return (selectedArchive, pack, pagedAttention)
    }

    public static func artifactURL(in directory: URL, file: String) throws -> URL {
        guard !file.isEmpty, file != ".", file != "..", !file.contains("/"), !file.utf8.contains(0) else {
            throw Failure.file(file)
        }
        return directory.appendingPathComponent(file)
    }

    public static func sha256Hex(_ data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    public static func defaultStagingDirectory(subsystem: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/\(subsystem)/sealed-pipelines-stage", isDirectory: true)
    }

    public static func verifiedBytes(at url: URL, digest: String) throws -> Data {
        let name = url.lastPathComponent
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw Failure.file(name) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, isRegular(info), info.st_size <= maximumFileBytes else {
            throw Failure.file(name)
        }
        var data = Data()
        try readChunks(descriptor, failure: .file(name)) { chunk in
            guard chunk.count <= maximumFileBytes - data.count else { throw Failure.file(name) }
            data.append(contentsOf: chunk)
        }
        guard sha256Hex(data) == digest else { throw Failure.digest(file: name) }
        return data
    }

    /// Returns ownership of an unlinked descriptor at offset zero.
    public static func makeSnapshotDescriptor(
        sourceURL: URL, expectedSHA256: String, magic: Data?, subsystem: String,
        stagingDirectory: URL?, beforeReadbackVerification: ((Int32) -> Void)?
    ) throws -> Int32 {
        let name = sourceURL.lastPathComponent
        let data = try verifiedBytes(at: sourceURL, digest: expectedSHA256)
        let payload: Data
        if let magic {
            guard data.starts(with: magic) else { throw Failure.file(name) }
            payload = data.dropFirst(magic.count)
        } else {
            payload = data
        }
        let expectedPayloadSHA256 = sha256Hex(payload)
        let directory = stagingDirectory ?? defaultStagingDirectory(subsystem: subsystem)
        let dirfd = try openPrivateDirectory(directory, createParents: stagingDirectory == nil ? 1 : 0)
        defer { close(dirfd) }

        var random = [UInt8](repeating: 0, count: 16)
        random.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        let filename = hex(random)
        let fd = openat(dirfd, filename, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.file(name) }
        var keepDescriptor = false
        var unlinked = false
        defer {
            if !unlinked { _ = unlinkat(dirfd, filename, 0) }
            if !keepDescriptor { close(fd) }
        }
        var info = stat()
        // Write the verified bytes only once the snapshot has no directory entry.
        guard fstat(fd, &info) == 0, isRegular(info), info.st_uid == geteuid(), info.st_nlink == 1,
              unlinkat(dirfd, filename, 0) == 0 else {
            throw Failure.file(name)
        }
        unlinked = true
        guard fstat(fd, &info) == 0, info.st_nlink == 0 else { throw Failure.file(name) }

        try payload.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = write(fd, bytes.baseAddress!.advanced(by: written), bytes.count - written)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.file(name) }
                written += count
            }
        }
        guard fsync(fd) == 0, fchmod(fd, S_IRUSR) == 0, lseek(fd, 0, SEEK_SET) == 0 else {
            throw Failure.file(name)
        }
        beforeReadbackVerification?(fd)
        try verifyReadback(fd, name: name, size: payload.count, digest: expectedPayloadSHA256)
        guard lseek(fd, 0, SEEK_SET) == 0 else { throw Failure.file(name) }
        keepDescriptor = true
        return fd
    }

    private static func verifyReadback(_ fd: Int32, name: String, size: Int, digest: String) throws {
        let failure = Failure.digest(file: name)
        guard lseek(fd, 0, SEEK_SET) == 0 else { throw failure }
        var count = 0
        var hash = SHA256()
        try readChunks(fd, failure: failure) { chunk in
            guard chunk.count <= size - count else { throw failure }
            count += chunk.count
            hash.update(bufferPointer: chunk)
        }
        var info = stat()
        guard count == size, fstat(fd, &info) == 0, info.st_nlink == 0,
              info.st_size == size, hex(hash.finalize()) == digest else { throw failure }
    }

    private static func readChunks(
        _ fd: Int32, failure: Failure, consume: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        try buffer.withUnsafeMutableBytes { bytes in
            while true {
                let count = read(fd, bytes.baseAddress, bytes.count)
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw failure }
                if count == 0 { return }
                try consume(UnsafeRawBufferPointer(start: bytes.baseAddress, count: count))
            }
        }
    }

    private static func openPrivateDirectory(_ url: URL, createParents: Int) throws -> Int32 {
        let path = url.path
        let components = path.split(separator: "/")
        let failure = Failure.file(path)
        let requiredComponents = createParents + 1
        guard url.isFileURL, path.hasPrefix("/"), components.count >= requiredComponents,
              !components.contains("."), !components.contains("..") else { throw failure }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open("/", flags)
        guard fd >= 0 else { throw failure }
        do {
            for (index, component) in components.enumerated() {
                let name = String(component)
                let isLeaf = index == components.count - 1
                let isCreatedParent = !isLeaf && index >= components.count - requiredComponents
                if (isLeaf || isCreatedParent), mkdirat(fd, name, 0o700) != 0, errno != EEXIST {
                    throw failure
                }
                let next = openat(fd, name, flags)
                guard next >= 0 else { throw failure }
                close(fd)
                fd = next
                if isLeaf || isCreatedParent {
                    var info = stat()
                    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                          info.st_uid == geteuid() else { throw failure }
                    if isLeaf {
                        guard info.st_mode & 0o7777 == 0o700 else { throw failure }
                    } else {
                        // A pre-existing ~/Library/Caches/<subsystem> created by system frameworks
                        // may be 0755; require owner-only write permission with no symlink.
                        guard info.st_mode & 0o022 == 0 else { throw failure }
                    }
                }
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func isRegular(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
#endif
