// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// QUAL F34: Qwen4-35B-A3B's JSON answers are grammar-constrained under Qwen
/// 3.5's contract (`DARKBLOOM_QWEN4_JSON_ANSWERS`), on a single Mac whose
/// engine accepts token constraints. Before, they were prompt-only: a stream
/// returned the model's code fence, or an answer that broke its schema, and
/// the plain response differed from it.
@Suite("Qwen4 JSON answers")
struct Qwen4JSONAnswerTests {
    private typealias F = QwenAnswerFixture
    private static let handle = TokenizerHandle(QwenByteTestTokenizer())
    static let a3b = "EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp"
    static let budget = 512

    /// Qwen4-35B-A3B's generation prompt (its template): `<think>` with
    /// thinking on, `<think></think>` with it off, no newline after either.
    static func a3bPrompt(thinking: Bool) -> [Int] {
        QwenByteTestTokenizer.tokens("<|im_start|>user\nhi<|im_end|>\n<|im_start|>assistant\n<think>"
            + (thinking ? "" : "</think>"))
    }

    private func request(_ format: String, model: String = Self.a3b, image: Bool = false) throws
        -> OpenAIChatCompletionRequest {
        var request = try F.request(format: format, maxTokens: Self.budget, image: image)
        request.model = model
        return request
    }

    private func make(_ request: OpenAIChatCompletionRequest, modelType: String, prompt: [Int],
                      pair: Bool = false, accepts: Bool = true, families: JSONAnswerPolicy.Families = .all,
                      qwen4: Qwen4FamilyDefault = .defaultTypes) -> JSONAnswerConstraint? {
        JSONAnswerPolicy.constraint(request: request, tokenizer: Self.handle, modelID: request.model,
            modelType: modelType, defaultMaxTokens: Self.budget, stopTokenIDs: F.stops, promptTokens: prompt,
            servesDistributedPair: pair, acceptsTokenConstraints: accepts, families: families, qwen4: qwen4)
    }

    private static func walk(_ text: String, _ constraint: JSONAnswerConstraint, from start: Int? = nil) -> Int? {
        var state = start ?? constraint.initialState
        for token in QwenByteTestTokenizer.tokens(text) {
            guard let next = constraint.nextState(state: state, tokenID: token) else { return nil }
            state = next
        }
        return state
    }

