import Dispatch
import Foundation

/// Configuration for Whisper Leak traffic-analysis mitigation (fixed-bucket
/// ciphertext padding + default 25 ms tick coalescing).
///
/// Fixed-bucket padding (256 B) alone does not stop Whisper Leak, which infers
/// topic from both per-chunk size AND inter-token timing. In Sovereign Serving
/// Mode, 25 ms tick coalescing is enabled by default alongside 256 B padding
/// (zero throughput loss, <= 25 ms TTFT/token jitter). Non-sovereign serving
/// uses `.disabled` and leaves SSE framing 100% untouched.
public struct WhisperLeakConfig: Codable, Sendable, Equatable {
    public static let defaultBucketSizeBytes = 256
    public static let defaultTickIntervalMilliseconds = 25
    public static let minimumBucketSizeBytes = 16
    public static let maximumBucketSizeBytes = 65_536

    public let enabled: Bool
    public let bucketSizeBytes: Int
    public let tickCoalescingEnabled: Bool
    public let tickIntervalMilliseconds: Int

    public init(
        enabled: Bool,
        bucketSizeBytes: Int = defaultBucketSizeBytes,
        tickCoalescingEnabled: Bool = true,
        tickIntervalMilliseconds: Int = defaultTickIntervalMilliseconds
    ) {
        self.enabled = enabled
        self.bucketSizeBytes = bucketSizeBytes
        self.tickCoalescingEnabled = tickCoalescingEnabled
        self.tickIntervalMilliseconds = tickIntervalMilliseconds
    }

    /// Default Sovereign Serving Mode profile: 256 B fixed-bucket padding +
    /// 25 ms tick coalescing enabled by default.
    public static let sovereignDefault = WhisperLeakConfig(
        enabled: true,
        bucketSizeBytes: defaultBucketSizeBytes,
        tickCoalescingEnabled: true,
        tickIntervalMilliseconds: defaultTickIntervalMilliseconds
    )

    /// Disabled profile for non-sovereign serving (0 B overhead, 0 ms delay).
    public static let disabled = WhisperLeakConfig(
        enabled: false,
        bucketSizeBytes: defaultBucketSizeBytes,
        tickCoalescingEnabled: false,
        tickIntervalMilliseconds: 0
    )

    enum CodingKeys: String, CodingKey {
        case enabled
        case bucketSizeBytes = "bucket_size_bytes"
        case tickCoalescingEnabled = "tick_coalescing_enabled"
        case tickIntervalMilliseconds = "tick_interval_ms"
    }
}

public enum WhisperLeakPaddingError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    case invalidBucketSize(Int)
    case payloadTooLarge(Int)
    case unalignedPaddedFrame(actualLength: Int, bucketSize: Int)
    case truncatedHeader(actualLength: Int)
    case invalidMagic
    case unsupportedVersion(UInt8)
    case invalidFlags(UInt8)
    case payloadLengthOutOfBounds(declared: Int, available: Int)
    case nonZeroPaddingBytes
    case malformedBatchPayload

    public var description: String {
        switch self {
        case .invalidBucketSize(let size):
            return "whisper leak padding: invalid bucket size \(size)"
        case .payloadTooLarge(let count):
            return "whisper leak padding: payload too large (\(count) bytes)"
        case .unalignedPaddedFrame(let actual, let bucket):
            return "whisper leak padding: frame length \(actual) is not a positive multiple of \(bucket)"
        case .truncatedHeader(let actual):
            return "whisper leak padding: frame truncated (\(actual) bytes)"
        case .invalidMagic:
            return "whisper leak padding: invalid envelope magic"
        case .unsupportedVersion(let version):
            return "whisper leak padding: unsupported envelope version \(version)"
        case .invalidFlags(let flags):
            return "whisper leak padding: unrecognized envelope flags 0x\(String(flags, radix: 16))"
        case .payloadLengthOutOfBounds(let declared, let available):
            return "whisper leak padding: declared payload length \(declared) exceeds \(available) bytes"
        case .nonZeroPaddingBytes:
            return "whisper leak padding: non-zero bytes in padding region"
        case .malformedBatchPayload:
            return "whisper leak padding: malformed coalesced batch payload"
        }
    }

    public var errorDescription: String? { description }
}

