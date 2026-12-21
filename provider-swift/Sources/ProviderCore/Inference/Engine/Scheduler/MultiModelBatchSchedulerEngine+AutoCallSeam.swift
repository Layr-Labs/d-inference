// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// The serving path's auto-call decisions as one seam a test can run alone:
/// the tool-choice policy `streamChatCompletionAttempt` prepares, whether a
/// first attempt records its row for the one same-Mac retry, and whether
/// `streamChatCompletion` wraps an attempt for that retry.
///
/// The engine passes no `switches`, so every family reads its own process
/// switch, exactly as the inline code did. A test passes the set of
/// environment keys it turns on; any key it leaves out is off. Nothing in
/// production sets `switches`.
extension MultiModelBatchSchedulerEngine {
    /// The switch `key`: on when a test's `switches` names it; otherwise the
    /// family's process value.
    static func autoCallSwitch(_ key: String, _ processValue: Bool, _ switches: Set<String>?) -> Bool {
        switches.map { $0.contains(key) } ?? processValue
    }

    /// The tool-choice policy the serving path prepares for `request`: the
    /// prompt policy, the declared tools, the client's stream mode, whether
    /// `auto` calls are checked before the response starts, and on the one
    /// retry (`InklingAutoCallRetry.Attempt.retry`) the call framed as
    /// `required`.
    static func servingToolPolicy(
        _ request: OpenAIChatCompletionRequest,
        modelType: String?,
        controls: ChatTemplateControls,
        allowInternalSchemaMetadata: Bool,
        glm5PairPostValidation: Bool,
        museReferencePrompt: Bool = MuseGlimmerReferencePrompt.current,
        attempt: InklingAutoCallRetry.Attempt? = InklingAutoCallRetry.current,
        switches: Set<String>? = nil
    ) throws -> ToolChoicePromptPolicy.Prepared {
        let on = { (key: String, value: Bool) in Self.autoCallSwitch(key, value, switches) }
        var policy = try ToolChoicePromptPolicy.prepare(
            request,
            modelType: modelType,
            allowInternalSchemaMetadata: allowInternalSchemaMetadata,
            glm5PairPostValidation: glm5PairPostValidation,
            museReferencePrompt: museReferencePrompt)
        policy = policy.withDeclaredTools(controls.declaredTools, modelType: modelType)
        policy.guardModelID = request.model
        policy.guardModelType = modelType
        // The coordinator path serves every request as a stream; the body
        // says whether the client streams (`StrictToolCallPolicy`).
        policy.configureClientStream(controls.clientStreams ?? (request.stream == true),
            request: request, modelType: modelType)
        let checksInkling = InklingAutoCallCheck.applies(
            modelType: modelType, enabled: on(InklingAutoCallCheck.environmentKey, InklingAutoCallCheck.enabled))
        policy.validatesAutoCallsBeforeStart = checksInkling
            || GemmaAutoCallCheck.applies(
                modelType: modelType, enabled: on(GemmaAutoCallCheck.environmentKey, GemmaAutoCallCheck.enabled))
            || Qwen4AutoCallCheck.applies(
                modelType: modelType, enabled: on(Qwen4AutoCallCheck.environmentKey, Qwen4AutoCallCheck.enabled))
        policy.checksEveryInklingCall = checksInkling && policy.mode == .auto && policy.tools?.isEmpty == false
            && on(InklingAutoCallCheck.everyCallKey, InklingAutoCallCheck.everyCallEnabled)
        // The one retry on this Mac of an Inkling 2 `auto` request whose
        // call was refused before anything left (`InklingAutoCallRetry`):
        // the same prompt, its call framed as `required` over the declared tools.
        // Gemma 4's retry holds the call to its schema with its tool grammar (`GemmaAutoCallRetry`);
        // Qwen4's frames it with its forced-call constraint (`Qwen4AutoCallRetry`).
        if case .retry? = attempt {
            guard InklingForcedToolCalls.applies(
                    modelType: modelType, enabled: on(InklingForcedToolCalls.environmentKey, InklingForcedToolCalls.enabled))
                    || GemmaAutoCallRetry.applies(
                        modelType: modelType, enabled: on(GemmaAutoCallRetry.environmentKey, GemmaAutoCallRetry.enabled),
                        checked: on(GemmaAutoCallCheck.environmentKey, GemmaAutoCallCheck.enabled))
                    || Qwen4AutoCallRetry.applies(
                        modelType: modelType, enabled: on(Qwen4AutoCallRetry.environmentKey, Qwen4AutoCallRetry.enabled),
                        checked: on(Qwen4AutoCallCheck.environmentKey, Qwen4AutoCallCheck.enabled)),
                  let forced = InklingAutoCallRetry.forced(policy) else { throw InklingAutoCallRetry.NotRetried() }
            policy = forced
        }
        // Gemma 4's resample (`GemmaFormatResample`) serves the request as
        // sent: the policy stays unframed, its call checked again. A first
        // attempt's checks tell its row why a call was refused.
        if case .resample? = attempt {
            guard GemmaFormatResample.applies(
                    modelType: modelType, enabled: on(GemmaFormatResample.environmentKey, GemmaFormatResample.enabled),
                    checked: on(GemmaAutoCallCheck.environmentKey, GemmaAutoCallCheck.enabled))
            else { throw InklingAutoCallRetry.NotRetried() }
        }
        // Gemma 4's chosen-tool retry (`GemmaChosenToolRetry`): the same
        // prompt, the call held to the one function the refused call chose.
        if case .retryChosen(let name)? = attempt {
            guard GemmaChosenToolRetry.applies(
                    modelType: modelType, enabled: on(GemmaChosenToolRetry.environmentKey, GemmaChosenToolRetry.enabled),
                    checked: on(GemmaAutoCallCheck.environmentKey, GemmaAutoCallCheck.enabled)),
                  let forced = InklingAutoCallRetry.forced(policy, only: name)
            else { throw InklingAutoCallRetry.NotRetried() }
            policy = forced
        }
        if case .first(let row)? = attempt { policy.autoCallRow = row }
        return policy
    }

