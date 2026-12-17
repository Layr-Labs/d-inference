// Streaming wire v2 (provider → coordinator): a persistent encrypted session
// negotiated once per provider connection and binary chunk-batch frames that
// carry raw NaCl boxes (no JSON, no base64, no per-request ephemeral key).
//
// Default ON (`DARKBLOOM_WIRE_V2=0` disables) and negotiated per connection:
// the provider offers wire_protocol=2 with a fresh ephemeral X25519 session key in
// register; it switches chunks and sealed usage to the session's per-request
// keys only after the coordinator's signed wire_v2 grant verifies. Every other
// message stays JSON text and with either side's switch off the legacy JSON and
// compact v1 paths are byte-for-byte unchanged.
//
// The Go coordinator implementation is coordinator/internal/wirev2; both share
// Tests/ProviderCoreTests/Fixtures/Protocol/wire_v2_vectors.json.

import CryptoKit
import Foundation
import os

public struct WireV2Grant: Sendable, Equatable {
    public var protocolVersion: Int
    public var sessionID: String
    public var coordinatorPublicKey: String
    public var keyID: String
    public var issuedAtMs: Int64
    public var signature: String

    public init(
        protocolVersion: Int,
        sessionID: String,
        coordinatorPublicKey: String,
        keyID: String,
        issuedAtMs: Int64,
        signature: String
    ) {
        self.protocolVersion = protocolVersion
        self.sessionID = sessionID
        self.coordinatorPublicKey = coordinatorPublicKey
        self.keyID = keyID
        self.issuedAtMs = issuedAtMs
        self.signature = signature
    }
}

public enum WireV2 {
    public static let providerEnvironmentKey = "DARKBLOOM_WIRE_V2"
    public static let protocolVersion = 2
    public static let magic: UInt8 = 0xDB
    public static let version: UInt8 = 2
    public static let chunkBatchFrameType: UInt8 = 0x01
    public static let headerSize = 32
    public static let sessionIDLength = 16
    public static let nonceSize = 24
    public static let tagSize = 16
    public static let minCiphertextSize = 40
    public static let macSize = 16
    public static let maxFrameBytes = 10 * 1024 * 1024
    public static let maxRecords = 4096
    public static let epochFrames: UInt64 = 4096
    public static let transcriptDomain = "darkbloom-wire-v2-handshake"

    public enum RecordType: UInt8, Sendable {
        case encryptedChunk = 0x01
        case plaintextChunk = 0x02
    }

    public enum WireV2Error: Error, CustomStringConvertible, Sendable, Equatable {
        case invalidKeyLength(Int)
        case invalidSessionIDLength(Int)
        case emptyBatch
        case tooManyRecords(Int)
        case frameTooLarge(Int)
        case invalidUTF8
        case invalidRecord(WireV2Record)
        case unsupportedRecordType(UInt8)
        case truncatedFrame
        case badMagic(UInt8)
        case unsupportedVersion(UInt8)
        case unsupportedFrameType(UInt8)
        case unsupportedFlags(UInt8)
        case sessionIDMismatch
        case sequenceMismatch(got: UInt64, want: UInt64)
        case epochMismatch(got: UInt32, want: UInt32)
        case frameAuthenticationFailed
        case malformedRecordCount
        case recordCountOutOfRange(UInt64)
        case truncatedRecord(Int)
        case malformedVarint
        case trailingBytes(Int)
        case ciphertextTooShort(Int)

        public var description: String {
            switch self {
            case .invalidKeyLength(let n): "wire v2: invalid key length \(n)"
            case .invalidSessionIDLength(let n): "wire v2: invalid session id length \(n)"
            case .emptyBatch: "wire v2: empty batch"
            case .tooManyRecords(let n): "wire v2: too many records \(n)"
            case .frameTooLarge(let n): "wire v2: frame too large \(n)"
            case .invalidUTF8: "wire v2: invalid UTF-8"
            case .invalidRecord(let r): "wire v2: invalid record \(r.requestID)"
            case .unsupportedRecordType(let t): "wire v2: unsupported record type \(t)"
            case .truncatedFrame: "wire v2: truncated frame"
            case .badMagic(let b): "wire v2: bad magic \(b)"
            case .unsupportedVersion(let v): "wire v2: unsupported version \(v)"
            case .unsupportedFrameType(let t): "wire v2: unsupported frame type \(t)"
            case .unsupportedFlags(let f): "wire v2: unsupported flags \(f)"
            case .sessionIDMismatch: "wire v2: session id mismatch"
            case .sequenceMismatch(let got, let want): "wire v2: sequence \(got), want \(want)"
            case .epochMismatch(let got, let want): "wire v2: epoch \(got), want \(want)"
            case .frameAuthenticationFailed: "wire v2: frame authentication failed"
            case .malformedRecordCount: "wire v2: malformed record count"
            case .recordCountOutOfRange(let n): "wire v2: record count \(n) out of range"
            case .truncatedRecord(let i): "wire v2: record \(i) truncated"
            case .malformedVarint: "wire v2: malformed varint"
            case .trailingBytes(let n): "wire v2: \(n) trailing bytes"
            case .ciphertextTooShort(let n): "wire v2: ciphertext too short \(n)"
            }
        }
    }