/// Lossless fixed-bucket envelope padder for blind-stream SSE frames.
///
/// Wire layout inside the encrypted plaintext:
///   [0..1]  Magic: "WL" (0x57, 0x4C)
///   [2]     Version: 0x01
///   [3]     Flags: 0x00 (single frame) | 0x01 (coalesced batch)
///   [4..7]  Payload byte length (big-endian UInt32)
///   [8..8+N-1] Payload bytes
///   [8+N..aligned-1] Zero padding to next multiple of `bucketSizeBytes`
///
/// For coalesced batches (`flags == 0x01`), the payload is:
///   [0..3]  Frame count (big-endian UInt32)
///   Repeated `frameCount` times:
///     [0..3] Frame length (big-endian UInt32)
///     [4..]  Exact raw SSE frame bytes
public enum WhisperLeakPadder: Sendable {
    public static let headerSize = 8
    private static let magic0: UInt8 = 0x57 // 'W'
    private static let magic1: UInt8 = 0x4C // 'L'
    private static let version1: UInt8 = 0x01
    private static let flagSingleFrame: UInt8 = 0x00
    private static let flagCoalescedBatch: UInt8 = 0x01

    /// Validates that `bucketSizeBytes` is within bounds and a power of two.
    public static func validateBucketSize(_ bucketSizeBytes: Int) throws {
        guard bucketSizeBytes >= WhisperLeakConfig.minimumBucketSizeBytes,
              bucketSizeBytes <= WhisperLeakConfig.maximumBucketSizeBytes,
              (bucketSizeBytes & (bucketSizeBytes - 1)) == 0
        else {
            throw WhisperLeakPaddingError.invalidBucketSize(bucketSizeBytes)
        }
    }

    /// Computes the aligned padded byte count for a given payload length.
    public static func alignedSize(forPayloadLength payloadLength: Int, bucketSizeBytes: Int) throws -> Int {
        try validateBucketSize(bucketSizeBytes)
        let unaligned = headerSize + payloadLength
        let remainder = unaligned % bucketSizeBytes
        return remainder == 0 ? unaligned : unaligned + (bucketSizeBytes - remainder)
    }

    /// Pads a single raw frame (e.g. an OpenRouter SSE `data: {...}\n\n` chunk)
    /// into a fixed-bucket-aligned envelope.
    public static func pad(
        _ frame: Data,
        bucketSizeBytes: Int = WhisperLeakConfig.defaultBucketSizeBytes
    ) throws -> Data {
        try encodeEnvelope(payload: frame, flags: flagSingleFrame, bucketSizeBytes: bucketSizeBytes)
    }

    /// Unpads a single-frame padded envelope back to the exact original bytes.
    public static func unpad(
        _ padded: Data,
        bucketSizeBytes: Int = WhisperLeakConfig.defaultBucketSizeBytes
    ) throws -> Data {
        let (flags, payload) = try decodeEnvelope(padded, bucketSizeBytes: bucketSizeBytes)
        guard flags == flagSingleFrame else {
            throw WhisperLeakPaddingError.invalidFlags(flags)
        }
        return payload
    }

    /// Pads a coalesced batch of one or more SSE frames into a single
    /// fixed-bucket-aligned envelope.
    public static func padBatch(
        _ frames: [Data],
        bucketSizeBytes: Int = WhisperLeakConfig.defaultBucketSizeBytes
    ) throws -> Data {
        guard frames.count <= Int(UInt32.max) else {
            throw WhisperLeakPaddingError.payloadTooLarge(frames.count)
        }
        let bodyCapacity = 4 + frames.reduce(0) { $0 + 4 + $1.count }
        var body = Data(capacity: bodyCapacity)
        appendBigEndian(UInt32(frames.count), to: &body)
        for frame in frames {
            guard frame.count <= Int(UInt32.max) else {
                throw WhisperLeakPaddingError.payloadTooLarge(frame.count)
            }
            appendBigEndian(UInt32(frame.count), to: &body)
            body.append(frame)
        }
        return try encodeEnvelope(payload: body, flags: flagCoalescedBatch, bucketSizeBytes: bucketSizeBytes)
    }

    /// Unpads a coalesced batch envelope into the exact ordered sequence of
    /// original SSE frames.
    public static func unpadBatch(
        _ padded: Data,
        bucketSizeBytes: Int = WhisperLeakConfig.defaultBucketSizeBytes
    ) throws -> [Data] {
        let (flags, payload) = try decodeEnvelope(padded, bucketSizeBytes: bucketSizeBytes)
        guard flags == flagCoalescedBatch else {
            throw WhisperLeakPaddingError.invalidFlags(flags)
        }
        return try decodeBatchPayload(payload)
    }

