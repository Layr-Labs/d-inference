import CryptoKit
import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if canImport(Metal)
import Metal
#endif

public enum SovereignWeightPin: Sendable, Equatable {
    case merkleRoot(String, chunkSizeBytes: Int = SovereignWeightVault.defaultChunkSizeBytes)
    case sha256(String)
    case both(sha256: String, merkleRoot: String, chunkSizeBytes: Int = SovereignWeightVault.defaultChunkSizeBytes)

    fileprivate var expectations: (sha256: String?, merkle: String?, chunkSize: Int) {
        switch self {
        case .sha256(let sha256): (sha256, nil, SovereignWeightVault.defaultChunkSizeBytes)
        case .merkleRoot(let root, let size): (nil, root, size)
        case .both(let sha256, let root, let size): (sha256, root, size)
        }
    }
}

public struct SovereignWeightVerification: Sendable, Equatable {
    public let byteCount: Int
    public let mappedLength: Int
    public let chunkSizeBytes: Int
    public let chunkCount: Int
    public let merkleRootHex: String
    public let sha256Hex: String?
    public let readOnlyProtected: Bool
    public let fileIdentity: SovereignWeightManifestCache.FileIdentity
}

public enum SovereignWeightVaultError: Error, Sendable, Equatable {
    case fileBackedMMapForbidden
    case lazyPreadForbidden
    case invalidPinPath(String)
    case invalidChunkSize(Int)
    case openFailed(path: String, errno: Int32)
    case invalidFileType(path: String)
    case emptyFile(path: String)
    case anonymousMappingFailed(errno: Int32)
    case mappingPolicyFailed(code: Int32)
    case readFailed(offset: Int, errno: Int32)
    case shortRead(offset: Int)
    case digestMismatch(kind: String, expected: String, actual: String)
    case readOnlyProtectFailed(errno: Int32)
    case vaultReleased
    case metalBufferCreationFailed
    case sensitiveArenaTooLarge
    case memoryLockFailed(errno: Int32)
}

private enum SovereignAnonymousMemory {
    static func roundedLength(_ length: Int) throws -> Int {
        let pageSize = Int(getpagesize())
        let (padded, overflow) = length.addingReportingOverflow(pageSize - 1)
        guard !overflow else { throw SovereignWeightVaultError.anonymousMappingFailed(errno: ENOMEM) }
        return (padded / pageSize) * pageSize
    }

    static func allocate(_ length: Int) throws -> UnsafeMutableRawPointer {
        guard let base = mmap(nil, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              base != MAP_FAILED else {
            throw SovereignWeightVaultError.anonymousMappingFailed(errno: errno)
        }
        #if canImport(Darwin)
        guard madvise(base, length, MADV_ZERO_WIRED_PAGES) == 0,
              minherit(base, length, Int32(VM_INHERIT_NONE)) == 0 else {
            let code = errno
            _ = munmap(base, length)
            throw SovereignWeightVaultError.mappingPolicyFailed(code: code)
        }
        #endif
        return base
    }

    static func wipe(_ base: UnsafeMutableRawPointer, _ length: Int) {
        #if canImport(Darwin)
        _ = memset_s(base, length, 0, length)
        #else
        explicit_bzero(base, length)
        #endif
    }
}

/// Write access is confined to disjoint chunks during pread. Only the loading
/// thread changes protection, before publishing the mapping to other callers.
private final class SovereignWeightMapping: @unchecked Sendable {
    let base: UnsafeMutableRawPointer
    let length: Int
    private var readOnly = false

    init(byteCount: Int) throws {
        length = try SovereignAnonymousMemory.roundedLength(byteCount)
        base = try SovereignAnonymousMemory.allocate(length)
    }

    func protectReadOnly() throws {
        guard mprotect(base, length, PROT_READ) == 0 else {
            throw SovereignWeightVaultError.readOnlyProtectFailed(errno: errno)
        }
        readOnly = true
    }

    deinit {
        if !readOnly || mprotect(base, length, PROT_READ | PROT_WRITE) == 0 {
            SovereignAnonymousMemory.wipe(base, length)
        }
        _ = munmap(base, length)
    }
}

private final class SovereignChunkDigests: @unchecked Sendable {
    private let lock = NSLock()
    private var digests: [Data]
    private var error: SovereignWeightVaultError?

    init(count: Int) { digests = Array(repeating: Data(), count: count) }

    func record(_ digest: Data, at index: Int) {
        lock.withLock { digests[index] = digest }
    }

