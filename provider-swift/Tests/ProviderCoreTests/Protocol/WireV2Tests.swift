import CryptoKit
import Foundation
import Network
import Testing

@testable import ProviderCore

/// Cross-language conformance against `wire_v2_vectors.json`, shared byte for
/// byte with the Go coordinator (`coordinator/tests/protocol/testdata/`).
private struct WireV2Fixture: Decodable {
    var sessionIdHex: String
    var sharedKeyHex: String
    var requestId: String
    var secondRequestId: String
    var requestKeyHex: String
    var requestKeySecondHex: String
    var noncePrefixHex: String
    var frameMacKeyEpoch0Hex: String
    var frameMacKeyEpoch1Hex: String
    var transcriptHex: String
    var chunkCiphertextHex: String
    var chunk2CiphertextHex: String
    var chunkPlaintextUtf8: String
    var chunk2PlaintextUtf8: String
    var sealedFrameSeq0Hex: String
    var sealedFrameSeq1Hex: String
    var sealedFrameLen: Int
    var protocolVersion: Int
    var keyId: String
    var issuedAtMs: Int64
    var providerStaticPublicKeyHex: String
    var providerSessionPublicKeyHex: String
    var coordinatorSessionPublicKeyHex: String
}

private func wireV2Data(_ hex: String) -> Data {
    var data = Data()
    data.reserveCapacity(hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        data.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return data
}

private func wireV2Hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

private func loadWireV2Fixture() throws -> WireV2Fixture {
    let url = try #require(Bundle.module.url(
        forResource: "wire_v2_vectors", withExtension: "json", subdirectory: "Fixtures/Protocol"))
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(WireV2Fixture.self, from: Data(contentsOf: url))
}

@Suite("Wire v2 protocol")
struct WireV2Tests {
    @Test("derived keys and handshake transcript match the shared Go fixture")
    func derivedKeysMatchFixture() throws {
        let fixture = try loadWireV2Fixture()
        let keys = try WireV2Keys(
            sessionID: wireV2Data(fixture.sessionIdHex),
            shared: wireV2Data(fixture.sharedKeyHex))
        #expect(keys.requestKey(fixture.requestId) == wireV2Data(fixture.requestKeyHex))
        #expect(keys.requestKey(fixture.secondRequestId) == wireV2Data(fixture.requestKeySecondHex))
        #expect(keys.requestNoncePrefix(fixture.requestId) == wireV2Data(fixture.noncePrefixHex))
        #expect(keys.frameMACKey(epoch: 0) == wireV2Data(fixture.frameMacKeyEpoch0Hex))
        #expect(keys.frameMACKey(epoch: 1) == wireV2Data(fixture.frameMacKeyEpoch1Hex))

        let transcript = WireV2.handshakeTranscript(
            sessionID: wireV2Data(fixture.sessionIdHex),
            providerStaticPublicKey: wireV2Data(fixture.providerStaticPublicKeyHex),
            providerSessionPublicKey: wireV2Data(fixture.providerSessionPublicKeyHex),
            coordinatorSessionPublicKey: wireV2Data(fixture.coordinatorSessionPublicKeyHex),
            keyID: fixture.keyId,
            issuedAtMs: fixture.issuedAtMs)
        #expect(transcript == wireV2Data(fixture.transcriptHex))
    }

