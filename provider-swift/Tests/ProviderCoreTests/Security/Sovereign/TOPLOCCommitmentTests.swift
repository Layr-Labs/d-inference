import CryptoKit
import Foundation
import XCTest
@testable import ProviderCore

final class TOPLOCCommitmentTests: XCTestCase {
    private struct TestSigner: AttestationSigner {
        let key = P256.Signing.PrivateKey()
        var publicKeyBase64: String { key.publicKey.rawRepresentation.base64EncodedString() }
        func sign(_ data: Data) throws -> Data { try key.signature(for: data).derRepresentation }
    }

    private let points: [TOPLOCActivation] = [
        .init(index: 6, bf16Bits: 125), .init(index: 1, bf16Bits: 30), .init(index: 4, bf16Bits: 75)
    ]

    func testExactMonomialEncodingAndEvaluation() throws {
        let chunk = try TOPLOCChunkCommitment(tokenCount: 3, activations: points)
        let expected = Data([1, 3, 0, 23, 0, 5, 0, 2] + Array(repeating: 0, count: 250))
        XCTAssertEqual(chunk.bytes.count, 258)
        XCTAssertEqual(chunk.bytes, expected)
        XCTAssertEqual(try TOPLOCChunkCommitment(bytes: expected), chunk)
        for point in points {
            XCTAssertEqual(try chunk.evaluate(atIndex: point.index), point.bf16Bits)
        }
        XCTAssertEqual(try chunk.evaluate(atIndex: 65520), 20)
        XCTAssertTrue(try chunk.verify(against: points).accepted)

        let changed = [
            TOPLOCActivation(index: 6, bf16Bits: 126),
            TOPLOCActivation(index: 1, bf16Bits: 33),
            TOPLOCActivation(index: 4, bf16Bits: 82)
        ]
        let result = try chunk.verify(against: changed)
        XCTAssertFalse(result.accepted)
        XCTAssertEqual(result.exponentMismatches, 0)
        XCTAssertEqual(result.meanMantissaDiff, 11.0 / 3.0)
        XCTAssertEqual(result.medianMantissaDiff, 3)
        XCTAssertTrue(try chunk.verify(against: changed, thresholds: .init(
            maxMeanMantissaDiff: 4, maxMedianMantissaDiff: 3)).accepted)

        // One boundary sign/exponent mismatch is tolerated when maxExponentMismatches allows it
        // without polluting mantissa diffs, while all-mismatching probes fail closed.
        let oneBoundaryMismatch = [
            TOPLOCActivation(index: 6, bf16Bits: 125),
            TOPLOCActivation(index: 1, bf16Bits: 30),
            TOPLOCActivation(index: 4, bf16Bits: 0xbf80)
        ]
        let boundaryTight = try chunk.verify(against: oneBoundaryMismatch)
        XCTAssertFalse(boundaryTight.accepted)
        XCTAssertEqual(boundaryTight.exponentMismatches, 1)
        XCTAssertEqual(boundaryTight.meanMantissaDiff, 0)
        XCTAssertTrue(try chunk.verify(
            against: oneBoundaryMismatch, thresholds: .init(maxExponentMismatches: 1)).accepted)
        let allMismatch = try chunk.verify(
            against: [TOPLOCActivation(index: 4, bf16Bits: 0xbf80)],
            thresholds: .init(maxExponentMismatches: 1, maxMeanMantissaDiff: 128, maxMedianMantissaDiff: 128))
        XCTAssertFalse(allMismatch.accepted)

        let fromFloats = try TOPLOCChunkCommitment(tokenCount: 2, hiddenState: [1.0, -2.0, 0.5])
        XCTAssertEqual(try fromFloats.evaluate(atIndex: 1), try TOPLOCActivation.bf16Bits(from: -2.0))
        XCTAssertThrowsError(try TOPLOCChunkCommitment(tokenCount: 1, hiddenState: [1.0, .nan])) {
            XCTAssertEqual($0 as? TOPLOCError, .nonFiniteActivation(index: 1))
        }
    }

    func testTopKUsesAbsoluteMagnitudeThenIndex() throws {
        let tied = (0..<128).reversed().map { TOPLOCActivation(index: $0, bf16Bits: 0x3f80) }
        let excluded = TOPLOCActivation(index: 128, bf16Bits: 0xbf80)
        let chunk = try TOPLOCChunkCommitment(tokenCount: 32, activations: [excluded] + tied)
        XCTAssertEqual(try chunk.evaluate(atIndex: 128), 0x3f80)
        let large = TOPLOCActivation(index: 129, bf16Bits: 0xc000)
        let withLarge = try TOPLOCChunkCommitment(tokenCount: 32, activations: tied + [large])
        for point in tied where point.index < 127 {
            XCTAssertEqual(try withLarge.evaluate(atIndex: point.index), point.bf16Bits)
        }
        XCTAssertEqual(try withLarge.evaluate(atIndex: large.index), large.bf16Bits)
        XCTAssertTrue(try withLarge.verify(against: tied + [large]).accepted)
    }

