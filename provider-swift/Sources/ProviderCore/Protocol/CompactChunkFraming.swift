// Compact binary framing for `inference_response_chunk` (contract B2, v1).
//
// Default OFF and negotiated per connection: the provider offers
// `chunk_framing_protocol: 1` in `register` only when
// DARKBLOOM_COMPACT_FRAMING=1, and switches chunks to binary only after the
// coordinator grants `{"type":"compact_framing","protocol":1}` on that
// connection. Every other message stays JSON text.

import Foundation
import os

public enum CompactChunkFraming {
    public static let providerEnvironmentKey = "DARKBLOOM_COMPACT_FRAMING"
    public static let protocolVersion = 1
    public static let magic: UInt8 = 0xDA
    public static let chunkFrameType: UInt8 = 0x01
    /// Maximum encoded binary chunk frame size, matching the Go coordinator.
    public static let maxFrameBytes = 10 * 1024 * 1024

    /// Go `unicode.IsSpace` white space, the exact set Go's
    /// `strings.TrimSpace` trims. Invisible non-whitespace such as U+200B is not
    /// trimmed, matching the coordinator's env parsing.
    private static let goWhitespace: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn:
            "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{0085}\u{00A0}\u{1680}" +
            "\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}" +
            "\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}")
        return set
    }()

    /// Provider opt-in flag: strictly `DARKBLOOM_COMPACT_FRAMING=1` after
    /// trimming only Go `unicode.IsSpace` white space.
    public static func providerOptIn(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[providerEnvironmentKey]?.trimmingCharacters(in: Self.goWhitespace) == "1"
    }

    /// Protocol version to advertise in `register`, or nil when not offering.
    ///
    /// An explicit caller opt-in (`optIn`) resolves once and wins over the
    /// environment; an explicit `configured` offer is not re-gated on the
    /// environment. Only v1 is supported: any other configured version is
    /// omitted rather than offered.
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

    /// `[0xDA, 0x01, 0x01]` + uvarint-length-prefixed UTF-8 request_id, data,
    /// ephemeral_public_key, ciphertext (Go `binary.PutUvarint`).
    ///
    /// Rejects frames above ``maxFrameBytes`` and refuses an `EncryptedPayload`
    /// with either field empty: the wire carries encrypted_data iff both fields
    /// are non-empty, matching Go's required-pair JSON shape.
    public static func encode(_ chunk: ProviderMessage.InferenceResponseChunk) throws -> Data {
        let ephemeralPublicKey = chunk.encryptedData?.ephemeralPublicKey ?? ""
        let ciphertext = chunk.encryptedData?.ciphertext ?? ""
        if chunk.encryptedData != nil,
           ephemeralPublicKey.isEmpty || ciphertext.isEmpty {
            throw EncodeError.incompleteEncryptedData
        }
        let total = 3
            + encodedFieldLength(chunk.requestId)
            + encodedFieldLength(chunk.data)
            + encodedFieldLength(ephemeralPublicKey)
            + encodedFieldLength(ciphertext)
        guard total <= maxFrameBytes else { throw EncodeError.frameTooLarge(total) }
        var frame = Data()
        frame.reserveCapacity(total)
        frame.append(magic)
        frame.append(UInt8(protocolVersion))
        frame.append(chunkFrameType)
        appendField(chunk.requestId, to: &frame)
        appendField(chunk.data, to: &frame)
        appendField(ephemeralPublicKey, to: &frame)
        appendField(ciphertext, to: &frame)
        return frame
    }

    /// Decodes a v1 frame. Frames over ``maxFrameBytes`` are rejected before
    /// materializing their bytes. Invalid UTF-8 field bytes are rejected with
    /// `.invalidUTF8` (Go's string decode is byte-preserving); this is safe
    /// because the provider never decodes inbound chunk frames in production.
    public static func decode(_ data: Data) throws -> ProviderMessage.InferenceResponseChunk {
        guard data.count <= maxFrameBytes else {
            throw DecodeError.frameTooLarge(data.count)
        }
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { throw DecodeError.truncatedHeader }
        guard bytes[0] == magic else { throw DecodeError.invalidMagic(bytes[0]) }
        guard bytes.count >= 2 else { throw DecodeError.truncatedHeader }
        guard bytes[1] == UInt8(protocolVersion) else {
            throw DecodeError.unsupportedVersion(bytes[1])
        }
        guard bytes.count >= 3 else { throw DecodeError.truncatedHeader }
        guard bytes[2] == chunkFrameType else { throw DecodeError.unsupportedFrameType(bytes[2]) }

        var index = 3
        let requestId = try readField(bytes, &index)
        let payload = try readField(bytes, &index)
        let ephemeralPublicKey = try readField(bytes, &index)
        let ciphertext = try readField(bytes, &index)
        guard index == bytes.count else {
            throw DecodeError.trailingBytes(bytes.count - index)
        }
        let encryptedData: EncryptedPayload?
        switch (ephemeralPublicKey.isEmpty, ciphertext.isEmpty) {
        case (true, true):
            encryptedData = nil
        case (false, false):
            encryptedData = EncryptedPayload(
                ephemeralPublicKey: ephemeralPublicKey,
                ciphertext: ciphertext)
        default:
            throw DecodeError.incompleteEncryptedData
        }
        return ProviderMessage.InferenceResponseChunk(
            requestId: requestId,
            data: payload,
            encryptedData: encryptedData)
    }

    /// True when the bytes carry the v1 binary chunk header. JSON text frames
    /// always start with `{`, so the transport can pick the WebSocket opcode per
    /// frame without racing a negotiation change.
    public static func isCompactChunkFrame(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        let start = data.startIndex
        return data[start] == magic
            && data[start + 1] == UInt8(protocolVersion)
            && data[start + 2] == chunkFrameType
    }

    private static func appendField(_ string: String, to data: inout Data) {
        appendUvarint(string.utf8.count, to: &data)
        data.append(contentsOf: string.utf8)
    }

    private static func encodedFieldLength(_ string: String) -> Int {
        let count = string.utf8.count
        return uvarintLength(count) + count
    }

    private static func uvarintLength(_ value: Int) -> Int {
        var remaining = UInt64(max(0, value))
        var length = 1
        while remaining >= 0x80 {
            remaining >>= 7
            length += 1
        }
        return length
    }

    private static func appendUvarint(_ value: Int, to data: inout Data) {
        var remaining = UInt64(max(0, value))
        while remaining >= 0x80 {
            data.append(UInt8(truncatingIfNeeded: remaining) | 0x80)
            remaining >>= 7
        }
        data.append(UInt8(remaining))
    }

    private static func readField(_ bytes: [UInt8], _ index: inout Int) throws -> String {
        let length = try readUvarint(bytes, &index)
        guard length <= bytes.count - index else { throw DecodeError.truncatedField }
        let end = index + length
        guard let string = String(bytes: bytes[index..<end], encoding: .utf8) else {
            throw DecodeError.invalidUTF8
        }
        index = end
        return string
    }

    private static func readUvarint(_ bytes: [UInt8], _ index: inout Int) throws -> Int {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var count = 0
        while true {
            guard index < bytes.count else { throw DecodeError.truncatedField }
            let byte = bytes[index]
            index += 1
            count += 1
            if count == 10 && byte > 1 { throw DecodeError.malformedVarint }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 {
                guard result <= UInt64(Int.max) else { throw DecodeError.malformedVarint }
                return Int(result)
            }
            shift += 7
            if count >= 10 { throw DecodeError.malformedVarint }
        }
    }

    public enum EncodeError: Error, Equatable, Sendable {
        case frameTooLarge(Int)
        case incompleteEncryptedData
    }

    public enum DecodeError: Error, Equatable, Sendable {
        case frameTooLarge(Int)
        case truncatedHeader
        case invalidMagic(UInt8)
        case unsupportedVersion(UInt8)
        case unsupportedFrameType(UInt8)
        case truncatedField
        case malformedVarint
        case invalidUTF8
        case incompleteEncryptedData
        case trailingBytes(Int)
    }
}

/// Per-connection negotiation state shared between the actor (which receives
/// the grant and resets it on every disconnect) and the nonisolated chunk
/// encode hot path (which reads it without an actor hop).
internal final class CompactFramingNegotiation: @unchecked Sendable {
    private let lock = os.OSAllocatedUnfairLock(initialState: ())
    private let providerOptIn: Bool
    private var negotiated = false

    init(providerOptIn: Bool = CompactChunkFraming.providerOptIn()) {
        self.providerOptIn = providerOptIn
    }

    var isNegotiated: Bool {
        lock.withLock { negotiated }
    }

    /// Accepts the coordinator's grant only when this provider opted in and the
    /// granted protocol is exactly v1.
    @discardableResult
    func negotiate(protocolVersion: Int) -> Bool {
        guard providerOptIn, protocolVersion == CompactChunkFraming.protocolVersion else {
            return false
        }
        lock.withLock { negotiated = true }
        return true
    }

    func reset() {
        lock.withLock { negotiated = false }
    }
}
