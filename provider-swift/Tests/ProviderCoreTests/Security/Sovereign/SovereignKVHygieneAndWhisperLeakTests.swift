#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import ProviderCore

@Suite("ZTEP v0 KV Hygiene, Whisper Leak & Canonical Posture Vector")
struct SovereignKVHygieneAndWhisperLeakTests {
    // MARK: - Parallel AES-256-GCM Idle KV Parking

    @Test func idleKVParkResumeRoundTripsMultiChunkAndZeroesPlaintext() throws {
        let key = SovereignIdleKVParker.generateEphemeralKey()
        let original = Data((0..<(200 * 1024)).map { UInt8(($0 &* 17 &+ 3) & 0xFF) })
        var working = original

        let parked = try SovereignIdleKVParker.park(
            plaintext: &working,
            slotID: "slot-qwen35-9b",
            sessionID: "session-abc123",
            key: key,
            chunkSizeBytes: 64 * 1024
        )

        #expect(working.isEmpty)
        #expect(parked.encryptedChunks.count == 4)
        #expect(parked.plaintextByteCount == original.count)
        #expect(parked.encryptedChunks[0].prefix(64) != original.prefix(64))

        let resumed = try SovereignIdleKVParker.resume(parked: parked, key: key)
        #expect(resumed == original)
    }

    @Test func idleKVParkHandlesNonZeroStartIndexDataSlice() throws {
        let key = SovereignIdleKVParker.generateEphemeralKey()
        let backing = Data((0..<4096).map { UInt8($0 & 0xFF) })
        let slice = backing.dropFirst(137)
        #expect(slice.startIndex == 137)
        let expected = Data(slice)

        var workingSlice = slice
        let parked = try SovereignIdleKVParker.park(
            plaintext: &workingSlice,
            slotID: "slot-slice",
            sessionID: "session-slice",
            key: key,
            chunkSizeBytes: 512
        )
        let resumed = try SovereignIdleKVParker.resume(parked: parked, key: key)
        #expect(resumed == expected)
    }

    @Test func idleKVParkBufferZeroesRawMemoryInPlace() throws {
        let key = SovereignIdleKVParker.generateEphemeralKey()
        var bytes = [UInt8](repeating: 0xDE, count: 8192)
        let parked = try bytes.withUnsafeMutableBytes { raw in
            try SovereignIdleKVParker.park(
                buffer: raw,
                slotID: "slot-raw",
                sessionID: "session-raw",
                key: key,
                chunkSizeBytes: 4096
            )
        }
        #expect(bytes.allSatisfy { $0 == 0 }, "Source KV buffer must be zeroed in-place via memset_s")
        let resumed = try SovereignIdleKVParker.resume(parked: parked, key: key)
        #expect(resumed == Data(repeating: 0xDE, count: 8192))
    }

    @Test func idleKVResumeFailsClosedOnWrongKeyTamperOrSessionMismatch() throws {
        let key = SovereignIdleKVParker.generateEphemeralKey()
        let wrongKey = SovereignIdleKVParker.generateEphemeralKey()
        var plain = Data("KV_TENSOR_SECRET_DATA_0123456789".utf8)
        let parked = try SovereignIdleKVParker.park(
            plaintext: &plain,
            slotID: "slot-1",
            sessionID: "session-A",
            key: key,
            chunkSizeBytes: 16
        )

        #expect(throws: (any Error).self) {
            try SovereignIdleKVParker.resume(parked: parked, key: wrongKey)
        }

