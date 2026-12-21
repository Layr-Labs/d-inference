import Foundation
import CryptoKit
import Darwin

/// Streaming verification of installed executables and bounded public metadata.
/// Checkpoint payload verification remains in the native loader. This is a
/// filesystem identity check, not library attestation. An executable's launch
/// is bound to the verified bytes by `launchVerifier(_:)`.
enum DistributedInstalledFiles {
    struct Identity: @unchecked Sendable {
        let url: URL
        let information: stat
        /// For an executable, the cdhashes of its arm64 images, from the
        /// verified bytes (`DistributedInstalledCodeDirectory`); empty when
        /// it has no usable code signature, and for any other file.
        let codeDirectoryHashes: Set<Data>
        /// Full 64-hex SHA-256 CodeDirectory digests of arm64 images whose
        /// embedded signature uses SHA-256 (hash type 2).
        let codeDirectorySHA256s: Set<String>
        /// The SHA-256 (hex) of the bytes verified.
        let sha256: String

        /// Unambiguous 64-hex SHA-256 CodeDirectory digest when every arm64
        /// slice uses a SHA-256 CodeDirectory (hash type 2) and there is a
        /// single arm64 image identity; nil otherwise (fail closed).
        var singleCodeDirectorySHA256: String? {
            codeDirectoryHashes.count == 1 && codeDirectorySHA256s.count == 1 ? codeDirectorySHA256s.first : nil
        }

        /// The check a launcher runs on the `helper` it spawned from this
        /// file, before that child runs: its image must be these bytes and,
        /// in a provider signed with a certificate, signed like the provider
        /// (`DistributedInstalledHelperSignature`). An executable without a
        /// code signature is refused here, before any spawn.
        func launchVerifier(_ helper: DistributedInstalledHelper,
                            signature: DistributedInstalledHelperSignature = .current) throws -> @Sendable (pid_t) throws -> Void {
            try signature.verifier(helper, file: url, pinned: codeDirectoryHashes)
        }

        func requireUnchanged() throws {
            let parent = try ClusterConfigurationFiles.directory(url.deletingLastPathComponent())
            defer { Darwin.close(parent.descriptor) }
            var current = stat()
            guard fstatat(parent.descriptor, url.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  DistributedInstalledFiles.same(information, current) else {
                throw ClusterConfigurationError.invalid("Verified installed input changed")
            }
            try parent.check()
        }

        /// `requireUnchanged`, then the bytes read and hashed again. For an
        /// input a launch does not bind to its verified bytes, such as the
        /// metallib a native worker reads itself: an executable's launch
        /// verifier checks the running image; the worker compares the digest
        /// of the library bytes it read with the one its launcher passes.
        func requireSameBytes(maximumBytes: Int, deadline: UInt64) throws {
            try requireUnchanged()
            let again = try DistributedInstalledFiles.digest(url, maximumBytes: maximumBytes, deadline: deadline)
            guard again.sha256 == sha256, DistributedInstalledFiles.same(information, again.identity.information) else {
                throw ClusterConfigurationError.invalid("Verified installed input changed")
            }
        }
    }

    static func verify(_ url: URL, expectedSHA256: String, maximumBytes: Int,
                       executable: Bool = false, deadline: UInt64) throws -> Identity {
        guard ClusterConfigurationSyntax.hash(expectedSHA256) else {
            throw ClusterConfigurationError.invalid("Invalid installed input bound or pin")
        }
        let read = try digest(url, maximumBytes: maximumBytes, executable: executable, deadline: deadline)
        guard read.sha256 == expectedSHA256 else {
            throw ClusterConfigurationError.invalid("Installed input identity or SHA-256 differs")
        }
        return read.identity
    }

    /// The SHA-256 of one installed input, read under the same safety rules
    /// `verify` applies (the one hashing of installed files: a release that
    /// records a digest computes it exactly as the member that checks it).
    static func digest(_ url: URL, maximumBytes: Int, executable: Bool = false,
                       deadline: UInt64) throws -> (identity: Identity, sha256: String) {
        guard (1...(256 * 1024 * 1024)).contains(maximumBytes) else {
            throw ClusterConfigurationError.invalid("Invalid installed input bound or pin")
        }
        try check(deadline)
        let parent = try ClusterConfigurationFiles.directory(url.deletingLastPathComponent())
        defer { Darwin.close(parent.descriptor) }
        let descriptor = openat(parent.descriptor, url.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw ClusterConfigurationError.invalid("Cannot open installed input") }
        defer { Darwin.close(descriptor) }
        var before = stat(), after = stat(), named = stat()
        guard fstat(descriptor, &before) == 0 else {
            throw ClusterConfigurationError.invalid("Cannot inspect installed input \(url.lastPathComponent)")
        }
        if let reason = unsafeReason(before, maximumBytes: maximumBytes, executable: executable) {
            throw ClusterConfigurationError.invalid("Installed input \(url.lastPathComponent) is unsafe: \(reason)")
        }
        var hasher = SHA256(), total = 0
        var codeDirectory = executable ? DistributedInstalledCodeDirectory(fileSize: Int(before.st_size)) : nil
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try check(deadline)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, count <= maximumBytes - total else {
                throw ClusterConfigurationError.invalid("Installed input read exceeded its bound")
            }
            if count == 0 { break }
            let chunk = Data(buffer.prefix(count))
            hasher.update(data: chunk); codeDirectory?.update(chunk); total += count
        }
        try check(deadline)
        guard fstat(descriptor, &after) == 0,
              fstatat(parent.descriptor, url.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0,
              same(before, after), same(after, named), total == before.st_size else {
            throw ClusterConfigurationError.invalid("Installed input identity or SHA-256 differs")
        }
        try parent.check()
        let sha256 = hasher.finalize().map({ String(format: "%02x", $0) }).joined()
        return (.init(url: url, information: after, codeDirectoryHashes: codeDirectory?.finish() ?? [],
                      codeDirectorySHA256s: codeDirectory?.finishSHA256() ?? [], sha256: sha256),
                sha256)
    }

    /// The first condition an installed input fails, worded for the operator (nil when it is safe). A file with
    /// more than one link is refused because another name could change it after verification; a hard-linked
    /// model folder (for example a cache that links the same files) must be copied or cloned instead.
    static func unsafeReason(_ information: stat, maximumBytes: Int, executable: Bool) -> String? {
        if information.st_mode & S_IFMT != S_IFREG { return "not a regular file" }
        if information.st_uid != geteuid() { return "owned by another user" }
        if information.st_nlink != 1 {
            return "has \(information.st_nlink) hard links (copy or clone it instead of linking it)"
        }
        if information.st_mode & 0o022 != 0 { return "writable by group or others" }
        if information.st_size <= 0 { return "empty" }
        if information.st_size > maximumBytes { return "larger than its bound of \(maximumBytes) bytes" }
        if executable && information.st_mode & 0o111 == 0 { return "not executable" }
        return nil
    }

    static func check(_ deadline: UInt64) throws {
        guard DispatchTime.now().uptimeNanoseconds < deadline else {
            throw ClusterConfigurationError.invalid("Installed preflight deadline expired")
        }
    }

    private static func same(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_uid == b.st_uid && a.st_mode == b.st_mode &&
        a.st_nlink == b.st_nlink && a.st_size == b.st_size &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }
}