    func record(_ failure: SovereignWeightVaultError) {
        lock.withLock { if error == nil { error = failure } }
    }

    func finish() throws -> [Data] {
        try lock.withLock {
            if let error { throw error }
            return digests
        }
    }
}

public final class SovereignWeightVault: @unchecked Sendable {
    public static let defaultChunkSizeBytes = 16 * 1024 * 1024

    public let verification: SovereignWeightVerification
    private let lock = NSLock()
    private var mapping: SovereignWeightMapping?

    private init(mapping: SovereignWeightMapping, verification: SovereignWeightVerification) {
        self.mapping = mapping
        self.verification = verification
    }

    public static func loadVerified(
        from url: URL, expectedPin: SovereignWeightPin, beforeVerifyHook: (() throws -> Void)? = nil
    ) throws -> SovereignWeightVault {
        let (expectedSHA, expectedRoot, chunkSize) = expectedPin.expectations
        guard chunkSize > 0 else { throw SovereignWeightVaultError.invalidChunkSize(chunkSize) }

        let path = url.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw SovereignWeightVaultError.openFailed(path: path, errno: errno) }
        var descriptorOpen = true
        defer { if descriptorOpen { _ = close(fd) } }
        #if canImport(Darwin)
        _ = fcntl(fd, F_NOCACHE, 1)
        #endif
        var status = stat()
        guard fstat(fd, &status) == 0 else {
            throw SovereignWeightVaultError.openFailed(path: path, errno: errno)
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else {
            throw SovereignWeightVaultError.invalidFileType(path: path)
        }
        let fileSize = Int(status.st_size)
        guard fileSize > 0 else { throw SovereignWeightVaultError.emptyFile(path: path) }
        let identity = SovereignWeightManifestCache.FileIdentity(path: path, status: status)
        let mapping = try SovereignWeightMapping(byteCount: fileSize)
        let chunkCount = (fileSize - 1) / chunkSize + 1
        let results = SovereignChunkDigests(count: chunkCount)

        DispatchQueue.concurrentPerform(iterations: chunkCount) { index in
            let offset = index * chunkSize
            let length = min(chunkSize, fileSize - offset)
            let destination = mapping.base.advanced(by: offset)
            var bytesRead = 0
            while bytesRead < length {
                let position = offset + bytesRead
                let count = pread(fd, destination + bytesRead, length - bytesRead, off_t(position))
                if count < 0 {
                    if errno == EINTR { continue }
                    results.record(.readFailed(offset: position, errno: errno))
                    return
                }
                guard count > 0 else {
                    results.record(.shortRead(offset: position))
                    return
                }
                bytesRead += count
            }
            let chunk = UnsafeRawBufferPointer(start: destination, count: length)
            results.record(Data(hashBytes(chunk)), at: index)
        }
        _ = close(fd)
        descriptorOpen = false

        let digests = try results.finish()
        try beforeVerifyHook?()
        let merkleHex = hex(merkleRoot(fromChunkDigests: digests, totalByteCount: UInt64(fileSize)))
        if let expectedRoot {
            try checkDigest(merkleHex, expected: expectedRoot, kind: "Merkle root")
        }
        let wholeHex = try expectedSHA.map { expected in
            let bytes = UnsafeRawBufferPointer(start: mapping.base, count: fileSize)
            let digest = hex(hashBytes(bytes))
            try checkDigest(digest, expected: expected, kind: "SHA-256")
            return digest
        }
        try mapping.protectReadOnly()
        let verification = SovereignWeightVerification(
            byteCount: fileSize, mappedLength: mapping.length, chunkSizeBytes: chunkSize,
            chunkCount: chunkCount, merkleRootHex: merkleHex, sha256Hex: wholeHex,
            readOnlyProtected: true, fileIdentity: identity)
        return SovereignWeightVault(mapping: mapping, verification: verification)
    }

    static func merkleRoot(fromChunkDigests digests: [Data], totalByteCount: UInt64) -> Data {
        func hash(_ domain: UInt8, _ left: Data, _ right: Data = Data()) -> Data {
            var hasher = SHA256()
            hasher.update(data: [domain])
            hasher.update(data: left)
            hasher.update(data: right)
            return Data(hasher.finalize())
        }

        var level = digests.map { hash(0x00, $0) }
        while level.count > 1 {
            var parents: [Data] = []
            parents.reserveCapacity(level.count / 2 + level.count % 2)
            for index in stride(from: 0, to: level.count, by: 2) {
                let left = level[index]
                parents.append(index + 1 < level.count ? hash(0x01, left, level[index + 1]) : left)
            }
            level = parents
        }
        var counts = withUnsafeBytes(of: UInt64(digests.count).bigEndian) { Data($0) }
        withUnsafeBytes(of: totalByteCount.bigEndian) { counts.append(contentsOf: $0) }
        return hash(0x02, counts, level.first ?? Data(SHA256.hash(data: Data())))
    }