    private static let offWords: Set<String> = ["0", "false", "no", "off"]

    public static func providerOptIn(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[providerEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return true }
        return !offWords.contains(raw)
    }

    public static func offeredProtocol(
        optIn: Bool? = nil,
        configured: Int? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int? {
        let enabled = optIn ?? (configured != nil ? true : providerOptIn(environment: environment))
        guard enabled else { return nil }
        if let configured {
            return configured == protocolVersion ? protocolVersion : nil
        }
        return protocolVersion
    }

    /// True when the bytes carry the v2 chunk-batch header. JSON text starts
    /// with `{` and compact v1 with 0xDA, so the header selects the binary
    /// WebSocket opcode without racing a negotiation change.
    public static func isWireV2Frame(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        let bytes = [UInt8](data.prefix(3))
        return bytes[0] == magic && bytes[1] == version && bytes[2] == chunkBatchFrameType
    }

    /// The exact byte statement the coordinator's request signing key signs for
    /// a wire_v2 grant: each field is a 4-byte big-endian length followed by its
    /// bytes, in order: domain, "2", session id, provider static public key,
    /// provider session public key, coordinator session public key, key id,
    /// issued_at_ms decimal. Mirrors Go wirev2.HandshakeTranscript.
    public static func handshakeTranscript(
        sessionID: Data,
        providerStaticPublicKey: Data,
        providerSessionPublicKey: Data,
        coordinatorSessionPublicKey: Data,
        keyID: String,
        issuedAtMs: Int64
    ) -> Data {
        let fields: [Data] = [
            Data(transcriptDomain.utf8),
            Data("2".utf8),
            sessionID,
            providerStaticPublicKey,
            providerSessionPublicKey,
            coordinatorSessionPublicKey,
            Data(keyID.utf8),
            Data(String(issuedAtMs).utf8),
        ]
        var out = Data()
        for field in fields {
            var length = UInt32(field.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(field)
        }
        return out
    }
}

/// One request's chunk/usage box key and nonce prefix.
public struct WireV2RequestMaterial: Sendable, Equatable {
    public let key: Data
    public let prefix: Data
}

/// One active session's derived symmetric keys. Immutable: every request
/// derives its own chunk/usage key from the master key and id, and every frame
/// epoch derives its own MAC key, so a key of one request or epoch opens
/// neither another request's chunks nor another epoch's frames.
public struct WireV2Keys: Sendable, Equatable {
    public let sessionID: Data
    private let master: Data
    private let prefixKey: Data

    public init(sessionID: Data, shared: Data) throws {
        guard sessionID.count == WireV2.sessionIDLength else {
            throw WireV2.WireV2Error.invalidSessionIDLength(sessionID.count)
        }
        guard shared.count == 32 else {
            throw WireV2.WireV2Error.invalidKeyLength(shared.count)
        }
        self.sessionID = sessionID
        let prk = Self.hmacSHA256(key: sessionID, data: shared)
        self.master = Self.hkdfExpand32(prk: prk, info: Data("darkbloom-wire-v2 master".utf8))
        self.prefixKey = Self.hkdfExpand32(prk: prk, info: Data("darkbloom-wire-v2 prefix".utf8))
    }

    /// SHA-256(prefixKey || 0x00 || request_id)[:16].
    public func requestNoncePrefix(_ requestID: String) -> Data {
        var data = Data(capacity: prefixKey.count + 1 + requestID.utf8.count)
        data.append(prefixKey)
        data.append(0x00)
        data.append(contentsOf: requestID.utf8)
        return Data(SHA256.hash(data: data).prefix(16))
    }

    /// HKDF-Expand(master, "darkbloom-wire-v2 request-key" || request_id).
    public func requestKey(_ requestID: String) -> Data {
        var info = Data("darkbloom-wire-v2 request-key".utf8)
        info.append(contentsOf: requestID.utf8)
        return Self.hmacSHA256(key: master, data: info + Data([0x01]))
    }

    public func requestMaterial(_ requestID: String) -> WireV2RequestMaterial {
        WireV2RequestMaterial(
            key: requestKey(requestID),
            prefix: requestNoncePrefix(requestID))
    }

    /// HKDF-Expand(master, "darkbloom-wire-v2 frame-mac" || uint32BE(epoch)).
    public func frameMACKey(epoch: UInt32) -> Data {
        var info = Data("darkbloom-wire-v2 frame-mac".utf8)
        var be = epoch.bigEndian
        withUnsafeBytes(of: &be) { info.append(contentsOf: $0) }
        return Self.hkdfExpand32(prk: master, info: info)
    }

    public func responseContext(for requestID: String) -> WireV2ResponseContext {
        let material = requestMaterial(requestID)
        return WireV2ResponseContext(
            sharedKey: material.key,
            prefix: [UInt8](material.prefix),
            sessionID: sessionID)
    }

    private static func hmacSHA256(key: Data, data: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
        return Data(code)
    }

    private static func hkdfExpand32(prk: Data, info: Data) -> Data {
        var message = info
        message.append(0x01)
        return hmacSHA256(key: prk, data: message)
    }
}

/// The encryption context of one request on an active v2 session: the
/// ResponseFrameSealer uses sharedKey and prefix for the request's chunks and
/// sealed usage, matching the coordinator's per-request derivation.
public struct WireV2ResponseContext: Sendable, Equatable {
    public let sharedKey: Data
    public let prefix: [UInt8]
    public let sessionID: Data

    public init(sharedKey: Data, prefix: [UInt8], sessionID: Data) {
        self.sharedKey = sharedKey
        self.prefix = prefix
        self.sessionID = sessionID
    }
}

public struct WireV2Record: Sendable, Equatable {
    public let type: WireV2.RecordType
    public let requestID: String
    public let ciphertext: Data
    public let data: Data

    public static func encryptedChunk(requestID: String, ciphertext: Data) -> WireV2Record {
        WireV2Record(type: .encryptedChunk, requestID: requestID, ciphertext: ciphertext, data: Data())
    }

    public static func plaintextChunk(requestID: String, data: Data) -> WireV2Record {
        WireV2Record(type: .plaintextChunk, requestID: requestID, ciphertext: Data(), data: data)
    }
}

/// Seals ordered chunk-batch frames for one session direction. Both ends derive
/// the same epoch key from the frame sequence, so rotation needs no round trip.
public struct WireV2FrameEncoder: Sendable {
    private let keys: WireV2Keys
    private var nextSeq: UInt64 = 0
    private let epochFrames: UInt64

    public init(keys: WireV2Keys, epochFrames: UInt64 = WireV2.epochFrames) {
        self.keys = keys
        self.epochFrames = max(1, epochFrames)
    }

    public var sequence: UInt64 { nextSeq }

    public mutating func encode(_ records: [WireV2Record]) throws -> Data {
        guard !records.isEmpty else { throw WireV2.WireV2Error.emptyBatch }
        guard records.count <= WireV2.maxRecords else {
            throw WireV2.WireV2Error.tooManyRecords(records.count)
        }
        var body = Data()
        appendUvarint(UInt64(records.count), to: &body)
        for record in records {
            try validate(record)
            body.append(record.type.rawValue)
            let requestID = [UInt8](record.requestID.utf8)
            appendUvarint(UInt64(requestID.count), to: &body)
            body.append(contentsOf: requestID)
            let payload = record.type == .encryptedChunk ? record.ciphertext : record.data
            appendUvarint(UInt64(payload.count), to: &body)
            body.append(payload)
        }
        let total = WireV2.headerSize + body.count + WireV2.macSize
        guard total <= WireV2.maxFrameBytes else {
            throw WireV2.WireV2Error.frameTooLarge(total)
        }
        let seq = nextSeq
        let epoch = UInt32(seq / epochFrames)
        var frame = Data(capacity: total)
        frame.append(WireV2.magic)
        frame.append(WireV2.version)
        frame.append(WireV2.chunkBatchFrameType)
        frame.append(0x00)
        frame.append(keys.sessionID)
        var seqBE = seq.bigEndian
        withUnsafeBytes(of: &seqBE) { frame.append(contentsOf: $0) }
        var epochBE = epoch.bigEndian
        withUnsafeBytes(of: &epochBE) { frame.append(contentsOf: $0) }
        frame.append(body)
        let tag = Self.mac(key: keys.frameMACKey(epoch: epoch), data: frame)
        frame.append(tag)
        nextSeq += 1
        return frame
    }

    /// Encodes records as one or more frames, splitting at maxRecordsPerFrame
    /// so a busy dispatch turn never exceeds the protocol's record bound.
    public mutating func encodeFrames(
        _ records: [WireV2Record],
        maxRecordsPerFrame: Int = 64
    ) throws -> [Data] {
        guard !records.isEmpty else { return [] }
        let limit = max(1, min(maxRecordsPerFrame, WireV2.maxRecords))
        var frames: [Data] = []
        var start = 0
        while start < records.count {
            let end = min(start + limit, records.count)
            frames.append(try encode(Array(records[start..<end])))
            start = end
        }
        return frames
    }

    private func validate(_ record: WireV2Record) throws {
        switch record.type {
        case .encryptedChunk:
            guard record.ciphertext.count >= WireV2.minCiphertextSize else {
                throw WireV2.WireV2Error.ciphertextTooShort(record.ciphertext.count)
            }
            guard record.ciphertext.count <= WireV2.maxFrameBytes else {
                throw WireV2.WireV2Error.invalidRecord(record)
            }
        case .plaintextChunk:
            guard record.data.count <= WireV2.maxFrameBytes else {
                throw WireV2.WireV2Error.invalidRecord(record)
            }
        }
    }

    private func appendUvarint(_ value: UInt64, to data: inout Data) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(truncatingIfNeeded: v) | 0x80)
            v >>= 7
        }
        data.append(UInt8(truncatingIfNeeded: v))
    }

    public static func mac(key: Data, data: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
        return Data(code.prefix(WireV2.macSize))
    }
}

