import Foundation
import Testing

@testable import ProviderCore

private enum WireFastPathVector {
    static let providerSecretHex = "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
    static let consumerSecretHex = "a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0"
    static let prefix: [UInt8] = Array(0x10...0x1f)
    static let encryptedPayload = EncryptedPayload(
        ephemeralPublicKey: "rUOL+uMfbAk9YdQzklXqeYCSyfrdB7l4J/Swrp3ufBw=",
        ciphertext: "EBESExQVFhcYGRobHB0eHwAAAAAAAAAC6qbPyOrEHEnEBuSMnuj2DjjR1FbQgtDp8WMvw0BuKaV3IPXgXwwu+PocsthsKiZ65eL9bHnAhuY1Ol3iEbTjfg==")
}

@Suite("Provider wire fast path")
struct ProviderWireFastPathTests {
    @Test("the switch is default ON with explicit off-word rollback")
    func switchParsing() {
        let key = ProviderWireFastPath.environmentKey
        #expect(key == "DARKBLOOM_PROVIDER_WIRE_FAST_PATH")
        #expect(ProviderWireFastPath.isEnabled(environment: [:]))
        for value in ["0", "false", "no", "off", " 0 ", " OFF ", "\tfalse\n"] {
            #expect(!ProviderWireFastPath.isEnabled(environment: [key: value]), "\(value)")
        }
        for value in ["", "1", " 1", "1\n", "\t1 ", "true", "on", "yes"] {
            #expect(ProviderWireFastPath.isEnabled(environment: [key: value]), "\(value)")
        }
    }

    @Test("the opt-in reaches the installed LaunchAgent at its exact value")
    func forwarding() {
        let key = ProviderWireFastPath.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["1", "0", "on", "off"] {
            #expect(
                LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key] == value,
                "\(key)=\(value)")
        }
    }

    @Test("fast sealing emits byte-for-byte the same payloads and digest in every mode")
    func sealParity() throws {
        let provider = try NodeKeyPair(rawSecret: Data(hexString: WireFastPathVector.providerSecretHex))
        let consumer = try NodeKeyPair(rawSecret: Data(hexString: WireFastPathVector.consumerSecretHex))
        let sharedKey = try provider.precomputeSharedKey(recipientPublicKey: consumer.publicKeyBytes)
        let usage = UsageInfo(
            promptTokens: 128, completionTokens: 21, reasoningTokens: 5,
            cacheOutcome: .hit, cachedTokens: 64)
        let terminal = SealedTerminalFields(
            finishReason: .stop, stopSequence: "</answer>",
            responseHash: String(repeating: "c", count: 64), seSignature: "c2ln")
        let plaintexts: [Data] = [
            Data(),
            Data("frame 0".utf8),
            Data("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n".utf8),
            Data("héllo 🌍\n\n".utf8),
            Data(repeating: 0x61, count: 9000),
        ]
        let modes: [(digests: Bool, pads: Bool)] = [
            (false, false), (false, true), (true, false), (true, true),
        ]

        for mode in modes {
            let standard = ResponseFrameSealer(
                keyPair: provider, sharedKey: sharedKey, prefix: WireFastPathVector.prefix,
                digestsFrames: mode.digests, padsFrames: mode.pads, fastPath: false)
            let fast = ResponseFrameSealer(
                keyPair: provider, sharedKey: sharedKey, prefix: WireFastPathVector.prefix,
                digestsFrames: mode.digests, padsFrames: mode.pads, fastPath: true)

            for plaintext in plaintexts {
                let expected = try standard.sealFrame(plaintext)
                let actual = try fast.sealFrame(plaintext)
                #expect(actual == expected, "frame mismatch digests=\(mode.digests) pads=\(mode.pads)")
                #expect(fast.framesSealed == standard.framesSealed)
                #expect(
                    fast.framesSHA256 == standard.framesSHA256,
                    "digest mismatch digests=\(mode.digests) pads=\(mode.pads)")
            }
            let expectedUsage = try standard.sealUsage(usage, terminal: terminal)
            let actualUsage = try fast.sealUsage(usage, terminal: terminal)
            #expect(actualUsage == expectedUsage, "usage mismatch digests=\(mode.digests) pads=\(mode.pads)")
            #expect(fast.framesSealed == standard.framesSealed)
            #expect(
                fast.framesSHA256 == standard.framesSHA256,
                "usage digest mismatch digests=\(mode.digests) pads=\(mode.pads)")
            let opened = try JSONDecoder().decode(
                SealedResponseUsage.self, from: consumer.decryptPayload(actualUsage))
            #expect(opened == SealedResponseUsage(
                frameCount: UInt64(plaintexts.count), usage: usage, terminal: terminal))
        }
    }

    @Test("fast sealing matches the shared coordinator vector with and without padding")
    func sharedVectorParity() throws {
        let provider = try NodeKeyPair(rawSecret: Data(hexString: WireFastPathVector.providerSecretHex))
        let consumer = try NodeKeyPair(rawSecret: Data(hexString: WireFastPathVector.consumerSecretHex))
        let sharedKey = try provider.precomputeSharedKey(recipientPublicKey: consumer.publicKeyBytes)
        let plain = "frame 2"
        for pads in [false, true] {
            let standard = ResponseFrameSealer(
                keyPair: provider, sharedKey: sharedKey, prefix: WireFastPathVector.prefix,
                padsFrames: pads)
            let fast = ResponseFrameSealer(
                keyPair: provider, sharedKey: sharedKey, prefix: WireFastPathVector.prefix,
                padsFrames: pads, fastPath: true)
            let a = try standard.sealFrame(Data(plain.utf8))
            let b = try fast.sealFrame(Data(plain.utf8))
            #expect(b == a)
            if !pads {
                #expect(String(decoding: try consumer.decryptPayload(b), as: UTF8.self) == plain)
            }
        }
    }

    @Test("fast JSON chunk encoding is byte-for-byte identical and falls back on escaped fields")
    func jsonParity() throws {
        let payload = WireFastPathVector.encryptedPayload
        let cases: [(String, String, EncryptedPayload?, Bool)] = [
            ("req-1", "", payload, true),
            ("req-2", "hello", payload, true),
            ("req-3", "", nil, true),
            ("req-4", "héllo 🌍", payload, false),
            ("req-\"quote\"", "", payload, false),
            ("req-\\slash", "", payload, false),
            ("req-\u{1}", "", payload, false),
            ("", "", nil, true),
            (String(repeating: "q", count: 200), "", payload, true),
        ]
        for (requestId, data, encrypted, expectFast) in cases {
            let outbound = OutboundMessage.inferenceChunk(
                requestId: requestId, data: data, encryptedData: encrypted)
            let standard = try CoordinatorClientCodec.encodeOutboundMessage(outbound)
            let fast = try CoordinatorClientCodec.encodeOutboundMessage(outbound, wireFastPath: true)
            #expect(fast == standard, "requestId=\(requestId) data=\(data)")
            let direct = CoordinatorClientCodec.encodeFastInferenceChunk(
                requestId: requestId, data: data, encryptedData: encrypted)
            #expect((direct != nil) == expectFast, "requestId=\(requestId) data=\(data)")
            if let direct {
                #expect(direct == standard, "direct mismatch requestId=\(requestId)")
            }
            let compact = try CoordinatorClientCodec.encodeOutboundMessage(
                outbound, compactChunkFraming: true)
            let compactFast = try CoordinatorClientCodec.encodeOutboundMessage(
                outbound, compactChunkFraming: true, wireFastPath: true)
            #expect(compactFast == compact)
        }
    }
}

