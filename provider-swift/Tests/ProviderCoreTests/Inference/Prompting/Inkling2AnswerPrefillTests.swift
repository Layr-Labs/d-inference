// Copyright © 2026 Eigen Labs.

import Foundation
import Jinja
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore
@testable import ProviderCoreFoundation

/// Inkling 2 with thinking off, answering at once: asked for by the
/// coordinator's `answer_prefill` hint (or this Mac's override), a thinking-off
/// request with no tools in its prompt has its prompt end with an open answer
/// message and its output read from inside that message; everything else is
/// unchanged.
@Suite("Inkling 2 thinking off answering at once")
struct Inkling2AnswerPrefillTests {
    static let type = Inkling2ModelIdentity.modelType
    static let openAnswer = "<|message_model|><|content_text|>"
    /// Inkling 2's ids for the two markers (`tokenizer_config.json`).
    static let ids = ["<|message_model|>": 200_001, "<|content_text|>": 200_004]
    static let weather = #"[{"type":"function","function":{"name":"get_weather","#
        + #""parameters":{"type":"object","properties":{"city":{"type":"string"}}}}}]"#

    static func request(_ json: String, content: String = #""hi""#) throws
        -> (OpenAIChatCompletionRequest, ChatTemplateControls, ToolChoicePromptPolicy.Prepared)
    {
        let body = Data((#"{"model":"m","messages":[{"role":"user","content":"# + content + "}]" + json + "}").utf8)
        let decoded = try ProviderLoop.decodeOpenAIRequest(body, modelType: type)
        return (decoded, ProviderLoop.extractChatTemplateControls(from: body),
                try ToolChoicePromptPolicy.prepare(decoded, modelType: type))
    }

    /// Whether a request answers at once, asked for by the coordinator's hint
    /// (`hint`) under this Mac's override (`local`).
    static func applies(_ json: String, content: String = #""hi""#, modelType: String? = type,
                        logprobs: Bool = false, hint: Bool = true,
                        local: Inkling2AnswerPrefill.Override = .followsHint,
                        toolsLocal: Inkling2AnswerPrefill.Override = .followsHint,
                        forcedLocal: Inkling2AnswerPrefill.Override = .followsHint) throws -> Bool {
        try kind(json, content: content, modelType: modelType, logprobs: logprobs, hint: hint, local: local,
                 toolsLocal: toolsLocal, forcedLocal: forcedLocal) != nil
    }

    /// Which kind of request answers at once, under the three switches and
    /// the declined-reasoning switch (`declined`, off by default).
    static func kind(_ json: String, content: String = #""hi""#, modelType: String? = type,
                     logprobs: Bool = false, hint: Bool = true,
                     local: Inkling2AnswerPrefill.Override = .followsHint,
                     toolsLocal: Inkling2AnswerPrefill.Override = .followsHint,
                     forcedLocal: Inkling2AnswerPrefill.Override = .followsHint,
                     declined: Bool = false) throws -> Inkling2AnswerPrefill.Kind? {
        let (decoded, controls, prepared) = try request(json, content: content)
        return Inkling2AnswerPrefill.$localDeclinedReasoning.withValue(declined) {
            Inkling2AnswerPrefill.kind(decoded, controls: controls.askingAnswerPrefill(hint),
                                       modelType: modelType, prepared: prepared, logprobs: logprobs,
                                       localOverride: local, localToolsOverride: toolsLocal,
                                       localForcedCallOverride: forcedLocal)
        }
    }

    // MARK: - The switch

    @Test func theSwitchReachesTheLaunchAgent() {
        let key = Inkling2AnswerPrefill.environmentKey
        #expect(key == "DARKBLOOM_INKLING_THINKING_OFF_ANSWER_PREFILL")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }

    @Test func theToolsSwitchReachesTheLaunchAgent() {
        let key = Inkling2AnswerPrefill.toolsEnvironmentKey
        #expect(key == "DARKBLOOM_INKLING_THINKING_OFF_TOOLS_ANSWER_PREFILL")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }

    /// The tools switch reads like the main one, on its own key.
    @Test func theToolsSwitchIsOnUnlessSetOff() {
        let key = Inkling2AnswerPrefill.toolsEnvironmentKey
        #expect(Inkling2AnswerPrefill.override(environment: [:], key: key) == .on)
        #expect(Inkling2AnswerPrefill.override(environment: [Inkling2AnswerPrefill.environmentKey: "0"], key: key) == .on)
        for (raw, expected) in [("1", .on), ("0", .off), (" Off ", .off), ("no", .off), ("2", .on)]
            as [(String, Inkling2AnswerPrefill.Override)] {
            #expect(Inkling2AnswerPrefill.override(environment: [key: raw], key: key) == expected, "\(raw)")
        }
    }

    @Test func theForcedCallSwitchReachesTheLaunchAgent() {
        let key = Inkling2AnswerPrefill.forcedCallEnvironmentKey
        #expect(key == "DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }

    /// The forced-call switch is on unless an off word, on its own key (on by
    /// default since 0.10.20).
    @Test func theForcedCallSwitchIsOnUnlessSetOff() {
        let key = Inkling2AnswerPrefill.forcedCallEnvironmentKey
        #expect(Inkling2AnswerPrefill.forcedCallOverride(environment: [:]) == .on)
        #expect(Inkling2AnswerPrefill.forcedCallOverride(environment: [Inkling2AnswerPrefill.environmentKey: "1"]) == .on)
        for (raw, expected) in [("1", .on), (" ON ", .on), ("yes", .on), ("true", .on), ("2", .on), ("", .on),
                                ("0", .off), ("off", .off), (" No ", .off), ("false", .off)]
            as [(String, Inkling2AnswerPrefill.Override)] {
            #expect(Inkling2AnswerPrefill.forcedCallOverride(environment: [key: raw]) == expected, "\(raw)")
        }
    }

    /// Unset, an on word or any other value answers at once (the default);
    /// only an off word turns it off. No switch value follows the hint.
    @Test func theSwitchIsOnUnlessSetOff() {
        #expect(Inkling2AnswerPrefill.override(environment: [:]) == .on)
        for (raw, expected) in [("1", .on), (" ON ", .on), ("yes", .on), ("true", .on),
                                ("0", .off), ("off", .off), ("No", .off),
                                ("2", .on), ("", .on)] as [(String, Inkling2AnswerPrefill.Override)] {
            #expect(Inkling2AnswerPrefill.override(environment: [Inkling2AnswerPrefill.environmentKey: raw])
                    == expected, "\(raw)")
        }
    }

    /// The scheduler reads the override once per process (`localOverride`); a
    /// task can set it around one request.
    @Test func aTaskCanSetTheOverride() {
        Inkling2AnswerPrefill.$localOverride.withValue(.on) { #expect(Inkling2AnswerPrefill.localOverride == .on) }
        Inkling2AnswerPrefill.$localOverride.withValue(.off) { #expect(Inkling2AnswerPrefill.localOverride == .off) }
    }

    // MARK: - The coordinator's hint

    /// The hint reaches the controls only from the coordinator frame: a body
    /// cannot set it, and the frame's absent or false hint asks nothing.
    @Test func onlyTheFrameSetsTheHint() throws {
        let (_, controls, _) = try Self.request(#","reasoning":{"enabled":false},"answer_prefill":true"#)
        #expect(!controls.answerPrefillHint)
        #expect(controls.servingCoordinatorRequest(planned: false, gemmaPromptContract: nil,
                                                   answerPrefill: true).answerPrefillHint)
        #expect(!controls.servingCoordinatorRequest(planned: false, gemmaPromptContract: nil).answerPrefillHint)
    }

    /// The frame carries `answer_prefill` only when true; a decoder reads only
    /// a boolean true as asking, and a frame without it (an older
    /// coordinator) asks nothing.
    @Test func theFrameHintRoundTrips() throws {
        let asked = CoordinatorMessage.inferenceRequest(.init(requestId: "r", answerPrefill: true))
        let data = try ProviderProtocolCodec.encodeCoordinatorMessage(asked)
        #expect(String(decoding: data, as: UTF8.self).contains(#""answer_prefill":true"#))
        #expect(try ProviderProtocolCodec.decodeCoordinatorMessage(from: data) == asked)
        let plain = try ProviderProtocolCodec.encodeCoordinatorMessage(.inferenceRequest(.init(requestId: "r")))
        #expect(!String(decoding: plain, as: UTF8.self).contains("answer_prefill"))
        for (frame, expected) in [
            (#"{"type":"inference_request","request_id":"r","body":null}"#, false),
            (#"{"type":"inference_request","request_id":"r","body":null,"answer_prefill":true}"#, true),
            (#"{"type":"inference_request","request_id":"r","body":null,"answer_prefill":false}"#, false),
            (#"{"type":"inference_request","request_id":"r","body":null,"answer_prefill":"yes"}"#, false),
        ] {
            guard case .inferenceRequest(let request) = try ProviderProtocolCodec.decodeCoordinatorMessage(from: frame)
            else {
                Issue.record("not an inference request: \(frame)")
                continue
            }
            #expect(request.answerPrefill == expected, "\(frame)")
        }
    }

    /// Unset, the hint decides; the override wins either way.
    @Test func theOverrideDecidesOverTheHint() throws {
        let off = #","reasoning":{"enabled":false}"#
        #expect(try Self.applies(off, hint: true))
        #expect(try !Self.applies(off, hint: false))
        #expect(try Self.applies(off, hint: false, local: .on))
        #expect(try !Self.applies(off, hint: true, local: .off))
    }

    // MARK: - Which requests

    /// Every form of thinking off answers at once when asked (the hint, or the
    /// override on); thinking on, an effort above none and the template
    /// default never do.
    @Test func onlyThinkingOffGetsThePrefill() throws {
        for (json, off) in [
            ("", false), (#","reasoning_effort":"none""#, true), (#","reasoning_effort":"OFF""#, true),
            (#","reasoning_effort":"low""#, false), (#","reasoning":{"enabled":false}"#, true),
            (#","chat_template_kwargs":{"enable_thinking":false}"#, true),
            (#","reasoning":{"enabled":true},"reasoning_effort":"none""#, false),
        ] {
            #expect(try Self.applies(json) == off, "\(json)")
            #expect(try !Self.applies(json, hint: false), "\(json)")
            #expect(try Self.applies(json, hint: false, local: .on) == off, "\(json)")
            #expect(try !Self.applies(json, modelType: "gemma4"), "\(json)")
        }
    }

    /// Media and logprobs keep the prompt as before: those paths read the
    /// output from its first frame. A forced call keeps it only with its own
    /// switch off (`forcedCallsCallAtOnceUnderTheirOwnSwitch`); `auto` tools
    /// answer at once (`autoToolsAnswerAtOnceUnderTheirOwnSwitch`).
    @Test func mediaAndLogprobsAreUnchanged() throws {
        let off = #","reasoning":{"enabled":false}"#
        #expect(try Self.applies(off))
        #expect(try Self.applies(off + #","tools":"# + Self.weather))
        #expect(try !Self.applies(off + #","tools":"# + Self.weather + #","tool_choice":"required""#,
                                  forcedLocal: .off))
        #expect(try !Self.applies(off + #","tools":"# + Self.weather
            + #","tool_choice":{"type":"function","function":{"name":"get_weather"}}"#, forcedLocal: .off))
        #expect(try !Self.applies(off, logprobs: true))
        let image = #"[{"type":"text","text":"what is this"},"#
            + #"{"type":"image_url","image_url":{"url":"data:image/png;base64,iVBORw0KGgo="}}]"#
        #expect(try !Self.applies(off, content: image))
        // `tool_choice: none` removes the tools from the prompt, so nothing
        // can be called: the request answers at once.
        #expect(try Self.applies(off + #","tools":"# + Self.weather + #","tool_choice":"none""#))
    }

    /// Thinking off with `auto` tools answers at once under the tools switch
    /// as well as the main one; the main switch off turns both off, the tools
    /// switch off only this case.
    @Test func autoToolsAnswerAtOnceUnderTheirOwnSwitch() throws {
        let off = #","reasoning":{"enabled":false}"#
        let tools = #","tools":"# + Self.weather
        #expect(try Self.kind(off) == .noTools)
        #expect(try Self.kind(off + tools) == .autoTools)
        #expect(try Self.kind(off + tools + #","tool_choice":"auto""#) == .autoTools)
        #expect(try Self.kind(off + tools, hint: false, local: .on, toolsLocal: .on) == .autoTools)
        #expect(try Self.kind(off + tools, toolsLocal: .off) == nil)
        #expect(try Self.kind(off, toolsLocal: .off) == .noTools)
        #expect(try Self.kind(off + tools, local: .off, toolsLocal: .on) == nil)
        #expect(try Self.kind(off + tools, hint: false) == nil)
        #expect(try Self.kind(off + tools + #","tool_choice":"none""#) == .noTools)
        #expect(try Self.kind(off + tools + #","tool_choice":"required""#, forcedLocal: .off) == nil)
        #expect(try Self.kind(#","reasoning":{"enabled":true}"# + tools) == nil)
        #expect(try Self.kind(off + tools, logprobs: true) == nil)
        #expect(try Self.kind(off + tools, modelType: "gemma4") == nil)
    }

    /// Thinking off with a forced call (`required` or a named function) calls
    /// at once under the forced-call switch as well as the main one: its
    /// prompt ends with the empty thought, and the reply does not start in
    /// the answer. The main switch off turns it off; the forced-call switch
    /// off only this case.
    @Test func forcedCallsCallAtOnceUnderTheirOwnSwitch() throws {
        let off = #","reasoning":{"enabled":false}"#
        let tools = #","tools":"# + Self.weather
        let required = #","tool_choice":"required""#
        let named = #","tool_choice":{"type":"function","function":{"name":"get_weather"}}"#
        #expect(try Self.kind(off + tools + required) == .forcedCall)
        #expect(try Self.kind(off + tools + named) == .forcedCall)
        #expect(try Self.kind(off + tools + required, hint: false, local: .on, forcedLocal: .on) == .forcedCall)
        #expect(try Self.kind(off + tools + required, toolsLocal: .off) == .forcedCall)
        #expect(try Self.kind(off + tools + required, forcedLocal: .off) == nil)
        #expect(try Self.kind(off + tools, forcedLocal: .off) == .autoTools)
        #expect(try Self.kind(off + tools + required, local: .off, forcedLocal: .on) == nil)
        #expect(try Self.kind(off + tools + required, hint: false) == nil)
        #expect(try Self.kind(#","reasoning":{"enabled":true}"# + tools + required) == nil)
        #expect(try Self.kind(off + tools + required, logprobs: true) == nil)
        #expect(try Self.kind(off + tools + required, modelType: "gemma4") == nil)
        #expect(!Inkling2AnswerPrefill.Kind.forcedCall.startsInAnswer)
        #expect(Inkling2AnswerPrefill.Kind.noTools.startsInAnswer && Inkling2AnswerPrefill.Kind.autoTools.startsInAnswer)
    }

    // MARK: - Declined reasoning

    @Test func theDeclinedReasoningSwitchIsOnUnlessSetOff() {
        let key = Inkling2AnswerPrefill.declinedReasoningEnvironmentKey
        #expect(key == "DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
        #expect(Inkling2AnswerPrefill.declinedReasoningIsOn(environment: [:]))
        for (raw, expected) in [("1", true), (" ON ", true), ("yes", true), ("true", true), ("2", true), ("", true),
                                ("0", false), ("off", false), (" No ", false), ("false", false)] {
            #expect(Inkling2AnswerPrefill.declinedReasoningIsOn(environment: [key: raw]) == expected, "\(raw)")
        }
    }

    /// `reasoning.exclude` true or `include_reasoning` false declines the
    /// reasoning; anything else does not.
    @Test func aBodyDeclinesReasoningOnlyByExcludeOrIncludeReasoningFalse() throws {
        for (json, declines) in [
            (#","reasoning":{"effort":"high","exclude":true}"#, true),
            (#","include_reasoning":false"#, true),
            (#","reasoning":{"enabled":true,"exclude":false}"#, false),
            (#","include_reasoning":true"#, false),
            (#","reasoning":{"effort":"high"}"#, false),
        ] {
            let (_, controls, _) = try Self.request(json)
            #expect(controls.declinesReasoning == declines, "\(json)")
            #expect(Inkling2PromptContract.declinesReasoning(controls: controls, modelType: Self.type) == declines,
                    "\(json)")
            #expect(!Inkling2PromptContract.declinesReasoning(controls: controls, modelType: "gemma4"), "\(json)")
        }
    }

    /// With the switch on, a thinking-on request that declined its reasoning
    /// is served as thinking off and answers at once, with or without tools;
    /// off (the default), it is unchanged.
    @Test func declinedReasoningAnswersAtOnceOnlyWithItsSwitch() throws {
        let declinedOn = #","reasoning":{"enabled":true,"effort":"high","exclude":true}"#
        let tools = #","tools":"# + Self.weather
        #expect(try Self.kind(declinedOn) == nil)
        #expect(try Self.kind(declinedOn, declined: true) == .noTools)
        #expect(try Self.kind(#","include_reasoning":false"#, declined: true) == .noTools)
        #expect(try Self.kind(declinedOn + tools, declined: true) == .autoTools)
        #expect(try Self.kind(declinedOn + tools + #","tool_choice":"required""#, declined: true) == .forcedCall)
        #expect(try Self.kind(declinedOn, local: .off, declined: true) == nil)
        #expect(try Self.kind(declinedOn, logprobs: true, declined: true) == nil)
        #expect(try Self.kind(declinedOn, modelType: "gemma4", declined: true) == nil)
        #expect(try Self.kind(#","reasoning":{"enabled":true,"effort":"high"}"#, declined: true) == nil)
    }

    /// A forced call appends the empty, closed thought: three ids in the
    /// slot's vocabulary, or nothing changes. The other kinds append the open
    /// answer message.
    @Test func theEmptyThoughtIsThreeVocabularyIds() {
        let ids = Self.ids.merging(["<|content_thinking|>": 200_008, "<|end_message|>": 200_010]) { first, _ in first }
        #expect(Inkling2AnswerPrefill.tokens(for: .forcedCall, tokenToId: { ids[$0] }) == [200_001, 200_008, 200_010])
        #expect(Inkling2AnswerPrefill.tokens(for: .noTools, tokenToId: { ids[$0] }) == [200_001, 200_004])
        #expect(Inkling2AnswerPrefill.tokens(for: .autoTools, tokenToId: { ids[$0] }) == [200_001, 200_004])
        #expect(Inkling2AnswerPrefill.tokens(for: .forcedCall, tokenToId: { Self.ids[$0] }) == nil)
        #expect(Inkling2AnswerPrefill.emptyThoughtMarkers.joined() == InklingForcedToolConstraint.emptyThoughtSuffix)
    }

    /// From inside the answer, with tools declared, a call that opens the
    /// answer is that call, as after `<|content_text|>`.
    @Test func aCallCanOpenThePrefilledAnswer() {
        let call = #"get_weather<|content_invoke_tool_json|>{"name":"get_weather","args":{"city":"Paris"}}"#
            + "<|end_message|><|content_model_end_sampling|>"
        var lexer = Inkling2OutputChannels(readsCallOpeningAnswer: true, startsInAnswer: true)
        let pieces = lexer.parse(call) + lexer.finish()
        #expect(pieces.contains { if case .toolCall = $0 { true } else { false } })
        #expect(!pieces.contains { if case .content(let text) = $0 { !text.isEmpty } else { false } })
    }

    /// Client stops never apply inside a call's arguments when `auto` tools
    /// answer at once; they still skip thoughts and control tokens.
    @Test func toolsStopStringsSkipCallArguments() {
        guard case .outside(let spans, startsInside: let startsInside)
            = Inkling2AnswerPrefill.toolsStopStringScope.matching
        else {
            Issue.record("expected an excluding scope")
            return
        }
        #expect(!startsInside)
        #expect(spans.contains { $0.opener == "<|content_thinking|>" })
        #expect(spans.contains { $0.opener == "<|content_invoke_tool_json|>" })
        #expect(!spans.contains { $0.opener == "<|content_invoke_tool_json" })
        #expect(spans.contains { $0.opener == "<|end_message" })
        #expect(!spans.contains { $0.opener == "<|content_text|>" })
    }

    /// The two markers are ids in the slot's vocabulary, or nothing changes.
    @Test func theOpenAnswerMessageIsTwoVocabularyIds() {
        #expect(Inkling2AnswerPrefill.tokens(tokenToId: { Self.ids[$0] }) == [200_001, 200_004])
        #expect(Inkling2AnswerPrefill.tokens(tokenToId: { $0 == "<|message_model|>" ? 200_001 : nil }) == nil)
        #expect(Inkling2AnswerPrefill.tokens(tokenToId: { _ in -1 }) == nil)
        #expect(Inkling2AnswerPrefill.markers.joined() == Self.openAnswer)
    }

    // MARK: - The prompt and the next turn

    /// The template renders this reply in the next turn's history as an
    /// answer message starting with exactly the two markers, so the prefilled
    /// prompt stays a prefix of the next turn's prompt and prefix reuse holds.
    @Test func thePrefilledPromptIsAPrefixOfTheNextTurn() throws {
        let effort = Value.string("none")
        let first: [[String: Any]] = [["role": "user", "content": "What is the capital of France?"]]
        let prompt = try Inkling2PromptContractTests.render(first, effort: effort) + Self.openAnswer
        let next = try Inkling2PromptContractTests.render(first + [
            ["role": "assistant", "content": "Paris."],
            ["role": "user", "content": "And of Italy?"],
        ], effort: effort)
        #expect(next.hasPrefix(prompt))
        #expect(next.dropFirst(prompt.count).hasPrefix("Paris.<|end_message|><|content_model_end_sampling|>"))
        // Without the prefill the prompt ends between messages, one boundary earlier.
        #expect(prompt.hasSuffix("<|end_message|>" + Self.openAnswer))
    }

    // MARK: - The output

    /// The content and the reasoning one reply reads as.
    static func read(_ reply: String, startsInAnswer: Bool) -> [String] {
        var lexer = Inkling2OutputChannels(callsAreText: true, startsInAnswer: startsInAnswer)
        var content = "", reasoning = ""
        for piece in lexer.parse(reply) + lexer.finish() {
            switch piece {
            case .content(let text): content += text
            case .reasoning(let text): reasoning += text
            case .toolCall: Issue.record("unexpected call")
            }
        }
        return [content, reasoning]
    }

    /// From inside the answer the reply is content up to `<|end_message|>`;
    /// read from the boundary, as without the prefill, the same bytes are
    /// outside every message and dropped.
    @Test func theLexerStartsInsideTheAnswer() {
        let reply = "Paris.<|end_message|><|content_model_end_sampling|>"
        #expect(Self.read(reply, startsInAnswer: true) == ["Paris.", ""])
        #expect(Self.read(reply, startsInAnswer: false) == ["", ""])
        // A thought the model still opens after its answer is reasoning.
        let after = "Paris.<|end_message|><|message_model|><|content_thinking|>ok<|end_message|>"
        #expect(Self.read(after, startsInAnswer: true) == ["Paris.", "ok"])
    }

    /// Starting inside the answer reads a reply exactly as the lexer reads it
    /// after `<|content_text|>`, including an answer that opens with a call
    /// where calls can open answers (`readsCallOpeningAnswer`).
    @Test func startingInsideTheAnswerReadsAsAfterItsMarker() {
        let call = #"get_weather<|content_invoke_tool_json|>{"name":"get_weather","args":{"city":"Paris"}}"#
        for reply in ["Paris.<|end_message|>", call + "<|end_message|>", "Par"] {
            for readsCallOpeningAnswer in [false, true] {
                var started = Inkling2OutputChannels(readsCallOpeningAnswer: readsCallOpeningAnswer,
                                                     startsInAnswer: true)
                var marked = Inkling2OutputChannels(readsCallOpeningAnswer: readsCallOpeningAnswer)
                let fromStart = started.parse(reply) + started.finish()
                let afterMarker = marked.parse("<|content_text|>" + reply) + marked.finish()
                #expect(fromStart == afterMarker, "\(reply), \(readsCallOpeningAnswer)")
                #expect(started.unterminatedChannel == marked.unterminatedChannel, "\(reply)")
            }
        }
    }

    /// The router publishes the answer's first bytes as they arrive, with the
    /// thought withheld as for every thinking-off request.
    @Test func theRouterStreamsTheAnswerFromItsFirstBytes() throws {
        let (_, _, prepared) = try Self.request(#","reasoning":{"enabled":false}"#)
        var router = NativeToolStreamRouter(handler: nil, requiresToolCall: false, nativePrefix: nil,
            tools: nil, withholdReasoning: true, streamedCalls: prepared,
            nativeInklingChannels: true, inklingStartsInAnswer: true)
        var content = ""
        for event in try router.process("Par") {
            if case .parsed(let piece) = event { content += piece.content }
        }
        #expect(content == "Par")
        for event in try router.process("is.<|end_message|><|content_model_end_sampling|>") + router.finishText() {
            if case .parsed(let piece) = event { content += piece.content }
        }
        #expect(content == "Paris.")
    }

    /// Client stop strings apply from the answer's first token: the scope
    /// excludes only thoughts and control-token spellings, and the reply does
    /// not start inside an excluded span.
    @Test func stopStringsApplyFromTheFirstAnswerToken() {
        guard case .outside(let spans, startsInside: let startsInside) = Inkling2AnswerPrefill.stopStringScope.matching
        else {
            Issue.record("expected an excluding scope")
            return
        }
        #expect(!startsInside)
        #expect(spans.contains { $0.opener == "<|content_thinking|>" })
        #expect(!spans.contains { $0.opener == "<|content_text|>" })
    }
}
