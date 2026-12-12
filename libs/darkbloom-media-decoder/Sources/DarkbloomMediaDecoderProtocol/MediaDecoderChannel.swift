// Copyright © 2026 Eigen Labs.
import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// Blocking message framing over one end of a stream socket: an 8-byte
/// little-endian length, then the message. Both sides bound what they accept.
public struct MediaDecoderChannel: Sendable {
    public enum ChannelError: Error, Equatable {
        /// The peer closed the socket (between messages or mid-message).
        case closed
        /// A message longer than this side accepts.
        case oversized
        case io(Int32)
    }

    /// The descriptor the provider passes the helper its socket on.
    public static let helperDescriptor: Int32 = 3

    public let descriptor: Int32

    public init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    public func send(_ message: Data) throws {
        var header = UInt64(message.count).littleEndian
        try withUnsafeBytes(of: &header) { try write($0) }
        try message.withUnsafeBytes { try write($0) }
    }

    /// The next message; refuses one over `maxLength` before reading its body.
    public func receive(maxLength: Int) throws -> Data {
        var header: UInt64 = 0
        try withUnsafeMutableBytes(of: &header) { try read(into: $0) }
        let length = UInt64(littleEndian: header)
        guard length <= UInt64(maxLength) else { throw ChannelError.oversized }
        var message = Data(count: Int(length))
        try message.withUnsafeMutableBytes { try read(into: $0) }
        return message
    }

    private func write(_ buffer: UnsafeRawBufferPointer) throws {
        guard var cursor = buffer.baseAddress else { return }
        var remaining = buffer.count
        while remaining > 0 {
            let written = Darwin.write(descriptor, cursor, remaining)
            if written < 0 {
                if errno == EINTR { continue }
                throw errno == EPIPE ? ChannelError.closed : ChannelError.io(errno)
            }
            cursor += written
            remaining -= written
        }
    }

    private func read(into buffer: UnsafeMutableRawBufferPointer) throws {
        guard var cursor = buffer.baseAddress else { return }
        var remaining = buffer.count
        while remaining > 0 {
            let count = Darwin.read(descriptor, cursor, remaining)
            if count < 0 {
                if errno == EINTR { continue }
                throw ChannelError.io(errno)
            }
            if count == 0 { throw ChannelError.closed }
            cursor += count
            remaining -= count
        }
    }
}
