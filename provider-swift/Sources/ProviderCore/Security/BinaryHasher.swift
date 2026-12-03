/// Binary self-hash computation and file hashing utilities.

import CryptoKit
import Darwin
import Foundation
import ProviderCoreFoundation
import ProviderMetallibControl
import os

private let hashLogger = Logger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "security")

enum RuntimeMetallibBindingError: Error, Equatable {
    case sourceUnavailable
    case snapshotCreateFailed
    case invalidTemporaryDirectory
    case snapshotUnlinkFailed
    /// The bytes read back from the written snapshot differ from the bytes
    /// copied into it.
    case snapshotReadbackMismatch
}

public struct RuntimeMetallibBindingInfo: Sendable, Equatable {
    public let sourceURL: URL
    public let loaderPath: String
    public let digest: String
}

final class RuntimeMetallibSnapshot: @unchecked Sendable {
    let fileDescriptor: Int32
    let sourceURL: URL
    let digest: String
    let loaderPath: String

    init(fileDescriptor: Int32, sourceURL: URL, digest: String) {
        self.fileDescriptor = fileDescriptor
        self.sourceURL = sourceURL
        self.digest = digest
        self.loaderPath = "/dev/fd/\(fileDescriptor)"
    }

    deinit {
        Darwin.close(fileDescriptor)
    }
}

final class RuntimeMetallibBinder: @unchecked Sendable {
    private let lock = NSLock()
    private let locateDefault: @Sendable () -> URL?
    private let setLoaderPath: @Sendable (String) -> Void
    private var bound: RuntimeMetallibSnapshot?

    init(
        locateDefault: @escaping @Sendable () -> URL?,
        setLoaderPath: @escaping @Sendable (String) -> Void
    ) {
        self.locateDefault = locateDefault
        self.setLoaderPath = setLoaderPath
    }

    func bind(from explicitURL: URL?) -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard let requestedURL = explicitURL ?? locateDefault() else {
            return nil
        }
        let sourceURL = requestedURL.standardizedFileURL.resolvingSymlinksInPath()

        if let bound {
            guard bound.sourceURL == sourceURL else {
                hashLogger.error(
                    "Refusing conflicting runtime metallib source: bound=\(bound.sourceURL.path, privacy: .public) requested=\(sourceURL.path, privacy: .public)"
                )
                return nil
            }
            do {
                let candidate = try makeRuntimeMetallibSnapshot(sourceURL: sourceURL)
                guard candidate.digest == bound.digest else {
                    hashLogger.error(
                        "Refusing changed runtime metallib bytes at \(sourceURL.path, privacy: .public)"
                    )
                    return nil
                }
                return bound.digest
            } catch {
                hashLogger.error(
                    "Failed to verify bound runtime metallib at \(sourceURL.path, privacy: .public): \(error)"
                )
                return nil
            }
        }

        do {
            let snapshot = try makeRuntimeMetallibSnapshot(sourceURL: sourceURL)
            setLoaderPath(snapshot.loaderPath)
            bound = snapshot
            return snapshot.digest
        } catch {
            hashLogger.error(
                "Failed to bind runtime metallib at \(sourceURL.path, privacy: .public): \(error)"
            )
            return nil
        }
    }

    func bindingInfo() -> RuntimeMetallibBindingInfo? {
        lock.lock()
        defer { lock.unlock() }
        guard let bound else { return nil }
        return RuntimeMetallibBindingInfo(
            sourceURL: bound.sourceURL,
            loaderPath: bound.loaderPath,
            digest: bound.digest
        )
    }
}

private let runtimeMetallibBinder = RuntimeMetallibBinder(
    locateDefault: { locateRuntimeMetallib() },
    setLoaderPath: { path in
        path.withCString {
            darkbloom_mlx_set_metallib_path($0)
        }
    }
)

// MARK: - Binary Self-Hash

