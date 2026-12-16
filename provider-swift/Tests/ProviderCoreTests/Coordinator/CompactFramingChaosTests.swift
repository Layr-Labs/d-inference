import Foundation
import Network
import Testing
@testable import ProviderCore

@Suite("CompactFramingChaosTests", .serialized)
struct CompactFramingChaosTests {
    private static let environmentKey = "DARKBLOOM_COMPACT_FRAMING"
    private static let grantJSON = Data(#"{"type":"compact_framing","protocol":1}"#.utf8)
    private static let goWhitespace: [UInt32] = [
        0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680,
        0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007,
        0x2008, 0x2009, 0x200A,
        0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
    ]

    private func fixtureHardware() -> HardwareInfo {
        .init(machineModel: "fixture", chipName: "Apple M4", chipFamily: .m4, chipTier: .pro,
              memoryGb: 24, memoryAvailableGb: 20,
              cpuCores: .init(total: 12, performance: 8, efficiency: 4),
              gpuCores: 16, memoryBandwidthGbs: 200)
    }

    private func fixtureConfig(attested: Bool) -> CoordinatorClientConfig {
        .init(
            url: "wss://coordinator.invalid/ws",
            hardware: fixtureHardware(),
            models: [.init(id: "fixture-model", modelType: "qwen3", sizeBytes: 1, estimatedMemoryGb: 1)],
            backendName: "mlx-swift",
            attestation: attested ? RawJSON(rawBytes: Data(#"{"signed":"fixture"}"#.utf8)) : nil)
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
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

    private func decodeError(_ bytes: [UInt8]) -> CompactChunkFraming.DecodeError? {
        do {
            _ = try CompactChunkFraming.decode(Data(bytes))
            return nil
        } catch let error as CompactChunkFraming.DecodeError {
            return error
        } catch {
            Issue.record("unexpected decode error type: \(error)")
            return nil
        }
    }

    private func decodeError(_ data: Data) -> CompactChunkFraming.DecodeError? {
        do {
            _ = try CompactChunkFraming.decode(data)
            return nil
        } catch let error as CompactChunkFraming.DecodeError {
            return error
        } catch {
            Issue.record("unexpected decode error type: \(error)")
            return nil
        }
    }

    private func encodeError(_ chunk: ProviderMessage.InferenceResponseChunk) -> CompactChunkFraming.EncodeError? {
        do {
            _ = try CompactChunkFraming.encode(chunk)
            return nil
        } catch let error as CompactChunkFraming.EncodeError {
            return error
        } catch {
            Issue.record("unexpected encode error type: \(error)")
            return nil
        }
    }

    // MARK: - Opt-in and offer parsing

    @Test("provider opt-in trims the Go whitespace set and is strictly case-sensitive")
    func providerOptInWhitespaceAndCase() {
        for codepoint in Self.goWhitespace {
            let scalar = Unicode.Scalar(codepoint)!
            let value = "\(scalar)1\(scalar)"
            let environment = [Self.environmentKey: value]
            #expect(CompactChunkFraming.providerOptIn(environment: environment),
                    "whitespace U+\(String(codepoint, radix: 16))")
            #expect(CompactChunkFraming.offeredProtocol(environment: environment) == 1,
                    "offer whitespace U+\(String(codepoint, radix: 16))")
        }
        let rejected = [
            "", "0", "true", "TRUE", "True", "t", "yes", "on", "2", "01",
            "+1", "1.0", "1\n0", "1 1", "\t\t", " 1 1 ", "\u{FEFF}1", "1\u{FEFF}",
            "\u{180E}1", "\u{200B}1", "1\u{200B}",
        ]
        for value in rejected {
            let environment = [Self.environmentKey: value]
            #expect(!CompactChunkFraming.providerOptIn(environment: environment),
                    "rejected \(value.debugDescription)")
            #expect(CompactChunkFraming.offeredProtocol(environment: environment) == nil,
                    "offer nil \(value.debugDescription)")
        }
    }

    @Test("offered protocol matrix covers explicit opt-in, configured versions, and environment precedence")
    func offeredProtocolMatrix() {
        let cases: [(Bool?, Int?, String?, Int?)] = [
            (nil, nil, nil, nil),
            (nil, nil, "1", 1),
            (nil, nil, "0", nil),
            (true, nil, "0", 1),
            (false, nil, "1", nil),
            (true, 1, "0", 1),
            (true, 2, "1", nil),
            (false, 1, "1", nil),
            (nil, 1, "0", 1),
            (nil, 1, nil, 1),
            (nil, 0, "1", nil),
            (nil, -1, "1", nil),
            (nil, 2, "1", nil),
            (nil, 99, "1", nil),
            (nil, Int.max, "1", nil),
            (false, nil, "1", nil),
        ]
        for (optIn, configured, envValue, expected) in cases {
            let environment = envValue.map { [Self.environmentKey: $0] } ?? [:]
            let got = CompactChunkFraming.offeredProtocol(
                optIn: optIn, configured: configured, environment: environment)
            #expect(got == expected,
                    "optIn=\(String(describing: optIn)) configured=\(String(describing: configured)) env=\(String(describing: envValue))")
        }
    }