        let wrongSession = ParkedKVBlock(
            slotID: parked.slotID,
            sessionID: "session-B",
            plaintextByteCount: parked.plaintextByteCount,
            chunkSizeBytes: parked.chunkSizeBytes,
            baseNonce: parked.baseNonce,
            encryptedChunks: parked.encryptedChunks
        )
        #expect(throws: (any Error).self) {
            try SovereignIdleKVParker.resume(parked: wrongSession, key: key)
        }

        var tamperedChunks = parked.encryptedChunks
        tamperedChunks[0][0] ^= 0x80
        let tampered = ParkedKVBlock(
            slotID: parked.slotID,
            sessionID: parked.sessionID,
            plaintextByteCount: parked.plaintextByteCount,
            chunkSizeBytes: parked.chunkSizeBytes,
            baseNonce: parked.baseNonce,
            encryptedChunks: tamperedChunks
        )
        #expect(throws: (any Error).self) {
            try SovereignIdleKVParker.resume(parked: tampered, key: key)
        }
    }

    // MARK: - OpenRouter-Safe Whisper Leak Padding, Cover Traffic & Serialized Coalescer

    @Test func whisperLeakSSETransparentStreamParsesLosslesslyForUnupgradedOpenRouterClients() throws {
        let emitted = LockedFrameCollector()
        let coalescer = WhisperLeakTickCoalescer(
            config: .sovereignDefault,
            autoScheduleTimer: false,
            onEmit: { frame in emitted.append(frame) }
        )

        let jsonPayloads = [
            #"{"id":"chatcmpl-1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}"#,
            #"{"id":"chatcmpl-1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"Hello, world!"},"finish_reason":null}]}"#,
            #"{"id":"chatcmpl-1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":" Answer is 42."},"finish_reason":"stop"}]}"#,
        ]

        #expect(try coalescer.tick()) // 256 B cover-traffic SSE comment heartbeat
        for payload in jsonPayloads {
            try coalescer.enqueue(Data("data: \(payload)\n\n".utf8))
        }
        #expect(try coalescer.tick())
        #expect(try coalescer.tick())
        try coalescer.enqueue(Data("data: [DONE]\n\n".utf8))
        #expect(try coalescer.flush())

        try coalescer.enqueue(Data("data: dropped\n\n".utf8))
        coalescer.stop()
        #expect(coalescer.pendingFrameCount == 0)

        let wireFrames = emitted.snapshot()
        #expect(wireFrames.count == 4)
        for wf in wireFrames {
            #expect(wf.count >= 256)
            #expect(wf.count % 256 == 0)
        }

        let combinedStream = wireFrames.reduce(into: Data()) { $0.append($1) }
        let extractedDataLines = WhisperLeakPadder.extractSSEDataLines(from: combinedStream)
        #expect(extractedDataLines == jsonPayloads + ["[DONE]"])

        for payload in extractedDataLines.dropLast() {
            let obj = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            #expect(obj?["id"] as? String == "chatcmpl-1")
        }
    }

    @Test func whisperLeakNegotiatedBinaryV1RoundTripsAndRejectsNonZeroPadding() throws {
        let emitted = LockedFrameCollector()
        let coalescer = WhisperLeakTickCoalescer(
            config: .binaryNegotiatedV1,
            autoScheduleTimer: false,
            onEmit: { frame in emitted.append(frame) }
        )

        let frames = [
            Data("data: {\"delta\":\"a\"}\n\n".utf8),
            Data(String(repeating: "x", count: 248).utf8),
            Data(String(repeating: "y", count: 249).utf8),
        ]
        #expect(try coalescer.tick())
        for f in frames { try coalescer.enqueue(f) }
        #expect(try coalescer.flush())
        coalescer.stop()

        let wire = emitted.snapshot()
        #expect(wire.count == 2)
        for w in wire { #expect(w.count % 256 == 0) }
        #expect(try WhisperLeakPadder.unpadFrames(wire[0], bucketSizeBytes: 256).isEmpty)
        #expect(try WhisperLeakPadder.unpadFrames(wire[1], bucketSizeBytes: 256) == frames)

        var tampered = try WhisperLeakPadder.pad(Data("token".utf8), bucketSizeBytes: 256)
        tampered[tampered.count - 1] = 0x01
        #expect(throws: WhisperLeakPaddingError.nonZeroPaddingBytes) {
            try WhisperLeakPadder.unpad(tampered, bucketSizeBytes: 256)
        }
    }

    // MARK: - Canonical Posture Vector, Length-Prefixed Hash & App Attest Binding

    @Test func sovereignPostureVectorHonestBooleansLengthPrefixedHashAndRegisterAckRoundTrip() async throws {
        let policy = SovereignServingModeTests.makePassingPolicy()
        let preAckVector = SovereignPostureVector.from(
            policy: policy,
            sovereignWireNegotiated: false,
            whisperLeakNegotiatedActive: false,
            osBuild: "26A428",
            capturedAt: Date(timeIntervalSince1970: 1_796_190_000)
        )
        #expect(preAckVector.isHostPostureAdmissible)
        #expect(!preAckVector.isAdmissibleForSovereignTier)
        #expect(preAckVector.coordinatorJwsRequired == false)
        #expect(preAckVector.jwsVerifiedBeforeEcdh == false)
        #expect(preAckVector.sealedCacheMetadataMode == "unnegotiated")
        #expect(preAckVector.whisperLeakPaddingEnabled == false)

        let vector = SovereignPostureVector.from(
            policy: policy,
            sovereignWireNegotiated: true,
            whisperLeakNegotiatedActive: true,
            osBuild: "26A428",
            capturedAt: Date(timeIntervalSince1970: 1_796_190_000)
        )

        #expect(vector.schemaVersion == 1)
        #expect(vector.tier == "darkbloom-mac-sovereign")
        #expect(vector.isAdmissibleForSovereignTier)
        #expect(vector.tcbUpToDateSource == .providerAsserted)
        #expect(vector.teeAttested == "unknown")
        #expect(vector.gpuAttested == "unknown")
        #expect(vector.memoryOnlyPrefixCache == true)
        #expect(vector.pleSsdMmapOffloadDisabled == true)
        #expect(vector.weightManifestVerified == false)
        #expect(vector.nonMmapWeightVault == false)
        #expect(vector.idleKvEncrypted == false)
        #expect(vector.gpuKvZeroOnRelease == false)
        #expect(vector.cleartextUsageSuppressed == false)
        #expect(vector.whisperLeakV1Supported == true)
        #expect(vector.whisperLeakPaddingEnabled == true)
        #expect(vector.whisperLeakPaddingBucketBytes == 256)
        #expect(vector.whisperLeakTickMs == 25)

        // Wrong schema or tier reports `.invalidSchemaOrTier` (R2-P2-4).
        var wrongTier = vector
        wrongTier.tier = "standard"
        #expect(wrongTier.admissionViolations().contains(.invalidSchemaOrTier))
        #expect(!wrongTier.isAdmissibleForSovereignTier)

        var spoofedMetal = vector
        spoofedMetal.metalDeviceClass = "CaptureMTLDevice"
        #expect(spoofedMetal.admissionViolations().contains(.metalDeviceUnverifiedOrWrapped))

        // Length-prefixed cross-repo clientDataHash verification (R2-P1-3):
        let nonce = "coord-nonce-42"
        let canonicalBytes = try vector.canonicalJSON()
        let nonceBytes = Data(nonce.utf8)
        var manualHasher = SHA256()
        manualHasher.update(data: Data("darkbloom.sovereign.posture.v1\0".utf8))
        var pLen = UInt32(canonicalBytes.count).bigEndian
        var nLen = UInt32(nonceBytes.count).bigEndian
        withUnsafeBytes(of: &pLen) { manualHasher.update(bufferPointer: $0) }
        manualHasher.update(data: canonicalBytes)
        withUnsafeBytes(of: &nLen) { manualHasher.update(bufferPointer: $0) }
        manualHasher.update(data: nonceBytes)
        let expectedHash = Data(manualHasher.finalize())
        let expectedHex = expectedHash.map { String(format: "%02x", $0) }.joined()

        // R3-P1-2: Signing via the App-Attest-registered P-256 AttestationSigner
        // binds the fresh coordinator nonce without touching App Attest's
        // shadow key counter out of band!
        let stubSigner = StubP256AttestationSigner()
        let seEnvelope = try SignedSovereignPostureEnvelope.sign(
            vector,
            coordinatorNonce: nonce,
            using: stubSigner
        )
        #expect(seEnvelope.bindingMethod == .secureEnclaveP256)
        #expect(seEnvelope.coordinatorNonce == nonce)
        #expect(seEnvelope.clientDataHashHex == expectedHex)
        #expect(seEnvelope.publicKey == stubSigner.publicKeyBase64)
        #expect(seEnvelope.decodeVerifiedPosture() == vector)
        #expect(try stubSigner.verify(signatureB64: seEnvelope.assertionB64, for: expectedHash))

        let appAttestEnvelope = try await SignedSovereignPostureEnvelope.bindWithAppAttest(
            vector,
            coordinatorNonce: nonce,
            keyID: "se-app-attest-key-id"
        ) { keyID, hash in
            #expect(keyID == "se-app-attest-key-id")
            #expect(hash == expectedHash)
            return Data("cbor-app-attest-assertion".utf8)
        }
        #expect(appAttestEnvelope.bindingMethod == .appAttestAssertion)
        #expect(appAttestEnvelope.clientDataHashHex == expectedHex)
        #expect(appAttestEnvelope.decodeVerifiedPosture() == vector)

        // Round-trip `register_ack` and `sovereign_posture_attestation` protocol messages.
        let ack = CoordinatorMessage.RegisterAck(
            sovereignAccepted: true,
            whisperLeakV1: true,
            sovereignChallengeNonce: nonce,
            coordinatorFeatures: ["whisper_leak_v1"]
        )
        let encodedAck = try ProviderProtocolCodec.encodeCoordinatorMessage(.registerAck(ack))
        #expect(try ProviderProtocolCodec.decodeCoordinatorMessage(from: encodedAck) == .registerAck(ack))

        let encodedAttest = try ProviderProtocolCodec.encodeProviderMessage(
            .sovereignPostureAttestation(appAttestEnvelope))
        #expect(try ProviderProtocolCodec.decodeProviderMessage(from: encodedAttest)
            == .sovereignPostureAttestation(appAttestEnvelope))
    }

    @Test func weightManifestCacheHitsOnUnchangedFileAndInvalidatesOnMutation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sovereign-manifest-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("weights.safetensors")
        try Data(repeating: 0x11, count: 4096).write(to: file)

        let cache = SovereignWeightManifestCache()
        #expect(cache.verifiedDigest(for: file) == nil)
        cache.record(digest: "deadbeef", for: file)
        #expect(cache.verifiedDigest(for: file) == "deadbeef")

        // Mutating size immediately invalidates the stat identity key.
        try Data(repeating: 0x22, count: 8192).write(to: file)
        #expect(cache.verifiedDigest(for: file) == nil)
    }
}

private final class LockedFrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []
    func append(_ frame: Data) { lock.withLock { frames.append(frame) } }
    func snapshot() -> [Data] { lock.withLock { frames } }
}

private struct StubP256AttestationSigner: AttestationSigner {
    private let privateKey = P256.Signing.PrivateKey()

    var publicKeyBase64: String {
        privateKey.publicKey.rawRepresentation.base64EncodedString()
    }

    func sign(_ data: Data) throws -> Data {
        try privateKey.signature(for: data).derRepresentation
    }

    func verify(signatureB64: String, for data: Data) throws -> Bool {
        guard let der = Data(base64Encoded: signatureB64) else { return false }
        let sig = try P256.Signing.ECDSASignature(derRepresentation: der)
        return privateKey.publicKey.isValidSignature(sig, for: data)
    }
}
