import CryptoKit
import Darwin
import Foundation

/// `mlx.metallib` read once into memory that this process owns, with the
/// SHA-256 of exactly those bytes.
///
/// MLX creates its default library from `bytes` (`GPU.setDefaultLibrary`), so
/// `sha256` describes the kernels Metal runs whatever happens to the file
/// later. The bytes live in anonymous pages, not a file mapping, and are made
/// read-only before they are hashed: a later write to the file, or a stray
/// write in this process, cannot change them.
public struct ProcessMetallibImage {
    /// The file the bytes came from, with symbolic links resolved.
    public let sourceURL: URL
    /// The library bytes. They stay mapped while any reference is alive.
    public let bytes: NSData
    /// Lowercase hex SHA-256 of `bytes`.
    public let sha256: String

    /// More than any shipped metallib (about 220 MB): a larger file is refused.
    public static let maximumBytes = 1 << 30

    public enum ReadError: Error, Equatable, Sendable {
        /// Not openable, not a regular file, or a read failed.
        case unreadable
        case empty
        case tooLarge
        /// The file held more or fewer bytes than its size said.
        case changedWhileReading
        case memoryUnavailable
    }

    /// Where MLX looks first for its default library: beside the executable,
    /// then in `Resources/` beside it.
    public static func locate(besideExecutable executableURL: URL, fileExists: (URL) -> Bool) -> URL? {
        let directory = executableURL.deletingLastPathComponent()
        return [
            directory.appendingPathComponent("mlx.metallib"),
            directory.appendingPathComponent("Resources/mlx.metallib"),
        ].first(where: fileExists)
    }

    /// Reads the whole regular file at `url` once and hashes those bytes.
    public static func read(_ url: URL, maximumBytes: Int = maximumBytes) throws -> ProcessMetallibImage {
        let sourceURL = url.standardizedFileURL.resolvingSymlinksInPath()
        let descriptor = open(sourceURL.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw ReadError.unreadable }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw ReadError.unreadable
        }
        guard status.st_size > 0 else { throw ReadError.empty }
        guard status.st_size <= off_t(maximumBytes) else { throw ReadError.tooLarge }
        let size = Int(status.st_size)

        guard let region = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
              region != UnsafeMutableRawPointer(bitPattern: -1)
        else { throw ReadError.memoryUnavailable }
        var owned = false
        defer { if !owned { munmap(region, size) } }

        var filled = 0
        while filled < size {
            let count = readRetryingInterrupts(descriptor, into: region + filled, count: size - filled)
            guard count >= 0 else { throw ReadError.unreadable }
            guard count > 0 else { throw ReadError.changedWhileReading }
            filled += count
        }
        // A byte past `st_size` means the file grew after `fstat`.
        var extra: UInt8 = 0
        let trailing = readRetryingInterrupts(descriptor, into: &extra, count: 1)
        guard trailing >= 0 else { throw ReadError.unreadable }
        guard trailing == 0 else { throw ReadError.changedWhileReading }

        guard mprotect(region, size, PROT_READ) == 0 else { throw ReadError.memoryUnavailable }
        let digest = SHA256.hash(data: UnsafeRawBufferPointer(start: region, count: size))
        let bytes = NSData(bytesNoCopy: region, length: size) { pointer, length in
            munmap(pointer, length)
        }
        owned = true
        return ProcessMetallibImage(
            sourceURL: sourceURL,
            bytes: bytes,
            sha256: digest.map { String(format: "%02x", $0) }.joined()
        )
    }

    /// `read(2)`, retried while a signal interrupts it.
    private static func readRetryingInterrupts(
        _ descriptor: Int32, into buffer: UnsafeMutableRawPointer, count: Int
    ) -> Int {
        var result: Int
        repeat { result = Darwin.read(descriptor, buffer, count) } while result < 0 && errno == EINTR
        return result
    }
}
