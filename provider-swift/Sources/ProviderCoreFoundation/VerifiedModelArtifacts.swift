import Foundation
#if canImport(Crypto)
import Crypto
#else
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// An owned snapshot of the non-weight files used to construct a tokenizer.
public struct VerifiedModelArtifacts: Sendable {
    public enum Failure: Error, Equatable, LocalizedError {
        case missingRequiredArtifact(String)
        case unreadableArtifact(String)
        case oversizedArtifact(String)
        case digestMismatch(String)
        case manifestDigestMismatch
        case unverifiedDiskLoadForbidden

        public var errorDescription: String? {
            switch self {
            case .missingRequiredArtifact(let name): "Missing model artifact: \(name)"
            case .unreadableArtifact(let name): "Unreadable model artifact: \(name)"
            case .oversizedArtifact(let name): "Model artifact exceeds its byte limit: \(name)"
            case .digestMismatch(let name): "Model artifact digest changed: \(name)"
            case .manifestDigestMismatch: "Model artifact manifest digest changed"
            case .unverifiedDiskLoadForbidden: "Model load requires verified artifacts"
            }
        }
    }

    /// The files a load captures, which `WeightHasher.snapshotFingerprint`
    /// observes by content.
    static let names = [
        "config.json", "tokenizer.json", "tokenizer_config.json",
        "chat_template.jinja", "chat_template.json",
        "preprocessor_config.json", "generation_config.json",
    ]
    /// The files `capture(from:)` reads, when present.
    public static var artifactNames: [String] { names }
    private static let defaultMaximumFileBytes = 64 * 1024 * 1024
    private let files: [String: Data]
    private let maximumFileBytes: Int
    public let fileDigests: [String: String]
    public let manifestSHA256: String

    public init(
        files: [String: Data], expectedFileDigests: [String: String]? = nil,
        expectedManifestSHA256: String? = nil
    ) throws {
        // Copy even mapped or externally backed Data so verification owns the bytes.
        var owned: [String: Data] = [:]
        for (name, bytes) in files {
            guard Self.names.contains(name) else { throw Failure.unreadableArtifact(name) }
            guard bytes.count <= Self.defaultMaximumFileBytes else { throw Failure.oversizedArtifact(name) }
            owned[name] = bytes.withUnsafeBytes { Data($0) }
        }
        try self.init(files: owned, maximumFileBytes: Self.defaultMaximumFileBytes,
                      expectedFileDigests: expectedFileDigests, expectedManifestSHA256: expectedManifestSHA256)
    }

    private init(
        files: [String: Data], maximumFileBytes: Int, expectedFileDigests: [String: String]? = nil,
        expectedManifestSHA256: String? = nil
    ) throws {
        guard files["config.json"] != nil else { throw Failure.missingRequiredArtifact("config.json") }
        for (name, bytes) in files {
            guard Self.names.contains(name) else { throw Failure.unreadableArtifact(name) }
            guard bytes.count <= maximumFileBytes else { throw Failure.oversizedArtifact(name) }
        }
        let digests = files.mapValues(Self.digest)
        if let expectedFileDigests {
            for name in Set(digests.keys).union(expectedFileDigests.keys).sorted() {
                guard digests[name] == expectedFileDigests[name] else { throw Failure.digestMismatch(name) }
            }
        }
        let manifest = Self.manifestDigest(digests)
        if let expectedManifestSHA256, manifest != expectedManifestSHA256 {
            throw Failure.manifestDigestMismatch
        }
        self.files = files
        self.maximumFileBytes = maximumFileBytes
        self.fileDigests = digests
        self.manifestSHA256 = manifest
    }

    public static func capture(
        from directory: URL, maximumFileBytes: Int = 64 * 1024 * 1024
    ) throws -> VerifiedModelArtifacts {
        var files: [String: Data] = [:]
        for name in names {
            files[name] = try read(name, from: directory, maximumFileBytes: maximumFileBytes)
        }
        return try VerifiedModelArtifacts(files: files, maximumFileBytes: maximumFileBytes)
    }

    public func bytes(for name: String) throws -> Data? {
        guard let bytes = files[name] else { return nil }
        guard Self.digest(bytes) == fileDigests[name] else { throw Failure.digestMismatch(name) }
        return bytes
    }

    public func requiredBytes(for name: String) throws -> Data {
        guard let bytes = try bytes(for: name) else { throw Failure.missingRequiredArtifact(name) }
        return bytes
    }

    public func verifyDigests() throws {
        for name in files.keys { _ = try bytes(for: name) }
        guard Self.manifestDigest(fileDigests) == manifestSHA256 else { throw Failure.manifestDigestMismatch }
    }

    /// Requires each artifact to be the file `manifest` lists under its name,
    /// and to be absent exactly when `manifest` does not list it.
    public func requireListed(in manifest: ModelManifest) throws {
        var listed: [String: String] = [:]
        for file in manifest.files { listed[file.path] = file.sha256.lowercased() }
        for name in Self.names where fileDigests[name] != listed[name] { throw Failure.digestMismatch(name) }
    }

    public func verifyMatchesDirectory(_ directory: URL) throws {
        for name in Self.names {
            let current = try Self.read(name, from: directory, maximumFileBytes: maximumFileBytes)
            guard current.map(Self.digest) == fileDigests[name] else { throw Failure.digestMismatch(name) }
        }
    }

    public func parseConfigJSON() throws -> (modelType: String?, raw: [String: Any]) {
        let data = try requiredBytes(for: "config.json")
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Failure.unreadableArtifact("config.json")
        }
        return (raw["model_type"] as? String, raw)
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func manifestDigest(_ digests: [String: String]) -> String {
        let canonical = digests.sorted { $0.key < $1.key }.map { "\($0.key)\t\($0.value)\n" }.joined()
        return digest(Data(canonical.utf8))
    }

    private static func read(_ name: String, from directory: URL, maximumFileBytes: Int) throws -> Data? {
        let path = directory.appendingPathComponent(name).resolvingSymlinksInPath().path
        // Nonblocking open avoids waiting on a FIFO substituted before fstat.
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT {
                var entry = stat()
                if lstat(directory.appendingPathComponent(name).path, &entry) != 0, errno == ENOENT {
                    return nil
                }
            }
            throw Failure.unreadableArtifact(name)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw Failure.unreadableArtifact(name)
        }
        guard info.st_size >= 0, info.st_size <= maximumFileBytes,
            maximumFileBytes < Int.max else { throw Failure.oversizedArtifact(name) }
        let length = Int(info.st_size)
        let data: Data
        let extra: Data?
        do {
            data = length == 0 ? Data() : (try handle.read(upToCount: length) ?? Data())
            extra = try handle.read(upToCount: 1)
        } catch {
            throw Failure.unreadableArtifact(name)
        }
        if extra?.isEmpty == false, length == maximumFileBytes { throw Failure.oversizedArtifact(name) }
        guard data.count == length, extra?.isEmpty != false else { throw Failure.unreadableArtifact(name) }
        return data
    }
}
