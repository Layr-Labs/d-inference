// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation

/// Inkling 2 with thinking off, answering at once.
///
/// The template has no thinking switch: thinking off renders effort 0
/// (`Inkling2PromptContract.templateEffort`), at which the model may still
/// write a thought before its answer, and `NativeToolStreamRouter` withholds
/// it. The client then receives nothing visible until the thought ends. When
/// a request answers at once, the rendered prompt of a thinking-off request
/// with no tools in it (none declared, or `tool_choice` `none`) ends with an
/// open answer message (`<|message_model|><|content_text|>`), so the model
/// writes its answer from the first token, and the output lexer starts inside
/// that message (`Inkling2OutputChannels`, `startsInAnswer`).
///
/// Whether it does: on by default, for every eligible request (the local API
/// and requests from a coordinator that never sends the hint included). This
/// Mac's switch turns it off with an off word. The coordinator's per-request
/// `answer_prefill` frame hint (`ChatTemplateControls.answerPrefillHint`)
/// decides only under `followsHint`, which no switch word selects.
///
/// The two tokens are where the next turn's history renders this reply
/// (`<|message_model|><|content_text|>ANSWER<|end_message|>…`), so the prompt
/// stays a prefix of the next turn's and prefix reuse is unchanged.
///
/// A thinking-off request with tools in its prompt and `tool_choice` `auto`
/// answers at once too, under its own switch (`toolsEnvironmentKey`): its
/// reply can still be a call, which the lexer reads where a call opens the
/// answer (`Inkling2OutputChannels`, `readsCallOpeningAnswer`), and the call
/// checks run on it as on any call.
///
/// A thinking-off request with a forced call (`required` or a named function)
/// can call at once, under its own switch (`forcedCallEnvironmentKey`, on
/// unless an off word): its
/// prompt ends with an empty, closed thought
/// (`<|message_model|><|content_thinking|><|end_message|>`), so the next
/// message is the call, which the forced-call sampler frames as before with
/// the thought already over (`InklingForcedToolConstraint`). Requests with
/// thinking on, with media or with logprobs, and other models are unchanged.
enum Inkling2AnswerPrefill {
    /// `DARKBLOOM_INKLING_THINKING_OFF_ANSWER_PREFILL`.
    static let environmentKey = "DARKBLOOM_INKLING_THINKING_OFF_ANSWER_PREFILL"
    /// `DARKBLOOM_INKLING_THINKING_OFF_TOOLS_ANSWER_PREFILL`: the same for
    /// requests with `auto` tools in the prompt, so a Mac can turn that case
    /// off alone. `environmentKey` off turns both off.
    static let toolsEnvironmentKey = "DARKBLOOM_INKLING_THINKING_OFF_TOOLS_ANSWER_PREFILL"
    /// `DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL`: the empty thought
    /// for requests with a forced call. On unless an off word
    /// (`forcedCallOverride`; on by default since 0.10.20: on an M5 Ultra its
    /// first token came 45 % sooner, with every call valid and as correct).
    /// `environmentKey` off turns it off too.
    static let forcedCallEnvironmentKey = "DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL"
    /// `DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL`: on unless an off
    /// word (on by default since 0.10.20: on an M5 Ultra its first content came
    /// 77 % sooner, with no loss of validity or correctness). On, a request that declined its
    /// reasoning (`reasoning.exclude` true or `include_reasoning` false) is
    /// served as thinking off, so it answers at once like one
    /// (`Inkling2PromptContract.withholdsReasoning`). The caller may have asked
    /// for the thought it declined to see, and skipping it can change the
    /// answer; `0` keeps the thought.
    static let declinedReasoningEnvironmentKey = "DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL"
    /// The open answer message, as the model writes it after its own thought.
    static let markers = ["<|message_model|>", "<|content_text|>"]
    /// An empty thought message, closed: the model's next message is the call.
    static let emptyThoughtMarkers = ["<|message_model|>", "<|content_thinking|>", "<|end_message|>"]

    /// Which eligible request answers at once.
    enum Kind: Sendable, Equatable {
        /// No tools in the prompt (none declared, or `tool_choice` `none`).
        case noTools
        /// Tools in the prompt, `tool_choice` `auto`: the reply may be a call.
        case autoTools
        /// A forced call (`required` or a named function): the prompt ends
        /// with an empty thought, not inside the answer.
        case forcedCall

        /// The reply starts inside the open answer message.
        var startsInAnswer: Bool { self != .forcedCall }
    }

    /// This Mac's override of the coordinator's hint.
    enum Override: Sendable, Equatable {
        /// Every eligible request answers at once, the local API included
        /// (the default).
        case on
        /// No request does, whatever the hint.
        case off
        /// The hint decides (set only as a task-local override, e.g. in a test).
        case followsHint
    }

    /// The override as this process read it, once, at first use. Task-local
    /// so a test can set it around one request.
    @TaskLocal static var localOverride: Override = override()
    /// The tools switch (`toolsEnvironmentKey`) as this process read it.
    @TaskLocal static var localToolsOverride: Override = override(key: toolsEnvironmentKey)
    /// The forced-call switch (`forcedCallEnvironmentKey`) as this process read it.
    @TaskLocal static var localForcedCallOverride: Override = forcedCallOverride()
    /// The declined-reasoning switch (`declinedReasoningEnvironmentKey`) as
    /// this process read it.
    @TaskLocal static var localDeclinedReasoning: Bool = declinedReasoningIsOn()