/// Compute the SHA-256 hash of the currently running binary.
///
/// This hash is included in the attestation blob so the coordinator can
/// verify the provider is running the expected (blessed) version. A modified
/// binary produces a different hash and is rejected.
///
/// Reads in 64 KB chunks to avoid loading the entire binary into memory.
public func selfBinaryHash() -> String? {
    guard let path = executablePath() else {
        hashLogger.error("Binary self-hash: cannot determine executable path")
        return nil
    }
    guard let hash = hashFile(atPath: path) else {
        hashLogger.error("Binary self-hash: failed to hash \(path, privacy: .public)")
        return nil
    }
    let prefix = hash.prefix(16)
    hashLogger.info("Binary self-hash (\(path, privacy: .public)): \(prefix, privacy: .public)...")
    return hash
}

/// Compute the SHA-256 hash of a file using streaming reads.
///
/// Reads in 64 KB chunks to avoid loading entire files into memory.
/// Used for binary integrity verification and model weight fingerprinting.
public func hashFile(atPath path: String) -> String? {
    guard let handle = FileHandle(forReadingAtPath: path) else {
        return nil
    }
    defer { try? handle.close() }

    return sha256Digest(of: handle).hexString
}

/// Compute SHA-256 of a byte buffer, returning the hex digest.
public func sha256Hex(_ data: Data) -> String {
    let digest = SHA256.hash(data: data)
    return digest.hexString
}

/// Hash an already-open stream. Callers retain their own path/error policy
/// and handle lifetime; anonymous metallib copying has a separate write loop.
func sha256Digest(of handle: FileHandle, chunkSize: Int = 65_536) -> SHA256.Digest {
    var hasher = SHA256()
    while true {
        // `readData(ofLength:)` returns autoreleased storage; see `readDrained`.
        let chunk = autoreleasepool { handle.readData(ofLength: chunkSize) }
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
    }
    return hasher.finalize()
}

// MARK: - Metallib hashing

/// Locate the `mlx.metallib` the C++ MLX loader will actually select.
///
/// MLX checks the binary directory in this order:
///   1. `<executable-dir>/mlx.metallib`
///   2. `<executable-dir>/Resources/mlx.metallib`
///
/// `MLX_METALLIB_PATH` is intentionally ignored: MLX does not read that
/// environment variable. Explicit binding pins the loader to an anonymous
/// snapshot through `bindRuntimeMetallibForMLX`; this function only discovers
/// the default source. Hashing an env-only path would attest different bytes.
public func locateRuntimeMetallib() -> URL? {
    guard let path = executablePath() else { return nil }
    return locateRuntimeMetallib(
        executableURL: URL(fileURLWithPath: path),
        fileExists: { FileManager.default.fileExists(atPath: $0.path) }
    )
}

/// Dependency-injected form used to prove loader precedence without mutating the
/// running test bundle.
func locateRuntimeMetallib(
    executableURL: URL,
    fileExists: (URL) -> Bool
) -> URL? {
    let directory = executableURL.deletingLastPathComponent()
    let candidates = [
        directory.appendingPathComponent("mlx.metallib"),
        directory.appendingPathComponent("Resources/mlx.metallib"),
    ]
    return candidates.first(where: fileExists)
}

