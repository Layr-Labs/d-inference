import CryptoKit
import Foundation

/// What one segmented stage hand-off carries. Activation and token frames are
/// bounded per prompt chunk or decode step; state frames carry a layer range's
/// KV cache or recurrent state when ownership moves between ranks.
public enum StageHandoffKind: UInt8, Codable, Sendable, CaseIterable {
    case activation = 1
    case kvSnapshot = 2
    case recurrentState = 3
    case token = 4
}

/// Fixed-size header of one hand-off frame. The frame binds its request/lane
/// stream, membership epoch, layer cut, ordinal, byte offset and total size in
/// one SHA-256 digest together with its payload, so a record cannot be replayed
/// into another stream, reordered, replayed after its offset, truncated or
/// altered without the receiver refusing it before the payload is consumed.
public struct StageHandoffHeader: Equatable, Sendable {
    public static let magic: UInt32 = 0x4442_4853 // "DBHS"
    public static let version: UInt8 = 1
    public static let byteCount = 96
    public static let digestOffset = 64
    /// The existing worker hand-off segment bound (`ReferenceCheck`: 4 KiB ...
    /// 16 MiB). A frame larger than this is refused before any payload copy.
    public static let maximumPayloadBytes = 16 << 20
    /// One request's complete KV/recurrent state can exceed 4 GiB at long
    /// context, so offsets and total size are 64-bit; the cap bounds a stream.
    public static let maximumTotalBytes: UInt64 = 1 << 40

    public let kind: StageHandoffKind
    public let epoch: UInt64
    public let boundary: UInt16
    public let streamID: UUID
    public let sequence: UInt32
    public let offset: UInt64
    public let totalBytes: UInt64
    public let payloadBytes: UInt32
    public let digest: Data

    /// A zero `digest` asks the encoder to compute the content digest; a
    /// non-zero digest must match the header fields and payload or encoding is
    /// refused rather than silently replaced.
    public init(kind: StageHandoffKind, epoch: UInt64, boundary: UInt16, streamID: UUID, sequence: UInt32,
                offset: UInt64, totalBytes: UInt64, payloadBytes: UInt32,
                digest: Data = Data(repeating: 0, count: 32)) {
        self.kind = kind
        self.epoch = epoch
        self.boundary = boundary
        self.streamID = streamID
        self.sequence = sequence
        self.offset = offset
        self.totalBytes = totalBytes
        self.payloadBytes = payloadBytes
        self.digest = digest
    }
}

public enum StageHandoffCodec {
    public static let maximumFrameBytes = StageHandoffHeader.byteCount + StageHandoffHeader.maximumPayloadBytes

    /// One complete frame: 96-byte header followed by the payload bytes.
    public static func encode(header: StageHandoffHeader, payload: Data) throws -> Data {
        try validate(header: header, payloadCount: payload.count)
        guard let kind = UInt8(exactly: header.kind.rawValue) else { throw StageError.handoff("Kind is out of range") }
        var fields = Data(capacity: 64)
        fields.appendBigEndian(StageHandoffHeader.magic)
        fields.append(StageHandoffHeader.version)
        fields.append(kind)
        fields.appendBigEndian(UInt16(0))
        fields.appendBigEndian(header.boundary)
        fields.appendBigEndian(UInt16(0))
        fields.appendBigEndian(header.epoch)
        fields.appendBigEndian(header.sequence)
        fields.append(contentsOf: uuidBytes(header.streamID))
        fields.appendBigEndian(header.offset)
        fields.appendBigEndian(header.totalBytes)
        fields.appendBigEndian(UInt32(payload.count))
        fields.appendBigEndian(UInt32(0))
        precondition(fields.count == StageHandoffHeader.digestOffset)
        var hasher = SHA256()
        hasher.update(data: fields)
        hasher.update(data: payload)
        let computedDigest = Data(hasher.finalize())
        guard header.digest == Data(repeating: 0, count: 32) || header.digest == computedDigest else {
            throw StageError.handoff("Hand-off digest differs from the computed content digest")
        }
        var frame = fields
        frame.append(computedDigest)
        frame.append(payload)
        return frame
    }