    /// The A3B types answer under Qwen 3.5's contract: the same constraint
    /// class, family, terminator and budget, and the same masks at every step
    /// of a thought and its answer, as a Qwen 3.5 answer to the same request.
    /// The one difference: the A3B answer starts at its value, so the first
    /// answer mask (and only it) refuses leading whitespace.
    @Test(arguments: ["qwen4_moe", "qwen4_moe_text"])
    func a3bAnswersAsQwen35(modelType: String) throws {
        for thinking in [false, true] {
            for format in [F.jsonObject, F.schemaFormat(F.schema)] {
                let prompt = Self.a3bPrompt(thinking: thinking)
                let a3b = try #require(make(try request(format), modelType: modelType, prompt: prompt),
                                       "\(modelType) thinking \(thinking)")
                let qwen35 = try #require(make(try request(format, model: "EigenLabs/Qwen3.8-27B-4bit-mtp"),
                                               modelType: "qwen3_5", prompt: prompt))
                #expect(a3b.initialPhase == (thinking ? .reasoning : .answer))
                #expect(a3b is QwenJSONAnswerConstraint && a3b.format.family == "Qwen")
                #expect(a3b.fallbackTokenID == F.imEnd && a3b.maxTokens == qwen35.maxTokens)
                #expect(a3b.capsWhitespace == qwen35.capsWhitespace && a3b.answerReserve == qwen35.answerReserve)
                #expect(a3b.startsAtValue && !qwen35.startsAtValue)
                let thought = thinking ? "Count the tables.</think>" : ""
                let answer = #"{"tables_used":["a"],"count":3}"#
                var states = (a3b.initialState, qwen35.initialState)
                var whitespaceRefused = false
                for (index, token) in QwenByteTestTokenizer.tokens(thought + answer).enumerated() {
                    let remaining = Self.budget - index
                    let a = a3b.allowedTokenIDs(state: states.0, remainingTokens: remaining)
                    let b = qwen35.allowedTokenIDs(state: states.1, remainingTokens: remaining)
                    let answerStart = index == QwenByteTestTokenizer.tokens(thought).count
                    if answerStart {
                        // The answer's first byte: Qwen 3.5 also admits whitespace there, A3B nothing more.
                        let extra = Set(b).subtracting(a)
                        whitespaceRefused = Set(a).isSubset(of: Set(b)) && extra.contains(10)
                            && extra.allSatisfy { $0 < 256 && FlintJSONState.whitespace(UInt8($0)) }
                    } else {
                        #expect(a == b, "\(modelType) thinking \(thinking) step \(index)")
                    }
                    guard let nextA = a3b.nextState(state: states.0, tokenID: token),
                          let nextB = qwen35.nextState(state: states.1, tokenID: token) else {
                        Issue.record("\(modelType) thinking \(thinking): step \(index) refused")
                        return
                    }
                    states = (nextA, nextB)
                }
                #expect(whitespaceRefused, "the first answer mask differs only by whitespace")
                #expect(a3b.nextState(state: states.0, tokenID: F.imEnd) == -1)
            }
        }
    }

    /// Admission: the A3B types unset; Flash-Next only with an on word;
    /// neither with an off word, on a cluster pair, on an engine that runs no
    /// token constraint, or with `DARKBLOOM_JSON_ANSWER_GRAMMAR=qwen`. Every
    /// other type answers as it did, whatever the Qwen4 setting.
    @Test func admissionFollowsTheTypeTheSwitchTheMacAndTheEngine() {
        func family(_ type: String?, _ setting: Qwen4FamilyDefault = .defaultTypes, pair: Bool = false,
                    accepts: Bool = true, families: JSONAnswerPolicy.Families = .all) -> String? {
            JSONAnswerPolicy.profile(modelID: Self.a3b, modelType: type, families: families,
                servesDistributedPair: pair, acceptsTokenConstraints: accepts, qwen4: setting)?.family
        }
        for type in ["qwen4_moe", "qwen4_moe_text"] {
            #expect(family(type) == "Qwen", "\(type)")
            #expect(family(type, .everyFamily) == "Qwen", "\(type)")
            #expect(family(type, .off) == nil, "\(type)")
            #expect(family(type, pair: true) == nil, "\(type) pair")
            #expect(family(type, accepts: false) == nil, "\(type) engine")
            #expect(family(type, families: .qwenOnly) == nil, "\(type) qwen-only")
        }
        for type in ["qwen4_exp", "qwen4_exp_text"] {
            #expect(family(type) == nil, "\(type): Flash-Next stays as before unset")
            #expect(family(type, .everyFamily) == "Qwen", "\(type) opted in")
            #expect(family(type, .everyFamily, pair: true) == nil, "\(type) pair")
        }
        for setting in [Qwen4FamilyDefault.off, .defaultTypes, .everyFamily] {
            #expect(family("qwen3_5", setting) == "Qwen" && family("qwen3_5_moe", setting) == "Qwen")
            #expect(family("qwen3_5", setting, pair: true, accepts: false) == "Qwen", "Qwen 3.5 as before")
            let unadmitted: [String?] = ["qwen3_vl_moe", "mimo_v2", "inkling2_loop", "diffusion_gemma", "llama", nil]
            for type in unadmitted {
                #expect(family(type, setting) == nil, "\(String(describing: type))")
            }
        }
        #expect(JSONAnswerPolicy.qwen4EnvironmentKey == "DARKBLOOM_QWEN4_JSON_ANSWERS")
        #expect(Qwen4FamilyDefault.parse(nil) == .defaultTypes && Qwen4FamilyDefault.parse("0") == .off
            && Qwen4FamilyDefault.parse("1") == .everyFamily)
        let key = JSONAnswerPolicy.qwen4EnvironmentKey
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
    }

    /// The text path (`ToolConstraintFactory`) and the media path
    /// (`MediaJSONAnswers`) both build it, on a single Mac whose engine runs
    /// token constraints only.
    @Test func theTextAndMediaPathsBuildItOnASingleMacOnly() throws {
        let text = try request(F.jsonObject)
        let media = try request(F.jsonObject, image: true)
        for (pair, accepts) in [(false, true), (true, true), (false, false)] {
            let built = try ToolConstraintFactory.make(
                prepared: ToolChoicePromptPolicy.prepare(text, modelType: "qwen4_moe"), request: text,
                tokenizer: Self.handle, modelContext: .init(modelId: text.model, modelType: "qwen4_moe"),
                defaultMaxTokens: Self.budget, stopTokenIDs: F.stops, nativePromptTokens: Self.a3bPrompt(thinking: false),
                servesDistributedPair: pair, acceptsTokenConstraints: accepts)
            #expect((built is QwenJSONAnswerConstraint) == (!pair && accepts), "text pair \(pair) engine \(accepts)")
            let withMedia = MediaJSONAnswers.constraint(request: media, tokenizer: Self.handle, modelID: media.model,
                modelType: "qwen4_moe", defaultMaxTokens: Self.budget, stopTokenIDs: F.stops,
                promptTokens: Self.a3bPrompt(thinking: true), servesDistributedPair: pair, acceptsTokenConstraints: accepts)
            #expect((withMedia is QwenJSONAnswerConstraint) == (!pair && accepts), "media pair \(pair) engine \(accepts)")
        }
    }

    /// A constrained answer is one JSON value from its first byte, and nothing
    /// follows it but the terminator: no fence, no leading or trailing
    /// whitespace. The plain path's normalization (trim, then the first
    /// candidate that parses) therefore returns it unchanged, even when a
    /// string value holds a fence, so the plain response and the stream carry
    /// the same text.
    @Test func thePlainPathReturnsTheStreamedAnswerUnchanged() throws {
        let formatRequest = try request(F.jsonObject)
        let format = try #require(formatRequest.responseFormat)
        let constraint = try #require(make(formatRequest, modelType: "qwen4_moe", prompt: Self.a3bPrompt(thinking: false)))
        for answer in [#"{"note":"```json\n{\"a\":1}\n```"}"#, #"{"a":[1,2,{"b":"x y"}],"c":null}"#,
                       "{\n  \"indented\": true\n}"] {
            let end = try #require(Self.walk(answer, constraint), "\(answer)")
            #expect(constraint.nextState(state: end, tokenID: F.imEnd) == -1, "\(answer)")
            #expect(try OpenAIResponseFormatSupport.normalizedContent(answer, for: format) == answer, "\(answer)")
        }
        for refused in ["```json\n{}", "\n{}", " {}", "{} ", "{}\n", "Sure: {}"] {
            let accepted = Self.walk(refused, constraint)
                .map { constraint.nextState(state: $0, tokenID: F.imEnd) == -1 } ?? false
            #expect(!accepted, "\(refused.debugDescription)")
        }
        // After a thought too: the answer starts at `{` right after `</think>`.
        let thinking = try #require(make(formatRequest, modelType: "qwen4_moe", prompt: Self.a3bPrompt(thinking: true)))
        #expect(Self.walk("Plan.</think>\n{}", thinking) == nil)
        let end = try #require(Self.walk("Plan.</think>{}", thinking))
        #expect(thinking.nextState(state: end, tokenID: F.imEnd) == -1)
    }
}