    @Test("registration offer honors whitespace-trimmed env values and rejects non-v1 values")
    func registrationOfferEnvironmentEdges() throws {
        let attested = fixtureConfig(attested: true)
        for value in [" 1\n", "\t1", "\u{00A0}1\u{3000}"] {
            let data = try CoordinatorClientCodec.encodeRegistration(
                from: attested, environment: [Self.environmentKey: value])
            #expect(try jsonObject(data)["chunk_framing_protocol"] as? Int == 1, "value \(value.debugDescription)")
        }
        for value in ["", "0", "true", "TRUE", "2", "1\n0"] {
            let data = try CoordinatorClientCodec.encodeRegistration(
                from: attested, environment: [Self.environmentKey: value])
            #expect(try jsonObject(data)["chunk_framing_protocol"] == nil, "value \(value.debugDescription)")
        }
        let unattested = fixtureConfig(attested: false)
        let message = CoordinatorClientCodec.registrationMessage(
            from: unattested, environment: [Self.environmentKey: "\u{00A0}1\u{00A0}"])
        guard case .register(let register) = message else {
            Issue.record("expected register message")
            return
        }
        #expect(register.chunkFramingProtocol == 1)
    }

    // MARK: - Negotiation state machine

    @Test("negotiation state rejects every non-v1 protocol and resets cleanly")
    func negotiationStateEdges() {
        let optedIn = CompactFramingNegotiation(providerOptIn: true)
        #expect(!optedIn.isNegotiated)
        for version in [0, -1, -99, 2, 3, 99, 256, Int.max, Int.min] {
            #expect(!optedIn.negotiate(protocolVersion: version), "reject \(version)")
            #expect(!optedIn.isNegotiated, "off after \(version)")
        }
        #expect(optedIn.negotiate(protocolVersion: 1))
        #expect(optedIn.isNegotiated)
        #expect(optedIn.negotiate(protocolVersion: 1))
        #expect(!optedIn.negotiate(protocolVersion: 2))
        #expect(optedIn.isNegotiated, "bad duplicate does not un-negotiate")
        optedIn.reset()
        #expect(!optedIn.isNegotiated)
        optedIn.reset()
        #expect(!optedIn.isNegotiated)
        #expect(optedIn.negotiate(protocolVersion: 1))
        #expect(optedIn.isNegotiated)
        optedIn.reset()

        let optedOut = CompactFramingNegotiation(providerOptIn: false)
        #expect(!optedOut.isNegotiated)
        #expect(!optedOut.negotiate(protocolVersion: 1))
        #expect(!optedOut.isNegotiated)
        optedOut.reset()
        #expect(!optedOut.negotiate(protocolVersion: 1))
        #expect(!optedOut.isNegotiated)
    }

