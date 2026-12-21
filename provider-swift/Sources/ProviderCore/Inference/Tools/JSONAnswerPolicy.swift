// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// Grammar-constrained JSON `response_format` answers on the text path of the
/// families with a pinned answer contract (`JSONAnswerProfile`): Qwen 3.5, 3.6
/// and 3.8, PrismML Bonsai 2 27B, Nemotron 3.5 Lightning and GLM-5.3-Flash
/// (with its own kill switch).
/// Eligibility never changes the rendered prompt: the service's format
/// instruction still steers the model, and every request this policy declines
/// keeps that prompt-only behavior without a new refusal.
enum JSONAnswerPolicy {
    /// `DARKBLOOM_JSON_ANSWER_GRAMMAR=qwen` (or `0`, `off`, `false`, `no`,
    /// `none`) keeps the grammar to the Qwen 3.5, 3.6 and 3.8 types, as before
    /// Bonsai, Lightning and Qwen4 were admitted; unset or any other value
    /// admits every family below. GLM-5.3-Flash keeps its own switch
    /// (`glmEnvironmentKey`). Read once per process.
    static let familiesEnvironmentKey = "DARKBLOOM_JSON_ANSWER_GRAMMAR"

    enum Families: Equatable, Sendable {
        case all
        case qwenOnly

        static let current = Families(environmentValue: ProcessInfo.processInfo.environment[familiesEnvironmentKey])

        init(environmentValue: String?) {
            let value = environmentValue?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            self = ["qwen", "0", "off", "false", "no", "none"].contains(value) ? .qwenOnly : .all
        }
    }

    /// `DARKBLOOM_GLM_JSON_ANSWERS`: GLM-5.3-Flash JSON answers are
    /// constrained by default; `0`, `off`, `false` or `no` keeps them
    /// prompt-steered and checked after generation (`GLM5NextResponseFormat`).
    /// Read once per process.
    static let glmEnvironmentKey = "DARKBLOOM_GLM_JSON_ANSWERS"
    static let glmEnabled = glmEnabled(environmentValue: ProcessInfo.processInfo.environment[glmEnvironmentKey])

    static func glmEnabled(environmentValue: String?) -> Bool {
        let value = environmentValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return !["0", "off", "false", "no"].contains(value)
    }

    /// `DARKBLOOM_QWEN_JSON_WHITESPACE_CAP`: constrained Qwen answers cap JSON
    /// whitespace outside strings at 64 bytes and end a closed value with its
    /// terminator only, as Gemma's do, so a model reaching for a refused
    /// spelling (a code fence) cannot fill its budget with blank lines and end
    /// as a cut `length` answer. On by default; `0`, `off`, `false` or `no`
    /// restores unbounded whitespace. Read once per process.
    static let qwenWhitespaceCapEnvironmentKey = "DARKBLOOM_QWEN_JSON_WHITESPACE_CAP"
    static let qwenWhitespaceCap = qwenWhitespaceCap(
        environmentValue: ProcessInfo.processInfo.environment[qwenWhitespaceCapEnvironmentKey])

    static func qwenWhitespaceCap(environmentValue: String?) -> Bool {
        let value = environmentValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return !["0", "off", "false", "no"].contains(value)
    }

    /// `DARKBLOOM_QWEN_JSON_TOOL_FREE_CHOICES`: a Qwen JSON answer whose
    /// request renders no tool is constrained although it names a
    /// `tool_choice`: `auto` or `none` with no tools declared, or `none`,
    /// whose tools are removed before rendering (`ToolChoicePromptPolicy`).
    /// On by default; `0`, `off`, `false` or `no` keeps those requests
    /// prompt-only, as before. Read once per process.
    static let qwenToolFreeChoicesEnvironmentKey = "DARKBLOOM_QWEN_JSON_TOOL_FREE_CHOICES"
    static let qwenToolFreeChoices = qwenToolFreeChoices(
        environmentValue: ProcessInfo.processInfo.environment[qwenToolFreeChoicesEnvironmentKey])

    /// The same off words as `qwenWhitespaceCap(environmentValue:)`.
    static func qwenToolFreeChoices(environmentValue: String?) -> Bool {
        qwenWhitespaceCap(environmentValue: environmentValue)
    }

