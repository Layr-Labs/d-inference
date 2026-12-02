import Dispatch
import Foundation

/// Wire framing mode for Whisper Leak traffic-analysis mitigation.
///
/// - `sseTransparent`: **Default for OpenRouter & all unupgraded SSE/OpenAI clients.**
///   Pads every SSE event (`data: {...}\n\n`) to a multiple of `bucketSizeBytes`
///   (256 B) using standard WHATWG Server-Sent Events comment lines (`: ...\n`)
///   and emits 256 B `: ...\n\n` cover-traffic heartbeats on empty 25 ms ticks.
///   Every spec-compliant OpenRouter/OpenAI/EventSource parser ignores `:` comment
///   lines automatically, keeping JSON chunks 100% valid with zero client changes.
/// - `binaryEnvelopeV1`: Compact binary `WL\x01` envelope framing, used ONLY
///   when the consumer explicitly negotiates capability `whisper_leak_v1`.
public enum WhisperLeakFramingMode: String, Codable, Sendable, Equatable {
    case sseTransparent = "sse_transparent"
    case binaryEnvelopeV1 = "whisper_leak_v1"
}

/// Configuration for Whisper Leak traffic-analysis mitigation (fixed-bucket
/// ciphertext padding + default 25 ms tick coalescing + cover-traffic heartbeats).
public struct WhisperLeakConfig: Codable, Sendable, Equatable {
    public static let defaultBucketSizeBytes = 256
    public static let defaultTickIntervalMilliseconds = 25
    public static let minimumBucketSizeBytes = 16
    public static let maximumBucketSizeBytes = 65_536

    public let enabled: Bool
    public let bucketSizeBytes: Int
    public let tickCoalescingEnabled: Bool
    public let tickIntervalMilliseconds: Int
    public let coverTrafficEnabled: Bool
    public let framingMode: WhisperLeakFramingMode

    public init(
        enabled: Bool,
        bucketSizeBytes: Int = defaultBucketSizeBytes,
        tickCoalescingEnabled: Bool = true,
        tickIntervalMilliseconds: Int = defaultTickIntervalMilliseconds,
        coverTrafficEnabled: Bool = true,
        framingMode: WhisperLeakFramingMode = .sseTransparent
    ) {
        self.enabled = enabled
        self.bucketSizeBytes = bucketSizeBytes
        self.tickCoalescingEnabled = tickCoalescingEnabled
        self.tickIntervalMilliseconds = tickIntervalMilliseconds
        self.coverTrafficEnabled = coverTrafficEnabled
        self.framingMode = framingMode
    }

    /// Default Sovereign Serving Mode profile: OpenRouter-safe SSE-transparent
    /// 256 B fixed-bucket padding + 25 ms tick coalescing + cover-traffic heartbeats.
    public static let sovereignDefault = WhisperLeakConfig(
        enabled: true,
        bucketSizeBytes: defaultBucketSizeBytes,
        tickCoalescingEnabled: true,
        tickIntervalMilliseconds: defaultTickIntervalMilliseconds,
        coverTrafficEnabled: true,
        framingMode: .sseTransparent
    )

    /// Negotiated binary `whisper_leak_v1` profile (only when client advertises capability).
    public static let binaryNegotiatedV1 = WhisperLeakConfig(
        enabled: true,
        bucketSizeBytes: defaultBucketSizeBytes,
        tickCoalescingEnabled: true,
        tickIntervalMilliseconds: defaultTickIntervalMilliseconds,
        coverTrafficEnabled: true,
        framingMode: .binaryEnvelopeV1
    )

    /// Disabled profile for non-sovereign serving (0 B overhead, 0 ms delay).
    public static let disabled = WhisperLeakConfig(
        enabled: false,
        bucketSizeBytes: defaultBucketSizeBytes,
        tickCoalescingEnabled: false,
        tickIntervalMilliseconds: 0,
        coverTrafficEnabled: false,
        framingMode: .sseTransparent
    )

