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

    /// Regression test (P2-5): `park` MUST handle `Data` slices with non-zero `startIndex`.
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

    @Test func whisperLeakSovereignDefaultUsesSSETransparent256BPaddingAnd25msCoalescingWithCoverTraffic() {
        let cfg = WhisperLeakConfig.sovereignDefault
        #expect(cfg.enabled)
        #expect(cfg.bucketSizeBytes == 256)
        #expect(cfg.tickCoalescingEnabled)
        #expect(cfg.tickIntervalMilliseconds == 25)
        #expect(cfg.coverTrafficEnabled)
        #expect(cfg.framingMode == .sseTransparent)

        let disabled = WhisperLeakConfig.disabled
        #expect(!disabled.enabled)
        #expect(!disabled.tickCoalescingEnabled)
        #expect(!disabled.coverTrafficEnabled)
    }

    /// Verifies OpenRouter / WHATWG EventSource compatibility (P1-5):
    /// Every padded chunk and 25 ms cover-traffic heartbeat is an exact multiple
    /// of 256 B, AND standard SSE parsing recovers the exact original JSON frames
    /// bit-for-bit with ZERO client-side decoder changes.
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

        // Empty tick emits a 256 B SSE-comment cover-traffic heartbeat (no data lines).
        #expect(try coalescer.tick())
        for payload in jsonPayloads {
            try coalescer.enqueue(Data("data: \(payload)\n\n".utf8))
        }
        #expect(try coalescer.tick())
        // Another idle tick between chunks emits a cover heartbeat.
        #expect(try coalescer.tick())
        try coalescer.enqueue(Data("data: [DONE]\n\n".utf8))
        #expect(try coalescer.flush())

        // stop() clears any subsequent buffered frames.
        try coalescer.enqueue(Data("data: dropped\n\n".utf8))
        coalescer.stop()
        #expect(coalescer.pendingFrameCount == 0)

        let wireFrames = emitted.snapshot()
        #expect(wireFrames.count == 4)
        for wf in wireFrames {
            #expect(wf.count >= 256)
            #expect(wf.count % 256 == 0)
        }

        // Standard WHATWG SSE parser (ignoring `:` comment lines) recovers every
        // original OpenRouter data payload verbatim!
        let combinedStream = wireFrames.reduce(into: Data()) { $0.append($1) }
        let extractedDataLines = WhisperLeakPadder.extractSSEDataLines(from: combinedStream)
        #expect(extractedDataLines == jsonPayloads + ["[DONE]"])

        // Confirm every non-[DONE] payload is valid RFC-8259 JSON.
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
        #expect(try coalescer.tick()) // cover-traffic binary heartbeat (0 frames)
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

    @Test func whisperLeakDisabledPassesRawSSEFramesImmediately() throws {
        let emitted = LockedFrameCollector()
        let coalescer = WhisperLeakTickCoalescer(
            config: .disabled,
            autoScheduleTimer: false,
            onEmit: { frame in emitted.append(frame) }
        )
        let raw = Data("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n".utf8)
        try coalescer.enqueue(raw)
        #expect(emitted.snapshot() == [raw])
    }

    // MARK: - Canonical Posture Vector, Non-Tautological Admission & App Attest Binding

    @Test func sovereignPostureVectorHonestConsumerTCBNonTautologicalMetalAndCanonicalB64Binding() async throws {
        let policy = SovereignServingModeTests.makePassingPolicy()
        let vector = SovereignPostureVector.from(
            policy: policy,
            weightsVerified: true,
            osBuild: "26A428",
            capturedAt: Date(timeIntervalSince1970: 1_796_190_000)
        )

        #expect(vector.schemaVersion == 1)
        #expect(vector.tier == "darkbloom-mac-sovereign")
        #expect(vector.isAdmissibleForSovereignTier)
        #expect(vector.tcbUpToDateSource == .providerAsserted)
        #expect(vector.teeAttested == "unknown")
        #expect(vector.gpuAttested == "unknown")
        #expect(vector.whisperLeakPaddingEnabled)
        #expect(vector.whisperLeakPaddingBucketBytes == 256)
        #expect(vector.whisperLeakTickMs == 25)

        // Missing OS build -> `unknown` (never hardware-attested).
        let noBuild = SovereignPostureVector.from(policy: policy, weightsVerified: true, osBuild: nil)
        #expect(noBuild.tcbUpToDateSource == .unknown)

        // Non-tautological checks (P1-4): spoofing CaptureMTLDevice or wrong tier fails admission.
        var spoofedMetal = vector
        spoofedMetal.metalDeviceClass = "CaptureMTLDevice"
        #expect(!spoofedMetal.isAdmissibleForSovereignTier)
        #expect(spoofedMetal.admissionViolations().contains(.metalDeviceUnverifiedOrWrapped))

        var wrongTier = vector
        wrongTier.tier = "standard"
        #expect(!wrongTier.isAdmissibleForSovereignTier)

        var wrongSchema = vector
        wrongSchema.schemaVersion = 99
        #expect(!wrongSchema.isAdmissibleForSovereignTier)

        // Cross-repo canonical hash: SHA256("darkbloom.sovereign.posture.v1\0" || posture_bytes || coordinator_nonce)
        let nonce = "coord-nonce-42"
        let canonicalBytes = try vector.canonicalJSON()
        var manualHasher = SHA256()
        manualHasher.update(data: Data("darkbloom.sovereign.posture.v1\0".utf8))
        manualHasher.update(data: canonicalBytes)
        manualHasher.update(data: Data(nonce.utf8))
        let expectedHash = Data(manualHasher.finalize())
        let expectedHex = expectedHash.map { String(format: "%02x", $0) }.joined()

        // App Attest assertion binding passes exact `clientDataHash` to generateAssertion.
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
        #expect(appAttestEnvelope.postureB64 == canonicalBytes.base64EncodedString())
        #expect(appAttestEnvelope.decodeVerifiedPosture() == vector)

        // Ed25519 sign/verify + tamper detection over exact `posture_b64` bytes.
        let signingKey = Curve25519.Signing.PrivateKey()
        let signed = try SignedSovereignPostureEnvelope.sign(vector, coordinatorNonce: nonce, using: signingKey)
        #expect(signed.verifyEd25519(expectedPublicKey: signingKey.publicKey))

        let wire = try JSONEncoder().encode(signed)
        let decoded = try JSONDecoder().decode(SignedSovereignPostureEnvelope.self, from: wire)
        #expect(decoded == signed)
        #expect(decoded.verifyEd25519(expectedPublicKey: signingKey.publicKey))

        // Mutating posture_b64 breaks verification fail-closed.
        let tamperedEnvelope = SignedSovereignPostureEnvelope(
            postureB64: Data("{\"tampered\":true}".utf8).base64EncodedString(),
            coordinatorNonce: signed.coordinatorNonce,
            clientDataHashHex: signed.clientDataHashHex,
            bindingMethod: signed.bindingMethod,
            publicKey: signed.publicKey,
            assertionB64: signed.assertionB64
        )
        #expect(!tamperedEnvelope.verifyEd25519(expectedPublicKey: signingKey.publicKey))
        #expect(tamperedEnvelope.decodeVerifiedPosture() == nil)
    }
}

private final class LockedFrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []
    func append(_ frame: Data) { lock.withLock { frames.append(frame) } }
    func snapshot() -> [Data] { lock.withLock { frames } }
}