/// Copy the selected metallib into an unlinked, open file, then hash the
/// written file through that same descriptor. `/dev/fd/N` lets MLX load the
/// exact retained inode, so the digest describes the bytes MLX reads; later
/// replacements of the public colocated pathname cannot change loaded bytes.
///
/// `privateDirectory` (release builds, `ServiceLaunchCheck.enforcedInThisBuild`)
/// ignores `TMPDIR`: the snapshot is created in an owner-only (0700) directory
/// this process creates under the per-user temporary directory the system
/// reports (`userTemporaryDirectory`, `confstr(_CS_DARWIN_USER_TEMP_DIR)`),
/// not one the launch environment names. Debug builds honour `TMPDIR`.
func makeRuntimeMetallibSnapshot(
    sourceURL: URL,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    privateDirectory: Bool = ServiceLaunchCheck.enforcedInThisBuild,
    userTemporaryDirectory: () -> String? = darwinUserTemporaryDirectory,
    onAnonymousReady: ((String) -> Void)? = nil
) throws -> RuntimeMetallibSnapshot {
    guard let source = FileHandle(forReadingAtPath: sourceURL.path) else {
        throw RuntimeMetallibBindingError.sourceUnavailable
    }
    defer { try? source.close() }

    let (descriptor, temporaryPath) = privateDirectory
        ? try createPrivateMetallibSnapshotFile(in: userTemporaryDirectory())
        : try createMetallibSnapshotFile(environment: environment)
    // From this point onward no filesystem name exists for the writable fd.
    // A same-UID peer cannot open/retain a second writer during copy+hash.
    onAnonymousReady?(temporaryPath)
    var retainDescriptor = false
    defer {
        if !retainDescriptor {
            Darwin.close(descriptor)
        }
    }

    let destination = FileHandle(
        fileDescriptor: descriptor,
        closeOnDealloc: false
    )
    var copied = SHA256()
    while true {
        let bytes = try source.readDrained(upToCount: 1024 * 1024) ?? Data()
        if bytes.isEmpty { break }
        // The write calls into Objective-C too: its autoreleased objects, if
        // any, drain with each chunk as well.
        try autoreleasepool { try destination.write(contentsOf: bytes) }
        copied.update(data: bytes)
    }
    try destination.synchronize()
    _ = fchmod(descriptor, S_IRUSR)
    // The attested digest is of the written file as read back through this
    // descriptor, not of the bytes handed to write; both must agree.
    try destination.seek(toOffset: 0)
    let written = sha256Digest(of: destination)
    guard written == copied.finalize() else {
        throw RuntimeMetallibBindingError.snapshotReadbackMismatch
    }
    try destination.seek(toOffset: 0)
    retainDescriptor = true
    return RuntimeMetallibSnapshot(
        fileDescriptor: descriptor,
        sourceURL: sourceURL.standardizedFileURL.resolvingSymlinksInPath(),
        digest: written.hexString
    )
}

/// Debug builds: an unlinked snapshot file in `TMPDIR` when set, otherwise
/// Foundation's temporary directory. Foundation can choose the per-user
/// system temporary directory even when TMPDIR is explicitly set; honour that
/// process setting without changing permissions or falling back outside a
/// caller's allowed root.
private func createMetallibSnapshotFile(environment: [String: String]) throws -> (Int32, String) {
    let directory: String
    if let configured = environment["TMPDIR"] {
        guard configured.hasPrefix("/"), !configured.utf8.contains(0) else {
            throw RuntimeMetallibBindingError.invalidTemporaryDirectory
        }
        directory = configured
    } else {
        directory = NSTemporaryDirectory()
    }
    let temporaryURL = URL(fileURLWithPath: directory, isDirectory: true)
        .appendingPathComponent("darkbloom-mlx-metallib.XXXXXX")
    var template = Array(temporaryURL.path.utf8CString)
    let descriptor = template.withUnsafeMutableBufferPointer {
        mkstemp($0.baseAddress)
    }
    guard descriptor >= 0 else {
        throw RuntimeMetallibBindingError.snapshotCreateFailed
    }
    let temporaryPath = String(cString: template)
    guard unlink(temporaryPath) == 0 else {
        Darwin.close(descriptor)
        throw RuntimeMetallibBindingError.snapshotUnlinkFailed
    }
    return (descriptor, temporaryPath)
}

/// The directory, under the per-user temporary directory, that release builds
/// keep their (unlinked) metallib snapshots in.
let privateMetallibSnapshotDirectoryName = "darkbloom-mlx-metallib"

/// The per-user temporary directory as the system reports it
/// (`confstr(_CS_DARWIN_USER_TEMP_DIR)`), which does not read `TMPDIR`.
func darwinUserTemporaryDirectory() -> String? {
    let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
    guard length > 1 else { return nil }
    var buffer = [CChar](repeating: 0, count: length)
    guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, length) == length else { return nil }
    return String(cString: buffer)
}