    /// `DARKBLOOM_QWEN_JSON_ANSWER_RESERVE`: a constrained Qwen JSON answer
    /// whose prompt opens a thought keeps half its output, 64 to 256 tokens,
    /// for the answer, as GPT-OSS's JSON answers do: once only that much is
    /// left, the thought must end (`JSONAnswerConstraint.answerReserve`), so a
    /// long thought can no longer leave an empty `length` answer. The share is
    /// at least 64 tokens, so below a `max_tokens` of 128 it is more than
    /// half, and at 65 or less (64 plus the close marker) the thought closes
    /// at its first token. On by default; `0`, `off`, `false` or `no` lets the
    /// thought run to the budget, as before. Read once per process.
    static let qwenAnswerReserveEnvironmentKey = "DARKBLOOM_QWEN_JSON_ANSWER_RESERVE"
    static let qwenAnswerReserve = qwenAnswerReserve(
        environmentValue: ProcessInfo.processInfo.environment[qwenAnswerReserveEnvironmentKey])

    /// The same off words as `qwenWhitespaceCap(environmentValue:)`.
    static func qwenAnswerReserve(environmentValue: String?) -> Bool {
        qwenWhitespaceCap(environmentValue: environmentValue)
    }

    /// A client `stop` sequence can end the answer before its JSON value is
    /// complete, and a streamed answer is checked only when generation ends
    /// (`JSONAnswerOutput`), after its content has left. Such a request keeps
    /// prompt-only steering, as a Gemma answer does (`GemmaJSONAnswerPolicy`).
    /// GLM's answer is withheld until it validates (`GLM5NextResponseFormatOutput`),
    /// so a stop that cuts it is refused before any of it leaves, with or
    /// without the grammar, and GLM keeps the grammar. An empty sequence
    /// matches nothing (the engine drops it).
    static func stopsDeclineConstraint(_ request: OpenAIChatCompletionRequest, profile: JSONAnswerProfile) -> Bool {
        profile.family != JSONAnswerProfile.glm5Next.family && request.stop?.contains { !$0.isEmpty } == true
    }

    /// The request renders no tool: none declared and no `tool_choice`, or,
    /// with `toolFreeChoices`, a choice that leaves the prompt tool-free.
    static func rendersNoTools(_ request: OpenAIChatCompletionRequest, toolFreeChoices: Bool) -> Bool {
        let declaresNone = request.tools?.isEmpty ?? true
        switch request.toolChoice {
        case nil: return declaresNone
        case .mode(.auto)?: return toolFreeChoices && declaresNone
        case .mode(.none)?: return toolFreeChoices
        default: return false
        }
    }

    private static let logger = ProviderLogger(
        subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "json-answer")

    /// `DARKBLOOM_BONSAI9B_JSON_ANSWERS`: the Bonsai 2 9B's JSON answers are
    /// grammar-constrained under Bonsai's contract (`bonsai2`, Qwen 3.5's
    /// tokenizer and ids). Its JSON rows then decode without drafting, and a
    /// decode step that holds one does not speculate. On by default; `0`,
    /// `off`, `false` or `no` keeps them prompt-only, as before. Read once
    /// per process.
    static let bonsai9BEnvironmentKey = "DARKBLOOM_BONSAI9B_JSON_ANSWERS"
    static let bonsai9BEnabled = bonsai9BEnabled(
        environmentValue: ProcessInfo.processInfo.environment[bonsai9BEnvironmentKey])

    /// The same off words as `qwenWhitespaceCap(environmentValue:)`.
    static func bonsai9BEnabled(environmentValue: String?) -> Bool {
        qwenWhitespaceCap(environmentValue: environmentValue)
    }

    /// `DARKBLOOM_QWEN4_JSON_ANSWERS`: Qwen4 JSON answers are grammar-constrained
    /// under Qwen 3.5's contract (`qwen35`). Qwen4-35B-A3B's tokenizer has the
    /// same byte-level BPE ids, think markers and answer terminators, which
    /// `JSONAnswerVocabulary` checks against the loaded tokenizer before anything
    /// is constrained. Its template opens a thought with `<think>` (thinking on)
    /// or renders `<think></think>` (off), which `initialPhase` reads as Qwen
    /// 3.5's. Admitted on a single Mac whose engine runs token constraints. The
    /// answer behaves as Qwen 3.5's (the thought and its answer reserve, the
    /// whitespace cap, tool-free choices, and `format` / `pattern` checked after
    /// generation, never in the grammar), with one difference: with the cap on,
    /// it starts at its value (`JSONAnswerBoundary.startsAtValue`). The plain
    /// response trims surrounding whitespace and a stream does not, so both
    /// return the same text. Before, these answers were prompt-only and checked
    /// after generation: a stream could return a code fence or an answer that
    /// breaks the schema (QUAL F34).
    /// The setting is `Qwen4FamilyDefault`'s, over the Qwen4 types:
    /// - unset (or any other value): Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`);
    /// - `1`, `on`, `true`, `yes`: Flash-Next (`qwen4_exp`, `qwen4_exp_text`) too;
    /// - `0`, `off`, `false`, `no`, `none`, `disabled`: neither, prompt-only as before.
    /// Read once per process; the LaunchAgent forwards it.
    static let qwen4EnvironmentKey = "DARKBLOOM_QWEN4_JSON_ANSWERS"
    static let qwen4Setting = Qwen4FamilyDefault.parse(ProcessInfo.processInfo.environment[qwen4EnvironmentKey])
    static let qwen4DefaultModelTypes: Set<String> = ToolArgumentGrammar.defaultModelTypes
    static let qwen4OptInModelTypes: Set<String> = ["qwen4_exp", "qwen4_exp_text"]

