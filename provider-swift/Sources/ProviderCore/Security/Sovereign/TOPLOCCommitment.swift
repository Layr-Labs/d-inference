import CryptoKit
import Foundation

public enum TOPLOCRequestMode: Sendable {
    case opaqueBlind
    case optInAuditable
    case canary

    func requireCommitmentPermission() throws {
        guard self != .opaqueBlind else { throw TOPLOCError.opaqueBlindRequestForbidden }
    }
}

public enum TOPLOCError: Error, Sendable, Equatable {
    case opaqueBlindRequestForbidden
    case invalidTokenCount(Int)
    case emptyActivations
    case nonFiniteActivation(index: Int)
    case indexOutOfFieldRange(Int)
    case duplicateIndex(Int)
    case invalidChunkByteLength(Int)
    case invalidFormatVersion(UInt8)
    case invalidCoefficient(UInt16)
    case emptyChunks
    case invalidPublicKey
    case signingFailed(String)
}

public struct TOPLOCActivation: Sendable, Equatable {
    public let index: Int
    public let bf16Bits: UInt16

    public init(index: Int, bf16Bits: UInt16) {
        self.index = index
        self.bf16Bits = bf16Bits == 0x8000 ? 0 : bf16Bits
    }

    public static func bf16Bits(from value: Float) throws -> UInt16 {
        guard value.isFinite else { throw TOPLOCError.nonFiniteActivation(index: 0) }
        let bits = value.bitPattern
        let rounded = UInt16(truncatingIfNeeded: (bits &+ 0x7fff &+ ((bits >> 16) & 1)) >> 16)
        guard isFinite(rounded) else { throw TOPLOCError.nonFiniteActivation(index: 0) }
        return rounded == 0x8000 ? 0 : rounded
    }

    fileprivate static func isFinite(_ bits: UInt16) -> Bool { bits & 0x7f80 != 0x7f80 }
}

public struct TOPLOCChunkCommitment: Sendable, Equatable {
    public static let chunkSizeTokens = 32
    public static let topK = 128
    public static let chunkByteLength = 258
    public static let fieldModulus: UInt32 = 65521
    public static let formatVersion: UInt8 = 1

    public struct VerificationThresholds: Sendable {
        public let maxExponentMismatches: Int
        public let maxMeanMantissaDiff: Double
        public let maxMedianMantissaDiff: Double

        public init(
            maxExponentMismatches: Int = 0, maxMeanMantissaDiff: Double = 0, maxMedianMantissaDiff: Double = 0
        ) {
            self.maxExponentMismatches = maxExponentMismatches
            self.maxMeanMantissaDiff = maxMeanMantissaDiff
            self.maxMedianMantissaDiff = maxMedianMantissaDiff
        }
    }

    public struct Verification: Sendable, Equatable {
        public let accepted: Bool
        public let exponentMismatches: Int
        public let meanMantissaDiff: Double
        public let medianMantissaDiff: Double
    }

    public let tokenCount: Int
    public let coefficients: [UInt16]

    public init(tokenCount: Int, activations: [TOPLOCActivation]) throws {
        try Self.validateTokenCount(tokenCount)
        try Self.validate(activations)
        self.init(tokenCount: tokenCount, validatedActivations: activations)
    }

    public init(tokenCount: Int, hiddenState: [Float]) throws {
        guard !hiddenState.isEmpty else { throw TOPLOCError.emptyActivations }
        let activations = try hiddenState.enumerated().map { index, value in
            do {
                return TOPLOCActivation(index: index, bf16Bits: try TOPLOCActivation.bf16Bits(from: value))
            } catch TOPLOCError.nonFiniteActivation {
                throw TOPLOCError.nonFiniteActivation(index: index)
            }
        }
        try self.init(tokenCount: tokenCount, activations: activations)
    }

    fileprivate init(tokenCount: Int, validatedActivations: [TOPLOCActivation]) {
        self.tokenCount = tokenCount
        var terms = Self.interpolate(Self.topActivations(validatedActivations))
        terms.append(contentsOf: repeatElement(0, count: Self.topK - terms.count))
        self.coefficients = terms
    }

