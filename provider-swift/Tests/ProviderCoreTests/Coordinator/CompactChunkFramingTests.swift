import Foundation
import Network
import Testing
@testable import ProviderCore

@Suite("CompactChunkFramingTests", .serialized)
struct CompactChunkFramingTests {
    private static let environmentKey = "DARKBLOOM_COMPACT_FRAMING"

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

    // MARK: - Provider opt-in

    @Test("provider opt-in reads only DARKBLOOM_COMPACT_FRAMING=1")
    func providerOptInReadsFlag() {
        #expect(!CompactChunkFraming.providerOptIn(environment: [:]))
        #expect(!CompactChunkFraming.providerOptIn(environment: [Self.environmentKey: "0"]))
        #expect(!CompactChunkFraming.providerOptIn(environment: [Self.environmentKey: "true"]))
        #expect(CompactChunkFraming.providerOptIn(environment: [Self.environmentKey: "1"]))
        #expect(CompactChunkFraming.offeredProtocol(environment: [:]) == nil)
        #expect(CompactChunkFraming.offeredProtocol(environment: [Self.environmentKey: "0"]) == nil)
        #expect(CompactChunkFraming.offeredProtocol(environment: [Self.environmentKey: "1"]) == 1)
        #expect(CompactChunkFraming.protocolVersion == 1)
    }

