import Foundation
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

/// JSON `response_format` answers to requests with images or video take the
/// text path's grammar on the media path (`MediaJSONAnswers`).
@Suite("JSON answers with media")
struct MediaJSONAnswersTests {
    private typealias F = GemmaAnswerFixture
    private static let handle = TokenizerHandle(GemmaPieceTestTokenizer(), toolConstraintContractVerified: true)

    private func prompt(thinking: Bool = false) -> [Int] {
        F.tokenizer.encode(text: GemmaPieceTestTokenizer.prompt(thinking: thinking), addSpecialTokens: false)
    }

    private func constraint(_ request: OpenAIChatCompletionRequest, modelType: String? = "gemma4",
                            thinking: Bool = false, pair: Bool = false, runsConstraints: Bool = true,
                            enabled: Bool = true) -> (any CBv2TokenConstraint)? {
        MediaJSONAnswers.constraint(request: request, tokenizer: Self.handle, modelID: request.model,
            modelType: modelType, defaultMaxTokens: 100, stopTokenIDs: F.stops, promptTokens: prompt(thinking: thinking),
            servesDistributedPair: pair, acceptsTokenConstraints: runsConstraints, enabled: enabled)
    }

    @Test func aGemmaMediaRequestsJSONAnswerTakesTheGrammar() throws {
        for format in [F.jsonObject, F.schemaFormat(F.schema)] {
            for (thinking, phase) in [(false, GemmaJSONAnswerBoundary.Phase.answer), (true, .opening)] {
                let request = try GemmaJSONAnswerPolicyTests.request(format: format, image: true)
                let answer = try #require(constraint(request, thinking: thinking) as? GemmaJSONAnswerConstraint)
                #expect(answer.initialPhase == phase && answer.maxTokens == 64)
            }
        }
    }

    @Test func outOfScopeMediaRequestsStayPromptOnly() throws {
        let request = try GemmaJSONAnswerPolicyTests.request(format: F.jsonObject, image: true)
        #expect(constraint(request, enabled: false) == nil)
        // A pair's media routes and an engine without token constraints refuse one.
        #expect(constraint(request, pair: true) == nil)
        #expect(constraint(request, runsConstraints: false) == nil)
        // GLM's media path withholds and checks its own JSON answers.
        #expect(constraint(request, modelType: "glm5_next") == nil)
        #expect(constraint(request, modelType: "diffusion_gemma") == nil)
        #expect(constraint(try GemmaJSONAnswerPolicyTests.request(format: nil, image: true)) == nil)
        #expect(constraint(try GemmaJSONAnswerPolicyTests.request(format: #"{"type":"text"}"#, image: true)) == nil)
        #expect(constraint(try GemmaJSONAnswerPolicyTests.request(format: F.jsonObject, stop: #"["END"]"#,
                                                                  image: true)) == nil)
        // The text path's policies still leave media to the media path.
        #expect(GemmaJSONAnswerPolicy.constraint(request: request, tokenizer: Self.handle, modelType: "gemma4",
            defaultMaxTokens: 100, stopTokenIDs: F.stops, promptTokens: prompt()) == nil)
    }

    @Test func theSwitchIsOnUnlessSetOffAndReachesTheLaunchdJob() {
        for (value, on) in [(nil, true), ("", true), ("1", true), ("on", true), ("0", false), (" OFF ", false),
                            ("false", false), ("no", false)] as [(String?, Bool)] {
            #expect(MediaJSONAnswers.isEnabled(value) == on, "\(value ?? "unset")")
        }
        let key = MediaJSONAnswers.environmentKey
        #expect(key == "DARKBLOOM_JSON_ANSWERS_MEDIA")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
    }

    @Test func theMediaPathSubmitsAndChecksTheConstrainedAnswer() throws {
        let source = try String(contentsOf: Self.sources.appendingPathComponent(
            "ProviderCore/Inference/Engine/Scheduler/MultiModelBatchSchedulerEngine.swift"), encoding: .utf8)
            .filter { !$0.isWhitespace }
        #expect(source.contains("MediaJSONAnswers.constraint("))
        #expect(source.contains("mediaKind:visionPrepared.mediaKind,tokenConstraint:mediaAnswerConstraint,"))
        #expect(source.contains("letmediaNativePrefix=mediaJSONAnswer?.channelPrefix??"))
        #expect(source.contains("nativeReasoningPrefix:mediaNativePrefix,"))
        #expect(source.contains("answerFormat:mediaJSONAnswer?.format"))
    }

    static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Tools
        .deletingLastPathComponent()  // Inference
        .deletingLastPathComponent()  // ProviderCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // provider-swift
        .appendingPathComponent("Sources")
}