/// Release builds: an unlinked snapshot file in an owner-only directory this
/// process creates (or reuses, when it is a directory this user owns) under
/// `userTemporaryDirectory`. The directory is opened without following a
/// symbolic link and the file is created in it relative to that descriptor
/// with `O_EXCL | O_NOFOLLOW`, so no link swapped into the path redirects it.
private func createPrivateMetallibSnapshotFile(in userTemporaryDirectory: String?) throws -> (Int32, String) {
    guard let base = userTemporaryDirectory, base.hasPrefix("/"), !base.utf8.contains(0) else {
        throw RuntimeMetallibBindingError.invalidTemporaryDirectory
    }
    let directory = URL(fileURLWithPath: base, isDirectory: true)
        .appendingPathComponent(privateMetallibSnapshotDirectoryName, isDirectory: true).path
    guard mkdir(directory, S_IRWXU) == 0 || errno == EEXIST else {
        throw RuntimeMetallibBindingError.invalidTemporaryDirectory
    }
    let directoryDescriptor = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directoryDescriptor >= 0 else {
        throw RuntimeMetallibBindingError.invalidTemporaryDirectory
    }
    defer { Darwin.close(directoryDescriptor) }
    var directoryStatus = stat()
    // A directory another user owns is refused; one of this user's with wider
    // permissions (an earlier run's umask, a manual chmod) is narrowed to 0700.
    guard fstat(directoryDescriptor, &directoryStatus) == 0,
          directoryStatus.st_mode & S_IFMT == S_IFDIR,
          directoryStatus.st_uid == geteuid(),
          fchmod(directoryDescriptor, S_IRWXU) == 0
    else {
        throw RuntimeMetallibBindingError.invalidTemporaryDirectory
    }
    for _ in 0..<8 {
        let name = "snapshot.\(UUID().uuidString)"
        let descriptor = openat(directoryDescriptor, name,
                                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            if errno == EEXIST { continue }
            throw RuntimeMetallibBindingError.snapshotCreateFailed
        }
        var fileStatus = stat()
        guard unlinkat(directoryDescriptor, name, 0) == 0,
              fstat(descriptor, &fileStatus) == 0,
              fileStatus.st_mode & S_IFMT == S_IFREG,
              fileStatus.st_nlink == 0
        else {
            Darwin.close(descriptor)
            throw RuntimeMetallibBindingError.snapshotUnlinkFailed
        }
        return (descriptor, directory + "/" + name)
    }
    throw RuntimeMetallibBindingError.snapshotCreateFailed
}

/// Pin MLX to an anonymous snapshot before the first GPU diagnostic/operation.
/// Passing `nil` selects the production loader-visible colocated metallib.
/// Rebinding is idempotent only when both canonical source and digest match;
/// a different source or changed bytes fail closed without changing MLX state.
///
/// The returned digest describes the retained inode MLX loads, not a mutable
/// public pathname.
public func bindRuntimeMetallibForMLX(from explicitURL: URL? = nil) -> String? {
    runtimeMetallibBinder.bind(from: explicitURL)
}

/// Immutable details for the exact anonymous snapshot currently bound to MLX.
public func runtimeMetallibBindingInfo() -> RuntimeMetallibBindingInfo? {
    runtimeMetallibBinder.bindingInfo()
}

/// SHA-256 hash of the anonymous metallib snapshot bound to the live MLX
/// loader. Returns nil until binding succeeds.
public func metallibHash() -> String? {
    runtimeMetallibBinder.bindingInfo()?.digest
}

func runtimeMetallibHash(
    executableURL: URL,
    fileExists: (URL) -> Bool
) -> String? {
    guard let url = locateRuntimeMetallib(
        executableURL: executableURL,
        fileExists: fileExists
    ) else {
        return nil
    }
    return hashFile(atPath: url.path)
}

// MARK: - Helpers

/// Get the path to the currently running executable.
func executablePath() -> String? {
    // ProcessInfo gives us the full resolved path
    let args = ProcessInfo.processInfo.arguments
    guard let first = args.first else { return nil }

    // Resolve via /proc/self or _NSGetExecutablePath for accuracy
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    var size = UInt32(MAXPATHLEN)
    guard _NSGetExecutablePath(&buffer, &size) == 0 else {
        return first
    }

    // Resolve symlinks
    guard let resolved = realpath(buffer, nil) else {
        return String(cString: buffer)
    }
    defer { free(resolved) }
    return String(cString: resolved)
}
