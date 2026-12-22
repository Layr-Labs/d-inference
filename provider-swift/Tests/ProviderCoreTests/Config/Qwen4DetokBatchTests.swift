// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

private struct CollapsingBatchTokenizer: MLXLMCommon.Tokenizer {
    let pieces: [Int: String]

    static func collapse(_ text: String) -> String {
        text.replacingOccurrences(of: " {2,},", with: " ,", options: .regularExpression)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        Self.collapse(tokenIds.compactMap { pieces[$0] }.joined())
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { [] }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { throw TokenizerError.missingChatTemplate }
}

/// Exercise the provider's real vocabulary validator with one token per byte.
/// IDs are raw bytes. The tokenizer exposes the corresponding ByteLevel spellings.
private final class ProbedByteTokenizer: MLXLMCommon.Tokenizer, ByteLevelDetokenizationProviding,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var checks = 0
    private var windows: [[Int]] = []
    private let mismatched: Bool

    static let spellings: [String] = {
        var next = 256
        return (0..<256).map { byte in
            switch byte {
            case 33...126, 161...172, 174...255:
                return String(UnicodeScalar(byte)!)
            default:
                defer { next += 1 }
                return String(UnicodeScalar(next)!)
            }
        }
    }()

    init(mismatched: Bool) { self.mismatched = mismatched }

    var verificationCount: Int { lock.withLock { checks } }
    var decodeWindows: [[Int]] { lock.withLock { windows } }

    func byteLevelDetokenizationVocabulary() -> ByteLevelDetokenizationVocabulary? {
        lock.withLock { checks += 1 }
        let vocab = Dictionary(
            uniqueKeysWithValues: Self.spellings.enumerated().map { ($0.element, $0.offset) })
        return ByteLevelDetokenizationVocabulary(
            vocab: vocab, addedTokens: [], convertIdToToken: { self.convertIdToToken($0) })
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        text.utf8.map { Int($0) }
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        lock.withLock { windows.append(tokenIds) }
        return String(decoding: tokenIds.map { UInt8($0) }, as: UTF8.self)
    }

    func convertTokenToId(_ token: String) -> Int? { Self.spellings.firstIndex(of: token) }
    func convertIdToToken(_ id: Int) -> String? {
        guard Self.spellings.indices.contains(id) else { return nil }
        return Self.spellings[mismatched && id == 255 ? 254 : id]
    }

    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { throw TokenizerError.missingChatTemplate }
}