    func testBF16RoundToNearestEvenAndRejectNonfinite() throws {
        XCTAssertEqual(try TOPLOCActivation.bf16Bits(from: Float(bitPattern: 0x3f80_7fff)), 0x3f80)
        XCTAssertEqual(try TOPLOCActivation.bf16Bits(from: Float(bitPattern: 0x3f80_8000)), 0x3f80)
        XCTAssertEqual(try TOPLOCActivation.bf16Bits(from: Float(bitPattern: 0x3f81_8000)), 0x3f82)
        XCTAssertEqual(try TOPLOCActivation.bf16Bits(from: Float(bitPattern: 0x3f80_8001)), 0x3f81)
        XCTAssertEqual(try TOPLOCActivation.bf16Bits(from: Float(bitPattern: 0xbf81_8000)), 0xbf82)
        XCTAssertEqual(try TOPLOCActivation.bf16Bits(from: -0.0), 0)
        XCTAssertEqual(try TOPLOCActivation.bf16Bits(from: Float(bitPattern: 0x8000_0001)), 0)
        for value in [Float.nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try TOPLOCActivation.bf16Bits(from: value))
        }
        XCTAssertThrowsError(try TOPLOCChunkCommitment(
            tokenCount: 1, activations: [.init(index: 42, bf16Bits: 0xff80)])) {
            XCTAssertEqual($0 as? TOPLOCError, .nonFiniteActivation(index: 42))
        }
    }

    func testValidationRejectsInvalidChunksAndCoordinates() throws {
        let chunk = try TOPLOCChunkCommitment(tokenCount: 3, activations: points)
        XCTAssertThrowsError(try TOPLOCChunkCommitment(tokenCount: 33, activations: points)) {
            XCTAssertEqual($0 as? TOPLOCError, .invalidTokenCount(33))
        }
        XCTAssertThrowsError(try TOPLOCChunkCommitment(tokenCount: 1, activations: [])) {
            XCTAssertEqual($0 as? TOPLOCError, .emptyActivations)
        }
        XCTAssertThrowsError(try TOPLOCChunkCommitment(tokenCount: 1, activations: points + [points[0]])) {
            XCTAssertEqual($0 as? TOPLOCError, .duplicateIndex(6))
        }
        XCTAssertThrowsError(try chunk.evaluate(atIndex: 65521)) {
            XCTAssertEqual($0 as? TOPLOCError, .indexOutOfFieldRange(65521))
        }
        XCTAssertThrowsError(try TOPLOCChunkCommitment(bytes: chunk.bytes.dropLast())) {
            XCTAssertEqual($0 as? TOPLOCError, .invalidChunkByteLength(257))
        }
        var invalid = chunk.bytes
        invalid[0] = 2
        XCTAssertThrowsError(try TOPLOCChunkCommitment(bytes: invalid)) {
            XCTAssertEqual($0 as? TOPLOCError, .invalidFormatVersion(2))
        }
        invalid[0] = 1
        invalid[2] = 0xff
        invalid[3] = 0xf1
        XCTAssertThrowsError(try TOPLOCChunkCommitment(bytes: invalid)) {
            XCTAssertEqual($0 as? TOPLOCError, .invalidCoefficient(65521))
        }
    }

    func testOpaqueBlindRefusalAndStreamingChunkBoundary() throws {
        let signer = TestSigner()
        XCTAssertThrowsError(try TOPLOCStreamCollector(requestMode: .opaqueBlind)) {
            XCTAssertEqual($0 as? TOPLOCError, .opaqueBlindRequestForbidden)
        }
        XCTAssertThrowsError(try SignedTOPLOCCommitment.sign(
            requestMode: .opaqueBlind, requestID: "r", modelID: "m", modelWeightHash: "w",
            chipGeneration: "M5", chunks: [], issuedAtMs: 5, signer: signer)) {
            XCTAssertEqual($0 as? TOPLOCError, .opaqueBlindRequestForbidden)
        }
        var collector = try TOPLOCStreamCollector(requestMode: .optInAuditable)
        XCTAssertThrowsError(try collector.finalizeAndSign(
            requestID: "r", modelID: "m", modelWeightHash: "w", chipGeneration: "M5", issuedAtMs: 5, signer: signer)) {
            XCTAssertEqual($0 as? TOPLOCError, .emptyChunks)
        }
        for step in 0..<31 {
            // Each decode step reuses hidden-state indices 0..<hiddenDim.
            let stepHidden: [TOPLOCActivation] = [
                .init(index: 0, bf16Bits: UInt16(0x3f80 + step)),
                .init(index: 1, bf16Bits: 0x4000)
            ]
            XCTAssertNil(try collector.appendToken(activations: stepHidden))
        }
        XCTAssertThrowsError(try collector.appendToken(activations: [
            .init(index: 0, bf16Bits: 9), .init(index: 0, bf16Bits: 3)
        ])) { XCTAssertEqual($0 as? TOPLOCError, .duplicateIndex(0)) }
        let closingHidden: [TOPLOCActivation] = [
            .init(index: 0, bf16Bits: 0x4080), .init(index: 1, bf16Bits: 0x4100)
        ]
        let firstChunk = try XCTUnwrap(collector.appendToken(activations: closingHidden))
        XCTAssertEqual(firstChunk.tokenCount, 32)
        XCTAssertEqual(try firstChunk.evaluate(atIndex: 0), 0x4080)
        XCTAssertNil(try collector.appendToken(activations: [.init(index: 0, bf16Bits: 0x4120)]))
        let envelope = try collector.finalizeAndSign(
            requestID: "r", modelID: "m", modelWeightHash: "w", chipGeneration: "M5", issuedAtMs: 5, signer: signer)
        let counts = try envelope.chunks.map { base64 in
            try TOPLOCChunkCommitment(bytes: XCTUnwrap(Data(base64Encoded: base64))).tokenCount
        }
        XCTAssertEqual(counts, [32, 1])
        XCTAssertTrue(envelope.verifySignature(expectedPublicKeyBase64: signer.publicKeyBase64))
    }

    func testCanonicalTranscriptAndSignatureRejectFieldAndByteTampering() throws {
        let signer = TestSigner()
        let chunk = try TOPLOCChunkCommitment(tokenCount: 3, activations: points)
        let signed = try SignedTOPLOCCommitment.sign(
            requestMode: .canary, requestID: "r☃", modelID: "m", modelWeightHash: "w",
            chipGeneration: "M5", chunks: [chunk], issuedAtMs: -5, signer: signer)
        let transcript = try signed.canonicalTranscript()
        let prefix = transcript.dropLast(chunk.bytes.count).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(prefix, "6461726b626c6f6f6d2d746f706c6f632d763100000000010000000472e29883000000016d0000000177000000024d350000002000000080fffffffffffffffb0000000100000102")
        XCTAssertEqual(transcript.suffix(chunk.bytes.count), chunk.bytes)
        XCTAssertTrue(signed.verifySignature(expectedPublicKeyBase64: signer.publicKeyBase64))
        let sec1 = signer.key.publicKey.x963Representation.base64EncodedString()
        XCTAssertTrue(signed.verifySignature(expectedPublicKeyBase64: sec1))

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(signed)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), [
            "version", "request_id", "model_id", "model_weight_hash", "chip_generation", "chunk_size",
            "top_k", "chunks", "issued_at_ms", "public_key", "signature"
        ])
        func replacing(_ field: String, with value: Any) throws -> SignedTOPLOCCommitment {
            var altered = json
            altered[field] = value
            return try JSONDecoder().decode(
                SignedTOPLOCCommitment.self, from: JSONSerialization.data(withJSONObject: altered))
        }
        XCTAssertTrue(try replacing("public_key", with: sec1)
            .verifySignature(expectedPublicKeyBase64: signer.publicKeyBase64))

        let otherKey = TestSigner().publicKeyBase64
        let mutations: [(String, Any)] = [
            ("version", 2), ("request_id", "r"), ("model_id", "mm"), ("model_weight_hash", "ww"),
            ("chip_generation", "M6"), ("chunk_size", 31), ("top_k", 127), ("chunks", [String]()),
            ("issued_at_ms", -6), ("public_key", otherKey), ("signature", "AAAA")
        ]
        XCTAssertFalse(signed.verifySignature(expectedPublicKeyBase64: otherKey))
        for (name, value) in mutations {
            XCTAssertFalse(try replacing(name, with: value)
                .verifySignature(expectedPublicKeyBase64: signer.publicKeyBase64), name)
        }
        for index in chunk.bytes.indices {
            var bytes = chunk.bytes
            bytes[index] ^= 1
            XCTAssertFalse(try replacing("chunks", with: [bytes.base64EncodedString()])
                .verifySignature(expectedPublicKeyBase64: signer.publicKeyBase64), "chunk byte \(index)")
        }
    }
}