    enum CodingKeys: String, CodingKey {
        case enabled
        case bucketSizeBytes = "bucket_size_bytes"
        case tickCoalescingEnabled = "tick_coalescing_enabled"
        case tickIntervalMilliseconds = "tick_interval_ms"
        case coverTrafficEnabled = "cover_traffic_enabled"
        case framingMode = "framing_mode"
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

/// Lossless fixed-bucket padder supporting BOTH:
/// 1. **SSE-transparent padding** (`padSSETransparent` / `sseCoverTrafficHeartbeat`) —
///    uses WHATWG SSE comment lines (`: <spaces>\n\n`) so unupgraded OpenRouter /
///    OpenAI / EventSource clients parse every `data: {...}` frame losslessly!
/// 2. **Binary `WL\x01` envelope padding** (`pad` / `unpad` / `padBatch` / `unpadBatch`) —
///    for negotiated `whisper_leak_v1` blind streams.
public enum WhisperLeakPadder: Sendable {
    public static let headerSize = 8
    private static let magic0: UInt8 = 0x57 // 'W'
    private static let magic1: UInt8 = 0x4C // 'L'
    private static let version1: UInt8 = 0x01
    private static let flagSingleFrame: UInt8 = 0x00
    private static let flagCoalescedBatch: UInt8 = 0x01
    private static let flagCoverHeartbeat: UInt8 = 0x02

    /// Validates that `bucketSizeBytes` is within bounds and a power of two.
    public static func validateBucketSize(_ bucketSizeBytes: Int) throws {
        guard bucketSizeBytes >= WhisperLeakConfig.minimumBucketSizeBytes,
              bucketSizeBytes <= WhisperLeakConfig.maximumBucketSizeBytes,
              (bucketSizeBytes & (bucketSizeBytes - 1)) == 0
        else {
            throw WhisperLeakPaddingError.invalidBucketSize(bucketSizeBytes)
        }
    }

    // MARK: - OpenRouter-Safe SSE-Transparent Padding

    /// Pads one or more concatenated SSE frames (each ending in `\n\n`, e.g.
    /// `data: {...}\n\n`) to an exact positive multiple of `bucketSizeBytes`
    /// by appending a standard WHATWG SSE comment event (`:<spaces>\n\n`).
    ///
    /// Any standard SSE parser ignores lines starting with `:` and recovers the
    /// exact original `data:` events bit-for-bit without needing any custom unpadder.
    public static func padSSETransparent(
        _ frames: [Data],
        bucketSizeBytes: Int = WhisperLeakConfig.defaultBucketSizeBytes
    ) throws -> Data {
        try validateBucketSize(bucketSizeBytes)
        let rawCount = frames.reduce(0) { $0 + $1.count }
        var combined = Data(capacity: rawCount + bucketSizeBytes)
        for frame in frames {
            combined.append(frame)
        }
        // If empty, emit a pure SSE comment heartbeat of exactly `bucketSizeBytes`.
        if combined.isEmpty {
            return try sseCoverTrafficHeartbeat(bucketSizeBytes: bucketSizeBytes)
        }
        // If already an exact multiple of bucketSizeBytes, return untouched.
        let remainder = combined.count % bucketSizeBytes
        if remainder == 0 {
            return combined
        }
        // Append a valid SSE comment event `:<spaces>\n\n` (minimum 3 bytes: `:`, `\n`, `\n`).
        var padNeeded = bucketSizeBytes - remainder
        if padNeeded < 3 {
            padNeeded += bucketSizeBytes
        }
        combined.append(UInt8(ascii: ":"))
        let spaceCount = padNeeded - 3
        if spaceCount > 0 {
            combined.append(contentsOf: repeatElement(UInt8(ascii: " "), count: spaceCount))
        }
        combined.append(UInt8(ascii: "\n"))
        combined.append(UInt8(ascii: "\n"))
        return combined
    }

    /// Emits a fixed-size (`bucketSizeBytes`) WHATWG SSE comment heartbeat
    /// (`:<spaces>\n\n`) for constant-cadence cover traffic while a stream is open.
    public static func sseCoverTrafficHeartbeat(
        bucketSizeBytes: Int = WhisperLeakConfig.defaultBucketSizeBytes
    ) throws -> Data {
        try validateBucketSize(bucketSizeBytes)
        var out = Data(capacity: bucketSizeBytes)
        out.append(UInt8(ascii: ":"))
        let spaces = bucketSizeBytes - 3
        if spaces > 0 {
            out.append(contentsOf: repeatElement(UInt8(ascii: " "), count: spaces))
        }
        out.append(UInt8(ascii: "\n"))
        out.append(UInt8(ascii: "\n"))
        return out
    }

