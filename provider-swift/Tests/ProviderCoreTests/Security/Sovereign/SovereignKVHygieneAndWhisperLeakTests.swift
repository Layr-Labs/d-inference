#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import XCTest
@testable import ProviderCore

final class SovereignKVHygieneAndWhisperLeakTests: XCTestCase {
    // MARK: - Parallel AES-256-GCM Idle KV Parking

    func testIdleKVParkResumeRoundTripsMultiChunkAndZeroesPlaintext() throws {
        let key = SovereignIdleKVParker.generateEphemeralKey()
        let original = Data((0..<(200 * 1024)).map { UInt8(($0 &* 17 &+ 3) & 0xFF) })
        var working = original

        let parked = try SovereignIdleKVParker.park(
            plaintext: &working,
            slotID: "slot-qwen35-9b",
            sessionID: "tdx-session-abc123",
            key: key,
            chunkSizeBytes: 64 * 1024
        )

        // Plaintext caller buffer is wiped immediately on park.
        XCTAssertTrue(working.isEmpty)
        XCTAssertEqual(parked.encryptedChunks.count, 4)
        XCTAssertEqual(parked.plaintextByteCount, original.count)

        // Ciphertext differs from plaintext.
        XCTAssertNotEqual(parked.encryptedChunks[0].prefix(64), original.prefix(64))

        // Resume recovers exact original KV bytes.
        let resumed = try SovereignIdleKVParker.resume(parked: parked, key: key)
        XCTAssertEqual(resumed, original)
    }

    func testIdleKVParkBufferZeroesRawMemoryInPlace() throws {
        let key = SovereignIdleKVParker.generateEphemeralKey()
        var bytes = [UInt8](repeating: 0xDE, count: 8192)
        let parked = try bytes.withUnsafeMutableBytes { raw in
            try SovereignIdleKVParker.park(
                buffer: raw,
                slotID: "slot-raw",
                sessionID: "tdx-session-raw",
                key: key,
                chunkSizeBytes: 4096
            )
        }
        XCTAssertTrue(bytes.allSatisfy { $0 == 0 }, "Source KV buffer must be zeroed in-place via memset_s")
        let resumed = try SovereignIdleKVParker.resume(parked: parked, key: key)
        XCTAssertEqual(resumed, Data(repeating: 0xDE, count: 8192))
    }

    func testIdleKVResumeFailsClosedOnWrongKeyTamperOrSessionMismatch() throws {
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

        // Crypto-erasure: dropping TDX key renders parked KV permanently unreadable.
        XCTAssertThrowsError(try SovereignIdleKVParker.resume(parked: parked, key: wrongKey)) { error in
            guard case .decryptionFailed = error as? SovereignKVParkError else {
                XCTFail("Expected decryptionFailed, got \(error)")
                return
            }
        }

        // Cross-session replay fails AAD verification.
        let wrongSession = ParkedKVBlock(
            slotID: parked.slotID,
            sessionID: "session-B",
            plaintextByteCount: parked.plaintextByteCount,
            chunkSizeBytes: parked.chunkSizeBytes,
            baseNonce: parked.baseNonce,
            encryptedChunks: parked.encryptedChunks
        )
        XCTAssertThrowsError(try SovereignIdleKVParker.resume(parked: wrongSession, key: key))

        // Bit flip in ciphertext fails GCM authentication tag.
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
        XCTAssertThrowsError(try SovereignIdleKVParker.resume(parked: tampered, key: key))
    }

    // MARK: - Whisper Leak Fixed-Bucket Padding & Default 25 ms Tick Coalescing

    func testWhisperLeakSovereignDefaultEnables256BPaddingAnd25msTickCoalescing() {
        let cfg = WhisperLeakConfig.sovereignDefault
        XCTAssertTrue(cfg.enabled)
        XCTAssertEqual(cfg.bucketSizeBytes, 256)
        XCTAssertTrue(cfg.tickCoalescingEnabled, "Opus 5.5 sharpening: 25 ms tick coalescing must be ON by default")
        XCTAssertEqual(cfg.tickIntervalMilliseconds, 25)

        let disabled = WhisperLeakConfig.disabled
        XCTAssertFalse(disabled.enabled)
        XCTAssertFalse(disabled.tickCoalescingEnabled)
    }

