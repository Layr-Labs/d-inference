// Copyright © 2026 Eigen Labs.
//
// Eligibility extraction for the incremental byte-level detokenizer from the
// tokenizer's own configurations. Used by incremental decoding and the opt-in
// Qwen4 SDK batch fallback; a nil vocabulary falls back to the
// parent streaming detokenizer unchanged.

import Foundation
import Hub
import Tokenizers

struct IncrementalByteLevelDecodeConfiguration: @unchecked Sendable {
    struct VocabularyInputs: Equatable, Sendable {
        let vocab: [String: Int]
        let addedTokens: [ByteLevelDetokenizationVocabulary.AddedToken]
    }

    private let tokenizerConfig: Config
    private let tokenizerData: Config

    init(tokenizerConfig: Config, tokenizerData: Config) {
        self.tokenizerConfig = tokenizerConfig
        self.tokenizerData = tokenizerData
    }

    static func vocabularyInputs(
        tokenizerConfig: Config, tokenizerData: Config
    ) -> VocabularyInputs? {
        guard !tokenizerConfig.cleanUpTokenizationSpaces.boolean(or: true) else { return nil }
        guard tokenizerData["model"]["type"].string() == "BPE" else { return nil }
        guard decoderIsPureByteLevel(tokenizerData["decoder"]) else { return nil }
        guard let vocabFields = tokenizerData["model"]["vocab"].dictionary(),
            !vocabFields.isEmpty
        else { return nil }
        var vocab: [String: Int] = [:]
        var seenIDs = Set<Int>()
        vocab.reserveCapacity(vocabFields.count)
        seenIDs.reserveCapacity(vocabFields.count)
        for (key, value) in vocabFields {
            guard let id = value.integer(), id >= 0 else { return nil }
            let token = key.string
            guard vocab[token] == nil, seenIDs.insert(id).inserted else { return nil }
            vocab[token] = id
        }
        var addedTokens: [ByteLevelDetokenizationVocabulary.AddedToken] = []
        for entry in tokenizerData["addedTokens"].array(or: []) {
            guard let content = entry["content"].string() else { continue }
            addedTokens.append(.init(content: content, id: entry["id"].integer()))
        }
        return VocabularyInputs(vocab: vocab, addedTokens: addedTokens)
    }

    func makeVocabulary(
        upstream: any Tokenizers.Tokenizer,
        heldBackBytesEmpty: Bool
    ) -> ByteLevelDetokenizationVocabulary? {
        guard heldBackBytesEmpty,
            let inputs = Self.vocabularyInputs(
                tokenizerConfig: tokenizerConfig, tokenizerData: tokenizerData)
        else { return nil }
        guard let vocabulary = ByteLevelDetokenizationVocabulary(
            vocab: inputs.vocab, addedTokens: inputs.addedTokens,
            convertIdToToken: { upstream.convertIdToToken($0) })
        else { return nil }
        let expectedBytes = String(decoding: Array(UInt8.min...UInt8.max), as: UTF8.self)
        guard upstream.decode(tokens: vocabulary.singleByteTokenIDs, skipSpecialTokens: false)
            == expectedBytes
        else { return nil }
        return vocabulary
    }

    private static func decoderIsPureByteLevel(_ decoder: Config) -> Bool {
        guard let type = decoder.type.string() else { return false }
        switch type {
        case "ByteLevel":
            return true
        case "Sequence":
            let decoders = decoder.decoders.array(or: [])
            return decoders.count == 1 && decoderIsPureByteLevel(decoders[0])
        default:
            return false
        }
    }
}