    @Test("provider opt-in reaches the installed launchd service")
    func providerOptInReachesInstalledService() {
        let key = Self.environmentKey
        #expect(CompactChunkFraming.providerEnvironmentKey == key)
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["1", "0", "on", "off"] {
            #expect(
                LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key]
                    == value, "\(key)=\(value)")
        }
    }

    // MARK: - Register field

    @Test("register JSON omits chunk_framing_protocol when off and includes 1 when opted in")
    func registerFramingField() throws {
        let attested = fixtureConfig(attested: true)
        let offData = try CoordinatorClientCodec.encodeRegistration(from: attested, environment: [:])
        #expect(try jsonObject(offData)["chunk_framing_protocol"] == nil)

        let onData = try CoordinatorClientCodec.encodeRegistration(
            from: attested, environment: [Self.environmentKey: "1"])
        let onObject = try jsonObject(onData)
        #expect(onObject["chunk_framing_protocol"] as? Int == 1)
        guard case .register(let decoded) = try ProviderProtocolCodec.decodeProviderMessage(from: onData) else {
            Issue.record("expected register message")
            return
        }
        #expect(decoded.chunkFramingProtocol == 1)

        // Unattested (plain Codable) register path mirrors the raw-attestation one.
        let unattested = fixtureConfig(attested: false)
        let onMessage = CoordinatorClientCodec.registrationMessage(
            from: unattested, environment: [Self.environmentKey: "1"])
        guard case .register(let onRegister) = onMessage else {
            Issue.record("expected register message")
            return
        }
        #expect(onRegister.chunkFramingProtocol == 1)
        let unattestedData = try ProviderProtocolCodec.encodeProviderMessage(onMessage)
        #expect(try jsonObject(unattestedData)["chunk_framing_protocol"] as? Int == 1)
        guard case .register(let roundTripped) = try ProviderProtocolCodec.decodeProviderMessage(from: unattestedData) else {
            Issue.record("expected register message")
            return
        }
        #expect(roundTripped.chunkFramingProtocol == 1)

        let offMessage = CoordinatorClientCodec.registrationMessage(from: unattested, environment: [:])
        guard case .register(let offRegister) = offMessage else {
            Issue.record("expected register message")
            return
        }
        #expect(offRegister.chunkFramingProtocol == nil)
        let unattestedOffData = try ProviderProtocolCodec.encodeProviderMessage(offMessage)
        #expect(try jsonObject(unattestedOffData)["chunk_framing_protocol"] == nil)
    }

    // MARK: - Coordinator grant

    @Test("compact_framing coordinator message decodes and encodes")
    func compactFramingMessageDecode() throws {
        let decoded = try ProviderProtocolCodec.decodeCoordinatorMessage(
            from: #"{"type":"compact_framing","protocol":1}"#)
        #expect(decoded == .compactFraming(CoordinatorMessage.CompactFraming(protocolVersion: 1)))

        let encoded = try ProviderProtocolCodec.encodeCoordinatorMessage(decoded)
        let object = try jsonObject(encoded)
        #expect(object["type"] as? String == "compact_framing")
        #expect(object["protocol"] as? Int == 1)
        #expect(Set(object.keys) == ["type", "protocol"])
    }

    @Test("negotiation state honors grants only when opted in and resets per connection")
    func negotiationState() {
        let optedIn = CompactFramingNegotiation(providerOptIn: true)
        #expect(!optedIn.isNegotiated)
        #expect(!optedIn.negotiate(protocolVersion: 0))
        #expect(!optedIn.isNegotiated)
        #expect(optedIn.negotiate(protocolVersion: 1))
        #expect(optedIn.isNegotiated)
        optedIn.reset()
        #expect(!optedIn.isNegotiated)

        let optedOut = CompactFramingNegotiation(providerOptIn: false)
        #expect(!optedOut.negotiate(protocolVersion: 1))
        #expect(!optedOut.isNegotiated)
    }

    @Test("coordinator grant enables framing on a live client and reset returns to JSON")
    func inboundGrantAndReset() async throws {
        let client = CoordinatorClient(
            config: fixtureConfig(attested: false), stats: .init(), state: .init(),
            liveAPNsToken: { nil }, compactChunkFramingOptIn: true)
        let recorder = CompactFrameRecorder()
        client.chunkBatcher.installSinkForTesting { recorder.append($0) }
        let outbound = OutboundMessage.inferenceChunk(
            requestId: "req-1", data: "hello", encryptedData: nil)

        #expect(client.chunkSender.sendChunk(outbound))
        client.chunkSender.flush()

        await client.handleIncomingFrame(
            Data(#"{"type":"compact_framing","protocol":1}"#.utf8), receivedAt: .now)
        #expect(client.chunkFraming.isNegotiated)
        #expect(client.chunkSender.sendChunk(outbound))
        client.chunkSender.flush()

        client.chunkFraming.reset()
        #expect(!client.chunkFraming.isNegotiated)
        #expect(client.chunkSender.sendChunk(outbound))
        client.chunkSender.flush()

        let frames = recorder.snapshot()
        #expect(frames.count == 3)
        guard frames.count == 3 else { return }
        #expect(frames[0].first == UInt8(ascii: "{"))
        #expect(CompactChunkFraming.isCompactChunkFrame(frames[1]))
        #expect(ChunkFrameWriter.opcode(for: frames[0]) == .text)
        #expect(ChunkFrameWriter.opcode(for: frames[1]) == .binary)
        #expect(frames[2] == frames[0])

        guard case .inferenceResponseChunk(let jsonChunk) =
            try ProviderProtocolCodec.decodeProviderMessage(from: frames[0]) else {
            Issue.record("expected JSON inference_response_chunk")
            return
        }
        #expect(try CompactChunkFraming.decode(frames[1]) == jsonChunk)

        // An opted-out client ignores the grant and stays on JSON.
        let optedOut = CoordinatorClient(
            config: fixtureConfig(attested: false), stats: .init(), state: .init(),
            liveAPNsToken: { nil }, compactChunkFramingOptIn: false)
        await optedOut.handleIncomingFrame(
            Data(#"{"type":"compact_framing","protocol":1}"#.utf8), receivedAt: .now)
        #expect(!optedOut.chunkFraming.isNegotiated)
    }

    // MARK: - Binary frame codec

    @Test("binary chunk frame round-trips and matches JSON chunk semantics")
    func binaryChunkRoundTrip() throws {
        let encrypted = EncryptedPayload(
            ephemeralPublicKey: "ZXBoZW1lcmFs", ciphertext: "Y2lwaGVydGV4dA==")
        let chunk = ProviderMessage.InferenceResponseChunk(
            requestId: "req-123", data: "héllo 🌍", encryptedData: encrypted)
        let bytes = CompactChunkFraming.encode(chunk)
        #expect(Array(bytes.prefix(3)) == [0xDA, 0x01, 0x01])
        #expect(CompactChunkFraming.isCompactChunkFrame(bytes))
        #expect(try CompactChunkFraming.decode(bytes) == chunk)

        let jsonData = try ProviderProtocolCodec.encodeProviderMessage(.inferenceResponseChunk(chunk))
        guard case .inferenceResponseChunk(let fromJSON) =
            try ProviderProtocolCodec.decodeProviderMessage(from: jsonData) else {
            Issue.record("expected JSON inference_response_chunk")
            return
        }
        #expect(try CompactChunkFraming.decode(bytes) == fromJSON)

        let outbound = OutboundMessage.inferenceChunk(
            requestId: "req-123", data: "héllo 🌍", encryptedData: encrypted)
        let jsonFrame = try CoordinatorClientCodec.encodeOutboundMessage(outbound)
        #expect(jsonFrame.first == UInt8(ascii: "{"))
        #expect(!CompactChunkFraming.isCompactChunkFrame(jsonFrame))
        #expect(ChunkFrameWriter.opcode(for: jsonFrame) == .text)
        let binaryFrame = try CoordinatorClientCodec.encodeOutboundMessage(
            outbound, compactChunkFraming: true)
        #expect(binaryFrame == bytes)
        #expect(ChunkFrameWriter.opcode(for: binaryFrame) == .binary)

        // Empty data and absent encrypted_data.
        let plain = ProviderMessage.InferenceResponseChunk(
            requestId: "r", data: "", encryptedData: nil)
        let plainBytes = CompactChunkFraming.encode(plain)
        #expect(plainBytes == Data([0xDA, 0x01, 0x01, 0x01, 0x72, 0x00, 0x00, 0x00]))
        #expect(try CompactChunkFraming.decode(plainBytes) == plain)

        // Multi-byte uvarint lengths use Go binary.PutUvarint encoding.
        let long = ProviderMessage.InferenceResponseChunk(
            requestId: String(repeating: "q", count: 200),
            data: String(repeating: "a", count: 300),
            encryptedData: nil)
        let longBytes = CompactChunkFraming.encode(long)
        #expect(Array(longBytes[3..<5]) == [0xC8, 0x01])
        #expect(try CompactChunkFraming.decode(longBytes) == long)
    }

    @Test("malformed binary chunk frames are rejected")
    func malformedBinaryFramesRejected() throws {
        func error(_ bytes: [UInt8]) -> CompactChunkFraming.DecodeError? {
            do {
                _ = try CompactChunkFraming.decode(Data(bytes))
                return nil
            } catch let error as CompactChunkFraming.DecodeError {
                return error
            } catch {
                Issue.record("unexpected error type: \(error)")
                return nil
            }
        }

        #expect(error([]) == .truncatedHeader)
        #expect(error([0x00]) == .invalidMagic(0x00))
        #expect(error([0xDA]) == .truncatedHeader)
        #expect(error([0xDA, 0x02]) == .unsupportedVersion(0x02))
        #expect(error([0xDA, 0x01]) == .truncatedHeader)
        #expect(error([0xDA, 0x01, 0x02]) == .unsupportedFrameType(0x02))
        #expect(error([0xDA, 0x01, 0x01]) == .truncatedField)
        #expect(error([0xDA, 0x01, 0x01, 0x80]) == .truncatedField)
        #expect(error([0xDA, 0x01, 0x01, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80]) == .malformedVarint)
        #expect(error([0xDA, 0x01, 0x01, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02]) == .malformedVarint)
        // 10-byte varint with bit 63 set overflows Int.
        #expect(error([0xDA, 0x01, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]) == .malformedVarint)
        #expect(error([0xDA, 0x01, 0x01, 0x05, 0x61, 0x62]) == .truncatedField)
        #expect(error([0xDA, 0x01, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]) == .truncatedField)
        #expect(error([0xDA, 0x01, 0x01, 0x01, 0xFF, 0x00, 0x00, 0x00]) == .invalidUTF8)
        #expect(error([0xDA, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00]) == .trailingBytes(1))
        #expect(error([0xDA, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00]) == nil)
    }

    // MARK: - Warm path

    @Test("connection parameters enable TCP noDelay and keepalive cadence")
    func connectionParametersTCPOptions() throws {
        let url = try #require(URL(string: "ws://127.0.0.1:9/v1/providers/ws"))
        let params = CoordinatorClient.connectionParameters(for: url)
        let tcp = try #require(params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        #expect(tcp.noDelay)
        #expect(tcp.enableKeepalive)
        #expect(tcp.keepaliveIdle == 30)
        #expect(tcp.keepaliveInterval == 10)
        #expect(tcp.keepaliveCount == 3)
        #expect(CoordinatorTCPKeepAlive.idleSeconds == 30)
        #expect(CoordinatorTCPKeepAlive.intervalSeconds == 10)
        #expect(CoordinatorTCPKeepAlive.count == 3)
    }
}

private final class CompactFrameRecorder: @unchecked Sendable {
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
