// Copyright © 2026 Eigen Labs.
//
// Engine wiring for `IncrementalDetokenizationCore`.
//
// The streaming engine's parent `CBv2TextDetokenizerFactory` wraps
// `DetokenizerV2`, which re-decodes every token segment with the tokenizer on
// each token. For a byte-level BPE tokenizer whose tokens are vocabulary byte
// pieces, the decoded stream is the concatenation of those pieces, so the pure
// incremental core emits each complete UTF-8 scalar once with O(1) work per
// token. Incremental decoding defaults on for eligible tokenizers.
// With DARKBLOOM_INCREMENTAL_DETOKENIZER=0 the SDK fallback runs per token
// unless the production Qwen4 batch opt-in also verifies the vocabulary.
// Native completion tracking always uses the original SDK factory.
//
// The wrapper reproduces the parent's trailing-U+FFFD holdback and
// `StopHoldback` composition so push-by-push chunks, stop-string matching, and
// flush output match the parent byte for byte.

import Foundation
import MLXLMCommon

enum IncrementalDetokenizerPolicy {
    static let environmentKey = "DARKBLOOM_INCREMENTAL_DETOKENIZER"

    static func enabled(environment: [String: String]) -> Bool {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return true }
        return !["0", "false", "no", "off"].contains(raw)
    }
}

/// A tokenizer bridge that can expose its decoded vocabulary shape when an
/// eligible detokenization path requests it.
protocol ByteLevelDetokenizationProviding {
    func byteLevelDetokenizationVocabulary() -> ByteLevelDetokenizationVocabulary?
}

/// Token-ID to decoded-piece map for a byte-level BPE tokenizer.
struct ByteLevelDetokenizationVocabulary: Sendable {
    struct AddedToken: Sendable, Equatable {
        let content: String
        let id: Int?
    }

    static let maximumTokenID = (1 << 22) - 1

    private let pieces: [IncrementalDetokenizationCore.Piece]
    private let singleByteIDs: [Int]

    /// Builds and verifies the exact mapping from token IDs to decode pieces.
    /// Returns nil for any vocabulary shape that does not match the byte-level
    /// decoder or whose ID mapping disagrees with the tokenizer.
    init?(
        vocab: [String: Int],
        addedTokens: [AddedToken],
        convertIdToToken: (Int) -> String?
    ) {
        var addedContents = Set<String>()
        var addedByID: [Int: String] = [:]
        for added in addedTokens {
            guard let id = added.id else { continue }
            guard id >= 0, id <= Self.maximumTokenID, !added.content.isEmpty else { return nil }
            if let existing = addedByID[id], existing != added.content { return nil }
            addedByID[id] = added.content
            addedContents.insert(added.content)
        }

        var expectedByID: [Int: String] = [:]
        var tokenToID: [String: Int] = [:]
        for (token, id) in vocab {
            guard id >= 0, id <= Self.maximumTokenID else { return nil }
            if let existing = expectedByID[id], existing != token { return nil }
            expectedByID[id] = token
            if let existing = tokenToID[token], existing != id { return nil }
            tokenToID[token] = id
        }
        for (id, content) in addedByID {
            if let existing = expectedByID[id], existing != content { return nil }
            expectedByID[id] = content
        }
        guard let maximumID = expectedByID.keys.max(), maximumID >= 0 else { return nil }

        var pieces = Array(
            repeating: IncrementalDetokenizationCore.Piece.skip, count: maximumID + 1)
        for (id, token) in expectedByID {
            if addedContents.contains(token) {
                pieces[id] = .text(token)
            } else {
                guard let bytes = Self.bytes(forToken: token) else { return nil }
                pieces[id] = .bytes(bytes)
            }
        }
        // Every ID the tokenizer knows must decode exactly as mapped; an ID it
        // does not know must stay absent, matching `compactMap` in decode.
        for id in 0...maximumID {
            let resolved = convertIdToToken(id)
            if let expected = expectedByID[id] {
                guard resolved == expected else { return nil }
            } else {
                guard resolved == nil else { return nil }
            }
        }

        var byteIDs: [Int] = []
        byteIDs.reserveCapacity(256)
        for value in UInt8.min...UInt8.max {
            guard let token = Self.byteEncoder[value],
                let id = tokenToID[token], !addedContents.contains(token),
                case .bytes(let mapped) = pieces[id], mapped == [value]
            else { return nil }
            byteIDs.append(id)
        }
        self.pieces = pieces
        singleByteIDs = byteIDs
    }

    var singleByteTokenIDs: [Int] { singleByteIDs }

    func piece(for tokenID: Int) -> IncrementalDetokenizationCore.Piece {
        guard tokenID >= 0, tokenID < pieces.count else { return .skip }
        return pieces[tokenID]
    }

    private static let byteEncoder: [UInt8: String] = {
        let direct: [UInt8] =
            Array(UInt8(33)...UInt8(126)) + Array(UInt8(161)...UInt8(172))
            + Array(UInt8(174)...UInt8(255))
        var table: [UInt8: String] = [:]
        for value in direct {
            table[value] = String(UnicodeScalar(value))
        }
        var offset = 256
        for value in UInt8.min...UInt8.max where table[value] == nil {
            table[value] = String(UnicodeScalar(offset)!)
            offset += 1
        }
        return table
    }()

