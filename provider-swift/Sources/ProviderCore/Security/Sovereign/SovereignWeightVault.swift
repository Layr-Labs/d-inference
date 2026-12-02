#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Dispatch
import Foundation
#if canImport(Metal)
import Metal
#endif

/// Coordinator-pinned cryptographic expectation for a model weight file.
public enum SovereignWeightPin: Sendable, Equatable {
    /// Lowercase hex SHA-256 of the entire weight file.
    case sha256(String)
    /// Lowercase hex binary SHA-256 Merkle root over ordered chunk digests.
    case merkleRoot(String, chunkSizeBytes: Int = SovereignWeightVault.defaultChunkSizeBytes)
    /// Requires both whole-file SHA-256 and chunked Merkle root to match.
    case both(sha256: String, merkleRoot: String, chunkSizeBytes: Int = SovereignWeightVault.defaultChunkSizeBytes)
}

/// Verification receipt emitted once a weight file is sealed into anonymous
/// private wired memory.
public struct SovereignWeightVerification: Sendable, Equatable {
    public let byteCount: Int
    public let mappedLength: Int
    public let chunkSizeBytes: Int
    public let chunkCount: Int
    public let sha256Hex: String
    public let merkleRootHex: String
    public let memoryLocked: Bool
    public let readOnlyProtected: Bool
}

public enum SovereignWeightVaultError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    case fileBackedMMapForbidden
    case lazyPreadForbidden
    case invalidChunkSize(Int)
    case openFailed(path: String, errno: Int32)
    case invalidFileType(path: String)
    case emptyFile(path: String)
    case anonymousMappingFailed(errno: Int32)
    case readFailed(offset: Int, errno: Int32)
    case shortRead(offset: Int, expected: Int, actual: Int)
    case digestMismatch(kind: String, expected: String, actual: String)
    case memoryLockFailed(errno: Int32)
    case readOnlyProtectFailed(errno: Int32)
    case vaultReleased

    public var description: String {
        switch self {
        case .fileBackedMMapForbidden:
            return "sovereign weight vault: file-backed mmap weight loading is forbidden in Sovereign Serving Mode"
        case .lazyPreadForbidden:
            return "sovereign weight vault: lazy unverified pread weight loading is forbidden in Sovereign Serving Mode"
        case .invalidChunkSize(let size):
            return "sovereign weight vault: invalid chunk size \(size)"
        case .openFailed(let path, let err):
            return "sovereign weight vault: failed to open '\(path)' (errno=\(err))"
        case .invalidFileType(let path):
            return "sovereign weight vault: '\(path)' is not a regular file"
        case .emptyFile(let path):
            return "sovereign weight vault: '\(path)' is empty"
        case .anonymousMappingFailed(let err):
            return "sovereign weight vault: MAP_PRIVATE|MAP_ANON allocation failed (errno=\(err))"
        case .readFailed(let offset, let err):
            return "sovereign weight vault: pread failed at offset \(offset) (errno=\(err))"
        case .shortRead(let offset, let expected, let actual):
            return "sovereign weight vault: short read at offset \(offset) (expected \(expected), got \(actual))"
        case .digestMismatch(let kind, let expected, let actual):
            return "sovereign weight vault: \(kind) mismatch (expected \(expected.prefix(16))..., got \(actual.prefix(16))...)"
        case .memoryLockFailed(let err):
            return "sovereign weight vault: mlock() failed (errno=\(err))"
        case .readOnlyProtectFailed(let err):
            return "sovereign weight vault: mprotect(PROT_READ) failed (errno=\(err))"
        case .vaultReleased:
            return "sovereign weight vault: vault has already been zeroed and released"
        }
    }

    public var errorDescription: String? { description }
}

private struct UncheckedMutablePointerBox: @unchecked Sendable {
    let base: UnsafeMutableRawPointer
}

private final class ChunkResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var digests: [Data?]
    private var firstError: SovereignWeightVaultError?

    init(count: Int) {
        self.digests = Array(repeating: nil, count: count)
    }

    func recordDigest(_ digest: Data, at index: Int) {
        lock.withLock { digests[index] = digest }
    }

    func recordError(_ error: SovereignWeightVaultError) {
        lock.withLock {
            if firstError == nil { firstError = error }
        }
    }

    func finish() throws -> [Data] {
        try lock.withLock {
            if let error = firstError { throw error }
            return digests.compactMap { $0 }
        }
    }
}

