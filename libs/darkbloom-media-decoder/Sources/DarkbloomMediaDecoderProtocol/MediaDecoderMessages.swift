// Copyright © 2026 Eigen Labs.
import Foundation

/// Failure kinds the helper reports. Fixed values; they never carry request content.
public enum MediaDecoderStatus: UInt8, Error, Sendable, Equatable {
    case invalid = 1
    case limit = 2
    case unsupported = 3
    case memory = 4
    /// The request broke the protocol (a message the helper does not expect).
    case protocolViolation = 5
}

public enum StillImageFormat: UInt8, Sendable, Equatable {
    case heif = 1
    case avif = 2
}

public enum VideoCodec: UInt8, Sendable, Equatable {
    case h264 = 1
    case hevc = 2
    case av1 = 3
}

/// The YCbCr-to-RGB matrix of a video track (values match `dmd_matrix`).
public enum VideoMatrix: UInt8, Sendable, Equatable {
    case bt601 = 1
    case bt709 = 2
    case bt2020 = 3
    case smpte240m = 4
}

/// Coding-independent code points (ITU-T H.273) of a still without an ICC profile.
public struct ColorCodePoints: Sendable, Equatable {
    public var primaries: UInt16
    public var transfer: UInt16
    public var matrix: UInt16
    public var fullRange: Bool

    public init(primaries: UInt16, transfer: UInt16, matrix: UInt16, fullRange: Bool) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.fullRange = fullRange
    }
}

/// One coded sample of a video track, in decode order.
public struct VideoSample: Sendable, Equatable {
    public var data: Data
    public var presentationTime: Int64
    public var isSync: Bool

    public init(data: Data, presentationTime: Int64, isSync: Bool) {
        self.data = data
        self.presentationTime = presentationTime
        self.isSync = isSync
    }
}

/// A video track the helper decodes: everything it needs, sent once.
public struct VideoTrackDescription: Sendable, Equatable {
    public var codec: VideoCodec
    /// The decoder configuration record: avcC, hvcC or av1C.
    public var configuration: Data
    public var width: UInt32
    public var height: UInt32
    public var matrix: VideoMatrix
    public var fullRange: Bool
    public var samples: [VideoSample]

    public init(
        codec: VideoCodec, configuration: Data, width: UInt32, height: UInt32, matrix: VideoMatrix,
        fullRange: Bool, samples: [VideoSample]
    ) {
        self.codec = codec
        self.configuration = configuration
        self.width = width
        self.height = height
        self.matrix = matrix
        self.fullRange = fullRange
        self.samples = samples
    }
}

/// Provider-to-helper requests.
public enum MediaDecoderRequest: Sendable, Equatable {
    /// Decode one still. The helper refuses an image over `maxPixels`.
    case decodeStill(format: StillImageFormat, data: Data, maxPixels: UInt64, threads: UInt32)
    /// Start decoding a video track; frames are asked for one at a time.
    case openVideo(VideoTrackDescription, threads: UInt32)
    /// The frame at this position in presentation order, as BGRA.
    case videoFrame(presentationIndex: UInt32)
    /// What the helper's sandbox denies it (tests and diagnostics).
    case sandboxStatus
}

/// The helper's own sandbox policy, read with policy queries that perform no
/// access.
public struct SandboxStatus: Sendable, Equatable {
    public var sandboxed: Bool
    public var fileReadDenied: Bool
    public var fileWriteDenied: Bool
    public var networkDenied: Bool
    public var processExecDenied: Bool
    /// Looking up VideoToolbox's decoder service by name.
    public var decoderServiceDenied: Bool

    public init(
        sandboxed: Bool, fileReadDenied: Bool, fileWriteDenied: Bool, networkDenied: Bool, processExecDenied: Bool,
        decoderServiceDenied: Bool
    ) {
        self.sandboxed = sandboxed
        self.fileReadDenied = fileReadDenied
        self.fileWriteDenied = fileWriteDenied
        self.networkDenied = networkDenied
        self.processExecDenied = processExecDenied
        self.decoderServiceDenied = decoderServiceDenied
    }

    /// Everything a decoder could use to reach beyond its socket is denied.
    public var isConfined: Bool {
        sandboxed && fileReadDenied && fileWriteDenied && networkDenied && processExecDenied && decoderServiceDenied
    }