    // MARK: - Codec chaos

    @Test("malformed binary frames map to exact decode errors")
    func malformedDecodeErrors() {
        let header: [UInt8] = [0xDA, 0x01, 0x01]
        let validPlain = try! CompactChunkFraming.encode(
            ProviderMessage.InferenceResponseChunk(requestId: "r", data: "d"))
        let cases: [(String, [UInt8], CompactChunkFraming.DecodeError)] = [
            ("empty", [], .truncatedHeader),
            ("da", [0xDA], .truncatedHeader),
            ("da01", [0xDA, 0x01], .truncatedHeader),
            ("00", [0x00], .invalidMagic(0)),
            ("db0101", [0xDB, 0x01, 0x01], .invalidMagic(0xDB)),
            ("da02", [0xDA, 0x02], .unsupportedVersion(2)),
            ("da0201", [0xDA, 0x02, 0x01, 0, 0, 0, 0], .unsupportedVersion(2)),
            ("da0102", [0xDA, 0x01, 0x02], .unsupportedFrameType(2)),
            ("header_only", header, .truncatedField),
            ("missing_fourth", header + [0x00, 0x00, 0x00], .truncatedField),
            ("truncated_varint", header + [0x80], .truncatedField),
            ("truncated_varint_9", header + Array(repeating: 0x80, count: 9), .truncatedField),
            ("varint_10_continuation", header + Array(repeating: 0x80, count: 10), .malformedVarint),
            ("varint_ff02", header + Array(repeating: 0xFF, count: 9) + [0x02], .malformedVarint),
            ("varint_11_bytes", header + Array(repeating: 0x80, count: 10) + [0x01], .malformedVarint),
            ("varint_1_shift_63", header + Array(repeating: 0x80, count: 9) + [0x01], .malformedVarint),
            ("varint_max_uint64", header + Array(repeating: 0xFF, count: 9) + [0x01], .malformedVarint),
            ("length_past", header + [0x05, 0x61, 0x62], .truncatedField),
            ("data_length_past", header + [0x01, 0x72, 0x05, 0x61, 0x62], .truncatedField),
            ("trailing_1", Array(validPlain) + [0x00], .trailingBytes(1)),
            ("trailing_2", Array(validPlain) + [0x00, 0x00], .trailingBytes(2)),
            ("encrypted_no_ct", header + [0x01, 0x72, 0x00, 0x01, 0x6B, 0x00], .incompleteEncryptedData),
            ("encrypted_no_epk", header + [0x01, 0x72, 0x00, 0x00, 0x01, 0x63], .incompleteEncryptedData),
            ("invalid_utf8_ff", header + [0x01, 0xFF, 0x00, 0x00, 0x00], .invalidUTF8),
            ("invalid_utf8_overlong", header + [0x02, 0xC0, 0x80, 0x00, 0x00, 0x00], .invalidUTF8),
            ("invalid_utf8_surrogate", header + [0x03, 0xED, 0xA0, 0x80, 0x00, 0x00, 0x00], .invalidUTF8),
            ("invalid_utf8_truncated_seq", header + [0x02, 0xE2, 0x82, 0x00, 0x00, 0x00], .invalidUTF8),
        ]
        for (name, bytes, expected) in cases {
            let got = decodeError(bytes)
            #expect(got == expected, "\(name): got \(String(describing: got)) expected \(expected)")
        }
        let maxBytes = CompactChunkFraming.maxFrameBytes
        #expect(decodeError(Data(count: maxBytes + 1)) == .frameTooLarge(maxBytes + 1))
        #expect(decodeError(Data(count: maxBytes)) == .invalidMagic(0))
    }