    public static func decode(_ frame: Data) throws -> (header: StageHandoffHeader, payload: Data) {
        guard frame.count >= StageHandoffHeader.byteCount else {
            throw StageError.handoff("Frame shorter than its header")
        }
        guard frame.count <= maximumFrameBytes else {
            throw StageError.handoff("Frame exceeds the hand-off payload bound")
        }
        return try frame.withUnsafeBytes { bytes in
            let base = bytes.bindMemory(to: UInt8.self)
            func uint32(_ offset: Int) -> UInt32 {
                (UInt32(base[offset]) << 24) | (UInt32(base[offset + 1]) << 16)
                    | (UInt32(base[offset + 2]) << 8) | UInt32(base[offset + 3])
            }
            func uint64(_ offset: Int) -> UInt64 {
                (UInt64(uint32(offset)) << 32) | UInt64(uint32(offset + 4))
            }
            func uint16(_ offset: Int) -> UInt16 {
                (UInt16(base[offset]) << 8) | UInt16(base[offset + 1])
            }
            guard uint32(0) == StageHandoffHeader.magic else { throw StageError.handoff("Frame magic differs") }
            guard base[4] == StageHandoffHeader.version else { throw StageError.handoff("Frame version differs") }
            guard let kind = StageHandoffKind(rawValue: base[5]) else {
                throw StageError.handoff("Frame kind is unknown")
            }
            guard uint16(6) == 0, uint16(10) == 0, uint32(60) == 0 else {
                throw StageError.handoff("Frame reserved fields are non-zero")
            }
            let streamBytes = Array(base[24..<40])
            let streamID = UUID(uuid: (
                streamBytes[0], streamBytes[1], streamBytes[2], streamBytes[3],
                streamBytes[4], streamBytes[5], streamBytes[6], streamBytes[7],
                streamBytes[8], streamBytes[9], streamBytes[10], streamBytes[11],
                streamBytes[12], streamBytes[13], streamBytes[14], streamBytes[15]))
            let payloadCount = Int(uint32(56))
            guard payloadCount == frame.count - StageHandoffHeader.byteCount else {
                throw StageError.handoff("Frame payload length differs from its header")
            }
            let total = uint64(48)
            let offset = uint64(40)
            let header = StageHandoffHeader(
                kind: kind, epoch: uint64(12), boundary: uint16(8), streamID: streamID,
                sequence: uint32(20), offset: offset, totalBytes: total, payloadBytes: UInt32(payloadCount),
                digest: Data(base[StageHandoffHeader.digestOffset..<StageHandoffHeader.byteCount]))
            try validate(header: header, payloadCount: payloadCount)
            let payloadRange = StageHandoffHeader.byteCount..<frame.count
            let payload = frame.subdata(in: payloadRange)
            var hasher = SHA256()
            hasher.update(data: frame.subdata(in: 0..<StageHandoffHeader.digestOffset))
            hasher.update(data: payload)
            let computed = Data(hasher.finalize())
            guard computed == header.digest else { throw StageError.handoff("Frame digest differs") }
            return (header, payload)
        }
    }

    static func validate(header: StageHandoffHeader, payloadCount: Int) throws {
        guard payloadCount > 0 else { throw StageError.handoff("Hand-off frame has no payload") }
        guard payloadCount <= StageHandoffHeader.maximumPayloadBytes else {
            throw StageError.handoff("Hand-off frame exceeds the payload bound")
        }
        guard header.payloadBytes == UInt32(payloadCount) else {
            throw StageError.handoff("Hand-off payload count differs from its header")
        }
        guard header.totalBytes > 0, header.totalBytes <= StageHandoffHeader.maximumTotalBytes else {
            throw StageError.handoff("Hand-off total size is out of bounds")
        }
        guard header.offset <= header.totalBytes, UInt64(payloadCount) <= header.totalBytes - header.offset else {
            throw StageError.handoff("Hand-off segment runs past the stream's total size")
        }
        guard header.digest.count == 32 else { throw StageError.handoff("Hand-off digest has the wrong size") }
    }