    private static func hashBytes(_ bytes: UnsafeRawBufferPointer) -> SHA256.Digest {
        var hasher = SHA256()
        hasher.update(bufferPointer: bytes)
        return hasher.finalize()
    }

    private static func checkDigest(_ actual: String, expected: String, kind: String) throws {
        guard actual == expected.lowercased() else {
            throw SovereignWeightVaultError.digestMismatch(kind: kind, expected: expected, actual: actual)
        }
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func retainMapping() throws -> SovereignWeightMapping {
        guard let retained = lock.withLock({ mapping }) else { throw SovereignWeightVaultError.vaultReleased }
        return retained
    }

    public func withBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) throws -> T {
        let retained = try retainMapping()
        return try withExtendedLifetime(retained) {
            try body(UnsafeRawBufferPointer(start: retained.base, count: verification.byteCount))
        }
    }

    #if canImport(Metal)
    public func makeZeroCopyMetalBuffer(device: any MTLDevice) throws -> (any MTLBuffer)? {
        let retained = try retainMapping()
        // The driver owns a lease on the pages through the buffer's lifetime,
        // including command buffers that retain it after the vault is released.
        return device.makeBuffer(
            bytesNoCopy: retained.base, length: retained.length, options: .storageModeShared,
            deallocator: { [retained] _, _ in withExtendedLifetime(retained) {} })
    }
    #endif

    public func release() {
        let retained = lock.withLock {
            let retained = mapping
            mapping = nil
            return retained
        }
        withExtendedLifetime(retained) {}
    }

    deinit { release() }
}

#if canImport(Metal)
public final class SovereignMetalWeightBuffer: @unchecked Sendable {
    public let byteCount: Int
    private let lock = NSLock()
    private var retained: (vault: SovereignWeightVault, buffer: any MTLBuffer)?

    public init(vault: SovereignWeightVault, device: any MTLDevice) throws {
        guard let buffer = try vault.makeZeroCopyMetalBuffer(device: device) else {
            throw SovereignWeightVaultError.metalBufferCreationFailed
        }
        self.byteCount = vault.verification.byteCount
        self.retained = (vault, buffer)
    }

    public var vault: SovereignWeightVault? { lock.withLock { retained?.vault } }
    public var buffer: (any MTLBuffer)? { lock.withLock { retained?.buffer } }

    public func release() {
        let previous = lock.withLock {
            let previous = retained
            retained = nil
            return previous
        }
        withExtendedLifetime(previous) {}
    }

    deinit { release() }
}
#endif

public final class SovereignSensitiveArena: @unchecked Sendable {
    public static let defaultCapacityBytes = 16 * 1024 * 1024
    public static let maximumCapacityBytes = 64 * 1024 * 1024
    public typealias MemoryOperation = @Sendable (UnsafeMutableRawPointer, Int) -> Int32

    public let capacityBytes: Int
    private let mappedLength: Int
    private let memoryUnlock: MemoryOperation
    private let lock = NSLock()
    private var base: UnsafeMutableRawPointer?

    public init(
        capacityBytes: Int = defaultCapacityBytes,
        memoryLock: MemoryOperation = { mlock($0, $1) },
        memoryUnlock: @escaping MemoryOperation = { munlock($0, $1) }
    ) throws {
        guard capacityBytes > 0, capacityBytes <= Self.maximumCapacityBytes else {
            throw SovereignWeightVaultError.sensitiveArenaTooLarge
        }
        let length = try SovereignAnonymousMemory.roundedLength(capacityBytes)
        let mapped = try SovereignAnonymousMemory.allocate(length)
        guard memoryLock(mapped, length) == 0 else {
            let code = errno
            _ = munmap(mapped, length)
            throw SovereignWeightVaultError.memoryLockFailed(errno: code)
        }
        self.capacityBytes = capacityBytes
        self.mappedLength = length
        self.base = mapped
        self.memoryUnlock = memoryUnlock
    }