/// Opens ordered chunk-batch frames for one session direction. Frames are
/// accepted only in strict sequence order under the session's keys: a replayed,
/// reordered or skipped frame is refused and does not advance the sequence.
public struct WireV2FrameDecoder: Sendable {
    private let keys: WireV2Keys
    private var nextSeq: UInt64 = 0
    private let epochFrames: UInt64

    public init(keys: WireV2Keys, epochFrames: UInt64 = WireV2.epochFrames) {
        self.keys = keys
        self.epochFrames = max(1, epochFrames)
    }

    public var sequence: UInt64 { nextSeq }

    public mutating func decode(_ frame: Data) throws -> [WireV2Record] {
        guard frame.count <= WireV2.maxFrameBytes else {
            throw WireV2.WireV2Error.frameTooLarge(frame.count)
        }
        guard frame.count >= WireV2.headerSize + 1 + WireV2.macSize else {
            throw WireV2.WireV2Error.truncatedFrame
        }
        let bytes = [UInt8](frame)
        guard bytes[0] == WireV2.magic else { throw WireV2.WireV2Error.badMagic(bytes[0]) }
        guard bytes[1] == WireV2.version else { throw WireV2.WireV2Error.unsupportedVersion(bytes[1]) }
        guard bytes[2] == WireV2.chunkBatchFrameType else {
            throw WireV2.WireV2Error.unsupportedFrameType(bytes[2])
        }
        guard bytes[3] == 0x00 else { throw WireV2.WireV2Error.unsupportedFlags(bytes[3]) }
        let sessionBytes = Data(bytes[4..<20])
        guard constantTimeEqual(sessionBytes, keys.sessionID) else {
            throw WireV2.WireV2Error.sessionIDMismatch
        }
        let seq = bytes[20..<28].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let epoch = bytes[28..<32].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard seq == nextSeq else {
            throw WireV2.WireV2Error.sequenceMismatch(got: seq, want: nextSeq)
        }
        let wantEpoch = UInt32(seq / epochFrames)
        guard epoch == wantEpoch else {
            throw WireV2.WireV2Error.epochMismatch(got: epoch, want: wantEpoch)
        }
        let bodyEnd = bytes.count - WireV2.macSize
        let macInput = Data(bytes[0..<bodyEnd])
        let expectedMAC = WireV2FrameEncoder.mac(key: keys.frameMACKey(epoch: epoch), data: macInput)
        guard constantTimeEqual(expectedMAC, Data(bytes[bodyEnd..<bytes.count])) else {
            throw WireV2.WireV2Error.frameAuthenticationFailed
        }
        var offset = WireV2.headerSize
        let (count, countRead) = try Self.readUvarint(bytes, limit: bodyEnd, &offset)
        guard countRead > 0 else { throw WireV2.WireV2Error.malformedRecordCount }
        guard count > 0, count <= UInt64(WireV2.maxRecords) else {
            throw WireV2.WireV2Error.recordCountOutOfRange(count)
        }
        var records: [WireV2Record] = []
        records.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            guard offset < bodyEnd else { throw WireV2.WireV2Error.truncatedRecord(index) }
            let rawType = bytes[offset]
            offset += 1
            let requestIDBytes = try Self.readField(bytes, bodyEnd: bodyEnd, &offset, index: index)
            let payload = try Self.readField(bytes, bodyEnd: bodyEnd, &offset, index: index)
            let requestID = String(decoding: requestIDBytes, as: UTF8.self)
            guard requestID.utf8.elementsEqual(requestIDBytes) else {
                throw WireV2.WireV2Error.invalidUTF8
            }
            switch rawType {
            case WireV2.RecordType.encryptedChunk.rawValue:
                guard payload.count >= WireV2.minCiphertextSize else {
                    throw WireV2.WireV2Error.ciphertextTooShort(payload.count)
                }
                records.append(.encryptedChunk(requestID: requestID, ciphertext: Data(payload)))
            case WireV2.RecordType.plaintextChunk.rawValue:
                records.append(.plaintextChunk(requestID: requestID, data: Data(payload)))
            default:
                throw WireV2.WireV2Error.unsupportedRecordType(rawType)
            }
        }
        guard offset == bodyEnd else {
            throw WireV2.WireV2Error.trailingBytes(bodyEnd - offset)
        }
        nextSeq += 1
        return records
    }

    private static func readField(
        _ bytes: [UInt8],
        bodyEnd: Int,
        _ offset: inout Int,
        index: Int
    ) throws -> ArraySlice<UInt8> {
        guard offset <= bodyEnd else { throw WireV2.WireV2Error.truncatedRecord(index) }
        let (length, read) = try readUvarint(bytes, limit: bodyEnd, &offset)
        guard read > 0 else { throw WireV2.WireV2Error.malformedVarint }
        guard offset <= bodyEnd, length <= UInt64(bodyEnd - offset) else {
            throw WireV2.WireV2Error.truncatedRecord(index)
        }
        let end = offset + Int(length)
        let field = bytes[offset..<end]
        offset = end
        return field
    }

    private static func readUvarint(
        _ bytes: [UInt8], limit: Int, _ offset: inout Int
    ) throws -> (UInt64, Int) {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var count = 0
        while true {
            guard offset >= 0, offset < limit, offset < bytes.count else { return (0, -1) }
            let byte = bytes[offset]
            offset += 1
            count += 1
            if count == 10 && byte > 1 { throw WireV2.WireV2Error.malformedVarint }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return (result, count) }
            shift += 7
        }
    }

    private func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}

