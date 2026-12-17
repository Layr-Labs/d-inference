import Foundation
import Hub
import MLXLMCommon
import Testing
@testable import ProviderCore

struct IncrementalByteLevelDetokenizerTests {
    private struct Fixture {
        static let byteEncoder: [UInt8: String] = {
            let direct: [UInt8] =
                Array(UInt8(33)...UInt8(126)) + Array(UInt8(161)...UInt8(172))
                + Array(UInt8(174)...UInt8(255))
            var table: [UInt8: String] = [:]
            for value in direct { table[value] = String(UnicodeScalar(value)) }
            var offset = 256
            for value in UInt8.min...UInt8.max where table[value] == nil {
                table[value] = String(UnicodeScalar(offset)!)
                offset += 1
            }
            return table
        }()

        static let scalarToByte: [Unicode.Scalar: UInt8] = Dictionary(
            uniqueKeysWithValues: Fixture.byteEncoder.map {
                (String($0.value).unicodeScalars.first!, $0.key)
            })

        static func tokenString(_ bytes: [UInt8]) -> String {
            bytes.map { Fixture.byteEncoder[$0]! }.joined()
        }

        static let vocab: [String: Int] = {
            var vocab: [String: Int] = [:]
            for value in UInt8.min...UInt8.max {
                vocab[Fixture.tokenString([value])] = 5000 + ((Int(value) * 37) % 256)
            }
            vocab[Fixture.tokenString([0x61, 0x62])] = 100
            vocab[Fixture.tokenString([0xC3, 0xA9])] = 101
            vocab[Fixture.tokenString([0xF0, 0x9F, 0x98, 0x80])] = 102
            vocab[Fixture.tokenString([0xE2, 0x82])] = 103
            return vocab
        }()

        static let addedTokens: [ByteLevelDetokenizationVocabulary.AddedToken] = [
            .init(content: "<|im_end|>", id: 200),
            .init(content: "→end", id: 201),
            .init(content: "abc", id: 202),
        ]

        static let byteIDs: [Int] = (0..<256).map {
            Fixture.vocab[Fixture.byteEncoder[UInt8($0)]!]!
        }
    }

    private final class FakeTokenizer: MLXLMCommon.Tokenizer, ByteLevelDetokenizationProviding,
        @unchecked Sendable
    {
        let byID: [Int: String]
        let idByToken: [String: Int]
        let addedContents: Set<String>
        let vocabulary: ByteLevelDetokenizationVocabulary?
        private(set) var vocabularyRequests = 0

        init(buildVocabulary: Bool = true) {
            var byID: [Int: String] = [:]
            for (token, id) in Fixture.vocab { byID[id] = token }
            for entry in Fixture.addedTokens {
                if let id = entry.id { byID[id] = entry.content }
            }
            self.byID = byID
            var idByToken: [String: Int] = [:]
            for (token, id) in Fixture.vocab { idByToken[token] = id }
            for entry in Fixture.addedTokens {
                if let id = entry.id { idByToken[entry.content] = id }
            }
            self.idByToken = idByToken
            addedContents = Set(Fixture.addedTokens.compactMap { $0.id == nil ? nil : $0.content })
            vocabulary = buildVocabulary
                ? ByteLevelDetokenizationVocabulary(
                    vocab: Fixture.vocab, addedTokens: Fixture.addedTokens,
                    convertIdToToken: { byID[$0] })
                : nil
        }

        func encode(text: String, addSpecialTokens: Bool) -> [Int] { [] }

        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
            var out = ""
            var pending: [UInt8] = []
            func flush() {
                if !pending.isEmpty {
                    out += String(decoding: pending, as: UTF8.self)
                    pending.removeAll(keepingCapacity: true)
                }
            }
            for id in tokenIds {
                guard let token = byID[id] else { continue }
                if addedContents.contains(token) {
                    flush()
                    out += token
                } else {
                    for character in token {
                        let string = String(character)
                        guard string.unicodeScalars.count == 1,
                            let scalar = string.unicodeScalars.first,
                            let byte = Fixture.scalarToByte[scalar]
                        else { return "" }
                        pending.append(byte)
                    }
                }
            }
            flush()
            return out
        }

        func convertTokenToId(_ token: String) -> Int? { idByToken[token] }
        func convertIdToToken(_ id: Int) -> String? { byID[id] }
        var bosToken: String? { nil }
        var eosToken: String? { nil }
        var unknownToken: String? { nil }
        func applyChatTemplate(
            messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
            additionalContext: [String: any Sendable]?
        ) throws -> [Int] { [] }