    /// Whether `setting` admits a Qwen4 `modelType` (no other family's).
    static func qwen4Admits(modelType: String?, setting: Qwen4FamilyDefault = qwen4Setting) -> Bool {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        switch setting {
        case .off: return false
        case .defaultTypes: return qwen4DefaultModelTypes.contains(type)
        case .everyFamily: return qwen4DefaultModelTypes.contains(type) || qwen4OptInModelTypes.contains(type)
        }
    }

    /// The answer contract of an admitted model, or nil. The Qwen types are
    /// admitted by `model_type` alone; `prism_hadamard_qwen35` and
    /// `nemotron_h`, which Lightning shares with Nano, only for a listed
    /// build, and only on a single Mac: a cluster pair refuses any token
    /// constraint before reserving (`constrainedDecodingUnsupported`), so their
    /// pairs keep today's prompt-only service instead of gaining that refusal.
    /// A Qwen pair's refusal predates them and is failed over upstream. The
    /// Bonsai 2 9B is admitted with `bonsai9B` (`DARKBLOOM_BONSAI9B_JSON_ANSWERS`):
    /// it drafts, so a decode step holding one of its JSON rows (thinking off by
    /// default) does not speculate; prompt-only answers missed their format
    /// far more often than that costs.
    /// GLM-5.3-Flash is admitted only where its engine accepts token
    /// constraints (`EngineV2.acceptsTokenConstraints`: the native page-bank
    /// profiles, never a cluster pair), with `glm` on. Qwen4 (`qwen4`,
    /// `DARKBLOOM_QWEN4_JSON_ANSWERS`) answers under Qwen 3.5's contract, so
    /// exactly as a Qwen 3.5 answer (thought, whitespace cap, answer reserve,
    /// tool-free choices), on a single Mac whose engine accepts token
    /// constraints.
    static func profile(modelID: String?, modelType: String?, families: Families = .current,
                        servesDistributedPair: Bool = false, acceptsTokenConstraints: Bool = false,
                        glm: Bool = glmEnabled, bonsai9B: Bool = bonsai9BEnabled,
                        qwen4: Qwen4FamilyDefault = qwen4Setting) -> JSONAnswerProfile?
    {
        switch modelType {
        case "qwen3_5", "qwen3_5_moe":
            return .qwen35
        case "prism_hadamard_qwen35" where families == .all && !servesDistributedPair:
            if EngineV2SupportedModels.isBonsai2ListingModelID(modelID) { return .bonsai2 }
            return bonsai9B && Bonsai9BModelPolicy.matchesModelID(modelID) ? .bonsai2 : nil
        case "nemotron_h" where families == .all && !servesDistributedPair:
            return EngineV2SupportedModels.isNemotron35ListingModelID(modelID) ? .nemotron35 : nil
        case "glm5_next" where glm && acceptsTokenConstraints:
            return .glm5Next
        case let type? where families == .all && !servesDistributedPair && acceptsTokenConstraints
                && qwen4Admits(modelType: type, setting: qwen4):
            return .qwen35
        default:
            return nil
        }
    }