    @Test("non-canonical varint lengths and both-empty encrypted fields decode identically to Go")
    func nonCanonicalLengthsAndEmptyEncryptedPair() throws {
        let header: [UInt8] = [0xDA, 0x01, 0x01]
        let emptyRequest = try CompactChunkFraming.decode(
            Data(header + [0x80, 0x00, 0x00, 0x00, 0x00]))
        #expect(emptyRequest == ProviderMessage.InferenceResponseChunk(requestId: "", data: "", encryptedData: nil))
        let oneByteRequest = try CompactChunkFraming.decode(
            Data(header + [0x81, 0x00, 0x72, 0x00, 0x00, 0x00]))
        #expect(oneByteRequest == ProviderMessage.InferenceResponseChunk(requestId: "r", data: "", encryptedData: nil))
        let bothEmpty = try CompactChunkFraming.decode(Data(header + [0x01, 0x72, 0x00, 0x00, 0x00]))
        #expect(bothEmpty.encryptedData == nil)
        let bothPresent = try CompactChunkFraming.decode(
            Data(header + [0x01, 0x72, 0x00, 0x01, 0x6B, 0x01, 0x63]))
        #expect(bothPresent.encryptedData == EncryptedPayload(ephemeralPublicKey: "k", ciphertext: "c"))
    }

    @Test("encode errors and byte-length boundaries including maximum frame limits")
    func encodeErrorsAndBoundaries() throws {
        let incomplete: [ProviderMessage.InferenceResponseChunk] = [
            .init(requestId: "r", data: "", encryptedData: EncryptedPayload(ephemeralPublicKey: "k", ciphertext: "")),
            .init(requestId: "r", data: "", encryptedData: EncryptedPayload(ephemeralPublicKey: "", ciphertext: "c")),
            .init(requestId: "r", data: "", encryptedData: EncryptedPayload(ephemeralPublicKey: "", ciphertext: "")),
        ]
        for chunk in incomplete {
            #expect(encodeError(chunk) == .incompleteEncryptedData)
        }

        let maxBytes = CompactChunkFraming.maxFrameBytes
        let exact = ProviderMessage.InferenceResponseChunk(
            requestId: "", data: String(repeating: "a", count: maxBytes - 10), encryptedData: nil)
        let exactFrame = try CompactChunkFraming.encode(exact)
        #expect(exactFrame.count == maxBytes)
        #expect(Array(exactFrame.prefix(3)) == [0xDA, 0x01, 0x01])
        #expect(Array(exactFrame[4..<8]) == [0xF6, 0xFF, 0xFF, 0x04])
        #expect(try CompactChunkFraming.decode(exactFrame) == exact)
        let over = ProviderMessage.InferenceResponseChunk(
            requestId: "", data: String(repeating: "a", count: maxBytes - 9), encryptedData: nil)
        #expect(encodeError(over) == .frameTooLarge(maxBytes + 1))

        for (length, varintHex) in [(127, "7f"), (128, "8001"), (16383, "ff7f"), (16384, "808001")] {
            let chunk = ProviderMessage.InferenceResponseChunk(
                requestId: "r", data: String(repeating: "a", count: length), encryptedData: nil)
            let frame = try CompactChunkFraming.encode(chunk)
            let varint = hexData(varintHex)
            #expect(Array(frame[5..<(5 + varint.count)]) == Array(varint), "varint \(length)")
            #expect(try CompactChunkFraming.decode(frame) == chunk)
        }

        let unicode = ProviderMessage.InferenceResponseChunk(requestId: "🚀", data: "é", encryptedData: nil)
        let unicodeFrame = try CompactChunkFraming.encode(unicode)
        #expect(unicodeFrame == Data([0xDA, 0x01, 0x01, 0x04, 0xF0, 0x9F, 0x9A, 0x80, 0x02, 0xC3, 0xA9, 0x00, 0x00]))
        #expect(try CompactChunkFraming.decode(unicodeFrame) == unicode)
        let decomposed = ProviderMessage.InferenceResponseChunk(requestId: "e\u{0301}", data: "", encryptedData: nil)
        let decomposedFrame = try CompactChunkFraming.encode(decomposed)
        #expect(hexString(decomposedFrame) == "da01010365cc81000000")
        #expect(try CompactChunkFraming.decode(decomposedFrame).requestId.unicodeScalars.map(\.value) == [0x65, 0x301])
    }