    static func uuidBytes(_ id: UUID) -> [UInt8] {
        let tuple = id.uuid
        return [tuple.0, tuple.1, tuple.2, tuple.3, tuple.4, tuple.5, tuple.6, tuple.7,
                tuple.8, tuple.9, tuple.10, tuple.11, tuple.12, tuple.13, tuple.14, tuple.15]
    }
}

/// Segments one stage-hand-off payload into bounded frames in order.
public struct StageHandoffEncoder: Sendable {
    public let kind: StageHandoffKind
    public let streamID: UUID
    public let epoch: UInt64
    public let boundary: UInt16
    public let maxPayloadBytes: Int
    private let data: Data
    private var offset: UInt64 = 0
    private var sequence: UInt32 = 0

    /// A UInt32 sequence numbers frames from zero, so a stream may contain at
    /// most `2^32` frames before the ordinal would repeat.
    public static let maximumFrameCount: UInt64 = UInt64(UInt32.max) + 1

    static func frameCount(byteCount: UInt64, maxPayloadBytes: Int) -> UInt64 {
        guard byteCount > 0, maxPayloadBytes > 0 else { return 0 }
        return (byteCount + UInt64(maxPayloadBytes) - 1) / UInt64(maxPayloadBytes)
    }

    public init(data: Data, kind: StageHandoffKind, streamID: UUID = UUID(), epoch: UInt64,
                boundary: UInt16, maxPayloadBytes: Int = StageHandoffHeader.maximumPayloadBytes) throws {
        guard !data.isEmpty else { throw StageError.handoff("A hand-off stream needs at least one byte") }
        guard maxPayloadBytes > 0, maxPayloadBytes <= StageHandoffHeader.maximumPayloadBytes else {
            throw StageError.handoff("Hand-off segment size is out of bounds")
        }
        guard UInt64(data.count) <= StageHandoffHeader.maximumTotalBytes else {
            throw StageError.handoff("Hand-off payload exceeds the stream bound")
        }
        guard Self.frameCount(byteCount: UInt64(data.count), maxPayloadBytes: maxPayloadBytes) <= Self.maximumFrameCount else {
            throw StageError.handoff("Hand-off stream needs more frames than its sequence can number")
        }
        self.data = data
        self.kind = kind
        self.streamID = streamID
        self.epoch = epoch
        self.boundary = boundary
        self.maxPayloadBytes = maxPayloadBytes
    }

    public var totalBytes: UInt64 { UInt64(data.count) }
    public var nextOffset: UInt64 { offset }
    public var nextSequence: UInt32 { sequence }
    public var isFinished: Bool { offset == UInt64(data.count) }

    public mutating func nextFrame() throws -> Data? {
        guard offset < UInt64(data.count) else { return nil }
        let start = Int(offset)
        let count = min(maxPayloadBytes, data.count - start)
        guard sequence != UInt32.max || offset + UInt64(count) >= UInt64(data.count) else {
            throw StageError.handoff("Hand-off sequence exhausted before the stream ended")
        }
        let payload = data.subdata(in: start..<(start + count))
        let header = StageHandoffHeader(
            kind: kind, epoch: epoch, boundary: boundary, streamID: streamID, sequence: sequence,
            offset: offset, totalBytes: UInt64(data.count), payloadBytes: UInt32(count))
        let encoded = try StageHandoffCodec.encode(header: header, payload: payload)
        offset += UInt64(count)
        sequence &+= 1
        return encoded
    }
}

/// Receives one stage-hand-off stream, refusing any frame that does not match
/// its stream identity, expected order, contiguous offset or total size.
public struct StageHandoffReceiver: Sendable {
    public let kind: StageHandoffKind
    public let streamID: UUID
    public let epoch: UInt64
    public let boundary: UInt16
    public let maxPayloadBytes: Int
    public let expectedTotalBytes: UInt64?
    public private(set) var nextOffset: UInt64
    public private(set) var expectedSequence: UInt32
    public private(set) var totalBytes: UInt64?
    public private(set) var finished = false
    public private(set) var aborted = false