    public init(bytes: Data) throws {
        guard bytes.count == Self.chunkByteLength else {
            throw TOPLOCError.invalidChunkByteLength(bytes.count)
        }
        let start = bytes.startIndex
        guard bytes[start] == Self.formatVersion else { throw TOPLOCError.invalidFormatVersion(bytes[start]) }
        let tokenCount = Int(bytes[start + 1])
        try Self.validateTokenCount(tokenCount)
        var coefficients: [UInt16] = []
        for index in stride(from: start + 2, to: bytes.endIndex, by: 2) {
            let coefficient = UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])
            guard coefficient < Self.fieldModulus else { throw TOPLOCError.invalidCoefficient(coefficient) }
            coefficients.append(coefficient)
        }
        self.tokenCount = tokenCount
        self.coefficients = coefficients
    }

    public var bytes: Data {
        var data = Data([Self.formatVersion, UInt8(tokenCount)])
        for coefficient in coefficients {
            withUnsafeBytes(of: coefficient.bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    public func evaluate(atIndex index: Int) throws -> UInt16 {
        try Self.validateIndex(index)
        return evaluate(at: UInt32(index))
    }

    private func evaluate(at index: UInt32) -> UInt16 {
        UInt16(coefficients.reversed().reduce(UInt32(0)) {
            (Self.multiply($0, index) + UInt32($1)) % Self.fieldModulus
        })
    }

    public func verify(
        against activations: [TOPLOCActivation], thresholds: VerificationThresholds = .init()
    ) throws -> Verification {
        try Self.validate(activations)
        let selected = Self.topActivations(activations)
        var exponentMismatches = 0
        var mantissaDiffs: [Int] = []
        mantissaDiffs.reserveCapacity(selected.count)
        for activation in selected {
            let expected = activation.bf16Bits
            let evaluated = evaluate(at: UInt32(activation.index))
            if !TOPLOCActivation.isFinite(evaluated) || ((expected ^ evaluated) & 0xff80) != 0 {
                exponentMismatches += 1
                continue
            }
            mantissaDiffs.append(abs(Int(expected & 0x7f) - Int(evaluated & 0x7f)))
        }
        guard !mantissaDiffs.isEmpty else {
            return Verification(
                accepted: false, exponentMismatches: exponentMismatches,
                meanMantissaDiff: .infinity, medianMantissaDiff: .infinity)
        }
        mantissaDiffs.sort()
        let count = mantissaDiffs.count
        let mean = Double(mantissaDiffs.reduce(0, +)) / Double(count)
        let median = Double(mantissaDiffs[(count - 1) / 2] + mantissaDiffs[count / 2]) / 2
        return Verification(
            accepted: exponentMismatches <= thresholds.maxExponentMismatches
                && mean <= thresholds.maxMeanMantissaDiff && median <= thresholds.maxMedianMantissaDiff,
            exponentMismatches: exponentMismatches, meanMantissaDiff: mean, medianMantissaDiff: median)
    }

    fileprivate static func validate(_ activations: [TOPLOCActivation]) throws {
        guard !activations.isEmpty else { throw TOPLOCError.emptyActivations }
        var indices: Set<Int> = []
        indices.reserveCapacity(activations.count)
        for activation in activations {
            let index = activation.index
            try validateIndex(index)
            guard TOPLOCActivation.isFinite(activation.bf16Bits) else {
                throw TOPLOCError.nonFiniteActivation(index: index)
            }
            guard indices.insert(index).inserted else { throw TOPLOCError.duplicateIndex(index) }
        }
    }

    private static func validateIndex(_ index: Int) throws {
        guard index >= 0, index < Int(fieldModulus) else { throw TOPLOCError.indexOutOfFieldRange(index) }
    }

    private static func validateTokenCount(_ tokenCount: Int) throws {
        guard (1...chunkSizeTokens).contains(tokenCount) else { throw TOPLOCError.invalidTokenCount(tokenCount) }
    }

    private static func topActivations(_ activations: [TOPLOCActivation]) -> ArraySlice<TOPLOCActivation> {
        activations.sorted {
            let lhs = $0.bf16Bits & 0x7fff
            let rhs = $1.bf16Bits & 0x7fff
            return lhs == rhs ? $0.index < $1.index : lhs > rhs
        }.prefix(topK)
    }

    private static func multiply(_ lhs: UInt32, _ rhs: UInt32) -> UInt32 {
        UInt32((UInt64(lhs) * UInt64(rhs)) % UInt64(fieldModulus))
    }

    private static func subtract(_ lhs: UInt32, _ rhs: UInt32) -> UInt32 {
        (lhs + fieldModulus - rhs) % fieldModulus
    }

    private static func inverse(_ value: UInt32) -> UInt32 {
        var exponent = fieldModulus - 2
        var power = value
        var result: UInt32 = 1
        while exponent > 0 {
            if exponent & 1 == 1 { result = multiply(result, power) }
            power = multiply(power, power)
            exponent >>= 1
        }
        return result
    }

    private static func interpolate(_ points: ArraySlice<TOPLOCActivation>) -> [UInt16] {
        let x = points.map { UInt32($0.index) }
        var divided = points.map { UInt32($0.bf16Bits) }

        for order in 1..<x.count {
            for i in stride(from: x.count - 1, through: order, by: -1) {
                divided[i] = multiply(
                    subtract(divided[i], divided[i - 1]), inverse(subtract(x[i], x[i - order])))
            }
        }

        // Fold the Newton form from the highest term into ascending monomial coefficients.
        var coefficients = [divided[x.count - 1]]
        for i in stride(from: x.count - 2, through: 0, by: -1) {
            coefficients.append(0)
            for j in stride(from: coefficients.count - 1, through: 1, by: -1) {
                coefficients[j] = subtract(coefficients[j - 1], multiply(x[i], coefficients[j]))
            }
            coefficients[0] = subtract(divided[i], multiply(x[i], coefficients[0]))
        }
        return coefficients.map { UInt16($0) }
    }
}

/// Streams decode-step final hidden states and emits one 258-byte commitment
/// per 32-token chunk (from each chunk's closing token hidden state) plus any
/// trailing partial chunk on finalization.
public struct TOPLOCStreamCollector: Sendable {
    private let requestMode: TOPLOCRequestMode
    private var tokens = 0
    private var latestActivations: [TOPLOCActivation] = []
    private var chunks: [TOPLOCChunkCommitment] = []

    public init(requestMode: TOPLOCRequestMode) throws {
        try requestMode.requireCommitmentPermission()
        self.requestMode = requestMode
    }

    @discardableResult
    public mutating func appendToken(activations newActivations: [TOPLOCActivation]) throws -> TOPLOCChunkCommitment? {
        try requestMode.requireCommitmentPermission()
        try TOPLOCChunkCommitment.validate(newActivations)
        latestActivations = newActivations
        tokens += 1
        guard tokens == TOPLOCChunkCommitment.chunkSizeTokens else { return nil }

        let chunk = TOPLOCChunkCommitment(tokenCount: tokens, validatedActivations: latestActivations)
        chunks.append(chunk)
        latestActivations.removeAll(keepingCapacity: true)
        tokens = 0
        return chunk
    }

    public func finalizeAndSign(
        requestID: String, modelID: String, modelWeightHash: String, chipGeneration: String,
        issuedAtMs: Int64, signer: any AttestationSigner
    ) throws -> SignedTOPLOCCommitment {
        try requestMode.requireCommitmentPermission()
        var finalized = chunks
        if tokens > 0 {
            finalized.append(TOPLOCChunkCommitment(tokenCount: tokens, validatedActivations: latestActivations))
        }
        return try SignedTOPLOCCommitment.sign(
            requestMode: requestMode, requestID: requestID, modelID: modelID, modelWeightHash: modelWeightHash,
            chipGeneration: chipGeneration, chunks: finalized, issuedAtMs: issuedAtMs, signer: signer)
    }
}

public struct SignedTOPLOCCommitment: Codable, Sendable, Equatable {
    public static let envelopeVersion = 1
    public static let signingLabel = "darkbloom-toploc-v1\0"

    public let version: Int
    public let requestID: String
    public let modelID: String
    public let modelWeightHash: String
    public let chipGeneration: String
    public let chunkSize: Int
    public let topK: Int
    public let chunks: [String]
    public let issuedAtMs: Int64
    public let publicKey: String
    public let signature: String

    enum CodingKeys: String, CodingKey {
        case version, chunks, signature
        case requestID = "request_id"
        case modelID = "model_id"
        case modelWeightHash = "model_weight_hash"
        case chipGeneration = "chip_generation"
        case chunkSize = "chunk_size"
        case topK = "top_k"
        case issuedAtMs = "issued_at_ms"
        case publicKey = "public_key"
    }

    public static func sign(
        requestMode: TOPLOCRequestMode, requestID: String, modelID: String, modelWeightHash: String,
        chipGeneration: String, chunks: [TOPLOCChunkCommitment], issuedAtMs: Int64, signer: any AttestationSigner
    ) throws -> Self {
        try requestMode.requireCommitmentPermission()
        let bytes = chunks.map(\.bytes)
        let transcript = try makeTranscript(
            requestID: requestID, modelID: modelID, modelWeightHash: modelWeightHash,
            chipGeneration: chipGeneration, issuedAtMs: issuedAtMs, chunks: bytes)
        let publicKey = signer.publicKeyBase64
        _ = try decodePublicKey(publicKey)
        let signature: Data
        do {
            signature = try withDataIndependentTiming { try signer.sign(transcript) }
        } catch {
            throw TOPLOCError.signingFailed(String(describing: error))
        }
        return Self(
            version: envelopeVersion, requestID: requestID, modelID: modelID, modelWeightHash: modelWeightHash,
            chipGeneration: chipGeneration, chunkSize: TOPLOCChunkCommitment.chunkSizeTokens,
            topK: TOPLOCChunkCommitment.topK, chunks: bytes.map { $0.base64EncodedString() },
            issuedAtMs: issuedAtMs, publicKey: publicKey, signature: signature.base64EncodedString())
    }

    public func verifySignature(expectedPublicKeyBase64: String) -> Bool {
        guard let key = try? Self.decodePublicKey(publicKey),
              let expectedKey = try? Self.decodePublicKey(expectedPublicKeyBase64),
              key.rawRepresentation == expectedKey.rawRepresentation,
              let signatureBytes = Self.decodeBase64(signature),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signatureBytes),
              let transcript = try? canonicalTranscript() else { return false }
        return key.isValidSignature(signature, for: transcript)
    }

    public func canonicalTranscript() throws -> Data {
        guard version == Self.envelopeVersion, chunkSize == TOPLOCChunkCommitment.chunkSizeTokens,
              topK == TOPLOCChunkCommitment.topK else {
            throw TOPLOCError.signingFailed("Invalid TOPLOC envelope parameters")
        }
        let bytes = try chunks.map { chunk in
            guard let bytes = Self.decodeBase64(chunk) else { throw TOPLOCError.invalidChunkByteLength(0) }
            _ = try TOPLOCChunkCommitment(bytes: bytes)
            return bytes
        }
        return try Self.makeTranscript(
            requestID: requestID, modelID: modelID, modelWeightHash: modelWeightHash,
            chipGeneration: chipGeneration, issuedAtMs: issuedAtMs, chunks: bytes)
    }

    private static func makeTranscript(
        requestID: String, modelID: String, modelWeightHash: String, chipGeneration: String,
        issuedAtMs: Int64, chunks: [Data]
    ) throws -> Data {
        guard !chunks.isEmpty else { throw TOPLOCError.emptyChunks }
        var transcript = Data(signingLabel.utf8)
        func appendInteger(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.bigEndian) { transcript.append(contentsOf: $0) }
        }
        func appendLength(_ count: Int) throws {
            guard let length = UInt32(exactly: count) else {
                throw TOPLOCError.signingFailed("TOPLOC transcript length exceeds UInt32")
            }
            appendInteger(length)
        }
        appendInteger(UInt32(envelopeVersion))
        for field in [requestID, modelID, modelWeightHash, chipGeneration] {
            try appendLength(field.utf8.count)
            transcript.append(contentsOf: field.utf8)
        }
        appendInteger(UInt32(TOPLOCChunkCommitment.chunkSizeTokens))
        appendInteger(UInt32(TOPLOCChunkCommitment.topK))
        appendInteger(issuedAtMs)
        try appendLength(chunks.count)
        for chunk in chunks {
            try appendLength(chunk.count)
            transcript.append(chunk)
        }
        return transcript
    }

    private static func decodeBase64(_ encoded: String) -> Data? {
        guard let bytes = Data(base64Encoded: encoded), bytes.base64EncodedString() == encoded else { return nil }
        return bytes
    }

    private static func decodePublicKey(_ encoded: String) throws -> P256.Signing.PublicKey {
        if let bytes = decodeBase64(encoded) {
            if bytes.count == 64, let key = try? P256.Signing.PublicKey(rawRepresentation: bytes) { return key }
            if bytes.count == 65, let key = try? P256.Signing.PublicKey(x963Representation: bytes) { return key }
        }
        throw TOPLOCError.invalidPublicKey
    }
}