/// Authenticated non-`mmap` model weight vault (ZTEP v0).
///
/// Eliminates both empirically proven Trojan-weight TOCTOU attacks:
/// 1. File-backed `MAP_PRIVATE` (`Data(options: .alwaysMapped)` / `Qwen4ExpSafeTensorMMap`),
///    where in-place disk overwrites immediately poison already-faulted pages via
///    the unified buffer cache.
/// 2. Lazy `pread` (`mx.load`) between pre-load hash and `eval()`.
///
/// Instead, `SovereignWeightVault` allocates private anonymous memory
/// (`MAP_PRIVATE | MAP_ANON`), streams the weight file in a **single parallel
/// pass** via `pread()` directly into those anonymous pages while computing
/// per-chunk SHA-256 digests, verifies the coordinator-pinned whole-file SHA-256
/// and/or binary Merkle root, locks the pages with `mlock()`, and transitions
/// the mapping to `PROT_READ`. On any digest mismatch, the anonymous buffer is
/// immediately zeroed (`memset_s`) and unmapped.
public final class SovereignWeightVault: @unchecked Sendable {
    public typealias MemoryLockFn = @Sendable (UnsafeMutableRawPointer, Int) -> Int32
    public typealias MemoryUnlockFn = @Sendable (UnsafeMutableRawPointer, Int) -> Int32

    /// Default 16 MiB chunk size (benchmarked at 19.06–23.98 GB/s on M5 Max).
    public static let defaultChunkSizeBytes = 16 * 1024 * 1024

    public let verification: SovereignWeightVerification

    private let lock = NSLock()
    private var base: UnsafeMutableRawPointer?
    private let byteCount: Int
    private let mappedLength: Int
    private let memoryLocked: Bool
    private let unlockFn: MemoryUnlockFn

    /// Validates that no forbidden file-backed `mmap` or lazy-`pread` weight
    /// loader path is permitted when Sovereign Serving Mode is active.
    public static func validateLoadingPolicy(
        usesFileBackedMMap: Bool,
        usesLazyPread: Bool,
        sovereignMode: Bool
    ) throws {
        guard sovereignMode else { return }
        if usesFileBackedMMap {
            throw SovereignWeightVaultError.fileBackedMMapForbidden
        }
        if usesLazyPread {
            throw SovereignWeightVaultError.lazyPreadForbidden
        }
    }

    /// Computes the deterministic domain-separated binary SHA-256 Merkle root
    /// over ordered raw 32-byte chunk SHA-256 digests, binding both leaf count
    /// and total byte count to prevent CVE-2012-2459 odd-node second-preimage
    /// collisions (never duplicating trailing odd nodes).
    ///
    /// - Leaf nodes:     `SHA256(0x00 || chunkDigest)`
    /// - Internal nodes: `SHA256(0x01 || left || right)`; an unpaired trailing
    ///   odd node is promoted directly to the next level without duplication.
    /// - Final root:     `SHA256(0x02 || be64(leafCount) || be64(totalByteCount) || treeRoot)`
    public static func merkleRoot(
        fromChunkDigests chunkDigests: [Data],
        totalByteCount: UInt64
    ) -> Data {
        let treeRoot: Data
        if chunkDigests.isEmpty {
            treeRoot = Data(SHA256.hash(data: Data()))
        } else {
            var level: [Data] = chunkDigests.map { digest in
                var hasher = SHA256()
                hasher.update(data: Data([0x00]))
                hasher.update(data: digest)
                return Data(hasher.finalize())
            }
            while level.count > 1 {
                var nextLevel: [Data] = []
                nextLevel.reserveCapacity((level.count + 1) / 2)
                var idx = 0
                while idx < level.count {
                    if idx + 1 < level.count {
                        var hasher = SHA256()
                        hasher.update(data: Data([0x01]))
                        hasher.update(data: level[idx])
                        hasher.update(data: level[idx + 1])
                        nextLevel.append(Data(hasher.finalize()))
                    } else {
                        // Promote odd trailing node unpaired (eliminates CVE-2012-2459).
                        nextLevel.append(level[idx])
                    }
                    idx += 2
                }
                level = nextLevel
            }
            treeRoot = level[0]
        }

        var finalHasher = SHA256()
        finalHasher.update(data: Data([0x02]))
        var leafCountBE = UInt64(chunkDigests.count).bigEndian
        var byteCountBE = totalByteCount.bigEndian
        withUnsafeBytes(of: &leafCountBE) { finalHasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: &byteCountBE) { finalHasher.update(bufferPointer: $0) }
        finalHasher.update(data: treeRoot)
        return Data(finalHasher.finalize())
    }

