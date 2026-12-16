import Foundation
import Testing
@testable import ProviderCore

@Suite("CompactChunkFramingGoldenTests", .serialized)
struct CompactChunkFramingGoldenTests {
    private struct Fixture: Decodable {
        struct LengthBoundary: Decodable {
            let length: Int
            let varint_hex: String
            let varint_bytes: Int
            let field: String
            let vector: String
        }

        struct MaxFrameVector: Decodable {
            let request_id_length: Int
            let data_length: Int
            let ephemeral_public_key_length: Int
            let ciphertext_length: Int
            let varint_lengths: [Int]
            let varint_hex: [String]
            let header_bytes: Int
            let encoded_bytes: Int
        }

        struct ExpectedEncrypted: Decodable {
            let ephemeral_public_key: String
            let ciphertext: String
        }

        struct Expected: Decodable {
            let type: String
            let request_id: String
            let data: String
            let encrypted_data: ExpectedEncrypted?
        }

        struct Vector: Decodable {
            let name: String
            let request_id: String
            let data: String
            let ephemeral_public_key: String
            let ciphertext: String
            let has_encrypted_data: Bool
            let frame_hex: String
            let frame_length: Int
            let expected: Expected
        }

        struct Construct: Decodable {
            let kind: String
            let size: Int
            let header_hex: String
        }

        struct Malformed: Decodable {
            let name: String
            let frame_hex: String?
            let construct: Construct?
            let error_kind: String
            let error_substring: String
            let swift_error_kind: String
        }

        let schema: String
        let contract: String
        let protocol_version: Int
        let magic_hex: String
        let version_hex: String
        let frame_type_hex: String
        let header_hex: String
        let max_frame_bytes: Int
        let length_boundaries: [LengthBoundary]
        let max_frame_vector: MaxFrameVector
        let vectors: [Vector]
        let malformed: [Malformed]
    }