    /// Whether a prepared first attempt records its row, so a call refused
    /// before anything left may be served once more on this Mac.
    static func admitsAutoCallRetry(
        prepared: ToolChoicePromptPolicy.Prepared, request: OpenAIChatCompletionRequest, modelType: String?,
        logprobs: Bool, switches: Set<String>? = nil
    ) -> Bool {
        let on = { (key: String, value: Bool) in Self.autoCallSwitch(key, value, switches) }
        return InklingAutoCallRetry.admits(prepared: prepared, request: request, modelType: modelType, logprobs: logprobs,
                enabled: on(InklingAutoCallRetry.environmentKey, InklingAutoCallRetry.enabled),
                forcedCalls: on(InklingForcedToolCalls.environmentKey, InklingForcedToolCalls.enabled))
            || GemmaAutoCallRetry.admits(prepared: prepared, request: request, modelType: modelType, logprobs: logprobs,
                enabled: on(GemmaAutoCallRetry.environmentKey, GemmaAutoCallRetry.enabled),
                checked: on(GemmaAutoCallCheck.environmentKey, GemmaAutoCallCheck.enabled))
            || Qwen4AutoCallRetry.admits(prepared: prepared, request: request, modelType: modelType, logprobs: logprobs,
                enabled: on(Qwen4AutoCallRetry.environmentKey, Qwen4AutoCallRetry.enabled),
                checked: on(Qwen4AutoCallCheck.environmentKey, Qwen4AutoCallCheck.enabled))
    }

    /// Whether a prepared first attempt that no framed retry admits records
    /// its row for Gemma 4's resample (`GemmaFormatResample`): `temperature`
    /// and `topK` as the sampler reads them, `seeded` when the request carries
    /// a seed.
    static func admitsFormatResample(
        prepared: ToolChoicePromptPolicy.Prepared, request: OpenAIChatCompletionRequest, modelType: String?,
        logprobs: Bool, temperature: Float, topK: Int, seeded: Bool, switches: Set<String>? = nil
    ) -> Bool {
        let on = { (key: String, value: Bool) in Self.autoCallSwitch(key, value, switches) }
        return GemmaFormatResample.admits(prepared: prepared, request: request, modelType: modelType,
            logprobs: logprobs, temperature: temperature, topK: topK, seeded: seeded,
            enabled: on(GemmaFormatResample.environmentKey, GemmaFormatResample.enabled),
            checked: on(GemmaAutoCallCheck.environmentKey, GemmaAutoCallCheck.enabled))
    }

    /// Whether a prepared first attempt that no framed retry admits records
    /// its row for Gemma 4's chosen-tool retry (`GemmaChosenToolRetry`).
    static func admitsChosenToolRetry(
        prepared: ToolChoicePromptPolicy.Prepared, request: OpenAIChatCompletionRequest, modelType: String?,
        logprobs: Bool, switches: Set<String>? = nil
    ) -> Bool {
        let on = { (key: String, value: Bool) in Self.autoCallSwitch(key, value, switches) }
        return GemmaChosenToolRetry.admits(prepared: prepared, request: request, modelType: modelType,
            logprobs: logprobs,
            enabled: on(GemmaChosenToolRetry.environmentKey, GemmaChosenToolRetry.enabled),
            checked: on(GemmaAutoCallCheck.environmentKey, GemmaAutoCallCheck.enabled))
    }

    /// Whether any family's same-Mac retry is on, so `streamChatCompletion`
    /// wraps the attempt and the preparation may record its row.
    static func wrapsAutoCallRetry(switches: Set<String>? = nil) -> Bool {
        autoCallSwitch(InklingAutoCallRetry.environmentKey, InklingAutoCallRetry.enabled, switches)
            || autoCallSwitch(GemmaAutoCallRetry.environmentKey, GemmaAutoCallRetry.enabled, switches)
            || autoCallSwitch(Qwen4AutoCallRetry.environmentKey, Qwen4AutoCallRetry.enabled, switches)
            || autoCallSwitch(GemmaFormatResample.environmentKey, GemmaFormatResample.enabled, switches)
            || autoCallSwitch(GemmaChosenToolRetry.environmentKey, GemmaChosenToolRetry.enabled, switches)
    }
}