    func testWhisperLeakSingleFramePadUnpadExactBucketAlignmentAndOpenRouterParity() throws {
        let openRouterChunks: [String] = [
            "",
            "a",
            #"data: {"id":"chatcmpl-1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}"# + "\n\n",
            #"data: {"id":"chatcmpl-1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"Hello, world! 🔐"},"finish_reason":null}]}"# + "\n\n",
            String(repeating: "x", count: 248), // header (8) + 248 == 256 (exact boundary)
            String(repeating: "y", count: 249), // header (8) + 249 == 257 -> 512
            "data: [DONE]\n\n",
        ]

        for chunk in openRouterChunks {
            let raw = Data(chunk.utf8)
            let padded = try WhisperLeakPadder.pad(raw, bucketSizeBytes: 256)
            XCTAssertGreaterThanOrEqual(padded.count, 256)
            XCTAssertEqual(padded.count % 256, 0, "Every padded frame must be a multiple of 256 B")

            let recovered = try WhisperLeakPadder.unpad(padded, bucketSizeBytes: 256)
            XCTAssertEqual(recovered, raw, "Unpad must recover OpenRouter SSE bytes bit-for-bit")
            XCTAssertEqual(try WhisperLeakPadder.unpadFrames(padded, bucketSizeBytes: 256), [raw])
        }
    }

    func testWhisperLeakPadderRejectsNonZeroPaddingTampering() throws {
        var padded = try WhisperLeakPadder.pad(Data("token".utf8), bucketSizeBytes: 256)
        padded[padded.count - 1] = 0x01
        XCTAssertThrowsError(try WhisperLeakPadder.unpad(padded, bucketSizeBytes: 256)) { error in
            XCTAssertEqual(error as? WhisperLeakPaddingError, .nonZeroPaddingBytes)
        }
    }

    func testWhisperLeakTickCoalescerBatchesAndRecoversLosslessOpenRouterSSEStream() throws {
        let emitted = LockedFrameCollector()
        let coalescer = WhisperLeakTickCoalescer(
            config: .sovereignDefault,
            autoScheduleTimer: false,
            onEmit: { frame in
                emitted.append(frame)
            }
        )

        let sseFrames = [
            Data("data: {\"choices\":[{\"delta\":{\"content\":\"The \"}}]}\n\n".utf8),
            Data("data: {\"choices\":[{\"delta\":{\"content\":\"answer \"}}]}\n\n".utf8),
            Data("data: {\"choices\":[{\"delta\":{\"content\":\"is 42.\"}}]}\n\n".utf8),
        ]

        for frame in sseFrames {
            try coalescer.enqueue(frame)
        }
        XCTAssertEqual(coalescer.pendingFrameCount, 3)
        XCTAssertTrue(emitted.snapshot().isEmpty)

        // First 25 ms tick emits ONE 256 B-aligned coalesced batch envelope.
        XCTAssertTrue(try coalescer.tick())
        XCTAssertEqual(coalescer.pendingFrameCount, 0)

        let doneFrame = Data("data: [DONE]\n\n".utf8)
        try coalescer.enqueue(doneFrame)
        XCTAssertTrue(try coalescer.flush())

        let wireFrames = emitted.snapshot()
        XCTAssertEqual(wireFrames.count, 2)
        for wf in wireFrames {
            XCTAssertEqual(wf.count % 256, 0)
        }

        let recoveredAll = try wireFrames.flatMap { try WhisperLeakPadder.unpadFrames($0, bucketSizeBytes: 256) }
        XCTAssertEqual(recoveredAll, sseFrames + [doneFrame])
    }

    func testWhisperLeakDisabledPassesRawSSEFramesImmediately() throws {
        let emitted = LockedFrameCollector()
        let coalescer = WhisperLeakTickCoalescer(
            config: .disabled,
            autoScheduleTimer: false,
            onEmit: { frame in
                emitted.append(frame)
            }
        )
        let raw = Data("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n".utf8)
        try coalescer.enqueue(raw)
        XCTAssertEqual(emitted.snapshot(), [raw])
    }

