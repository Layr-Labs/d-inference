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

    /// Provider opt-in flag: strictly `DARKBLOOM_COMPACT_FRAMING=1`.
    public static func providerOptIn(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[providerEnvironmentKey]?.trimmingCharacters(in: .whitespaces) == "1"
    }

    /// Protocol version to advertise in `register`, or nil when the flag is off.
    public static func offeredProtocol(
        configured: Int? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int? {
        guard providerOptIn(environment: environment) else { return nil }
        let version = configured ?? protocolVersion
        return version > 0 ? version : nil
    }

    /// `[0xDA, 0x01, 0x01]` + uvarint-length-prefixed UTF-8 request_id, data,
    /// ephemeral_public_key, ciphertext (Go `binary.PutUvarint`).
    public static func encode(_ chunk: ProviderMessage.InferenceResponseChunk) -> Data {
        var frame = Data()
        frame.reserveCapacity(
            3 + chunk.requestId.utf8.count + chunk.data.utf8.count
                + (chunk.encryptedData?.ephemeralPublicKey.utf8.count ?? 0)
                + (chunk.encryptedData?.ciphertext.utf8.count ?? 0) + 16)
        frame.append(magic)
        frame.append(UInt8(protocolVersion))
        frame.append(chunkFrameType)
        appendField(chunk.requestId, to: &frame)
        appendField(chunk.data, to: &frame)
        appendField(chunk.encryptedData?.ephemeralPublicKey ?? "", to: &frame)
        appendField(chunk.encryptedData?.ciphertext ?? "", to: &frame)
        return frame
    }

    public static func decode(_ data: Data) throws -> ProviderMessage.InferenceResponseChunk {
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
        let encryptedData: EncryptedPayload? =
            ephemeralPublicKey.isEmpty && ciphertext.isEmpty
            ? nil
            : EncryptedPayload(
                ephemeralPublicKey: ephemeralPublicKey,
                ciphertext: ciphertext)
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

    public enum DecodeError: Error, Equatable, Sendable {
        case truncatedHeader
        case invalidMagic(UInt8)
        case unsupportedVersion(UInt8)
        case unsupportedFrameType(UInt8)
        case truncatedField
        case malformedVarint
        case invalidUTF8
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
    /// granted protocol is at least the version it offered.
    @discardableResult
    func negotiate(protocolVersion: Int) -> Bool {
        guard providerOptIn, protocolVersion >= CompactChunkFraming.protocolVersion else {
            return false
        }
        lock.withLock { negotiated = true }
        return true
    }

    func reset() {
        lock.withLock { negotiated = false }
    }
}