    /// The constraint for an eligible request, or nil. Requests with a rendered
    /// tool are out of scope, as is any `tool_choice` beyond Qwen's tool-free
    /// ones (`rendersNoTools`), and so are requests with media unless
    /// `allowsMedia` (the media path, `MediaJSONAnswers`), and a prompt that
    /// opens a thought on a family admitted for its answers alone (Lightning's
    /// default). On Qwen a schema outside the subset is widened first
    /// (`QwenJSONSchemaRewrite`). A client stop sequence outside GLM
    /// (`stopsDeclineConstraint`), an unsupported schema, an unrecognized
    /// prompt boundary, an unverified tokenizer or a nonpositive budget falls
    /// back with a content-free log line.
    static func constraint(
        request: OpenAIChatCompletionRequest,
        tokenizer: TokenizerHandle,
        modelID: String?,
        modelType: String?,
        defaultMaxTokens: Int,
        stopTokenIDs: Set<Int>,
        promptTokens: [Int]?,
        servesDistributedPair: Bool,
        acceptsTokenConstraints: Bool = false,
        families: Families = .current,
        glm: Bool = glmEnabled,
        widensSchemas: Bool = QwenJSONSchemaRewrite.enabled,
        allowsMedia: Bool = false,
        capsQwenWhitespace: Bool = qwenWhitespaceCap,
        admitsQwenToolFreeChoices: Bool = qwenToolFreeChoices,
        reservesQwenAnswer: Bool = qwenAnswerReserve,
        bonsai9B: Bool = bonsai9BEnabled,
        qwen4: Qwen4FamilyDefault = qwen4Setting,
        validatesWidened: Bool? = nil,
        propertyNames: ToolConstraintSchemaCompiler.PropertyNames = .response
    ) -> JSONAnswerConstraint? {
        guard let profile = profile(modelID: modelID, modelType: modelType, families: families,
                                    servesDistributedPair: servesDistributedPair,
                                    acceptsTokenConstraints: acceptsTokenConstraints, glm: glm,
                                    bonsai9B: bonsai9B, qwen4: qwen4),
              let format = request.responseFormat, format.requiresJSONOutput,
              rendersNoTools(request, toolFreeChoices: admitsQwenToolFreeChoices && profile.family == "Qwen"),
              request.reasoningParser == .qwen3, allowsMedia || !MediaIngest.hasMedia(request) else { return nil }
        let phase = promptTokens.flatMap { tokens in
            tokens.isEmpty ? nil : profile.initialPhase(promptTail: tokenizer.inner.decode(
                tokenIds: Array(tokens.suffix(ReasoningPromptProbe.tailTokenCount)), skipSpecialTokens: false))
        }
        if phase == .reasoning, !profile.constrainsReasoning { return nil }
        if stopsDeclineConstraint(request, profile: profile) { return declined(profile, "client stop sequence") }
        guard case let (answer, widening)? = QwenJSONSchemaRewrite.answerFormat(format, profile: profile,
                  widens: widensSchemas, validatesWidened: validatesWidened,
                  propertyNames: servesDistributedPair ? .identifiers : propertyNames) else {
            return declined(profile, "schema outside the constrained subset")
        }
        guard let phase else {
            return declined(profile, "unrecognized prompt boundary")
        }
        guard let vocabulary = try? JSONAnswerVocabulary.cached(for: tokenizer, profile: profile,
                                                                 stopTokenIDs: stopTokenIDs) else {
            return declined(profile, "tokenizer does not match the pinned vocabulary")
        }
        // Only Qwen answers can hold a free span; only they may conform to
        // CBv2FreeSpanTokenConstraint (QwenJSONAnswerConstraint).
        let maxTokens = request.maxTokens ?? defaultMaxTokens
        // Qwen4 answers start at their value (`JSONAnswerBoundary.startsAtValue`);
        // its types are none of the Qwen 3.5 types, so this never reaches them.
        let startsAtValue = qwen4Admits(modelType: modelType, setting: qwen4)
        let built: JSONAnswerConstraint? = profile.family == "Qwen"
            ? try? QwenJSONAnswerConstraint(format: answer, profile: profile, vocabulary: vocabulary,
                                            initialPhase: phase, maxTokens: maxTokens,
                                            capsWhitespace: capsQwenWhitespace,
                                            reservesAnswer: reservesQwenAnswer,
                                            startsAtValue: startsAtValue) as JSONAnswerConstraint
            : try? JSONAnswerConstraint(format: answer, profile: profile, vocabulary: vocabulary,
                                        initialPhase: phase, maxTokens: maxTokens)
        guard let constraint = built else {
            return declined(profile, "no positive output budget")
        }
        if let widening { logger.info("\(profile.family) json_schema outside the constrained subset: \(widening.note)") }
        return constraint
    }

    /// Fixed reasons only: never schema text, prompt content or token IDs.
    private static func declined(_ profile: JSONAnswerProfile, _ reason: StaticString) -> JSONAnswerConstraint? {
        logger.info("\(profile.family) JSON response_format served prompt-only: \(reason)")
        return nil
    }
}