    var flags: UInt8 {
        [sandboxed, fileReadDenied, fileWriteDenied, networkDenied, processExecDenied, decoderServiceDenied]
            .enumerated().reduce(0) { $0 | ($1.element ? UInt8(1) << $1.offset : 0) }
    }

    init(flags: UInt8) {
        func bit(_ index: Int) -> Bool { flags & (1 << index) != 0 }
        self.init(
            sandboxed: bit(0), fileReadDenied: bit(1), fileWriteDenied: bit(2), networkDenied: bit(3),
            processExecDenied: bit(4), decoderServiceDenied: bit(5))
    }
}

/// A decoded still: 8-bit RGBA rows (`width * 4` bytes each), alpha not
/// premultiplied, the file's rotation, mirroring and crop applied.
public struct DecodedStill: Sendable, Equatable {
    public var width: UInt32
    public var height: UInt32
    public var hasAlpha: Bool
    public var iccProfile: Data?
    public var codePoints: ColorCodePoints?
    public var pixels: Data

    public init(
        width: UInt32, height: UInt32, hasAlpha: Bool, iccProfile: Data?, codePoints: ColorCodePoints?,
        pixels: Data
    ) {
        self.width = width
        self.height = height
        self.hasAlpha = hasAlpha
        self.iccProfile = iccProfile
        self.codePoints = codePoints
        self.pixels = pixels
    }
}

/// Helper-to-provider replies; each request gets exactly one.
public enum MediaDecoderReply: Sendable, Equatable {
    case failure(MediaDecoderStatus)
    case still(DecodedStill)
    case videoOpened
    /// `width * 4 * height` bytes of BGRA.
    case videoFrame(Data)
    case sandboxStatus(SandboxStatus)
}

/// The wire encoding: little-endian fields, one tag byte per message. Framing
/// (a length before each message) is `MediaDecoderChannel`'s.
public enum MediaDecoderCoding {
    public enum DecodingError: Error, Equatable {
        case malformed
    }

    // MARK: Requests

    public static func encode(_ request: MediaDecoderRequest) -> Data {
        var writer = Writer()
        switch request {
        case .decodeStill(let format, let data, let maxPixels, let threads):
            writer.u8(1)
            writer.u8(format.rawValue)
            writer.u64(maxPixels)
            writer.u32(threads)
            writer.bytes(data)
        case .openVideo(let track, let threads):
            writer.u8(2)
            writer.u8(track.codec.rawValue)
            writer.u32(track.width)
            writer.u32(track.height)
            writer.u8(track.matrix.rawValue)
            writer.u8(track.fullRange ? 1 : 0)
            writer.u32(threads)
            writer.bytes(track.configuration)
            writer.u32(UInt32(track.samples.count))
            for sample in track.samples {
                writer.u64(UInt64(bitPattern: sample.presentationTime))
                writer.u8(sample.isSync ? 1 : 0)
                writer.bytes(sample.data)
            }
        case .videoFrame(let index):
            writer.u8(3)
            writer.u32(index)
        case .sandboxStatus:
            writer.u8(4)
        }
        return writer.data
    }

    public static func decodeRequest(_ data: Data) throws -> MediaDecoderRequest {
        var reader = Reader(data)
        let request: MediaDecoderRequest
        switch try reader.u8() {
        case 1:
            guard let format = StillImageFormat(rawValue: try reader.u8()) else { throw DecodingError.malformed }
            let maxPixels = try reader.u64()
            let threads = try reader.u32()
            request = .decodeStill(format: format, data: try reader.bytes(), maxPixels: maxPixels, threads: threads)
        case 2:
            guard let codec = VideoCodec(rawValue: try reader.u8()) else { throw DecodingError.malformed }
            let width = try reader.u32()
            let height = try reader.u32()
            guard let matrix = VideoMatrix(rawValue: try reader.u8()) else { throw DecodingError.malformed }
            let fullRange = try reader.u8() != 0
            let threads = try reader.u32()
            let configuration = try reader.bytes()
            let count = Int(try reader.u32())
            // Each sample takes at least 13 bytes, which bounds the count by the message.
            guard count <= reader.remaining / 13 else { throw DecodingError.malformed }
            var samples: [VideoSample] = []
            samples.reserveCapacity(count)
            for _ in 0 ..< count {
                let pts = Int64(bitPattern: try reader.u64())
                let isSync = try reader.u8() != 0
                samples.append(VideoSample(data: try reader.bytes(), presentationTime: pts, isSync: isSync))
            }
            request = .openVideo(
                VideoTrackDescription(
                    codec: codec, configuration: configuration, width: width, height: height, matrix: matrix,
                    fullRange: fullRange, samples: samples),
                threads: threads)
        case 3:
            request = .videoFrame(presentationIndex: try reader.u32())
        case 4:
            request = .sandboxStatus
        default:
            throw DecodingError.malformed
        }
        guard reader.remaining == 0 else { throw DecodingError.malformed }
        return request
    }