    /// Unpads either a single-frame envelope or a coalesced batch envelope into
    /// the ordered list of original raw SSE frames.
    public static func unpadFrames(
        _ padded: Data,
        bucketSizeBytes: Int = WhisperLeakConfig.defaultBucketSizeBytes
    ) throws -> [Data] {
        let (flags, payload) = try decodeEnvelope(padded, bucketSizeBytes: bucketSizeBytes)
        switch flags {
        case flagSingleFrame:
            return [payload]
        case flagCoalescedBatch:
            return try decodeBatchPayload(payload)
        default:
            throw WhisperLeakPaddingError.invalidFlags(flags)
        }
    }

    // MARK: - Internal framing

    private static func encodeEnvelope(
        payload: Data,
        flags: UInt8,
        bucketSizeBytes: Int
    ) throws -> Data {
        guard payload.count <= Int(UInt32.max) else {
            throw WhisperLeakPaddingError.payloadTooLarge(payload.count)
        }
        let totalLength = try alignedSize(forPayloadLength: payload.count, bucketSizeBytes: bucketSizeBytes)
        var out = Data(capacity: totalLength)
        out.append(magic0)
        out.append(magic1)
        out.append(version1)
        out.append(flags)
        appendBigEndian(UInt32(payload.count), to: &out)
        out.append(payload)
        let paddingCount = totalLength - out.count
        if paddingCount > 0 {
            out.append(contentsOf: repeatElement(UInt8(0), count: paddingCount))
        }
        return out
    }

    private static func decodeEnvelope(
        _ padded: Data,
        bucketSizeBytes: Int
    ) throws -> (flags: UInt8, payload: Data) {
        try validateBucketSize(bucketSizeBytes)
        guard padded.count >= headerSize else {
            throw WhisperLeakPaddingError.truncatedHeader(actualLength: padded.count)
        }
        guard padded.count >= bucketSizeBytes, padded.count % bucketSizeBytes == 0 else {
            throw WhisperLeakPaddingError.unalignedPaddedFrame(
                actualLength: padded.count,
                bucketSize: bucketSizeBytes
            )
        }
        let bytes = [UInt8](padded)
        guard bytes[0] == magic0, bytes[1] == magic1 else {
            throw WhisperLeakPaddingError.invalidMagic
        }
        guard bytes[2] == version1 else {
            throw WhisperLeakPaddingError.unsupportedVersion(bytes[2])
        }
        let flags = bytes[3]
        guard flags == flagSingleFrame || flags == flagCoalescedBatch else {
            throw WhisperLeakPaddingError.invalidFlags(flags)
        }
        let payloadLength = Int(readBigEndianUInt32(bytes, offset: 4))
        let available = bytes.count - headerSize
        guard payloadLength <= available else {
            throw WhisperLeakPaddingError.payloadLengthOutOfBounds(
                declared: payloadLength,
                available: available
            )
        }
        let paddingStart = headerSize + payloadLength
        for idx in paddingStart..<bytes.count {
            if bytes[idx] != 0 {
                throw WhisperLeakPaddingError.nonZeroPaddingBytes
            }
        }
        let payload = Data(bytes[headerSize..<paddingStart])
        return (flags, payload)
    }

    private static func decodeBatchPayload(_ payload: Data) throws -> [Data] {
        let bytes = [UInt8](payload)
        guard bytes.count >= 4 else {
            throw WhisperLeakPaddingError.malformedBatchPayload
        }
        let frameCount = Int(readBigEndianUInt32(bytes, offset: 0))
        var offset = 4
        var frames: [Data] = []
        frames.reserveCapacity(min(frameCount, 1024))
        for _ in 0..<frameCount {
            guard offset + 4 <= bytes.count else {
                throw WhisperLeakPaddingError.malformedBatchPayload
            }
            let len = Int(readBigEndianUInt32(bytes, offset: offset))
            offset += 4
            guard offset + len <= bytes.count else {
                throw WhisperLeakPaddingError.malformedBatchPayload
            }
            frames.append(Data(bytes[offset..<(offset + len)]))
            offset += len
        }
        guard offset == bytes.count else {
            throw WhisperLeakPaddingError.malformedBatchPayload
        }
        return frames
    }