/// Per-connection wire v2 negotiation and outbound batch encoder shared between
/// the actor (grant install/reset, inbound request contexts) and the
/// nonisolated chunk hot path (record batching on ChunkBatcher's serial queue).
public final class WireV2NegotiationState: @unchecked Sendable {
    private struct Active: Sendable {
        var keys: WireV2Keys
        var encoder: WireV2FrameEncoder
    }

    private struct State: Sendable {
        var active: Active?
        var generation: UInt64 = 0
    }

    private let lock = os.OSAllocatedUnfairLock(initialState: State())
    public let providerOptIn: Bool

    public init(providerOptIn: Bool = WireV2.providerOptIn()) {
        self.providerOptIn = providerOptIn
    }

    public var isActive: Bool {
        lock.withLock { $0.active != nil }
    }

    /// Installs the session keys after a verified grant. Returns false when the
    /// provider did not opt in.
    @discardableResult
    public func install(keys: WireV2Keys) -> Bool {
        guard providerOptIn else { return false }
        lock.withLock { state in
            state.generation &+= 1
            state.active = Active(keys: keys, encoder: WireV2FrameEncoder(keys: keys))
        }
        return true
    }

    /// Clears the session at every connection boundary; queued records of the
    /// old session are dropped by the unbind and a new session starts at seq 0.
    public func reset() {
        lock.withLock { state in
            state.generation &+= 1
            state.active = nil
        }
    }

    public func responseContext(for requestID: String) -> WireV2ResponseContext? {
        guard providerOptIn else { return nil }
        return lock.withLock { state in
            state.active?.keys.responseContext(for: requestID)
        }
    }

    /// Encodes records into one or more v2 batch frames and advances the
    /// session sequence. Returns nil when no session is active or encoding
    /// fails, so the caller drops the records instead of sending invalid bytes.
    public func encodeBatch(_ records: [WireV2Record]) -> [Data]? {
        guard providerOptIn else { return nil }
        return lock.withLock { state in
            guard var active = state.active else { return nil }
            do {
                let frames = try active.encoder.encodeFrames(records)
                state.active = active
                return frames
            } catch {
                return nil
            }
        }
    }
}