@Suite("Qwen4 batched detokenization switch")
struct Qwen4DetokBatchTests {
    @Test func localLoaderRetainsVerifiedBytesForTheOptInFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let vocab = Dictionary(uniqueKeysWithValues: ProbedByteTokenizer.spellings.enumerated().map {
            ($0.element, $0.offset)
        })
        let data: [String: Any] = [
            "model": ["type": "BPE", "vocab": vocab, "merges": [String]()],
            "decoder": ["type": "ByteLevel"], "added_tokens": [],
        ]
        try JSONSerialization.data(withJSONObject: data).write(to: root.appendingPathComponent("tokenizer.json"))
        try Data(#"{"model_type":"qwen4_moe"}"#.utf8).write(to: root.appendingPathComponent("config.json"))
        try Data(#"{"tokenizer_class":"Qwen4Tokenizer","clean_up_tokenization_spaces":false}"#.utf8)
            .write(to: root.appendingPathComponent("tokenizer_config.json"))
        try Data("{{ messages }}".utf8).write(to: root.appendingPathComponent("chat_template.jinja"))

        for batch in [false, true] {
            var env = [IncrementalDetokenizerPolicy.environmentKey: "0"]
            if batch { env[Qwen4DetokBatch.environmentKey] = "1" }
            let tokenizer = try await LocalTokenizerLoader(environment: env).load(from: root)
            let provider = try #require(tokenizer as? any ByteLevelDetokenizationProviding)
            let ids = provider.byteLevelDetokenizationVocabulary()?.singleByteTokenIDs
            #expect(ids == (batch ? Array(0..<256) : nil))
            let factory = IncrementalDetokenization.makeDetokenizerFactory(
                tokenizer: tokenizer, environment: env,
                fallbackBatchPush: Qwen4DetokBatch.enabled(modelType: "qwen4_moe", environment: env))
            let stream = factory.makeDetokenizer(stopStrings: ["STOP"])
            let first = stream.push([65, 195])
            let second = stream.push([169, 83, 84])
            #expect(!stream.matchedStopString)
            let last = stream.push([79, 80, 90])
            #expect(Array((first + second + last).utf8) == [65, 195, 169])
            #expect(stream.matchedStopString)
            #expect(stream.push([90]).isEmpty)
            #expect(stream.flush().isEmpty)
        }
    }

    @Test func verifiedMappingSelectsOnlyTheRequestedFallback() {
        let ids = [65, 195, 169]  // A followed by a two-byte UTF-8 scalar.
        let sequential = [[65], [65, 195], ids]
        let cases: [(
            incremental: String?, batch: String?, native: Bool, mismatch: Bool,
            probes: Int, windows: [[Int]]
        )] = [
            ("0", "1", false, false, 1, [ids]),
            ("0", "1", false, true, 1, sequential),
            ("0", nil, false, false, 0, sequential),
            (nil, "1", false, false, 1, []),
            ("0", "1", true, false, 0, sequential),
        ]
        for row in cases {
            var environment: [String: String] = [:]
            environment[IncrementalDetokenizerPolicy.environmentKey] = row.incremental
            environment[Qwen4DetokBatch.environmentKey] = row.batch
            let tokenizer = ProbedByteTokenizer(mismatched: row.mismatch)
            let factory = IncrementalDetokenization.makeDetokenizerFactory(
                tokenizer: tokenizer, nativeCompletionTracking: row.native,
                environment: environment,
                fallbackBatchPush: Qwen4DetokBatch.enabled(
                    modelType: "qwen4_moe", environment: environment))
            #expect(tokenizer.verificationCount == row.probes)
            let plain = factory.makeDetokenizer(stopStrings: [])
            let text = plain.push(ids)
            #expect(Array(text.utf8) == [65, 195, 169])
            #expect(tokenizer.decodeWindows == row.windows)
            #expect(!plain.matchedStopString)
            #expect(plain.flush().isEmpty)

            let stopped = factory.makeDetokenizer(stopStrings: ["STOP"])
            let first = stopped.push([65, 83, 84])
            #expect(!stopped.matchedStopString)
            let last = stopped.push([79, 80, 90])
            #expect(Array((first + last).utf8) == [65])
            #expect(stopped.matchedStopString)
            #expect(stopped.flush().isEmpty)
        }
    }

    @Test func rewritingVocabularyNeverBatchesEvenWithAnExplicitOptIn() {
        let tokenizer = CollapsingBatchTokenizer(pieces: [1: "  ", 2: ","])
        for incremental in ["1", "0"] {
            for native in [false, true] {
                var probes = 0
                func requestBatch() -> Bool {
                    probes += 1
                    return true
                }
                let factory = IncrementalDetokenization.makeDetokenizerFactory(
                    tokenizer: tokenizer, nativeCompletionTracking: native,
                    environment: [IncrementalDetokenizerPolicy.environmentKey: incremental],
                    fallbackBatchPush: requestBatch())
                #expect(probes == (native || incremental == "1" ? 0 : 1))
                let plain = factory.makeDetokenizer(stopStrings: [])
                #expect(Array(plain.push([1, 2]).utf8) == [32, 32, 44])
                #expect(plain.flush().isEmpty)
                let stopped = factory.makeDetokenizer(stopStrings: ["  ,"])
                #expect(stopped.push([1, 2]).isEmpty)
                #expect(stopped.matchedStopString)
                #expect(stopped.flush().isEmpty)
            }
        }
    }

    @Test func optInRequiresAQwen4A3BTargetAndAnOnWord() {
        let key = Qwen4DetokBatch.environmentKey
        for modelType in ["qwen4_moe", "qwen4_moe_text", "Qwen4_MoE_Text "] {
            #expect(Qwen4DetokBatch.enabled(modelType: modelType, environment: [key: "1"]))
            for value in ["on", "true", " TRUE ", "yes", "Yes"] {
                #expect(
                    Qwen4DetokBatch.enabled(modelType: modelType, environment: [key: value]),
                    "\(modelType) \(value)")
            }
            for value in ["0", "off", "false", "no", "", "2", "stages"] {
                #expect(
                    !Qwen4DetokBatch.enabled(modelType: modelType, environment: [key: value]),
                    "\(modelType) \(value)")
            }
            #expect(!Qwen4DetokBatch.enabled(modelType: modelType, environment: [:]))
        }
    }

    @Test func flashNextAndOtherModelFamiliesNeverTakeIt() {
        let key = Qwen4DetokBatch.environmentKey
        for modelType in [
            "qwen4_exp", "qwen4_exp_text", "qwen35", "qwen4_moe_vl", "",
            "qwen4_moe_text_extra", "qwen4_moe_extra",
        ] {
            for value in ["1", "true", "yes", "on"] {
                #expect(
                    !Qwen4DetokBatch.enabled(modelType: modelType, environment: [key: value]),
                    "\(modelType) \(value)")
            }
        }
        #expect(!Qwen4DetokBatch.enabled(modelType: nil, environment: [key: "1"]))
    }

    @Test func launchAgentForwardsTheSwitch() {
        let key = Qwen4DetokBatch.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }

    @Test func overridingTheSwitchDropsTheReviewedServingProfile() {
        let key = Qwen4DetokBatch.environmentKey
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([:]))
        for value in ["1", "0", "off", "on"] {
            #expect(
                !ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: value]), "\(value)")
        }
    }
}