    private static func appendBigEndian(_ value: UInt32, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func readBigEndianUInt32(_ bytes: [UInt8], offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }
}

/// 25 ms tick-coalescing + fixed-bucket framing helper for sovereign blind streams.
///
/// Frames enqueued within one tick interval are coalesced into a single
/// 256 B-aligned padded batch envelope and delivered to `onEmit` at the tick
/// boundary (or synchronously on `flush()` before `inference_complete`).
/// When `config.enabled == false`, frames are passed straight through unpadded
/// and immediately (100% backward-compatible with non-sovereign serving).
public final class WhisperLeakTickCoalescer: @unchecked Sendable {
    public let config: WhisperLeakConfig
    private let lock = NSLock()
    private let queue: DispatchQueue
    private let onEmit: @Sendable (Data) -> Void
    private var pending: [Data] = []
    private var timer: DispatchSourceTimer?
    private var stopped = false

    /// - Parameters:
    ///   - config: Whisper Leak framing configuration (defaults to `.sovereignDefault`).
    ///   - autoScheduleTimer: When `true`, starts a periodic `DispatchSourceTimer`
    ///     at `config.tickIntervalMilliseconds` when coalescing is enabled. Set
    ///     `false` in deterministic unit tests that drive `tick()` explicitly.
    ///   - onEmit: Sink receiving each wire-ready frame (padded when enabled,
    ///     raw original frame when disabled).
    public init(
        config: WhisperLeakConfig = .sovereignDefault,
        autoScheduleTimer: Bool = true,
        queue: DispatchQueue = DispatchQueue(label: "dev.darkbloom.sovereign.whisper-leak", qos: .userInteractive),
        onEmit: @escaping @Sendable (Data) -> Void
    ) {
        self.config = config
        self.queue = queue
        self.onEmit = onEmit

        if autoScheduleTimer && config.enabled && config.tickCoalescingEnabled && config.tickIntervalMilliseconds > 0 {
            let source = DispatchSource.makeTimerSource(queue: queue)
            let intervalMs = config.tickIntervalMilliseconds
            source.schedule(
                deadline: .now() + .milliseconds(intervalMs),
                repeating: .milliseconds(intervalMs),
                leeway: .milliseconds(1)
            )
            source.setEventHandler { [weak self] in
                _ = try? self?.tick()
            }
            self.timer = source
            source.resume()
        }
    }

    deinit {
        stop()
    }

    /// Number of raw frames currently buffered awaiting the next tick or flush.
    public var pendingFrameCount: Int {
        lock.withLock { pending.count }
    }

    /// Enqueues a single raw SSE frame.
    /// - When `config.enabled == false`: emits `frame` immediately, unmodified.
    /// - When `config.tickCoalescingEnabled == false`: pads and emits immediately.
    /// - When `config.tickCoalescingEnabled == true`: buffers until next tick or `flush()`.
    public func enqueue(_ frame: Data) throws {
        if !config.enabled {
            onEmit(frame)
            return
        }
        if !config.tickCoalescingEnabled || config.tickIntervalMilliseconds <= 0 {
            let padded = try WhisperLeakPadder.pad(frame, bucketSizeBytes: config.bucketSizeBytes)
            onEmit(padded)
            return
        }
        lock.withLock {
            guard !stopped else { return }
            pending.append(frame)
        }
    }

    /// Drains all buffered frames from the current tick window into one
    /// fixed-bucket padded batch envelope and delivers it to `onEmit`.
    /// Returns `true` if a padded envelope was emitted, `false` if empty.
    @discardableResult
    public func tick() throws -> Bool {
        let batch: [Data] = lock.withLock {
            guard !pending.isEmpty else { return [] }
            let drained = pending
            pending.removeAll(keepingCapacity: true)
            return drained
        }
        guard !batch.isEmpty else { return false }
        let envelope = try WhisperLeakPadder.padBatch(batch, bucketSizeBytes: config.bucketSizeBytes)
        onEmit(envelope)
        return true
    }

    /// Synchronously flushes any buffered frames (call as a barrier before
    /// emitting `inference_complete` so no terminal frame overtakes a chunk).
    @discardableResult
    public func flush() throws -> Bool {
        try tick()
    }

    /// Stops the periodic timer and drops any unsent state.
    public func stop() {
        let activeTimer: DispatchSourceTimer? = lock.withLock {
            stopped = true
            let current = timer
            timer = nil
            return current
        }
        activeTimer?.cancel()
    }
}