        func byteLevelDetokenizationVocabulary() -> ByteLevelDetokenizationVocabulary? {
            vocabularyRequests += 1
            return vocabulary
        }
    }

    private final class IneligibleTokenizer: MLXLMCommon.Tokenizer, @unchecked Sendable {
        func encode(text: String, addSpecialTokens: Bool) -> [Int] { [] }
        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "x" }
        func convertTokenToId(_ token: String) -> Int? { nil }
        func convertIdToToken(_ id: Int) -> String? { nil }
        var bosToken: String? { nil }
        var eosToken: String? { nil }
        var unknownToken: String? { nil }
        func applyChatTemplate(
            messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
            additionalContext: [String: any Sendable]?
        ) throws -> [Int] { [] }
    }

    private static let enabled: [String: String] = [
        "DARKBLOOM_INCREMENTAL_DETOKENIZER": "1"
    ]

    @Test func policyDefaultsOnWithRollbackAndLaunchAgentForwards() {
        #expect(IncrementalDetokenizerPolicy.enabled(environment: [:]))
        #expect(!IncrementalDetokenizerPolicy.enabled(environment: [
            "DARKBLOOM_INCREMENTAL_DETOKENIZER": "0"
        ]))
        #expect(!IncrementalDetokenizerPolicy.enabled(environment: [
            "DARKBLOOM_INCREMENTAL_DETOKENIZER": "off"
        ]))
        #expect(!IncrementalDetokenizerPolicy.enabled(environment: [
            "DARKBLOOM_INCREMENTAL_DETOKENIZER": "false"
        ]))
        for raw in ["", "1", "true", " TRUE ", "yes", "on"] {
            #expect(IncrementalDetokenizerPolicy.enabled(environment: [
                "DARKBLOOM_INCREMENTAL_DETOKENIZER": raw
            ]))
        }
        let key = IncrementalDetokenizerPolicy.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [])[key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"], injected: [])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:], injected: [])[key] == nil)
    }

    @Test func factoryFallsBackToParentWhenOffNativeOrIneligible() {
        let tokenizer = FakeTokenizer()
        let off = IncrementalDetokenization.makeDetokenizerFactory(
            tokenizer: tokenizer, environment: ["DARKBLOOM_INCREMENTAL_DETOKENIZER": "0"])
        #expect(off is CBv2TextDetokenizerFactory)
        #expect(off.makeDetokenizer(stopStrings: []) is CBv2TextDetokenizer)
        #expect(tokenizer.vocabularyRequests == 0)

        let native = IncrementalDetokenization.makeDetokenizerFactory(
            tokenizer: tokenizer, nativeCompletionTracking: true,
            environment: Self.enabled)
        #expect(native is CBv2TextDetokenizerFactory)
        #expect(tokenizer.vocabularyRequests == 0)

        let ineligible = IncrementalDetokenization.makeDetokenizerFactory(
            tokenizer: IneligibleTokenizer(), environment: Self.enabled)
        #expect(ineligible is CBv2TextDetokenizerFactory)

        let nilVocabulary = FakeTokenizer(buildVocabulary: false)
        let fallback = IncrementalDetokenization.makeDetokenizerFactory(
            tokenizer: nilVocabulary, environment: Self.enabled)
        #expect(fallback is CBv2TextDetokenizerFactory)

        let on = IncrementalDetokenization.makeDetokenizerFactory(
            tokenizer: tokenizer, environment: Self.enabled)
        #expect(on is IncrementalByteLevelDetokenizerFactory)
        #expect(tokenizer.vocabularyRequests == 1)
        #expect(on.makeDetokenizer(stopStrings: []) is IncrementalByteLevelDetokenizer)
    }

    private func expectParity(
        _ tokens: [Int], stopStrings: [String], scope: CBv2StopStringScope? = nil,
        batchSize: Int, tokenizer: FakeTokenizer, incremental: any CBv2DetokenizerFactory
    ) {
        let parent = CBv2TextDetokenizerFactory(tokenizer: tokenizer)
            .makeDetokenizer(stopStrings: stopStrings, scope: scope)
        let child = incremental.makeDetokenizer(stopStrings: stopStrings, scope: scope)
        var parentText = ""
        var childText = ""
        var index = 0
        while index < tokens.count {
            let end = min(tokens.count, index + batchSize)
            let batch = Array(tokens[index..<end])
            let p = parent.push(batch)
            let c = child.push(batch)
            parentText += p
            childText += c
            #expect(p == c)
            #expect(parent.matchedStopString == child.matchedStopString)
            if p != c || parent.matchedStopString != child.matchedStopString { return }
            index = end
        }
        let pf = parent.flush()
        let cf = child.flush()
        parentText += pf
        childText += cf
        #expect(pf == cf)
        #expect(parentText == childText)
        if stopStrings.isEmpty {
            #expect(childText == tokenizer.decode(tokenIds: tokens, skipSpecialTokens: false))
        }
    }

    @Test func incrementalOutputMatchesParentByteForByte() {
        let tokenizer = FakeTokenizer()
        let incremental = IncrementalDetokenization.makeDetokenizerFactory(
            tokenizer: tokenizer, environment: Self.enabled)
        let sample = Fixture.byteIDs + [100, 101, 102, 103, 200, 201, 202, 6000, 6001]
        for stop in [[], ["abc"], ["→end"], ["é"], ["\n"], ["abc", "<|im_end|>", "→"]] {
            for batch in [1, 2, 3, 7, 100] {
                for _ in 0..<8 {
                    var state = UInt64(stop.count + batch * 17 + 1)
                    var sequence: [Int] = []
                    let count = Int(state % 60) + 1
                    for _ in 0..<count {
                        state ^= state << 13
                        state ^= state >> 7
                        state ^= state << 17
                        sequence.append(sample[Int(state % UInt64(sample.count))])
                    }
                    expectParity(sequence, stopStrings: stop, batchSize: batch,
                        tokenizer: tokenizer, incremental: incremental)
                }
            }
        }
        let longTokens = (0..<1100).map { Fixture.byteIDs[($0 * 7) % 256] }
        for batch in [1, 17] {
            expectParity(longTokens, stopStrings: ["abc", "→"], batchSize: batch,
                tokenizer: tokenizer, incremental: incremental)
        }
        let malformed: [[UInt8]] = [
            [0x80], [0x82, 0x41], [0x41, 0x82], [0xE2, 0x82, 0x41], [0xE2, 0x82, 0xAC],
            [0xFF, 0xFE, 0x41], [0xC2, 0x41], [0xF0, 0x9F, 0x98], [0xED, 0xA0, 0x80],
            [0xE2, 0x82, 0xAC, 0x80, 0x41],
        ]
        for bytes in malformed {
            let ids = bytes.map { Fixture.vocab[Fixture.byteEncoder[$0]!]! }
            expectParity(ids, stopStrings: [], batchSize: 1,
                tokenizer: tokenizer, incremental: incremental)
            let mixed = ids + [201, 200] + ids
            expectParity(mixed, stopStrings: ["→"], batchSize: 1,
                tokenizer: tokenizer, incremental: incremental)
        }
        let scopes: [CBv2StopStringScope] = [
            CBv2StopStringScope(opener: "<think>", openerEnd: nil, closers: ["</think>"]),
            CBv2StopStringScope(
                excluding: [.init(opener: "<think>", closers: ["</think>"])], startingInside: false),
        ]
        let scopedTokens = [200, 201, 202] + Array(Fixture.byteIDs.prefix(80)) + [100, 101]
        for scope in scopes {
            for batch in [1, 5] {
                expectParity(scopedTokens, stopStrings: ["abc", "→", "é"], scope: scope,
                    batchSize: batch, tokenizer: tokenizer, incremental: incremental)
            }
        }
    }

    @Test func vocabularyRejectsIneligibleShapes() {
        let vocab = Fixture.vocab
        let byID: [Int: String] = {
            var map = Dictionary(uniqueKeysWithValues: vocab.map { ($0.value, $0.key) })
            for entry in Fixture.addedTokens {
                if let id = entry.id { map[id] = entry.content }
            }
            return map
        }()
        #expect(ByteLevelDetokenizationVocabulary(
            vocab: vocab, addedTokens: Fixture.addedTokens,
            convertIdToToken: { byID[$0] }) != nil)
        var missingByte = vocab
        missingByte.removeValue(forKey: Fixture.byteEncoder[0]!)
        #expect(ByteLevelDetokenizationVocabulary(
            vocab: missingByte, addedTokens: Fixture.addedTokens,
            convertIdToToken: { id in missingByte.first { $0.value == id }?.key }) == nil)
        var unmapped = vocab
        unmapped["→"] = 999
        #expect(ByteLevelDetokenizationVocabulary(
            vocab: unmapped, addedTokens: Fixture.addedTokens,
            convertIdToToken: { id in unmapped.first { $0.value == id }?.key }) == nil)
        #expect(ByteLevelDetokenizationVocabulary(
            vocab: vocab, addedTokens: Fixture.addedTokens,
            convertIdToToken: { id in id == 4000 ? "ghost" : byID[id] }) == nil)
        #expect(ByteLevelDetokenizationVocabulary(
            vocab: vocab, addedTokens: Fixture.addedTokens,
            convertIdToToken: { id in id == 201 ? "wrong" : byID[id] }) == nil)
        #expect(ByteLevelDetokenizationVocabulary(
            vocab: vocab, addedTokens: [
                .init(content: "a", id: 100), .init(content: "b", id: 100),
            ], convertIdToToken: { _ in nil }) == nil)
        #expect(ByteLevelDetokenizationVocabulary(
            vocab: vocab, addedTokens: [.init(content: "", id: 300)],
            convertIdToToken: { id in id == 300 ? "" : byID[id] }) == nil)
        let vocabulary = ByteLevelDetokenizationVocabulary(
            vocab: vocab, addedTokens: Fixture.addedTokens, convertIdToToken: { byID[$0] })
        #expect(vocabulary?.singleByteTokenIDs.count == 256)
        #expect(vocabulary?.piece(for: 6000) == .skip)
        #expect(vocabulary?.piece(for: -1) == .skip)
        #expect(vocabulary?.piece(for: ByteLevelDetokenizationVocabulary.maximumTokenID + 1) == .skip)
        #expect(vocabulary?.piece(for: 100) == .bytes([0x61, 0x62]))
        #expect(vocabulary?.piece(for: 201) == .text("→end"))
    }

    @Test func decodeConfigurationRequiresByteLevelBPEAndCleanupOff() throws {
        let byteLevelJSON = """
            {"model":{"type":"BPE","vocab":{"a":0,"b":1}},"decoder":{"type":"ByteLevel"},"addedTokens":[]}
            """
        let sequenceJSON = """
            {"model":{"type":"BPE","vocab":{"a":0}},"decoder":{"type":"Sequence","decoders":[{"type":"ByteLevel"}]},"addedTokens":[]}
            """
        let byteFallbackJSON = """
            {"model":{"type":"BPE","vocab":{"a":0}},"decoder":{"type":"ByteFallback"},"addedTokens":[]}
            """
        let unigramJSON = """
            {"model":{"type":"Unigram","vocab":{"a":0}},"decoder":{"type":"ByteLevel"},"addedTokens":[]}
            """
        let twoDecodersJSON = """
            {"model":{"type":"BPE","vocab":{"a":0}},"decoder":{"type":"Sequence","decoders":[{"type":"ByteLevel"},{"type":"ByteLevel"}]},"addedTokens":[]}
            """
        let negativeIDJSON = """
            {"model":{"type":"BPE","vocab":{"a":-1}},"decoder":{"type":"ByteLevel"},"addedTokens":[]}
            """
        let cleanConfig = try JSONDecoder().decode(
            Config.self, from: Data("{\"clean_up_tokenization_spaces\":false}".utf8))
        let cleanupConfig = try JSONDecoder().decode(
            Config.self, from: Data("{\"clean_up_tokenization_spaces\":true}".utf8))
        let missingCleanupConfig = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        func inputs(_ tokenizerData: String, _ tokenizerConfig: Config) -> Bool {
            guard let data = try? JSONDecoder().decode(Config.self, from: Data(tokenizerData.utf8))
            else { return false }
            return IncrementalByteLevelDecodeConfiguration.vocabularyInputs(
                tokenizerConfig: tokenizerConfig, tokenizerData: data) != nil
        }
        #expect(inputs(byteLevelJSON, cleanConfig))
        #expect(inputs(sequenceJSON, cleanConfig))
        #expect(!inputs(byteLevelJSON, cleanupConfig))
        #expect(!inputs(byteLevelJSON, missingCleanupConfig))
        #expect(!inputs(byteFallbackJSON, cleanConfig))
        #expect(!inputs(unigramJSON, cleanConfig))
        #expect(!inputs(twoDecodersJSON, cleanConfig))
        #expect(!inputs(negativeIDJSON, cleanConfig))
        #expect(inputs(#"{"model":{"type":"BPE","vocab":{"a":0,"b":0}},"decoder":{"type":"ByteLevel"},"addedTokens":[]}"#, cleanConfig) == false)
        #expect(inputs(#"{"model":{"type":"BPE","vocab":{}},"decoder":{"type":"ByteLevel"},"addedTokens":[]}"#, cleanConfig) == false)
        #expect(inputs(#"{"model":{"type":"BPE","vocab":{"a":0}},"decoder":{"type":"ByteLevel"},"addedTokens":[{"content":"<s>","id":5}]}"#, cleanConfig))
    }
}