    @Test("chunk batches encode and decode the exact shared fixture frames")
    func framesMatchFixture() throws {
        let fixture = try loadWireV2Fixture()
        let keys = try WireV2Keys(
            sessionID: wireV2Data(fixture.sessionIdHex),
            shared: wireV2Data(fixture.sharedKeyHex))
        var encoder = WireV2FrameEncoder(keys: keys)
        let frame0 = try encoder.encode([
            .encryptedChunk(requestID: fixture.requestId, ciphertext: wireV2Data(fixture.chunkCiphertextHex)),
            .plaintextChunk(requestID: fixture.secondRequestId, data: Data("héllo ☃".utf8)),
        ])
        #expect(wireV2Hex(frame0) == fixture.sealedFrameSeq0Hex)
        #expect(frame0.count == fixture.sealedFrameLen)
        let frame1 = try encoder.encode([
            .encryptedChunk(requestID: fixture.requestId, ciphertext: wireV2Data(fixture.chunk2CiphertextHex)),
        ])
        #expect(wireV2Hex(frame1) == fixture.sealedFrameSeq1Hex)

        var decoder = WireV2FrameDecoder(keys: keys)
        let records0 = try decoder.decode(wireV2Data(fixture.sealedFrameSeq0Hex))
        #expect(records0.count == 2)
        #expect(records0[0] == .encryptedChunk(
            requestID: fixture.requestId, ciphertext: wireV2Data(fixture.chunkCiphertextHex)))
        #expect(records0[1] == .plaintextChunk(
            requestID: fixture.secondRequestId, data: Data("héllo ☃".utf8)))
        let records1 = try decoder.decode(wireV2Data(fixture.sealedFrameSeq1Hex))
        #expect(records1 == [.encryptedChunk(
            requestID: fixture.requestId, ciphertext: wireV2Data(fixture.chunk2CiphertextHex))])
    }

    @Test("replayed, reordered, tampered and foreign-session frames are refused")
    func strictSequenceAndTamperChecks() throws {
        let fixture = try loadWireV2Fixture()
        let keys = try WireV2Keys(
            sessionID: wireV2Data(fixture.sessionIdHex),
            shared: wireV2Data(fixture.sharedKeyHex))
        var decoder = WireV2FrameDecoder(keys: keys)
        _ = try decoder.decode(wireV2Data(fixture.sealedFrameSeq0Hex))
        #expect(throws: WireV2.WireV2Error.sequenceMismatch(got: 0, want: 1)) {
            _ = try decoder.decode(wireV2Data(fixture.sealedFrameSeq0Hex))
        }
        // A skipped frame does not advance the sequence.
        var gapDecoder = WireV2FrameDecoder(keys: keys)
        #expect(throws: WireV2.WireV2Error.sequenceMismatch(got: 1, want: 0)) {
            _ = try gapDecoder.decode(wireV2Data(fixture.sealedFrameSeq1Hex))
        }
        let afterGap = try gapDecoder.decode(wireV2Data(fixture.sealedFrameSeq0Hex))
        #expect(afterGap.count == 2)
        var tampered = wireV2Data(fixture.sealedFrameSeq1Hex)
        tampered[tampered.count - 1] ^= 0x01
        #expect(throws: WireV2.WireV2Error.frameAuthenticationFailed) {
            _ = try decoder.decode(tampered)
        }
        _ = try decoder.decode(wireV2Data(fixture.sealedFrameSeq1Hex))

        let otherKeys = try WireV2Keys(
            sessionID: wireV2Data("0f0e0d0c0b0a09080706050403020100"),
            shared: wireV2Data(fixture.sharedKeyHex))
        var otherDecoder = WireV2FrameDecoder(keys: otherKeys)
        #expect(throws: WireV2.WireV2Error.sessionIDMismatch) {
            _ = try otherDecoder.decode(wireV2Data(fixture.sealedFrameSeq0Hex))
        }
    }

    @Test("a record-length varint crossing the body edge throws instead of trapping")
    func malformedVarintAtBodyEdgeThrows() throws {
        let keys = try WireV2Keys(
            sessionID: Data(repeating: 0x71, count: 16),
            shared: Data(repeating: 0x72, count: 32))
        // Build a valid-MAC frame whose last body byte is an unterminated
        // payload-length varint. The first MAC byte always has its high bit
        // clear, so the old reader consumed it as the varint's terminator,
        // advanced past bodyEnd, and trapped converting the negative
        // remainder to UInt64.
        var malformed: Data?
        for pad in 0..<256 {
            var frame = Data([WireV2.magic, WireV2.version, WireV2.chunkBatchFrameType, 0x00])
            frame.append(keys.sessionID)
            frame.append(Data(repeating: 0, count: 8))
            frame.append(Data(repeating: 0, count: 4))
            frame.append(contentsOf: [
                0x01,           // one record
                0x02,           // plaintext chunk
                0x01, UInt8(pad), // request_id of length 1
                0x80,           // payload length varint, no terminator in body
            ])
            let mac = WireV2FrameEncoder.mac(key: keys.frameMACKey(epoch: 0), data: frame)
            guard let first = mac.first, first & 0x80 == 0 else { continue }
            frame.append(mac)
            malformed = frame
            break
        }
        let frame = try #require(malformed)
        var decoder = WireV2FrameDecoder(keys: keys)
        do {
            _ = try decoder.decode(frame)
            Issue.record("malformed record-length varint decoded")
        } catch let error as WireV2.WireV2Error {
            #expect(error == .malformedVarint || error == .truncatedRecord(0))
        }
        #expect(decoder.sequence == 0)
    }

    @Test("frame MAC keys rotate by epoch without a round trip")
    func epochRotation() throws {
        let keys = try WireV2Keys(
            sessionID: Data(repeating: 0x42, count: WireV2.sessionIDLength),
            shared: Data(repeating: 0x24, count: 32))
        var encoder = WireV2FrameEncoder(keys: keys, epochFrames: 2)
        var decoder = WireV2FrameDecoder(keys: keys, epochFrames: 2)
        let record = WireV2Record.plaintextChunk(requestID: "req", data: Data("x".utf8))
        for index in 0..<4 {
            let frame = try encoder.encode([record])
            let bytes = [UInt8](frame)
            let epoch = bytes[28..<32].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            #expect(epoch == UInt32(index / 2))
            let decoded = try decoder.decode(frame)
            #expect(decoded == [record])
        }
        #expect(encoder.sequence == 4)
        #expect(decoder.sequence == 4)
    }

    @Test("sealed response frames match the shared fixture raw boxes")
    func sealedFramesMatchFixture() throws {
        let fixture = try loadWireV2Fixture()
        let keys = try WireV2Keys(
            sessionID: wireV2Data(fixture.sessionIdHex),
            shared: wireV2Data(fixture.sharedKeyHex))
        let material = keys.requestMaterial(fixture.requestId)
        let sealer = ResponseFrameSealer(
            keyPair: NodeKeyPair.generate(),
            sharedKey: material.key,
            prefix: [UInt8](material.prefix))
        #expect(sealer.prefix == [UInt8](wireV2Data(fixture.noncePrefixHex)))
        let first = try sealer.sealFrameRaw(Data(fixture.chunkPlaintextUtf8.utf8))
        #expect(wireV2Hex(first) == fixture.chunkCiphertextHex)
        let second = try sealer.sealFrameRaw(Data(fixture.chunk2PlaintextUtf8.utf8))
        #expect(wireV2Hex(second) == fixture.chunk2CiphertextHex)
        #expect(sealer.framesSealed == 2)
        #expect(first.prefix(WireV2.nonceSize) == wireV2Data(fixture.noncePrefixHex) + Data(repeating: 0, count: 8))
    }

    @Test("verified grant installs the session; invalid or stale grants are refused")
    func handshakeAcceptAndRefusals() throws {
        let fixture = try loadWireV2Fixture()
        let signingKey = Curve25519.Signing.PrivateKey()
        let verifier = CoordinatorRequestVerifier(keys: [signingKey.publicKey], requireSignature: true)
        let keyID = CoordinatorRequestJWS.keyID(of: signingKey.publicKey)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let issuedAtMs: Int64 = 1_700_000_000_000
        let sessionID = wireV2Data(fixture.sessionIdHex)
        let handshakeKey = NodeKeyPair.generate()
        let coordinatorKey = NodeKeyPair.generate()
        let providerStatic = NodeKeyPair.generate()
        let handshake = try WireV2Handshake(keyPair: handshakeKey, sessionID: sessionID)
        let transcript = WireV2.handshakeTranscript(
            sessionID: sessionID,
            providerStaticPublicKey: providerStatic.publicKeyBytes,
            providerSessionPublicKey: handshakeKey.publicKeyBytes,
            coordinatorSessionPublicKey: coordinatorKey.publicKeyBytes,
            keyID: keyID,
            issuedAtMs: issuedAtMs)
        let signature = try signingKey.signature(for: transcript)
        let grant = WireV2Grant(
            protocolVersion: fixture.protocolVersion,
            sessionID: sessionID.base64EncodedString(),
            coordinatorPublicKey: coordinatorKey.publicKeyBase64,
            keyID: keyID,
            issuedAtMs: issuedAtMs,
            signature: signature.base64EncodedString())
        let keys = try handshake.accept(
            grant: grant,
            providerStaticPublicKeyBase64: providerStatic.publicKeyBase64,
            verifier: verifier,
            now: now)
        let shared = try handshakeKey.precomputeSharedKey(
            recipientPublicKey: coordinatorKey.publicKeyBytes)
        let expectedKeys = try WireV2Keys(sessionID: sessionID, shared: shared)
        #expect(keys == expectedKeys)

        var badSignature = grant
        badSignature.signature = Data(repeating: 0, count: 64).base64EncodedString()
        #expect(throws: WireV2Handshake.Refusal.badSignature) {
            _ = try handshake.accept(
                grant: badSignature, providerStaticPublicKeyBase64: providerStatic.publicKeyBase64,
                verifier: verifier, now: now)
        }
        var stale = grant
        stale.issuedAtMs = issuedAtMs - 301_000
        #expect(throws: WireV2Handshake.Refusal.stale) {
            _ = try handshake.accept(
                grant: stale, providerStaticPublicKeyBase64: providerStatic.publicKeyBase64,
                verifier: verifier, now: now)
        }
        #expect(throws: WireV2Handshake.Refusal.sessionIDMismatch) {
            var otherSession = grant
            otherSession.sessionID = Data(repeating: 0x55, count: 16).base64EncodedString()
            _ = try handshake.accept(
                grant: otherSession, providerStaticPublicKeyBase64: providerStatic.publicKeyBase64,
                verifier: verifier, now: now)
        }
        #expect(throws: WireV2Handshake.Refusal.unknownKey) {
            _ = try handshake.accept(
                grant: grant, providerStaticPublicKeyBase64: providerStatic.publicKeyBase64,
                verifier: .none, now: now)
        }
    }

    @Test("v2 is default on with =0 rollback and a connection reset clears the session")
    func optInAndReset() throws {
        #expect(WireV2.offeredProtocol(optIn: false, environment: [:]) == nil)
        #expect(WireV2.offeredProtocol(optIn: true, environment: [:]) == 2)
        #expect(WireV2.providerOptIn(environment: [:]) == true)
        #expect(WireV2.providerOptIn(environment: ["DARKBLOOM_WIRE_V2": "1"]) == true)
        #expect(WireV2.providerOptIn(environment: ["DARKBLOOM_WIRE_V2": "0"]) == false)
        #expect(WireV2.providerOptIn(environment: ["DARKBLOOM_WIRE_V2": "off"]) == false)
        let keys = try WireV2Keys(
            sessionID: Data(repeating: 0x11, count: 16),
            shared: Data(repeating: 0x22, count: 32))
        let state = WireV2NegotiationState(providerOptIn: true)
        #expect(!state.isActive)
        #expect(state.encodeBatch([.plaintextChunk(requestID: "r", data: Data("a".utf8))]) == nil)
        #expect(state.install(keys: keys))
        #expect(state.isActive)
        #expect(state.responseContext(for: "r") != nil)
        let first = try #require(state.encodeBatch([.plaintextChunk(requestID: "r", data: Data("a".utf8))]))
        let firstFrame = try #require(first.first)
        #expect(firstFrame.first == WireV2.magic)
        state.reset()
        #expect(!state.isActive)
        #expect(state.responseContext(for: "r") == nil)
        #expect(state.install(keys: keys))
        let fresh = try #require(state.encodeBatch([.plaintextChunk(requestID: "r", data: Data("a".utf8))]))
        let freshFrame = try #require(fresh.first)
        #expect(freshFrame == firstFrame, "a reset session restarts at seq 0")

        let off = WireV2NegotiationState(providerOptIn: false)
        #expect(!off.install(keys: keys))
        #expect(!off.isActive)
    }
}