    /// Extracts all non-comment SSE `data:` payload lines from an SSE byte stream
    /// (standard WHATWG SSE event-stream parsing, ignoring `:` comment lines).
    public static func extractSSEDataLines(from stream: Data) -> [String] {
        let text = String(decoding: stream, as: UTF8.self)
        var results: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : String(rawLine)
            if line.isEmpty || line.hasPrefix(":") { continue }
            if line.hasPrefix("data: ") {
                results.append(String(line.dropFirst(6)))
            } else if line.hasPrefix("data:") {
                results.append(String(line.dropFirst(5)))
            }
        }
        return results
    }

    // MARK: - Negotiated Binary `whisper_leak_v1` Envelope Padding

    /// Computes the aligned padded byte count for a given payload length.
    public static func alignedSize(forPayloadLength payloadLength: Int, bucketSizeBytes: Int) throws -> Int {
        try validateBucketSize(bucketSizeBytes)
        let unaligned = headerSize + payloadLength
        let remainder = unaligned % bucketSizeBytes
        return remainder == 0 ? unaligned : unaligned + (bucketSizeBytes - remainder)
    }

    /// Pads a single raw frame into a binary `WL\x01` fixed-bucket envelope.
    public static func pad(
        _ frame: Data,
        bucketSizeBytes: Int = WhisperLeakConfig.defaultBucketSizeBytes
    ) throws -> Data {
        try encodeEnvelope(payload: frame, flags: flagSingleFrame, bucketSizeBytes: bucketSizeBytes)
    }

    /// Unpads a single-frame binary `WL\x01` envelope back to the exact original bytes.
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

    /// Pads a coalesced batch of frames into a single binary `WL\x01` envelope.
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

    /// Emits a binary `WL\x01` fixed-size cover-traffic heartbeat (0 frames).
    public static func binaryCoverTrafficHeartbeat(
        bucketSizeBytes: Int = WhisperLeakConfig.defaultBucketSizeBytes
    ) throws -> Data {
        try encodeEnvelope(payload: Data(), flags: flagCoverHeartbeat, bucketSizeBytes: bucketSizeBytes)
    }

    /// Unpads a coalesced batch binary `WL\x01` envelope.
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

    /// Unpads a single-frame, coalesced batch, or cover-traffic heartbeat binary
    /// `WL\x01` envelope into its ordered list of raw frames (empty for heartbeat).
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
        case flagCoverHeartbeat:
            guard payload.isEmpty else { throw WhisperLeakPaddingError.malformedBatchPayload }
            return []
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
        guard flags == flagSingleFrame || flags == flagCoalescedBatch || flags == flagCoverHeartbeat else {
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

/// Race-free 25 ms tick-coalescing + fixed-bucket framing scheduler for
/// sovereign blind streams.
///
/// Concurrency invariant: ALL mutable state (`pending`, `timer`, `stopped`) AND
/// every `onEmit` invocation execute strictly serialized on `queue`. Therefore
/// a periodic 25 ms timer `tick()` can NEVER race or reorder chunks against a
/// caller's `flush()` barrier before `inference_complete`.
///
/// When `config.coverTrafficEnabled == true`, empty ticks emit fixed-size
/// (256 B) padded cover-traffic heartbeats while the stream is open so emission
/// cadence reveals zero inter-token timing.
public final class WhisperLeakTickCoalescer: @unchecked Sendable {
    public let config: WhisperLeakConfig
    private let queue: DispatchQueue
    private let onEmit: @Sendable (Data) -> Void
    // Accessed ONLY on `queue`.
    private var pending: [Data] = []
    private var timer: DispatchSourceTimer?
    private var stopped = false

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
                guard let self else { return }
                _ = try? self.drainAndEmitOnQueue(emitCoverTrafficIfEmpty: self.config.coverTrafficEnabled)
            }
            self.timer = source
            source.resume()
        }
    }

