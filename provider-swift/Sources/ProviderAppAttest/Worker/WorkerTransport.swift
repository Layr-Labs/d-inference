import Darwin
import Foundation

struct WorkerDeadline: Sendable {
    let end: ContinuousClock.Instant
    init(seconds: Double) { end = ContinuousClock.now.advanced(by: .seconds(seconds)) }
    var remaining: Double {
        let parts = (end - ContinuousClock.now).components
        return max(0, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
    }
    func check() throws {
        guard remaining > 0 else { throw AppAttestWorkerError.deadlineExceeded }
    }
}

/// A file descriptor owned until the last reference goes: either end of the
/// bootstrap pipe (fd 3 in the worker), which carries one frame before frames
/// move to Mach messages (`WorkerChannel.swift`), or the credential lease's
/// lock file.
final class WorkerDescriptor: @unchecked Sendable {
    let fd: Int32
    init(_ fd: Int32) { self.fd = fd }
    deinit { Darwin.close(fd) }

    static func configure(_ fd: Int32) throws {
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { throw AppAttestWorkerError.systemFailure }
    }

    func wait(_ events: Int16, deadline: WorkerDeadline) throws {
        while true {
            try deadline.check()
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let milliseconds = Int32(max(1, min(200, ceil(deadline.remaining * 1000))))
            let result = poll(&descriptor, 1, milliseconds)
            if result < 0 {
                if errno == EINTR { continue }
                throw AppAttestWorkerError.systemFailure
            }
            if result == 0 { continue }
            if descriptor.revents & events != 0 { return }
            throw AppAttestWorkerError.connectionClosed
        }
    }

    func readExactly(_ count: Int, deadline: WorkerDeadline) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            try wait(Int16(POLLIN), deadline: deadline)
            let readCount = data.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), count - offset)
            }
            if readCount == 0 { throw AppAttestWorkerError.connectionClosed }
            if readCount < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw AppAttestWorkerError.systemFailure
            }
            offset += readCount
        }
        return data
    }

    func write(_ data: Data, deadline: WorkerDeadline) throws {
        var offset = 0
        while offset < data.count {
            try wait(Int16(POLLOUT), deadline: deadline)
            let written = data.withUnsafeBytes { buffer in
                Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if written <= 0 {
                if written < 0, errno == EINTR || errno == EAGAIN { continue }
                throw AppAttestWorkerError.connectionClosed
            }
            offset += written
        }
    }
}

enum WorkerFraming {
    static let maximumBytes = 64 * 1024

    /// One JSON value: the body of a channel message.
    static func body<T: Encodable>(_ value: T, limit: Int = maximumBytes) throws -> Data {
        let body = try JSONEncoder().encode(value)
        guard !body.isEmpty, body.count <= limit else { throw AppAttestWorkerError.frameTooLarge }
        return body
    }

    static func decode<T: Decodable>(_ type: T.Type, from body: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: body) }
        catch { throw AppAttestWorkerError.invalidMessage }
    }

    /// The bootstrap pipe's frame: a 4-byte big-endian length, then the body.
    static func encode<T: Encodable>(_ value: T, limit: Int = maximumBytes) throws -> Data {
        let json = try body(value, limit: limit)
        var size = UInt32(json.count).bigEndian
        var frame = withUnsafeBytes(of: &size) { Data($0) }
        frame.append(json)
        return frame
    }

    static func read<T: Decodable>(_ type: T.Type, from channel: WorkerDescriptor,
                                   deadline: WorkerDeadline, limit: Int = maximumBytes) throws -> T {
        let header = try channel.readExactly(4, deadline: deadline)
        let size = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard size > 0, size <= limit else { throw AppAttestWorkerError.frameTooLarge }
        return try decode(type, from: channel.readExactly(Int(size), deadline: deadline))
    }
}