    // MARK: Replies

    public static func encode(_ reply: MediaDecoderReply) -> Data {
        var writer = Writer()
        switch reply {
        case .failure(let status):
            writer.u8(0)
            writer.u8(status.rawValue)
        case .still(let still):
            writer.u8(1)
            writer.u32(still.width)
            writer.u32(still.height)
            writer.u8(still.hasAlpha ? 1 : 0)
            writer.bytes(still.iccProfile ?? Data())
            if let points = still.codePoints {
                writer.u8(1)
                writer.u16(points.primaries)
                writer.u16(points.transfer)
                writer.u16(points.matrix)
                writer.u8(points.fullRange ? 1 : 0)
            } else {
                writer.u8(0)
            }
            writer.bytes(still.pixels)
        case .videoOpened:
            writer.u8(2)
        case .videoFrame(let pixels):
            writer.u8(3)
            writer.bytes(pixels)
        case .sandboxStatus(let status):
            writer.u8(4)
            writer.u8(status.flags)
        }
        return writer.data
    }

    public static func decodeReply(_ data: Data) throws -> MediaDecoderReply {
        var reader = Reader(data)
        let reply: MediaDecoderReply
        switch try reader.u8() {
        case 0:
            guard let status = MediaDecoderStatus(rawValue: try reader.u8()) else { throw DecodingError.malformed }
            reply = .failure(status)
        case 1:
            let width = try reader.u32()
            let height = try reader.u32()
            let hasAlpha = try reader.u8() != 0
            let icc = try reader.bytes()
            var points: ColorCodePoints?
            if try reader.u8() != 0 {
                points = ColorCodePoints(
                    primaries: try reader.u16(), transfer: try reader.u16(), matrix: try reader.u16(),
                    fullRange: try reader.u8() != 0)
            }
            let pixels = try reader.bytes()
            guard UInt64(pixels.count) == UInt64(width) * UInt64(height) * 4 else { throw DecodingError.malformed }
            reply = .still(
                DecodedStill(
                    width: width, height: height, hasAlpha: hasAlpha, iccProfile: icc.isEmpty ? nil : icc,
                    codePoints: points, pixels: pixels))
        case 2:
            reply = .videoOpened
        case 3:
            reply = .videoFrame(try reader.bytes())
        case 4:
            reply = .sandboxStatus(SandboxStatus(flags: try reader.u8()))
        default:
            throw DecodingError.malformed
        }
        guard reader.remaining == 0 else { throw DecodingError.malformed }
        return reply
    }

    // MARK: Primitives

    struct Writer {
        var data = Data()

        mutating func u8(_ value: UInt8) { data.append(value) }
        mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        mutating func u64(_ value: UInt64) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        /// A length-prefixed byte string.
        mutating func bytes(_ value: Data) {
            u64(UInt64(value.count))
            data.append(value)
        }
    }

    struct Reader {
        let data: Data
        var offset: Int

        init(_ data: Data) {
            self.data = data
            self.offset = data.startIndex
        }

        var remaining: Int { data.endIndex - offset }

        mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= remaining else { throw DecodingError.malformed }
            defer { offset += count }
            return data[offset ..< offset + count]
        }

        mutating func integer<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let bytes = try take(MemoryLayout<T>.size)
            var value: T = 0
            for (index, byte) in bytes.enumerated() { value |= T(byte) << (8 * index) }
            return value
        }

        mutating func u8() throws -> UInt8 { try integer(UInt8.self) }
        mutating func u16() throws -> UInt16 { try integer(UInt16.self) }
        mutating func u32() throws -> UInt32 { try integer(UInt32.self) }
        mutating func u64() throws -> UInt64 { try integer(UInt64.self) }

        mutating func bytes() throws -> Data {
            let count = try u64()
            guard count <= UInt64(remaining) else { throw DecodingError.malformed }
            return Data(try take(Int(count)))
        }
    }
}