/// `DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR=<Qwen4-35B-A3B snapshot>`: the shipped
/// tokenizer matches the pinned Qwen contract (byte-level BPE below 248044, the
/// two think markers, `<|im_end|>` / `<|endoftext|>`), its template's prompt
/// tails read as Qwen 3.5's, and a real tokenization of an answer walks the
/// grammar to `<|im_end|>`.
@Suite("Qwen4 JSON answer real tokenizer",
       .enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR"] != nil))
struct Qwen4JSONAnswerRealTokenizerTests {
    @Test func theShippedQwen4TokenizerMatchesThePinnedContract() async throws {
        let (tokenizer, stops) = try await JSONAnswerRealTokenizerCheck.load("DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR")
        #expect(stops.isSuperset(of: [248_044, 248_046]))
        let profile = try #require(JSONAnswerPolicy.profile(modelID: Qwen4JSONAnswerTests.a3b, modelType: "qwen4_moe",
            families: .all, servesDistributedPair: false, acceptsTokenConstraints: true, qwen4: .defaultTypes))
        let vocabulary = try JSONAnswerVocabulary(tokenizer: tokenizer, profile: profile, stopTokenIDs: stops)
        #expect(vocabulary.pieceTokenIDs.count == 248_044 + 2)
        // The generation prompt's tails, as the template renders them, tokenized by the shipped tokenizer.
        for (tail, phase) in [("<|im_start|>assistant\n<think>", JSONAnswerPhase.reasoning),
                              ("<|im_start|>assistant\n<think></think>", .answer)] {
            let tokens = tokenizer.encode(text: "<|im_start|>user\nExtract the name.<|im_end|>\n" + tail,
                                          addSpecialTokens: false)
            let decoded = tokenizer.decode(tokenIds: Array(tokens.suffix(ReasoningPromptProbe.tailTokenCount)),
                                           skipSpecialTokens: false)
            #expect(profile.initialPhase(promptTail: decoded) == phase, "\(tail)")
        }
        let answer = try JSONAnswerFormat(.jsonObject(), forbidding: profile.contentMarkers, family: profile.family)
        let constraint = try JSONAnswerConstraint(format: answer, profile: profile, vocabulary: vocabulary,
            initialPhase: .answer, maxTokens: 256, capsWhitespace: true, startsAtValue: true)
        var state = constraint.initialState
        for token in tokenizer.encode(text: "{\"name\": \"Ada Lovelace\", \"born\": 1815, \"tags\": [\"é\", null]}",
                                      addSpecialTokens: false) {
            state = try #require(constraint.nextState(state: state, tokenID: token), "token \(token)")
        }
        #expect(constraint.nextState(state: state, tokenID: 248_046) == -1)
    }
}