@Suite("Wire v2 chunk path", .serialized)
struct WireV2ChunkPathTests {
    @Test("batcher groups consecutive v2 records into one batch frame")
    func batcherGroupsV2Records() throws {
        let keys = try WireV2Keys(
            sessionID: Data(repeating: 0x33, count: 16),
            shared: Data(repeating: 0x44, count: 32))
        let state = WireV2NegotiationState(providerOptIn: true)
        #expect(state.install(keys: keys))
        let batcher = ChunkBatcher(v2Encoder: { state.encodeBatch($0) })
        let connection = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        defer { connection.cancel() }
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let recorder = WireV2FrameRecorder()
        let firstDelivery = WireV2FirstDeliveryFlag()
        batcher.bind(connection: connection) { frames in
            if firstDelivery.take() {
                entered.signal()
                gate.wait()
                return
            }
            recorder.append(frames)
            done.signal()
        }
        batcher.flush()
        batcher.enqueue(Data([0x7B]))
        #expect(entered.wait(timeout: .now() + .seconds(10)) == .success)
        let ciphertext = Data(repeating: 0xAA, count: 48)
        batcher.enqueueV2Record(.encryptedChunk(requestID: "req-1", ciphertext: ciphertext))
        batcher.enqueueV2Record(.encryptedChunk(requestID: "req-2", ciphertext: ciphertext))
        gate.signal()
        #expect(done.wait(timeout: .now() + .seconds(10)) == .success)
        let frames = recorder.snapshot()
        #expect(frames.count == 1)
        var decoder = WireV2FrameDecoder(keys: keys)
        let records = try decoder.decode(frames[0])
        #expect(records == [
            .encryptedChunk(requestID: "req-1", ciphertext: ciphertext),
            .encryptedChunk(requestID: "req-2", ciphertext: ciphertext),
        ])
    }

    @Test("ChunkSender emits raw v2 records only when a session is active")
    func chunkSenderInterceptsRawChunks() throws {
        let keys = try WireV2Keys(
            sessionID: Data(repeating: 0x55, count: 16),
            shared: Data(repeating: 0x66, count: 32))
        let state = WireV2NegotiationState(providerOptIn: true)
        let batcher = ChunkBatcher(v2Encoder: { state.encodeBatch($0) })
        let connection = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        defer { connection.cancel() }
        let recorder = WireV2FrameRecorder()
        let legacy = Data("{\"type\":\"legacy\"}".utf8)
        let legacyCalls = WireV2CallCounter()
        batcher.bind(connection: connection) { recorder.append($0) }
        batcher.flush()
        let sender = ChunkSender(batcher: batcher, encode: { _ in
            legacyCalls.increment()
            return legacy
        }, wireV2: state)
        let ciphertext = Data(repeating: 0xBB, count: 48)
        let blindPayload = EncryptedPayload(
            ephemeralPublicKey: Data(repeating: 0x01, count: 32).base64EncodedString(),
            ciphertext: Data(repeating: 0xCC, count: 48).base64EncodedString())
        #expect(sender.sendChunk(.inferenceChunkRaw(
            requestId: "req-v2", ciphertext: ciphertext, publicKeyBase64: "ignored")))
        #expect(state.install(keys: keys))
        #expect(sender.sendChunk(.inferenceChunkRaw(
            requestId: "req-v2", ciphertext: ciphertext, publicKeyBase64: "ignored")))
        // A blind or otherwise legacy chunk keeps the JSON path on an active
        // v2 connection so the coordinator opens it with the per-request key.
        #expect(sender.sendChunk(.inferenceChunk(
            requestId: "blind-1", data: "", encryptedData: blindPayload)))
        sender.flush()
        #expect(legacyCalls.value() == 2, "legacy chunks must stay on the legacy encoder")
        let frames = recorder.snapshot()
        #expect(frames.count == 3)
        #expect(frames[0] == legacy)
        #expect(frames[2] == legacy)
        var decoder = WireV2FrameDecoder(keys: keys)
        let decoded = try decoder.decode(frames[1])
        #expect(decoded == [
            .encryptedChunk(requestID: "req-v2", ciphertext: ciphertext),
        ])
    }
}

private final class WireV2FirstDeliveryFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = true

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let value = pending
        pending = false
        return value
    }
}

private final class WireV2CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func value() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class WireV2FrameRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []

    func append(_ newFrames: [Data]) {
        lock.lock()
        defer { lock.unlock() }
        frames.append(contentsOf: newFrames)
    }

    func snapshot() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}