    // MARK: - Signed Sovereign Posture Vector & Honest TCB Provenance

    func testSovereignPostureVectorLabelsConsumerOSBuildProviderAssertedAndVerifiesSignature() throws {
        let policy = SovereignServingModeTests.makePassingPolicy()
        let consumerVector = SovereignPostureVector.from(
            policy: policy,
            weightsVerified: true,
            osBuild: "26A428",
            isMDAAttested: false,
            capturedAt: Date(timeIntervalSince1970: 1_796_190_000)
        )

        XCTAssertTrue(consumerVector.isAdmissibleForSovereignTier)
        XCTAssertEqual(consumerVector.admissionViolations(), [])
        XCTAssertEqual(consumerVector.tcbUpToDateSource, .providerAsserted,
                       "Consumer Mac local kern.osversion MUST be labeled provider_asserted, never hardware-attested")
        XCTAssertEqual(consumerVector.teeAttested, "unknown")
        XCTAssertEqual(consumerVector.gpuAttested, "unknown")
        XCTAssertEqual(consumerVector.modelWeightsProvenance, "verified")
        XCTAssertEqual(consumerVector.whisperLeakPaddingBucketBytes, 256)
        XCTAssertEqual(consumerVector.whisperLeakTickCoalescingMs, 25)

        // Managed MDA Mac explicitly sets mda_attested.
        let managedVector = SovereignPostureVector.from(
            policy: policy,
            weightsVerified: true,
            osBuild: "26A428",
            isMDAAttested: true,
            capturedAt: Date(timeIntervalSince1970: 1_796_190_000)
        )
        XCTAssertEqual(managedVector.tcbUpToDateSource, .mdaAttested)

        // Wire JSON contains exact coordinator snake_case keys.
        let jsonData = try consumerVector.canonicalJSON()
        let jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertEqual(jsonObj["tcb_up_to_date_source"] as? String, "provider_asserted")
        XCTAssertEqual(jsonObj["os_build"] as? String, "26A428")
        XCTAssertEqual(jsonObj["tee_attested"] as? String, "unknown")
        XCTAssertEqual(jsonObj["gpu_attested"] as? String, "unknown")
        XCTAssertEqual(jsonObj["whisper_leak_padding_bucket_bytes"] as? Int, 256)
        XCTAssertEqual(jsonObj["whisper_leak_tick_coalescing_ms"] as? Int, 25)
        XCTAssertEqual(jsonObj["sealed_cache_metadata_mode"] as? String, "only")
        XCTAssertEqual(jsonObj["prefix_cache_mode"] as? String, "memory_only")

        // Round-trip Codable + Ed25519 signature verification.
        let signingKey = Curve25519.Signing.PrivateKey()
        let signed = try SignedSovereignPostureVector.sign(consumerVector, using: signingKey)
        XCTAssertTrue(signed.verifyEd25519(expectedPublicKey: signingKey.publicKey))

        let wireEnvelope = try JSONEncoder().encode(signed)
        let decoded = try JSONDecoder().decode(SignedSovereignPostureVector.self, from: wireEnvelope)
        XCTAssertEqual(decoded, signed)
        XCTAssertTrue(decoded.verifyEd25519(expectedPublicKey: signingKey.publicKey))

        // Tampering any field breaks signature verification fail-closed.
        var tamperedPosture = consumerVector
        tamperedPosture.siliconTierEligible = false
        let tampered = SignedSovereignPostureVector(
            posture: tamperedPosture,
            payloadSHA256: signed.payloadSHA256,
            signatureAlgorithm: signed.signatureAlgorithm,
            publicKey: signed.publicKey,
            signature: signed.signature
        )
        XCTAssertFalse(tampered.verifyEd25519(expectedPublicKey: signingKey.publicKey))
        XCTAssertFalse(tamperedPosture.isAdmissibleForSovereignTier)
    }
}

private final class LockedFrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []

    func append(_ frame: Data) {
        lock.withLock { frames.append(frame) }
    }

    func snapshot() -> [Data] {
        lock.withLock { frames }
    }
}