    @Test("isCompactChunkFrame prefix checks and non-zero-startIndex slices")
    func prefixChecks() throws {
        let valid = try CompactChunkFraming.encode(ProviderMessage.InferenceResponseChunk(requestId: "r"))
        let cases: [(String, Data, Bool)] = [
            ("empty", Data(), false),
            ("da", Data([0xDA]), false),
            ("da01", Data([0xDA, 0x01]), false),
            ("header", Data([0xDA, 0x01, 0x01]), true),
            ("header_payload", valid, true),
            ("bad_magic", Data([0xDB, 0x01, 0x01]), false),
            ("bad_version", Data([0xDA, 0x02, 0x01]), false),
            ("bad_type", Data([0xDA, 0x01, 0x02]), false),
            ("json", Data(#"{"type":"inference_response_chunk"}"#.utf8), false),
            ("leading_zero", Data([0x00, 0xDA, 0x01, 0x01]), false),
        ]
        for (name, data, expected) in cases {
            #expect(CompactChunkFraming.isCompactChunkFrame(data) == expected, "\(name)")
        }
        let padded = Data([0x00, 0x00]) + valid
        let slice = padded.dropFirst(2)
        #expect(slice.startIndex == 2)
        #expect(CompactChunkFraming.isCompactChunkFrame(slice))
        #expect(!CompactChunkFraming.isCompactChunkFrame(padded))
        let json = Data(#"{"type":"inference_response_chunk"}"#.utf8)
        let jsonSlice = Data([0x00]) + json
        #expect(!CompactChunkFraming.isCompactChunkFrame(jsonSlice.dropFirst(1)))
    }

    @Test("writer opcode selects binary only for the v1 compact header")
    func writerOpcodeSelection() throws {
        let binary = try CompactChunkFraming.encode(
            ProviderMessage.InferenceResponseChunk(
                requestId: "req-1", data: "hello",
                encryptedData: EncryptedPayload(ephemeralPublicKey: "k", ciphertext: "c")))
        let json = Data(#"{"type":"inference_response_chunk","request_id":"r","data":"d"}"#.utf8)
        let cases: [(String, Data, NWProtocolWebSocket.Opcode)] = [
            ("binary", binary, .binary),
            ("prefix_only", Data([0xDA, 0x01, 0x01]), .binary),
            ("json", json, .text),
            ("empty", Data(), .text),
            ("two_bytes", Data([0xDA, 0x01]), .text),
            ("bad_type", Data([0xDA, 0x01, 0x02, 0x00]), .text),
            ("bad_magic", Data([0xDB, 0x01, 0x01]), .text),
            ("bad_version", Data([0xDA, 0x02, 0x01]), .text),
            ("leading_zero", Data([0x00, 0xDA, 0x01, 0x01]), .text),
        ]
        for (name, frame, expected) in cases {
            #expect(ChunkFrameWriter.opcode(for: frame) == expected, "\(name)")
        }
        let slice = (Data([0x00, 0x00]) + binary).dropFirst(2)
        #expect(slice.startIndex == 2)
        #expect(ChunkFrameWriter.opcode(for: slice) == .binary)
    }

    // MARK: - Coordinator grant chaos

    @Test("malformed and out-of-range compact_framing grants are ignored")
    func malformedGrantsAreIgnored() async throws {
        let client = CoordinatorClient(
            config: fixtureConfig(attested: false), stats: .init(), state: .init(),
            liveAPNsToken: { nil }, compactChunkFramingOptIn: true)
        let connection = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        defer { connection.cancel() }
        await client.installInboundSessionForTesting(connection: connection, registered: true)

        let malformed = [
            #"{"type":"compact_framing","protocol":0}"#,
            #"{"type":"compact_framing","protocol":-1}"#,
            #"{"type":"compact_framing","protocol":-99}"#,
            #"{"type":"compact_framing","protocol":2147483648}"#,
            #"{"type":"compact_framing","protocol":99999999999999999999999999}"#,
            #"{"type":"compact_framing","protocol":null}"#,
            #"{"type":"compact_framing","protocol":true}"#,
            #"{"type":"compact_framing","protocol":"1"}"#,
            #"{"type":"compact_framing","protocol":[1]}"#,
            #"{"type":"compact_framing","protocol":{"v":1}}"#,
            #"{"type":"compact_framing"}"#,
            #"{"type":"Compact_Framing","protocol":1}"#,
            #"{"protocol":1}"#,
            #"{}"#,
            #"not json"#,
            #""#,
            #"{"type":"compact_framing","protocol":1}x"#,
        ]
        for payload in malformed {
            await client.handleIncomingFrame(
                Data(payload.utf8), receivedAt: .now, connection: connection)
            #expect(!client.chunkFraming.isNegotiated, "payload \(payload)")
        }
        await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: connection)
        #expect(client.chunkFraming.isNegotiated)
    }

    @Test("grant fence survives registration changes, connection swaps, duplicates, and resets")
    func grantFenceChaos() async throws {
        let client = CoordinatorClient(
            config: fixtureConfig(attested: false), stats: .init(), state: .init(),
            liveAPNsToken: { nil }, compactChunkFramingOptIn: true)
        let first = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        let second = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        defer { first.cancel(); second.cancel() }

        // Unregistered session ignores every grant shape.
        await client.installInboundSessionForTesting(connection: first, registered: false)
        let grantConnections: [NWConnection?] = [first, second, nil]
        for connection in grantConnections {
            await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: connection)
            #expect(!client.chunkFraming.isNegotiated)
        }
        // Registered session accepts only its bound connection.
        await client.installInboundSessionForTesting(connection: first, registered: true)
        await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: second)
        #expect(!client.chunkFraming.isNegotiated)
        await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now)
        #expect(!client.chunkFraming.isNegotiated)
        await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: first)
        #expect(client.chunkFraming.isNegotiated)
        await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: first)
        #expect(client.chunkFraming.isNegotiated)

        // Reset rejects stale connection, then accepts the new connection.
        client.chunkFraming.reset()
        await client.installInboundSessionForTesting(connection: second, registered: true)
        await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: first)
        #expect(!client.chunkFraming.isNegotiated)
        await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: second)
        #expect(client.chunkFraming.isNegotiated)

        // Bad protocol after reset stays off; good protocol still works.
        client.chunkFraming.reset()
        await client.handleIncomingFrame(
            Data(#"{"type":"compact_framing","protocol":2}"#.utf8),
            receivedAt: .now, connection: second)
        #expect(!client.chunkFraming.isNegotiated)
        await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: second)
        #expect(client.chunkFraming.isNegotiated)

        // Teardown (no connection, unregistered) ignores a late grant.
        client.chunkFraming.reset()
        await client.installInboundSessionForTesting(connection: nil, registered: false)
        await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: second)
        #expect(!client.chunkFraming.isNegotiated)
    }

    @Test("opted-out client refuses grants and turns framing back to text after reset")
    func optedOutAndResetEncoding() async throws {
        let optedOut = CoordinatorClient(
            config: fixtureConfig(attested: false), stats: .init(), state: .init(),
            liveAPNsToken: { nil }, compactChunkFramingOptIn: false)
        let connection = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        defer { connection.cancel() }
        await optedOut.installInboundSessionForTesting(connection: connection, registered: true)
        await optedOut.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: connection)
        #expect(!optedOut.chunkFraming.isNegotiated)

        let client = CoordinatorClient(
            config: fixtureConfig(attested: false), stats: .init(), state: .init(),
            liveAPNsToken: { nil }, compactChunkFramingOptIn: true)
        let active = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        defer { active.cancel() }
        await client.installInboundSessionForTesting(connection: active, registered: true)
        let recorder = ChaosFrameRecorder()
        client.chunkBatcher.installSinkForTesting { recorder.append($0) }

        let plain = OutboundMessage.inferenceChunk(
            requestId: "req-plain", data: "hello", encryptedData: nil)
        let encrypted = OutboundMessage.inferenceChunk(
            requestId: "req-enc", data: "héllo 🌍",
            encryptedData: EncryptedPayload(ephemeralPublicKey: "ZXBoZW1lcmFs", ciphertext: "Y2lwaGVydGV4dA=="))

        #expect(client.chunkSender.sendChunk(plain))
        #expect(client.chunkSender.sendChunk(encrypted))
        client.chunkSender.flush()
        let jsonFramesBefore = recorder.snapshot()
        #expect(jsonFramesBefore.count == 2)
        for frame in jsonFramesBefore {
            #expect(frame.first == UInt8(ascii: "{"))
            #expect(ChunkFrameWriter.opcode(for: frame) == .text)
        }

        await client.handleIncomingFrame(Self.grantJSON, receivedAt: .now, connection: active)
        #expect(client.chunkFraming.isNegotiated)
        #expect(client.chunkSender.sendChunk(plain))
        #expect(client.chunkSender.sendChunk(encrypted))
        client.chunkSender.flush()
        let allFrames = recorder.snapshot()
        #expect(allFrames.count == 4)
        guard allFrames.count == 4 else { return }
        let binaryPlain = allFrames[2]
        let binaryEncrypted = allFrames[3]
        #expect(ChunkFrameWriter.opcode(for: binaryPlain) == .binary)
        #expect(ChunkFrameWriter.opcode(for: binaryEncrypted) == .binary)
        let expectedBinaryPlain = try CompactChunkFraming.encode(
            ProviderMessage.InferenceResponseChunk(requestId: "req-plain", data: "hello", encryptedData: nil))
        let expectedBinaryEncrypted = try CompactChunkFraming.encode(
            ProviderMessage.InferenceResponseChunk(
                requestId: "req-enc", data: "héllo 🌍",
                encryptedData: EncryptedPayload(
                    ephemeralPublicKey: "ZXBoZW1lcmFs", ciphertext: "Y2lwaGVydGV4dA==")))
        #expect(binaryPlain == expectedBinaryPlain)
        #expect(binaryEncrypted == expectedBinaryEncrypted)
        guard case .inferenceResponseChunk(let jsonPlain) =
            try ProviderProtocolCodec.decodeProviderMessage(from: jsonFramesBefore[0]),
              case .inferenceResponseChunk(let jsonEncrypted) =
            try ProviderProtocolCodec.decodeProviderMessage(from: jsonFramesBefore[1]) else {
            Issue.record("expected JSON inference_response_chunk frames")
            return
        }
        #expect(try CompactChunkFraming.decode(binaryPlain) == jsonPlain)
        #expect(try CompactChunkFraming.decode(binaryEncrypted) == jsonEncrypted)

        client.chunkFraming.reset()
        #expect(!client.chunkFraming.isNegotiated)
        #expect(client.chunkSender.sendChunk(plain))
        #expect(client.chunkSender.sendChunk(encrypted))
        client.chunkSender.flush()
        let afterReset = recorder.snapshot()
        #expect(afterReset.count == 6)
        guard afterReset.count == 6 else { return }
        #expect(Array(afterReset[4...5]) == jsonFramesBefore)
        #expect(afterReset[4].first == UInt8(ascii: "{"))
        #expect(ChunkFrameWriter.opcode(for: afterReset[4]) == .text)
    }
}

private final class ChaosFrameRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []

    func append(_ batch: [Data]) {
        lock.lock()
        defer { lock.unlock() }
        frames.append(contentsOf: batch)
    }

    func snapshot() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}
