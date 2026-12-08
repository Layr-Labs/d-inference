import Foundation
import Testing

@testable import ProviderCore

/// Frame 2 of the shared response vector (`ResponseFrameSealerTests`) sealed
/// padded, with the same keys and prefix. The coordinator's tests
/// (`coordinator/tests/internal/inference/responsepad`) open and unpad these
/// exact bytes.
private enum SharedPaddedVector {
    static let providerSecretHex = "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
    static let consumerSecretHex = "a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0"
    static let prefix: [UInt8] = Array(0x10...0x1f)
    static let frame2Plaintext = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n"
    static let paddedFrame2Ciphertext =
        "EBESExQVFhcYGRobHB0eHwAAAAAAAAACbzPTkpFKivZyvJW6+d05GDjR1FbQgtDp8WMvw0BuKaV3IPXgXwwu+PocsthsKiZ65eL9bHnAhuY1Ol3iEbTjfhV1v/DdXSbwkhGLIegS3ILEm3L71hLh1pK4PTANpiPvUKwBc1/Z8JNAiYsXv82c4mEJfcvFAh+nLeGbC+km3NnTms5eCSey2coisvn25Q7BqmP2c0oF6ZQb9kmgv4wBSnBBfVVhnq9IUKbTMzkmfYolpdFn80llqn9X42VcRXjqu1t09j5RTafUsmH/ZpmT/wigj1wcfRb3jOaLoW02ZQpXjLk+FuYci0toqCn1uCqz1leBpgLIN32v1mY/Bs8hWOEUZ7S1Nm1svlGx6OehKdk="
}

/// The coordinator's reader (`responsepad.Strip`): everything from the last
/// non-zero byte on, which must be the marker, at the padded length.
private func strip(_ padded: [UInt8]) -> [UInt8]? {
    guard let end = padded.lastIndex(where: { $0 != 0 }), padded[end] == ResponseFramePadding.marker,
        ResponseFramePadding.paddedLength(forFrameOf: end) == padded.count
    else { return nil }
    return Array(padded[..<end])
}

@Suite("Response frame padding")
struct ResponseFramePaddingTests {
    /// The same table as the coordinator's test: the two sides must agree.
    @Test("padded lengths match the coordinator's table")
    func paddedLengths() {
        let table: [Int: Int] = [
            0: 256, 1: 256, 254: 256, 255: 256, 256: 512, 511: 512, 1000: 1024,
            4095: 4096, 4096: 4352, 8190: 8192, 8191: 8192, 8192: 8704,
            16383: 16384, 16384: 17408, 65535: 65536, 65536: 67584,
        ]
        for (count, expected) in table {
            #expect(ResponseFramePadding.paddedLength(forFrameOf: count) == expected, "count \(count)")
        }
    }

    @Test("a padded frame is the frame, the marker, then zeros, and strips back to the frame",
          arguments: [0, 1, 200, 255, 256, 4095, 9000, 70000])
    func padsAndStrips(count: Int) {
        var frame = [UInt8](repeating: UInt8(ascii: "a"), count: count)
        if count > 0 { frame[count - 1] = 0 }
        let padded = ResponseFramePadding.pad(frame)
        #expect(padded.count == ResponseFramePadding.paddedLength(forFrameOf: count))
        #expect(Array(padded[..<count]) == frame)
        #expect(padded[count] == ResponseFramePadding.marker)
        #expect(padded[(count + 1)...].allSatisfy { $0 == 0 })
        #expect(strip(padded) == frame)
    }

    @Test("deltas whose text differs by a token's bytes seal to one length")
    func oneBucketOneLength() throws {
        let provider = NodeKeyPair.generate()
        let shared = try provider.precomputeSharedKey(recipientPublicKey: NodeKeyPair.generate().publicKeyBytes)
        let sealer = ResponseFrameSealer(keyPair: provider, sharedKey: shared, padsFrames: true)
        let lengths = try ["a", "internationalization", " the"].map { token in
            try sealer.sealFrame(Data("data: {\"choices\":[{\"delta\":{\"content\":\"\(token)\"}}]}\n\n".utf8))
                .ciphertext.count
        }
        #expect(Set(lengths).count == 1)
    }