    deinit {
        // Cancel timer without deadlocking if deallocated on `queue`.
        timer?.cancel()
        timer = nil
    }

    /// Number of raw frames currently buffered awaiting the next tick or flush.
    public var pendingFrameCount: Int {
        queue.sync { pending.count }
    }

    /// Enqueues a single raw SSE frame.
    /// - When `config.enabled == false`: emits `frame` immediately on `queue` unmodified.
    /// - When `config.tickCoalescingEnabled == false`: pads and emits on `queue`.
    /// - When `config.tickCoalescingEnabled == true`: buffers on `queue` until next tick or `flush()`.
    public func enqueue(_ frame: Data) throws {
        if !config.enabled {
            queue.sync {
                guard !stopped else { return }
                onEmit(frame)
            }
            return
        }
        if !config.tickCoalescingEnabled || config.tickIntervalMilliseconds <= 0 {
            let encoded = try encodeBatch([frame])
            queue.sync {
                guard !stopped else { return }
                onEmit(encoded)
            }
            return
        }
        queue.async { [self] in
            guard !self.stopped else { return }
            self.pending.append(frame)
        }
    }

    /// Drains all buffered frames on `queue` into one fixed-bucket padded frame
    /// and delivers it to `onEmit` strictly inside `queue`. When `pending` is
    /// empty and `config.coverTrafficEnabled == true`, emits a 256 B padded
    /// cover-traffic heartbeat while the stream is open.
    @discardableResult
    public func tick() throws -> Bool {
        try queue.sync {
            try drainAndEmitOnQueue(emitCoverTrafficIfEmpty: config.coverTrafficEnabled)
        }
    }

    /// Synchronous FIFO barrier draining every frame enqueued prior to this call
    /// inside `queue` (never emits an extra empty cover heartbeat at stream end).
    /// Call before emitting `inference_complete` so terminal frames never overtake chunks.
    @discardableResult
    public func flush() throws -> Bool {
        try queue.sync {
            try drainAndEmitOnQueue(emitCoverTrafficIfEmpty: false)
        }
    }

    /// Stops the periodic timer and drops all buffered unsent state atomically on `queue`.
    public func stop() {
        queue.sync {
            stopped = true
            pending.removeAll(keepingCapacity: false)
            timer?.cancel()
            timer = nil
        }
    }

    // MUST run on `queue`.
    private func drainAndEmitOnQueue(emitCoverTrafficIfEmpty: Bool) throws -> Bool {
        guard !stopped else { return false }
        if pending.isEmpty {
            guard emitCoverTrafficIfEmpty, config.enabled else { return false }
            let heartbeat = try encodeCoverHeartbeat()
            onEmit(heartbeat)
            return true
        }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        let encoded = try encodeBatch(batch)
        onEmit(encoded)
        return true
    }

    private func encodeBatch(_ frames: [Data]) throws -> Data {
        switch config.framingMode {
        case .sseTransparent:
            return try WhisperLeakPadder.padSSETransparent(frames, bucketSizeBytes: config.bucketSizeBytes)
        case .binaryEnvelopeV1:
            return try WhisperLeakPadder.padBatch(frames, bucketSizeBytes: config.bucketSizeBytes)
        }
    }

    private func encodeCoverHeartbeat() throws -> Data {
        switch config.framingMode {
        case .sseTransparent:
            return try WhisperLeakPadder.sseCoverTrafficHeartbeat(bucketSizeBytes: config.bucketSizeBytes)
        case .binaryEnvelopeV1:
            return try WhisperLeakPadder.binaryCoverTrafficHeartbeat(bucketSizeBytes: config.bucketSizeBytes)
        }
    }
}

/// Thread-safe one-shot latch recording whether an asynchronous Whisper Leak
/// coalescer tick failed sealing so `emitSSE` immediately aborts generation
/// and suppresses any trailing `inference_complete`.
final class SovereignSealFailureLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var failed = false

    var hasFailed: Bool {
        lock.withLock { failed }
    }

    /// Returns `true` on the first transition to failed (so `inference_error`
    /// is emitted at most once), `false` on subsequent calls.
    func markFailed() -> Bool {
        lock.withLock {
            guard !failed else { return false }
            failed = true
            return true
        }
    }
}
