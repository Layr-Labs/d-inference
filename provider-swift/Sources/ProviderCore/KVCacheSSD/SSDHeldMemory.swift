// Copyright © 2026 Eigen Labs.

import Darwin
import Foundation

/// The memory of one file that waits in memory, taken from macOS and given back
/// to it directly. `malloc` keeps freed blocks of this size for itself: after
/// 14 GiB of waiting files had left for a model load, macOS still counted
/// 13 GiB as used and the load was refused. The bytes are the encrypted file's,
/// so nothing needs to be wired or zeroed.
final class SSDHeldMemory: @unchecked Sendable {
    private let base: UnsafeMutableRawPointer
    private let length: Int
    private var used = 0

    init?(bytes: Int) {
        guard bytes > 0, let length = LockedHostRegion.pageRounded(bytes),
            let mapped = mmap(nil, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
            mapped != MAP_FAILED
        else { return nil }
        self.base = mapped
        self.length = length
    }

    deinit { munmap(base, length) }

    /// All bytes appended so far, in one piece that starts on a page.
    func withBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        try withExtendedLifetime(self) { try body(UnsafeRawBufferPointer(start: base, count: used)) }
    }

    static let directWriteBytes = 8 << 20

    /// Writes the bytes past macOS's file cache: a call returns once the disk
    /// has taken its part. Through the cache a write ends in memory, several GB
    /// of it, just when a model load needs that memory. Looks at `end` before
    /// every part. The rest behind the last whole page goes through the cache.
    func writeDirectly(to descriptor: Int32, until end: ContinuousClock.Instant?, beforePart: ((Int) -> Void)? = nil) throws {
        guard fcntl(descriptor, F_NOCACHE, 1) != -1 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        try withBytes { bytes in
            let whole = bytes.count / Int(getpagesize()) * Int(getpagesize())
            var offset = 0, part = 0
            while offset < bytes.count {
                beforePart?(part)
                if let end, ContinuousClock.now >= end { throw CancellationError() }
                let stop = offset < whole ? min(whole, offset + Self.directWriteBytes) : bytes.count
                let written = pwrite(descriptor, bytes.baseAddress?.advanced(by: offset), stop - offset, off_t(offset))
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                offset += written
                part += 1
            }
        }
    }

    /// Copies `parts` behind what is there already. The result is a view that
    /// keeps the whole mapping alive; nil when they do not fit.
    func append(_ parts: [Data]) -> Data? {
        let bytes = parts.reduce(0) { $0 + $1.count }
        guard bytes > 0, bytes <= length - used else { return nil }
        let start = base.advanced(by: used)
        for part in parts {
            part.withUnsafeBytes { source in
                guard let address = source.baseAddress else { return }
                base.advanced(by: used).copyMemory(from: address, byteCount: source.count)
            }
            used += part.count
        }
        return Data(bytesNoCopy: start, count: bytes, deallocator: .custom { [self] _, _ in
            withExtendedLifetime(self) {}
        })
    }
}