    /// Pure reference helper computing both whole-file SHA-256 and leaf-count-
    /// bound chunked Merkle root hex digests for `data` (used by manifest tools
    /// and unit tests).
    public static func referenceDigests(
        for data: Data,
        chunkSizeBytes: Int = defaultChunkSizeBytes
    ) throws -> (sha256Hex: String, merkleRootHex: String) {
        guard chunkSizeBytes > 0 else {
            throw SovereignWeightVaultError.invalidChunkSize(chunkSizeBytes)
        }
        let wholeHex = Self.hexString(Data(SHA256.hash(data: data)))
        var chunkDigests: [Data] = []
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSizeBytes, data.count)
            let startIdx = data.index(data.startIndex, offsetBy: offset)
            let endIdx = data.index(data.startIndex, offsetBy: end)
            chunkDigests.append(Data(SHA256.hash(data: data[startIdx..<endIdx])))
            offset = end
        }
        let merkleHex = Self.hexString(
            merkleRoot(fromChunkDigests: chunkDigests, totalByteCount: UInt64(data.count))
        )
        return (wholeHex, merkleHex)
    }

    /// Loads `url` in a single parallel pass into anonymous private memory
    /// (`MAP_PRIVATE | MAP_ANON`), verifies against `expectedPin`, wires with
    /// `mlock()` (when `requireMemoryLock` is true), and marks the pages
    /// `PROT_READ`. Any failure wipes and unmaps the buffer before throwing.
    public static func loadVerified(
        from url: URL,
        expectedPin: SovereignWeightPin,
        requireMemoryLock: Bool = true,
        memoryLock: @escaping MemoryLockFn = { ptr, len in mlock(ptr, len) },
        memoryUnlock: @escaping MemoryUnlockFn = { ptr, len in munlock(ptr, len) },
        beforeVerifyHook: (@Sendable () -> Void)? = nil
    ) throws -> SovereignWeightVault {
        let chunkSize: Int
        switch expectedPin {
        case .sha256:
            chunkSize = defaultChunkSizeBytes
        case .merkleRoot(_, let size):
            chunkSize = size
        case .both(_, _, let size):
            chunkSize = size
        }
        guard chunkSize > 0 else {
            throw SovereignWeightVaultError.invalidChunkSize(chunkSize)
        }

        let path = url.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw SovereignWeightVaultError.openFailed(path: path, errno: errno)
        }
        defer { _ = close(fd) }

        #if canImport(Darwin)
        _ = fcntl(fd, F_NOCACHE, 1)
        #endif

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw SovereignWeightVaultError.openFailed(path: path, errno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw SovereignWeightVaultError.invalidFileType(path: path)
        }
        let fileSize = Int(st.st_size)
        guard fileSize > 0 else {
            throw SovereignWeightVaultError.emptyFile(path: path)
        }

        guard let mappedLength = pageRounded(fileSize) else {
            throw SovereignWeightVaultError.anonymousMappingFailed(errno: ENOMEM)
        }

        #if canImport(Darwin)
        let anonFlags = MAP_PRIVATE | MAP_ANON
        #else
        let anonFlags = MAP_PRIVATE | MAP_ANONYMOUS
        #endif

        guard let mapped = mmap(nil, mappedLength, PROT_READ | PROT_WRITE, anonFlags, -1, 0),
              mapped != MAP_FAILED
        else {
            throw SovereignWeightVaultError.anonymousMappingFailed(errno: errno)
        }

        var locked = false
        func wipeAndUnmap() {
            _ = mprotect(mapped, mappedLength, PROT_READ | PROT_WRITE)
            Self.zeroBytes(mapped, length: mappedLength)
            if locked {
                _ = memoryUnlock(mapped, mappedLength)
            }
            _ = munmap(mapped, mappedLength)
        }

        #if canImport(Darwin)
        _ = madvise(mapped, mappedLength, MADV_ZERO_WIRED_PAGES)
        _ = minherit(mapped, mappedLength, Int32(VM_INHERIT_NONE))
        #endif

        let chunkCount = (fileSize + chunkSize - 1) / chunkSize
        let pointerBox = UncheckedMutablePointerBox(base: mapped)
        let results = ChunkResultBox(count: chunkCount)

        // Single-pass parallel `pread()` directly into anonymous RAM + per-chunk SHA-256.
        DispatchQueue.concurrentPerform(iterations: chunkCount) { chunkIndex in
            let chunkOffset = chunkIndex * chunkSize
            let expectedLength = min(chunkSize, fileSize - chunkOffset)
            let dest = pointerBox.base.advanced(by: chunkOffset)

            var bytesRead = 0
            while bytesRead < expectedLength {
                let remaining = expectedLength - bytesRead
                let n = pread(fd, dest.advanced(by: bytesRead), remaining, off_t(chunkOffset + bytesRead))
                if n < 0 {
                    if errno == EINTR { continue }
                    results.recordError(.readFailed(offset: chunkOffset + bytesRead, errno: errno))
                    return
                }
                if n == 0 {
                    results.recordError(.shortRead(
                        offset: chunkOffset + bytesRead,
                        expected: expectedLength,
                        actual: bytesRead
                    ))
                    return
                }
                bytesRead += n
            }

            let buffer = UnsafeRawBufferPointer(start: dest, count: expectedLength)
            let chunkDigest = Data(SHA256.hash(bufferPointer: buffer))
            results.recordDigest(chunkDigest, at: chunkIndex)
        }

        beforeVerifyHook?()

        let chunkDigests: [Data]
        do {
            chunkDigests = try results.finish()
        } catch {
            wipeAndUnmap()
            throw error
        }

        // Compute whole-file SHA-256 directly over the already-resident anonymous
        // buffer (never re-reading the file on disk — zero TOCTOU window!).
        var wholeHasher = SHA256()
        for chunkIndex in 0..<chunkCount {
            let chunkOffset = chunkIndex * chunkSize
            let length = min(chunkSize, fileSize - chunkOffset)
            let slice = UnsafeRawBufferPointer(start: mapped.advanced(by: chunkOffset), count: length)
            wholeHasher.update(bufferPointer: slice)
        }
        let wholeHex = Self.hexString(Data(wholeHasher.finalize()))
        let merkleHex = Self.hexString(
            merkleRoot(fromChunkDigests: chunkDigests, totalByteCount: UInt64(fileSize))
        )

        // Verify against coordinator-pinned digest(s) BEFORE sealing or exposing bytes.
        switch expectedPin {
        case .sha256(let expected):
            let normalized = expected.lowercased()
            guard wholeHex == normalized else {
                wipeAndUnmap()
                throw SovereignWeightVaultError.digestMismatch(kind: "sha256", expected: normalized, actual: wholeHex)
            }
        case .merkleRoot(let expected, _):
            let normalized = expected.lowercased()
            guard merkleHex == normalized else {
                wipeAndUnmap()
                throw SovereignWeightVaultError.digestMismatch(kind: "merkle_root", expected: normalized, actual: merkleHex)
            }
        case .both(let expectedSHA, let expectedMerkle, _):
            let normSHA = expectedSHA.lowercased()
            let normMerkle = expectedMerkle.lowercased()
            guard wholeHex == normSHA else {
                wipeAndUnmap()
                throw SovereignWeightVaultError.digestMismatch(kind: "sha256", expected: normSHA, actual: wholeHex)
            }
            guard merkleHex == normMerkle else {
                wipeAndUnmap()
                throw SovereignWeightVaultError.digestMismatch(kind: "merkle_root", expected: normMerkle, actual: merkleHex)
            }
        }

        if requireMemoryLock {
            guard memoryLock(mapped, mappedLength) == 0 else {
                let err = errno
                wipeAndUnmap()
                throw SovereignWeightVaultError.memoryLockFailed(errno: err)
            }
            locked = true
        }

        guard mprotect(mapped, mappedLength, PROT_READ) == 0 else {
            let err = errno
            wipeAndUnmap()
            throw SovereignWeightVaultError.readOnlyProtectFailed(errno: err)
        }

        let verification = SovereignWeightVerification(
            byteCount: fileSize,
            mappedLength: mappedLength,
            chunkSizeBytes: chunkSize,
            chunkCount: chunkCount,
            sha256Hex: wholeHex,
            merkleRootHex: merkleHex,
            memoryLocked: locked,
            readOnlyProtected: true
        )
        return SovereignWeightVault(
            base: mapped,
            byteCount: fileSize,
            mappedLength: mappedLength,
            memoryLocked: locked,
            unlockFn: memoryUnlock,
            verification: verification
        )
    }

    private init(
        base: UnsafeMutableRawPointer,
        byteCount: Int,
        mappedLength: Int,
        memoryLocked: Bool,
        unlockFn: @escaping MemoryUnlockFn,
        verification: SovereignWeightVerification
    ) {
        self.base = base
        self.byteCount = byteCount
        self.mappedLength = mappedLength
        self.memoryLocked = memoryLocked
        self.unlockFn = unlockFn
        self.verification = verification
    }

    deinit {
        release()
    }

    public var isReleased: Bool {
        lock.withLock { base == nil }
    }

    /// Provides scoped read-only access to the verified anonymous weight bytes.
    /// The buffer pointer must not escape `body`.
    public func withVerifiedBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) throws -> T {
        try lock.withLock {
            guard let base else { throw SovereignWeightVaultError.vaultReleased }
            return try body(UnsafeRawBufferPointer(start: base, count: byteCount))
        }
    }

    /// Returns a copy of a byte range from the verified anonymous weight vault.
    public func readBytes(at offset: Int, count: Int) throws -> Data {
        try withVerifiedBytes { buffer in
            precondition(offset >= 0 && count >= 0 && offset + count <= buffer.count)
            guard count > 0, let addr = buffer.baseAddress else { return Data() }
            return Data(bytes: addr.advanced(by: offset), count: count)
        }
    }

    #if canImport(Metal)
    /// Wraps the page-aligned anonymous vault mapping as a zero-copy `MTLBuffer`
    /// (`.storageModeShared`). Caller must keep `self` alive while the Metal
    /// buffer is referenced.
    public func makeZeroCopyMetalBuffer(device: any MTLDevice) throws -> (any MTLBuffer)? {
        try lock.withLock {
            guard let base else { throw SovereignWeightVaultError.vaultReleased }
            return device.makeBuffer(
                bytesNoCopy: base,
                length: mappedLength,
                options: .storageModeShared,
                deallocator: nil
            )
        }
    }
    #endif

    /// Securely zeroes (`memset_s`), unlocks (`munlock`), and unmaps (`munmap`)
    /// the anonymous weight region. Idempotent.
    public func release() {
        lock.withLock {
            guard let base else { return }
            self.base = nil
            _ = mprotect(base, mappedLength, PROT_READ | PROT_WRITE)
            Self.zeroBytes(base, length: mappedLength)
            if memoryLocked {
                _ = unlockFn(base, mappedLength)
            }
            _ = munmap(base, mappedLength)
        }
    }

    private static func pageRounded(_ bytes: Int) -> Int? {
        let page = Int(getpagesize())
        let (padded, overflow) = bytes.addingReportingOverflow(page - 1)
        return overflow ? nil : (padded / page) * page
    }

    private static func zeroBytes(_ ptr: UnsafeMutableRawPointer, length: Int) {
        guard length > 0 else { return }
        #if canImport(Darwin)
        _ = memset_s(ptr, length, 0, length)
        #else
        explicit_bzero(ptr, length)
        #endif
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Cached Weight Manifest File Identity (path, inode, mtime, size)

/// Process-lifetime cache of verified weight-file SHA-256 digests keyed by
/// `(path, inode, mtimeSec, mtimeNsec, size)` so Sovereign Serving Mode does not
/// repeat multi-minute full SHA-256 reads on unchanged multi-GB weights while
/// immediately re-verifying whenever any stat identity field changes.
public final class SovereignWeightManifestCache: @unchecked Sendable {
    public struct FileIdentity: Hashable, Sendable {
        public let path: String
        public let inode: UInt64
        public let mtimeSec: Int64
        public let mtimeNsec: Int64
        public let size: Int64

        public init(path: String, inode: UInt64, mtimeSec: Int64, mtimeNsec: Int64, size: Int64) {
            self.path = path
            self.inode = inode
            self.mtimeSec = mtimeSec
            self.mtimeNsec = mtimeNsec
            self.size = size
        }

        public static func read(at url: URL) -> FileIdentity? {
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
            #if canImport(Darwin)
            let mSec = Int64(st.st_mtimespec.tv_sec)
            let mNsec = Int64(st.st_mtimespec.tv_nsec)
            #else
            let mSec = Int64(st.st_mtim.tv_sec)
            let mNsec = Int64(st.st_mtim.tv_nsec)
            #endif
            return FileIdentity(
                path: url.path,
                inode: UInt64(st.st_ino),
                mtimeSec: mSec,
                mtimeNsec: mNsec,
                size: Int64(st.st_size)
            )
        }
    }

    public static let shared = SovereignWeightManifestCache()

    private let lock = NSLock()
    private var entries: [FileIdentity: String] = [:]

    public init() {}

    public func verifiedDigest(for url: URL) -> String? {
        guard let identity = FileIdentity.read(at: url) else { return nil }
        return lock.withLock { entries[identity] }
    }

    public func record(digest: String, for url: URL) {
        guard let identity = FileIdentity.read(at: url) else { return }
        lock.withLock { entries[identity] = digest }
    }

    public func clear() {
        lock.withLock { entries.removeAll() }
    }
}