    /// `0`, `false`, `no` or `off` (trimmed, any letter case) turn the
    /// declined-reasoning case off; unset or anything else leaves it on, the
    /// default.
    static func declinedReasoningIsOn(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        switch environment[declinedReasoningEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
        case "0", "false", "no", "off": false
        default: true
        }
    }

    /// The forced-call switch: `0`, `false`, `no` or `off` (trimmed, any letter
    /// case) turn it off; unset or anything else leaves it on, the default.
    static func forcedCallOverride(environment: [String: String] = ProcessInfo.processInfo.environment) -> Override {
        switch environment[forcedCallEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "0", "false", "no", "off": .off
        default: .on
        }
    }

    /// `0`, `false`, `no` or `off` turn every request off (trimmed, any
    /// letter case); unset, an on word (`1`, `true`, `yes`, `on`) or anything
    /// else leaves every eligible request on, the default. `key` is the
    /// switch read: `environmentKey` or `toolsEnvironmentKey`
    /// (`forcedCallEnvironmentKey` has its own reader, `forcedCallOverride`).
    static func override(environment: [String: String] = ProcessInfo.processInfo.environment,
                         key: String = environmentKey) -> Override {
        switch environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": .on
        case "0", "false", "no", "off": .off
        default: .on
        }
    }

    /// Whether a request's prompt ends with the open answer message, or for a
    /// forced call the empty thought (`kind`): asked for (the hint, or this
    /// Mac's override), and eligible: Inkling 2, thinking off by the template
    /// context's precedence (`Inkling2PromptContract.withholdsReasoning`), no
    /// media and no logprobs. The hint is `controls.answerPrefillHint`.
    static func applies(
        _ request: OpenAIChatCompletionRequest, controls: ChatTemplateControls, modelType: String?,
        prepared: ToolChoicePromptPolicy.Prepared, logprobs: Bool,
        localOverride: Override = Inkling2AnswerPrefill.localOverride,
        localToolsOverride: Override = Inkling2AnswerPrefill.localToolsOverride,
        localForcedCallOverride: Override = Inkling2AnswerPrefill.localForcedCallOverride
    ) -> Bool {
        kind(request, controls: controls, modelType: modelType, prepared: prepared, logprobs: logprobs,
             localOverride: localOverride, localToolsOverride: localToolsOverride,
             localForcedCallOverride: localForcedCallOverride) != nil
    }

    /// Which kind of request answers at once, or nil. Tools in the prompt
    /// with `tool_choice` `auto` also need the tools switch; a forced call
    /// needs the forced-call switch and gets the empty thought.
    static func kind(
        _ request: OpenAIChatCompletionRequest, controls: ChatTemplateControls, modelType: String?,
        prepared: ToolChoicePromptPolicy.Prepared, logprobs: Bool,
        localOverride: Override = Inkling2AnswerPrefill.localOverride,
        localToolsOverride: Override = Inkling2AnswerPrefill.localToolsOverride,
        localForcedCallOverride: Override = Inkling2AnswerPrefill.localForcedCallOverride
    ) -> Kind? {
        func asks(_ override: Override) -> Bool {
            switch override {
            case .on: true
            case .off: false
            case .followsHint: controls.answerPrefillHint
            }
        }
        guard asks(localOverride), !logprobs, !MediaIngest.hasMedia(request),
              Inkling2PromptContract.withholdsReasoning(request, controls: controls, modelType: modelType)
        else { return nil }
        if prepared.requiresToolCall { return asks(localForcedCallOverride) ? .forcedCall : nil }
        if prepared.tools?.isEmpty != false { return .noTools }
        return prepared.mode == .auto && asks(localToolsOverride) ? .autoTools : nil
    }

    /// The open answer message's token ids in the slot's vocabulary, or nil
    /// when either marker is not one token there.
    static func tokens(tokenToId: (String) -> Int?) -> [Int]? {
        ids(markers, tokenToId: tokenToId)
    }

    /// The token ids a request of `kind` appends to its prompt: the open
    /// answer message, or for a forced call the empty thought; nil when a
    /// marker is not one token in the slot's vocabulary.
    static func tokens(for kind: Kind, tokenToId: (String) -> Int?) -> [Int]? {
        ids(kind == .forcedCall ? emptyThoughtMarkers : markers, tokenToId: tokenToId)
    }

    private static func ids(_ spellings: [String], tokenToId: (String) -> Int?) -> [Int]? {
        let ids = spellings.compactMap(tokenToId)
        return ids.count == spellings.count && ids.allSatisfy({ $0 >= 0 }) ? ids : nil
    }

    /// Where client stop strings apply in a reply that starts inside the
    /// answer: everywhere but a thought and the control tokens' spellings.
    /// The model's default scope opens at `<|content_text|>`, which this reply
    /// never writes.
    static let stopStringScope = Inkling2PromptContract.undeclaredCallTextStopScope

    /// A call's arguments, where client stop strings never apply.
    static let callBodySpan = CBv2StopStringScope.Span(
        opener: "<|content_invoke_tool_json|>", closers: ["<|end_message|>", "<|content_model_end_sampling|>"])

    /// Where client stop strings apply in a reply with `auto` tools that
    /// starts inside the answer: as `stopStringScope`, and never inside a
    /// call's arguments. The call opener's control-token span is replaced by
    /// the call body's, so no opener is a prefix of another.
    static let toolsStopStringScope = CBv2StopStringScope(
        excluding: [Inkling2PromptContract.thoughtSpan, callBodySpan]
            + Inkling2PromptContract.controlTokenSpans.filter { $0.opener != "<|content_invoke_tool_json" })
}