    private static let scalarToByte: [Unicode.Scalar: UInt8] = {
        var table: [Unicode.Scalar: UInt8] = [:]
        for (value, token) in byteEncoder {
            guard let scalar = token.unicodeScalars.first, token.unicodeScalars.count == 1 else {
                continue
            }
            table[scalar] = value
        }
        return table
    }()

    private static func bytes(forToken token: String) -> [UInt8]? {
        let scalars = token.unicodeScalars
        guard token.count == scalars.count else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(scalars.count)
        for scalar in scalars {
            guard let value = scalarToByte[scalar] else { return nil }
            bytes.append(value)
        }
        return bytes
    }
}

enum IncrementalDetokenization {
    /// Returns the incremental factory only when the switch is on, the engine
    /// does not require the SDK's exact `CBv2TextDetokenizerFactory` type for
    /// native completion tracking, and the tokenizer is eligible. Otherwise
    /// uses the SDK fallback. Native tracking never requests batching.
    static func makeDetokenizerFactory(
        tokenizer: any MLXLMCommon.Tokenizer,
        nativeCompletionTracking: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fallbackBatchPush: @autoclosure () -> Bool = false
    ) -> any CBv2DetokenizerFactory {
        guard !nativeCompletionTracking else {
            return CBv2TextDetokenizerFactory(tokenizer: tokenizer)
        }
        let incremental = IncrementalDetokenizerPolicy.enabled(environment: environment)
        guard incremental || fallbackBatchPush(),
            let provider = tokenizer as? ByteLevelDetokenizationProviding,
            let vocabulary = provider.byteLevelDetokenizationVocabulary()
        else {
            return CBv2TextDetokenizerFactory(tokenizer: tokenizer)
        }
        guard incremental else {
            // Only an explicit opt-in with a verified byte vocabulary reaches this path.
            return CBv2TextDetokenizerFactory(tokenizer: tokenizer, batchPush: true)
        }
        return IncrementalByteLevelDetokenizerFactory(vocabulary: vocabulary)
    }
}

final class IncrementalByteLevelDetokenizerFactory: CBv2DetokenizerFactory {
    private let vocabulary: ByteLevelDetokenizationVocabulary

    init(vocabulary: ByteLevelDetokenizationVocabulary) {
        self.vocabulary = vocabulary
    }

    func makeDetokenizer(stopStrings: [String]) -> CBv2IncrementalDetokenizer {
        makeDetokenizer(stopStrings: stopStrings, scope: nil)
    }

    func makeDetokenizer(
        stopStrings: [String], scope: CBv2StopStringScope?
    ) -> CBv2IncrementalDetokenizer {
        IncrementalByteLevelDetokenizer(
            vocabulary: vocabulary,
            holdback: StopHoldback(stopStrings: stopStrings, scope: scope))
    }
}

final class IncrementalByteLevelDetokenizer: CBv2IncrementalDetokenizer {
    private let vocabulary: ByteLevelDetokenizationVocabulary
    private let holdback: StopHoldback
    private var core = IncrementalDetokenizationCore()
    private var pendingReplacementScalars = 0
    private(set) var matchedStopString = false

    init(vocabulary: ByteLevelDetokenizationVocabulary, holdback: StopHoldback) {
        self.vocabulary = vocabulary
        self.holdback = holdback
    }

    func push(_ tokens: [Int]) -> String {
        guard !matchedStopString else { return "" }
        var text = ""
        for token in tokens {
            let delta = core.append(vocabulary.piece(for: token))
            if !delta.isEmpty { text += holdingTrailingReplacements(delta) }
        }
        guard !holdback.isPassthrough else { return text }
        let scan = holdback.ingest(text)
        if scan.stopped { matchedStopString = true }
        return scan.text
    }

    func flush() -> String {
        guard !matchedStopString else { return "" }
        let tail = core.finish()
        let text = String(repeating: "\u{FFFD}", count: pendingReplacementScalars) + tail
        pendingReplacementScalars = 0
        guard !holdback.isPassthrough else { return text }
        let scan = holdback.ingest(text)
        if scan.stopped {
            matchedStopString = true
            return scan.text
        }
        return scan.text + holdback.flush()
    }

    /// Mirrors `DetokenizerV2`'s trailing-U+FFFD holdback: replacement scalars
    /// at the end of the current decoded prefix stay pending until a later
    /// piece makes them interior or the stream flushes.
    private func holdingTrailingReplacements(_ delta: String) -> String {
        if pendingReplacementScalars == 0, delta.unicodeScalars.last?.value != 0xFFFD {
            return delta
        }
        var scalars = [Unicode.Scalar]()
        if pendingReplacementScalars > 0 {
            scalars = Array(
                repeating: UnicodeScalar(0xFFFD)!, count: pendingReplacementScalars)
            pendingReplacementScalars = 0
        }
        scalars.append(contentsOf: delta.unicodeScalars)
        var end = scalars.count
        while end > 0, scalars[end - 1].value == 0xFFFD { end -= 1 }
        pendingReplacementScalars = scalars.count - end
        guard end > 0 else { return "" }
        return String(String.UnicodeScalarView(scalars[0..<end]))
    }
}