    @Test("a padding sealer pads every frame and never the usage")
    func usageIsNotPadded() throws {
        let provider = NodeKeyPair.generate()
        let consumer = NodeKeyPair.generate()
        let sealer = ResponseFrameSealer(
            keyPair: provider, sharedKey: try provider.precomputeSharedKey(recipientPublicKey: consumer.publicKeyBytes),
            padsFrames: true)
        let frame = try sealer.sealFrame(Data("data: x\n\n".utf8))
        #expect(strip([UInt8](try consumer.decryptPayload(frame))) == Array("data: x\n\n".utf8))
        let usage = UsageInfo(promptTokens: 10, completionTokens: 1)
        let opened = try JSONDecoder().decode(
            SealedResponseUsage.self, from: consumer.decryptPayload(try sealer.sealUsage(usage)))
        #expect(opened == SealedResponseUsage(frameCount: 1, usage: usage))
    }

    @Test("a padded frame matches the bytes the coordinator's tests open and unpad")
    func sharedVector() throws {
        let provider = try NodeKeyPair(rawSecret: Data(hexString: SharedPaddedVector.providerSecretHex))
        let consumer = try NodeKeyPair(rawSecret: Data(hexString: SharedPaddedVector.consumerSecretHex))
        let sealer = ResponseFrameSealer(
            keyPair: provider,
            sharedKey: try provider.precomputeSharedKey(recipientPublicKey: consumer.publicKeyBytes),
            prefix: SharedPaddedVector.prefix, padsFrames: true)
        _ = try sealer.sealFrame(Data("frame 0".utf8))
        _ = try sealer.sealFrame(Data("frame 1".utf8))
        let frame = try sealer.sealFrame(Data(SharedPaddedVector.frame2Plaintext.utf8))
        #expect(frame.ciphertext == SharedPaddedVector.paddedFrame2Ciphertext)
        #expect(strip([UInt8](try consumer.decryptPayload(frame))) == Array(SharedPaddedVector.frame2Plaintext.utf8))
    }

    @Test("inference_request.response_padding decodes; a malformed value asks for none",
          arguments: [("1", 1), ("2", 2), ("\"1\"", nil), ("null", nil)] as [(String, Int?)])
    func requestFieldDecodes(_ value: (String, Int?)) throws {
        let wire = #"{"type":"inference_request","request_id":"r","response_padding":"# + value.0 + "}"
        guard case .inferenceRequest(let request) = try CoordinatorClientCodec.decodeIncomingMessage(from: wire) else {
            Issue.record("not an inference request")
            return
        }
        #expect(request.responsePadding == value.1)
    }

    /// The coordinator signs every outer field it sends; the signed copy reads
    /// as the outer one does, and a malformed or zero value reads as absent.
    @Test("the signed payload carries response_padding; a malformed value reads as absent",
          arguments: [("1", 1), ("0", nil), ("\"1\"", nil), ("null", nil)] as [(String, Int?)])
    func signedPayloadField(_ value: (String, Int?)) throws {
        let payload = #"{"issued_at_ms":1,"request_id":"r","model":"m","recipient_public_key":"k","sealed_body_sha256":"d","response_padding":"#
            + value.0 + "}"
        let signed = try JSONDecoder().decode(SignedInferenceRequest.self, from: Data(payload.utf8))
        #expect(signed.responsePadding == value.1)
    }

    @Test("a request without response_padding asks for none and encodes without it")
    func requestFieldOmitted() throws {
        let wire = try ProviderProtocolCodec.encodeCoordinatorMessage(.inferenceRequest(.init(requestId: "r")))
        let object = try #require(try JSONSerialization.jsonObject(with: wire) as? [String: Any])
        #expect(object["response_padding"] == nil)
        guard case .inferenceRequest(let request) = try CoordinatorClientCodec.decodeIncomingMessage(from: wire) else {
            Issue.record("not an inference request")
            return
        }
        #expect(request.responsePadding == nil)
    }
}