    public func withMutableBytes<T>(_ body: (UnsafeMutableRawBufferPointer) throws -> T) throws -> T {
        try lock.withLock {
            guard let base else { throw SovereignWeightVaultError.vaultReleased }
            return try withDataIndependentTiming {
                try body(UnsafeMutableRawBufferPointer(start: base, count: capacityBytes))
            }
        }
    }

    public func withBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) throws -> T {
        try withMutableBytes { try body(UnsafeRawBufferPointer($0)) }
    }

    public func release() {
        lock.withLock {
            guard let base else { return }
            self.base = nil
            SovereignAnonymousMemory.wipe(base, mappedLength)
            _ = memoryUnlock(base, mappedLength)
            _ = munmap(base, mappedLength)
        }
    }

    deinit { release() }
}

public final class SovereignWeightManifestCache: @unchecked Sendable {
    public struct FileIdentity: Hashable, Sendable {
        public let path: String
        public let device: UInt64
        public let inode: UInt64
        public let mtimeSec: Int64
        public let mtimeNsec: Int64
        public let ctimeSec: Int64
        public let ctimeNsec: Int64
        public let size: Int64

        fileprivate init(path: String, status: stat) {
            self.path = path
            device = UInt64(truncatingIfNeeded: status.st_dev)
            inode = UInt64(status.st_ino)
            #if canImport(Darwin)
            let modified = status.st_mtimespec
            let changed = status.st_ctimespec
            #else
            let modified = status.st_mtim
            let changed = status.st_ctim
            #endif
            mtimeSec = Int64(modified.tv_sec)
            mtimeNsec = Int64(modified.tv_nsec)
            ctimeSec = Int64(changed.tv_sec)
            ctimeNsec = Int64(changed.tv_nsec)
            size = Int64(status.st_size)
        }

        public static func read(at url: URL) -> Self? {
            var status = stat()
            let path = url.path
            guard lstat(path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { return nil }
            return Self(path: path, status: status)
        }
    }

    public static let shared = SovereignWeightManifestCache()
    private let lock = NSLock()
    private var entries: [FileIdentity: SovereignWeightVerification] = [:]

    public init() {}

    public func verification(for url: URL) -> SovereignWeightVerification? {
        guard let identity = FileIdentity.read(at: url) else { return nil }
        return lock.withLock { entries[identity] }
    }

    fileprivate func record(_ verifications: [SovereignWeightVerification]) {
        guard !verifications.isEmpty else { return }
        let updatedPaths = Set(verifications.map(\.fileIdentity.path))
        lock.withLock {
            entries = entries.filter { !updatedPaths.contains($0.key.path) }
            for verification in verifications { entries[verification.fileIdentity] = verification }
        }
    }
}

public enum SovereignWeightAdmissionPolicy {
    /// The operator bypass (`DeveloperSwitch.disableSovereign`). Only a debug
    /// build honours it; a release binary does not contain the read.
    public static let disableEnvironmentKey = DeveloperSwitch.disableSovereign.environmentKey

    public static var isDisableBypassAllowed: Bool { DeveloperSwitch.disableSovereign.isHonoured() }

    public static func isDisabledByOperator(in environment: [String: String]) -> Bool {
        #if DEBUG
        DeveloperSwitch.disableSovereign.value(environment: environment) == "1"
        #else
        false
        #endif
    }

    public static func validateLoadingPolicy(
        usesFileBackedMMap: Bool, usesLazyPread: Bool, enforced: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        guard enforced, !isDisabledByOperator(in: environment) else { return }
        if usesFileBackedMMap { throw SovereignWeightVaultError.fileBackedMMapForbidden }
        if usesLazyPread { throw SovereignWeightVaultError.lazyPreadForbidden }
    }

    public static func vaultPinnedSafetensors(
        in directory: URL, pins: [String: SovereignWeightPin],
        manifestCache: SovereignWeightManifestCache = .shared
    ) throws -> [SovereignWeightVault] {
        let vaults = try pins.sorted(by: { $0.key < $1.key }).map { name, pin in
            guard name.hasSuffix(".safetensors"), !name.contains("/"), !name.utf8.contains(0) else {
                throw SovereignWeightVaultError.invalidPinPath(name)
            }
            return try SovereignWeightVault.loadVerified(
                from: directory.appendingPathComponent(name), expectedPin: pin)
        }
        manifestCache.record(vaults.map(\.verification))
        return vaults
    }
}