@Suite("Provider wire fast path benchmark")
struct ProviderWireFastPathBenchmarkTests {
    private static func measureMicros(
        iterations: Int, _ body: () throws -> Int
    ) rethrows -> (micros: Double, checksum: Int) {
        var checksum = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations { checksum &+= try body() }
        let elapsedMicros = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000.0
        return (elapsedMicros / Double(iterations), checksum)
    }

    @Test("diagnostic timing and checksum parity for sealing and JSON framing")
    func timingDiagnostic() throws {
        let provider = try NodeKeyPair(rawSecret: Data(hexString: WireFastPathVector.providerSecretHex))
        let consumer = try NodeKeyPair(rawSecret: Data(hexString: WireFastPathVector.consumerSecretHex))
        let sharedKey = try provider.precomputeSharedKey(recipientPublicKey: consumer.publicKeyBytes)
        let plaintext = Data("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n".utf8)
        let iterations = 2_000

        for pads in [false, true] {
            let standard = ResponseFrameSealer(
                keyPair: provider, sharedKey: sharedKey, prefix: WireFastPathVector.prefix,
                padsFrames: pads, fastPath: false)
            let fast = ResponseFrameSealer(
                keyPair: provider, sharedKey: sharedKey, prefix: WireFastPathVector.prefix,
                padsFrames: pads, fastPath: true)
            for _ in 0..<100 { _ = try standard.sealFrame(plaintext); _ = try fast.sealFrame(plaintext) }
            let off = try Self.measureMicros(iterations: iterations) {
                try standard.sealFrame(plaintext).ciphertext.utf8.count
            }
            let on = try Self.measureMicros(iterations: iterations) {
                try fast.sealFrame(plaintext).ciphertext.utf8.count
            }
            #expect(off.checksum == on.checksum && off.checksum > 0)
            print(String(
                format: "[wire-fast-path] seal pads=%@ off=%.2f us/frame on=%.2f us/frame checksum=%d",
                pads ? "on" : "off", off.micros, on.micros, off.checksum))
        }

        let outbound = OutboundMessage.inferenceChunk(
            requestId: "req-123", data: "", encryptedData: WireFastPathVector.encryptedPayload)
        let standardFrame = try CoordinatorClientCodec.encodeOutboundMessage(outbound)
        let fastFrame = try CoordinatorClientCodec.encodeOutboundMessage(outbound, wireFastPath: true)
        #expect(standardFrame == fastFrame)
        for _ in 0..<100 { _ = try CoordinatorClientCodec.encodeOutboundMessage(outbound) }
        let jsonOff = try Self.measureMicros(iterations: iterations) {
            try CoordinatorClientCodec.encodeOutboundMessage(outbound).count
        }
        let jsonOn = try Self.measureMicros(iterations: iterations) {
            try CoordinatorClientCodec.encodeOutboundMessage(outbound, wireFastPath: true).count
        }
        #expect(jsonOff.checksum == jsonOn.checksum && jsonOff.checksum > 0)
        print(String(
            format: "[wire-fast-path] json chunk off=%.2f us/frame on=%.2f us/frame bytes=%d",
            jsonOff.micros, jsonOn.micros, jsonOff.checksum / iterations))
    }
}
