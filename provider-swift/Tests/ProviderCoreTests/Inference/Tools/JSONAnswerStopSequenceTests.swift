// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// A client `stop` sequence can end a JSON answer before its value is
/// complete. A streamed answer of a `JSONAnswerPolicy` family is checked only
/// when generation ends, after its content has left, so a request with a stop
/// keeps prompt-only steering, as a Gemma answer does
/// (`JSONAnswerPolicy.stopsDeclineConstraint`). GLM, whose answer is withheld
/// until it validates, keeps its grammar.
@Suite("JSON answers with client stop sequences")
struct JSONAnswerStopSequenceTests {
    private typealias F = QwenAnswerFixture
    /// One handle per tokenizer, so each vocabulary is built once for the suite.
    private static let qwenHandle = TokenizerHandle(QwenByteTestTokenizer())
    private static let nemotronHandle = TokenizerHandle(NemotronByteTestTokenizer())
    private static let glmHandle = TokenizerHandle(GLMByteTestTokenizer())
    /// Rendered with thinking off, so output starts in the answer.
    private static let qwenPrompt = QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false))

    /// One admitted model of each family whose answer streams.
    private struct Family {
        let model: String
        let modelType: String
        let handle: TokenizerHandle
        let prompt: [Int]
        let stopTokenIDs: Set<Int>
    }

    private static let streamedFamilies = [
        Family(model: "EigenLabs/Qwen3.8-27B-4bit-mtp", modelType: "qwen3_5", handle: qwenHandle,
               prompt: qwenPrompt, stopTokenIDs: F.stops),
        Family(model: "ternary-bonsai-2-27b", modelType: "prism_hadamard_qwen35", handle: qwenHandle,
               prompt: qwenPrompt, stopTokenIDs: F.stops),
        Family(model: "nvidia-nemotron-3.5-lightning", modelType: "nemotron_h", handle: nemotronHandle,
               prompt: NemotronByteTestTokenizer.tokens(NemotronByteTestTokenizer.prompt(thinking: false)),
               stopTokenIDs: [2, 11]),
        Family(model: Qwen4JSONAnswerTests.a3b, modelType: "qwen4_moe", handle: qwenHandle,
               prompt: Qwen4JSONAnswerTests.a3bPrompt(thinking: false), stopTokenIDs: F.stops),
    ]

    private static let formats = [F.jsonObject, F.schemaFormat(F.schema)]

    private func request(_ format: String?, model: String, stop: [String]? = nil,
                         image: Bool = false) throws -> OpenAIChatCompletionRequest {
        var request = try F.request(format: format, image: image)
        request.model = model
        request.stop = stop
        return request
    }

    private func constraint(_ request: OpenAIChatCompletionRequest, _ family: Family) -> JSONAnswerConstraint? {
        JSONAnswerPolicy.constraint(request: request, tokenizer: family.handle, modelID: request.model,
            modelType: family.modelType, defaultMaxTokens: 100, stopTokenIDs: family.stopTokenIDs,
            promptTokens: family.prompt, servesDistributedPair: false, acceptsTokenConstraints: true,
            families: .all, qwen4: .defaultTypes)
    }

    @Test func aStopSequenceKeepsAStreamedAnswerPromptOnly() throws {
        for family in Self.streamedFamilies {
            for format in Self.formats {
                let label = "\(family.modelType) \(format)"
                #expect(constraint(try request(format, model: family.model), family) != nil, "\(label)")
                #expect(constraint(try request(format, model: family.model, stop: ["END"]), family) == nil,
                        "\(label) stop")
                // An empty sequence matches nothing, so the answer keeps its grammar.
                #expect(constraint(try request(format, model: family.model, stop: ["", ""]), family) != nil,
                        "\(label) empty stops")
            }
        }
    }

    /// The media path asks the same policy (`MediaJSONAnswers`).
    @Test func aStopSequenceKeepsAMediaAnswerPromptOnly() throws {
        func media(_ request: OpenAIChatCompletionRequest) -> (any CBv2TokenConstraint)? {
            MediaJSONAnswers.constraint(request: request, tokenizer: Self.qwenHandle, modelID: request.model,
                modelType: "qwen3_5", defaultMaxTokens: 100, stopTokenIDs: F.stops, promptTokens: Self.qwenPrompt,
                servesDistributedPair: false, acceptsTokenConstraints: true, enabled: true)
        }
        let model = "EigenLabs/Qwen3.8-27B-4bit-mtp"
        for format in Self.formats {
            #expect(media(try request(format, model: model, image: true)) is JSONAnswerConstraint, "\(format)")
            #expect(media(try request(format, model: model, stop: ["END"], image: true)) == nil, "\(format)")
        }
    }

    /// GLM's answer is withheld until it validates, so a stop that cuts it is
    /// refused before any of it leaves, grammar or not: it keeps the grammar.
    @Test func glmKeepsItsGrammarWithAStopSequence() throws {
        typealias T = GLMByteTestTokenizer
        for format in Self.formats {
            for stop in [nil, ["END"]] as [[String]?] {
                let request = try request(format, model: "glm-5.3-flash", stop: stop)
                let constraint = JSONAnswerPolicy.constraint(request: request, tokenizer: Self.glmHandle,
                    modelID: request.model, modelType: "glm5_next", defaultMaxTokens: 100, stopTokenIDs: T.stops,
                    promptTokens: T.tokens(T.prompt(thinking: true)), servesDistributedPair: false,
                    acceptsTokenConstraints: true, glm: true)
                #expect(constraint?.format.family == "GLM", "\(format) stop \(stop ?? [])")
            }
        }
    }

    /// Through the factory the text path calls: a stop declines only the JSON
    /// answer's grammar, and a request without a JSON format is served as
    /// before, stop or not.
    @Test func theFactoryDeclinesOnlyAJSONAnswerWithAStop() throws {
        func make(_ request: OpenAIChatCompletionRequest) throws -> (any CBv2TokenConstraint)? {
            try ToolConstraintFactory.make(
                prepared: ToolChoicePromptPolicy.prepare(request, modelType: "qwen3_5"), request: request,
                tokenizer: Self.qwenHandle, modelContext: .init(modelId: request.model, modelType: "qwen3_5"),
                defaultMaxTokens: 100, stopTokenIDs: F.stops, nativePromptTokens: Self.qwenPrompt)
        }
        let model = "EigenLabs/Qwen3.8-27B-4bit-mtp"
        for format in Self.formats {
            #expect(try make(request(format, model: model)) is JSONAnswerConstraint, "\(format)")
            #expect(try make(request(format, model: model, stop: ["END"])) == nil, "\(format)")
        }
        for format in [nil, #"{"type":"text"}"#] as [String?] {
            #expect(try make(request(format, model: model)) == nil)
            #expect(try make(request(format, model: model, stop: ["END"])) == nil)
        }
    }

    @Test func onlyANonEmptySequenceDeclines() throws {
        let qwen = JSONAnswerProfile.qwen35
        let model = "EigenLabs/Qwen3.8-27B-4bit-mtp"
        for stop in [nil, [], [""], ["", ""]] as [[String]?] {
            #expect(!JSONAnswerPolicy.stopsDeclineConstraint(try request(F.jsonObject, model: model, stop: stop),
                                                             profile: qwen))
        }
        for stop in [["END"], ["", "\n"]] {
            let request = try request(F.jsonObject, model: model, stop: stop)
            #expect(JSONAnswerPolicy.stopsDeclineConstraint(request, profile: qwen))
            #expect(JSONAnswerPolicy.stopsDeclineConstraint(request, profile: .bonsai2))
            #expect(JSONAnswerPolicy.stopsDeclineConstraint(request, profile: .nemotron35))
            #expect(!JSONAnswerPolicy.stopsDeclineConstraint(request, profile: .glm5Next))
        }
    }
}