    private static func fixtureURL() -> URL? {
        let bundleCandidates: [String?] = [
            "Fixtures/Protocol",
            "Fixtures",
            nil,
        ]
        for subdirectory in bundleCandidates {
            if let url = Bundle.module.url(
                forResource: "compact_chunk_frames",
                withExtension: "json",
                subdirectory: subdirectory),
               FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let sourceCandidates = [
            "Fixtures/compact_chunk_frames.json",
            "../Fixtures/Protocol/compact_chunk_frames.json",
            "../Fixtures/compact_chunk_frames.json",
        ]
        for relative in sourceCandidates {
            let url = here.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    private func loadFixture() throws -> Fixture {
        let url = try #require(
            Self.fixtureURL(),
            "compact_chunk_frames.json golden fixture not found in bundle or Protocol/Fixtures")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    private func hexData(_ hex: String) -> Data {
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    private func hexString<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func matches(_ error: CompactChunkFraming.DecodeError, kind: String) -> Bool {
        switch (error, kind) {
        case (.truncatedHeader, "truncated_header"): return true
        case (.invalidMagic(_), "invalid_magic"): return true
        case (.unsupportedVersion(_), "unsupported_version"): return true
        case (.unsupportedFrameType(_), "unsupported_frame_type"): return true
        case (.truncatedField, "truncated_field"): return true
        case (.malformedVarint, "malformed_varint"): return true
        case (.invalidUTF8, "invalid_utf8"): return true
        case (.incompleteEncryptedData, "incomplete_encrypted_data"): return true
        case (.trailingBytes(_), "trailing_bytes"): return true
        case (.frameTooLarge(_), "frame_too_large"): return true
        default: return false
        }
    }

    @Test("golden fixture header matches the v1 compact framing contract")
    func fixtureHeaderConstants() throws {
        let fixture = try loadFixture()
        #expect(fixture.schema == "darkbloom.wire.golden.v1")
        #expect(fixture.contract == "B2")
        #expect(fixture.protocol_version == CompactChunkFraming.protocolVersion)
        #expect(fixture.protocol_version == 1)
        #expect(fixture.magic_hex == "da")
        #expect(fixture.version_hex == "01")
        #expect(fixture.frame_type_hex == "01")
        #expect(fixture.header_hex == "da0101")
        #expect(fixture.max_frame_bytes == CompactChunkFraming.maxFrameBytes)
        #expect(fixture.max_frame_bytes == 10 * 1024 * 1024)
        #expect(CompactChunkFraming.magic == 0xDA)
        #expect(CompactChunkFraming.chunkFrameType == 0x01)
        #expect(!fixture.vectors.isEmpty)
        #expect(!fixture.malformed.isEmpty)
    }

    @Test("golden encode vectors produce exact bytes and round-trip through decode and JSON")
    func goldenEncodeVectors() throws {
        let fixture = try loadFixture()
        for vector in fixture.vectors {
            let encrypted: EncryptedPayload? = vector.has_encrypted_data
                ? EncryptedPayload(
                    ephemeralPublicKey: vector.ephemeral_public_key,
                    ciphertext: vector.ciphertext)
                : nil
            let chunk = ProviderMessage.InferenceResponseChunk(
                requestId: vector.request_id,
                data: vector.data,
                encryptedData: encrypted)
            let encoded = try CompactChunkFraming.encode(chunk)
            #expect(hexString(encoded) == vector.frame_hex, "encode bytes \(vector.name)")
            #expect(encoded.count == vector.frame_length, "encode length \(vector.name)")
            #expect(CompactChunkFraming.isCompactChunkFrame(encoded), "prefix \(vector.name)")

            let expectedEncrypted = vector.expected.encrypted_data.map {
                EncryptedPayload(ephemeralPublicKey: $0.ephemeral_public_key, ciphertext: $0.ciphertext)
            }
            let expected = ProviderMessage.InferenceResponseChunk(
                requestId: vector.expected.request_id,
                data: vector.expected.data,
                encryptedData: expectedEncrypted)
            #expect(vector.expected.type == "inference_response_chunk")
            let decoded = try CompactChunkFraming.decode(hexData(vector.frame_hex))
            #expect(decoded == expected, "decode golden \(vector.name)")
            #expect(try CompactChunkFraming.decode(encoded) == chunk, "round-trip \(vector.name)")

            let json = try ProviderProtocolCodec.encodeProviderMessage(.inferenceResponseChunk(chunk))
            guard case .inferenceResponseChunk(let decodedJSON) =
                try ProviderProtocolCodec.decodeProviderMessage(from: json) else {
                Issue.record("expected JSON inference_response_chunk for \(vector.name)")
                continue
            }
            #expect(decoded == decodedJSON, "binary/JSON parity \(vector.name)")
        }
    }

    @Test("golden malformed vectors map to the documented Swift decode errors")
    func goldenMalformedVectors() throws {
        let fixture = try loadFixture()
        for malformed in fixture.malformed {
            if let construct = malformed.construct, construct.kind == "oversized_frame" {
                do {
                    _ = try CompactChunkFraming.decode(Data(count: construct.size))
                    Issue.record("oversized frame \(malformed.name) decoded")
                } catch let error as CompactChunkFraming.DecodeError {
                    #expect(error == .frameTooLarge(construct.size), "oversized \(malformed.name)")
                    #expect(matches(error, kind: malformed.swift_error_kind), "kind \(malformed.name)")
                }
                continue
            }
            let frameHex = try #require(malformed.frame_hex, "missing frame_hex for \(malformed.name)")
            do {
                let decoded = try CompactChunkFraming.decode(hexData(frameHex))
                Issue.record("malformed frame \(malformed.name) decoded as \(decoded)")
            } catch let error as CompactChunkFraming.DecodeError {
                #expect(
                    matches(error, kind: malformed.swift_error_kind),
                    "\(malformed.name): got \(error), want \(malformed.swift_error_kind)")
            }
        }
    }

    @Test("golden maximum valid frame and exact-limit boundaries")
    func goldenMaxFrameAndBoundaries() throws {
        let fixture = try loadFixture()
        let maxBytes = CompactChunkFraming.maxFrameBytes
        let maxVector = fixture.max_frame_vector
        #expect(maxVector.encoded_bytes == maxBytes)
        #expect(maxVector.header_bytes == 3)
        #expect(maxVector.request_id_length == 0)
        #expect(maxVector.ephemeral_public_key_length == 0)
        #expect(maxVector.ciphertext_length == 0)
        #expect(maxVector.data_length == maxBytes - 10)
        #expect(maxVector.varint_lengths == [1, 4, 1, 1])
        #expect(maxVector.varint_hex == ["00", "f6ffff04", "00", "00"])

        let maxChunk = ProviderMessage.InferenceResponseChunk(
            requestId: "",
            data: String(repeating: "a", count: maxVector.data_length),
            encryptedData: nil)
        let maxFrame = try CompactChunkFraming.encode(maxChunk)
        #expect(maxFrame.count == maxBytes)
        #expect(hexString(maxFrame.prefix(3)) == fixture.header_hex)
        #expect(hexString(maxFrame[3..<4]) == maxVector.varint_hex[0])
        #expect(hexString(maxFrame[4..<8]) == maxVector.varint_hex[1])
        #expect(hexString(maxFrame.suffix(2)) == "0000")
        #expect(try CompactChunkFraming.decode(maxFrame) == maxChunk)

        let overMax = ProviderMessage.InferenceResponseChunk(
            requestId: "",
            data: String(repeating: "a", count: maxVector.data_length + 1),
            encryptedData: nil)
        do {
            _ = try CompactChunkFraming.encode(overMax)
            Issue.record("max+1 frame encoded")
        } catch let error as CompactChunkFraming.EncodeError {
            #expect(error == .frameTooLarge(maxBytes + 1))
        }
        do {
            _ = try CompactChunkFraming.decode(Data(count: maxBytes + 1))
            Issue.record("max+1 frame decoded")
        } catch let error as CompactChunkFraming.DecodeError {
            #expect(error == .frameTooLarge(maxBytes + 1))
        }
        do {
            _ = try CompactChunkFraming.decode(maxFrame + Data([0x00]))
            Issue.record("max frame with trailing byte decoded")
        } catch let error as CompactChunkFraming.DecodeError {
            #expect(error == .frameTooLarge(maxBytes + 1))
        }

        // Exact-max variant with a non-empty request_id: N = 10485749 data bytes.
        let exactMaxDataLength = 10_485_749
        #expect(10_485_749 == maxBytes - 11)
        let exactMaxChunk = ProviderMessage.InferenceResponseChunk(
            requestId: "r",
            data: String(repeating: "a", count: exactMaxDataLength),
            encryptedData: nil)
        let exactMaxFrame = try CompactChunkFraming.encode(exactMaxChunk)
        #expect(exactMaxFrame.count == maxBytes)
        #expect(hexString(exactMaxFrame.prefix(5)) == "da01010172")
        #expect(hexString(exactMaxFrame[5..<9]) == "f5ffff04")
        #expect(hexString(exactMaxFrame.suffix(2)) == "0000")
        #expect(try CompactChunkFraming.decode(exactMaxFrame) == exactMaxChunk)

        let exactMaxOver = ProviderMessage.InferenceResponseChunk(
            requestId: "r",
            data: String(repeating: "a", count: exactMaxDataLength + 1),
            encryptedData: nil)
        do {
            _ = try CompactChunkFraming.encode(exactMaxOver)
            Issue.record("exact-max + 1 frame encoded")
        } catch let error as CompactChunkFraming.EncodeError {
            #expect(error == .frameTooLarge(maxBytes + 1))
        }
    }

    @Test("golden uvarint length boundaries match binary.PutUvarint")
    func goldenVarintLengthBoundaries() throws {
        let fixture = try loadFixture()
        for boundary in fixture.length_boundaries {
            #expect(boundary.field == "data")
            let chunk = ProviderMessage.InferenceResponseChunk(
                requestId: "r",
                data: String(repeating: "a", count: boundary.length),
                encryptedData: nil)
            let frame = try CompactChunkFraming.encode(chunk)
            #expect(hexString(frame[3..<5]) == "0172")
            let varintEnd = 5 + boundary.varint_bytes
            #expect(hexString(frame[5..<varintEnd]) == boundary.varint_hex, "varint \(boundary.length)")
            #expect(frame.count == 3 + 2 + boundary.varint_bytes + boundary.length + 2)
            #expect(try CompactChunkFraming.decode(frame) == chunk)
        }
    }
}