    public init(kind: StageHandoffKind, streamID: UUID, epoch: UInt64, boundary: UInt16,
                maxPayloadBytes: Int = StageHandoffHeader.maximumPayloadBytes,
                expectedTotalBytes: UInt64? = nil, resumeOffset: UInt64 = 0, firstSequence: UInt32 = 0) throws {
        guard maxPayloadBytes > 0, maxPayloadBytes <= StageHandoffHeader.maximumPayloadBytes else {
            throw StageError.handoff("Hand-off segment size is out of bounds")
        }
        if let expectedTotalBytes {
            guard expectedTotalBytes > 0, expectedTotalBytes <= StageHandoffHeader.maximumTotalBytes,
                  resumeOffset < expectedTotalBytes else {
                throw StageError.handoff("Hand-off expected size and resume offset disagree")
            }
        }
        self.kind = kind
        self.streamID = streamID
        self.epoch = epoch
        self.boundary = boundary
        self.maxPayloadBytes = maxPayloadBytes
        self.expectedTotalBytes = expectedTotalBytes
        self.nextOffset = resumeOffset
        self.totalBytes = expectedTotalBytes
        self.expectedSequence = firstSequence
    }

    public var remainingBytes: UInt64? {
        totalBytes.map { $0 > nextOffset ? $0 - nextOffset : 0 }
    }

    /// Consumes one frame and returns its payload bytes. The caller owns the
    /// assembled buffer; this type keeps no copy of the payload.
    public mutating func ingest(_ frame: Data) throws -> Data {
        guard !aborted else { throw StageError.handoff("Hand-off stream was aborted") }
        guard !finished else { throw StageError.handoff("Hand-off stream already finished") }
        let (header, payload) = try StageHandoffCodec.decode(frame)
        guard header.kind == kind, header.streamID == streamID, header.epoch == epoch, header.boundary == boundary else {
            throw StageError.handoff("Hand-off frame belongs to another stream, epoch or cut")
        }
        guard Int(header.payloadBytes) <= maxPayloadBytes else {
            throw StageError.handoff("Hand-off segment exceeds this receiver's segment bound")
        }
        guard header.sequence == expectedSequence else {
            throw StageError.handoff("Hand-off segment is out of order or repeated")
        }
        guard header.offset == nextOffset else {
            throw StageError.handoff("Hand-off segment offset is not contiguous")
        }
        if let totalBytes = self.totalBytes {
            guard header.totalBytes == totalBytes else { throw StageError.handoff("Hand-off total size changed") }
        } else {
            guard header.totalBytes <= StageHandoffHeader.maximumTotalBytes else {
                throw StageError.handoff("Hand-off total size is out of bounds")
            }
            let firstOffset: UInt64 = 0
            guard header.offset == firstOffset || header.offset == self.nextOffset else {
                throw StageError.handoff("Hand-off segment offset is not contiguous")
            }
            self.totalBytes = header.totalBytes
        }
        let end = header.offset + UInt64(header.payloadBytes)
        guard end <= totalBytes ?? 0 else { throw StageError.handoff("Hand-off segment runs past the total size") }
        guard expectedSequence != UInt32.max || end == totalBytes else {
            throw StageError.handoff("Hand-off sequence exhausted before the stream ended")
        }
        nextOffset = end
        expectedSequence &+= 1
        return payload
    }

    public mutating func finish() throws {
        guard !aborted else { throw StageError.handoff("Hand-off stream was aborted") }
        guard !finished else { throw StageError.handoff("Hand-off stream already finished") }
        guard let totalBytes else { throw StageError.handoff("Hand-off stream received no frames") }
        guard nextOffset == totalBytes else { throw StageError.handoff("Hand-off stream ended early") }
        finished = true
    }

    /// Cancellation, peer loss and timeouts release the receiver; aborting
    /// twice is harmless.
    public mutating func abort() {
        guard !aborted else { return }
        aborted = true
        finished = false
    }
}

extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt32) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt64) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }
}
