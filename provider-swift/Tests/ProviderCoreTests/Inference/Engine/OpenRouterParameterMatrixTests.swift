// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// The parameters OpenRouter forwards, through the coordinator request path:
/// `ProviderLoop.decodeInboundChatRequest` (strict decode, the repair retry,
/// the body extensions), `MultiModelBatchSchedulerEngine.translate` with the
/// extensions as the scheduler passes them, then
/// `EngineV2Translation.samplingParams`. Each parameter is either honored (it
/// reaches the engine request) or refused with a 4xx; it is never silently
/// dropped where OpenRouter expects it honored, and never a 5xx. `min_p` is
/// applied after translation by `EngineV2Bridge` (`cbv2Request.sampling.minP`),
/// so here it is followed to the translated request. A divergence is a known
/// issue while it reproduces (PM-n, TESTAUDIT's parameter matrix).
@Suite("OpenRouter parameters reach the engine or are refused with a 4xx")
struct OpenRouterParameterMatrixTests {
    struct Served {
        var inbound: InboundChatRequest
        var translated: ChatCompletionRequest
        var sampling: CBv2SamplingParams
    }

    static func body(_ fields: String) -> Data {
        Data((#"{"model":"m","messages":[{"role":"user","content":"hi"}]"# + (fields.isEmpty ? "" : "," + fields) + "}").utf8)
    }

    /// The scheduler's translation of a decoded body (`MultiModelBatchSchedulerEngine`, the v2 submit).
    static func served(_ fields: String) throws -> Served {
        let inbound = try ProviderLoop.decodeInboundChatRequest(body(fields))
        let logprobs = inbound.extensions.logprobsSpec
        let overrides = inbound.extensions.samplingOverrides
        let translated = MultiModelBatchSchedulerEngine.translate(
            openAIRequest: inbound.request, defaultMaxTokens: 512,
            logprobs: logprobs != nil ? true : nil, topLogprobs: logprobs?.topLogprobs,
            logitBias: overrides?.logitBias, seed: overrides?.seed)
        return Served(inbound: inbound, translated: translated,
                      sampling: EngineV2Translation.samplingParams(from: translated))
    }

    /// The refusal a body that fails to decode gets (`rejectInvalidBody`: HTTP 400), or nil when it decodes.
    static func decodeRefusal(_ fields: String) -> InferenceRefusalReason? {
        do {
            _ = try ProviderLoop.decodeInboundChatRequest(body(fields))
            return nil
        } catch {
            return InferenceRefusalReason(chatDecodeFailure: error)
        }
    }

    // MARK: - Honored

    @Test func samplingKnobsReachTheSampler() throws {
        let s = try Self.served(#""temperature":0.7,"top_p":0.9,"top_k":40,"repetition_penalty":1.1,"#
            + #""presence_penalty":0.5,"frequency_penalty":-0.25"#)
        #expect(s.sampling.temperature == 0.7 && s.sampling.topP == 0.9 && s.sampling.topK == 40)
        #expect(s.sampling.repetitionPenalty == 1.1)
        #expect(s.sampling.presencePenalty == 0.5 && s.sampling.frequencyPenalty == -0.25)
    }

    /// `samplingParams` leaves `minP` 0 by design; `EngineV2Bridge` applies the translated `min_p`.
    @Test func minPReachesTheTranslatedRequest() throws {
        let s = try Self.served(#""min_p":0.05"#)
        #expect(s.translated.min_p == 0.05)
        #expect(s.sampling.minP == 0)
    }

    @Test func seedAndLogitBiasReachTheSampler() throws {
        let s = try Self.served(#""seed":42,"logit_bias":{"50256":-100,"11":5}"#)
        #expect(s.sampling.seed == 42)
        #expect(s.sampling.logitBias == [50256: -100, 11: 5])
    }

    @Test(arguments: [
        (#""stop":"\n\n""#, ["\n\n"]),
        (#""stop":["a","b","c","d"]"#, ["a", "b", "c", "d"]),
        (#""stop":["a","b","c","d","e"]"#, ["a", "b", "c", "d", "e"]),
    ])
    func stopSequencesReachTheEngine(fields: String, stops: [String]) throws {
        let s = try Self.served(fields)
        #expect(s.translated.stop?.asArray == stops)
    }

    @Test func maxTokensReachesTheEngine() throws {
        #expect(try Self.served(#""max_tokens":77"#).translated.max_tokens == 77)
    }

    /// `logprobs` with `top_logprobs` k: k alternatives; without k: one (the chosen token's logprob); the
    /// engine clamps k to OpenAI's maximum of 20.
    @Test(arguments: [
        (#""logprobs":true,"top_logprobs":3"#, 3), (#""logprobs":true"#, 1),
        (#""logprobs":true,"top_logprobs":20"#, 20), (#""logprobs":true,"top_logprobs":25"#, 20),
        (#""top_logprobs":3"#, 0), (#""logprobs":false,"top_logprobs":3"#, 0),
    ])
    func logprobsReachTheSampler(fields: String, topLogprobs: Int) throws {
        #expect(try Self.served(fields).sampling.topLogprobs == topLogprobs)
    }

    @Test(arguments: [
        #""response_format":{"type":"text"}"#, #""response_format":{"type":"json_object"}"#,
        #""response_format":{"type":"json_schema","json_schema":{"name":"o","strict":true,"schema":{"type":"object"}}}"#,
        #""tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object"}}}],"tool_choice":"none""#,
        #""tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object"}}}],"tool_choice":"auto""#,
        #""tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object"}}}],"tool_choice":"required""#,
        #""tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object"}}}],"tool_choice":{"type":"function","function":{"name":"f"}}"#,
        #""tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object"}}}],"parallel_tool_calls":false"#,
        #""include_reasoning":false"#, #""reasoning":{"exclude":true}"#, #""reasoning":{"effort":"low"}"#,
    ])
    func structuredAndToolParametersDecode(fields: String) throws {
        let s = try Self.served(fields)
        if fields.contains("parallel_tool_calls") { #expect(s.inbound.request.parallelToolCalls == false) }
        if fields.contains("json_object") || fields.contains("json_schema") {
            #expect(s.inbound.request.responseFormat?.requiresJSONOutput == true)
        }
    }

    // MARK: - Refused with a 4xx

    @Test(arguments: [#""temperature":3"#, #""temperature":-0.5"#])
    func temperatureOutsideZeroToTwoIsA400(fields: String) throws {
        let s = try Self.served(fields)
        #expect(RequestValidation.$override.withValue(true) {
            RequestValidation.refusal(for: s.inbound.request, requiresMessages: false)
        } == .samplingOutOfRange)
    }

    @Test(arguments: [#""temperature":"hot""#, #""max_tokens":"many""#, #""top_p":[1]"#])
    func aMistypedParameterIsA400NotA5xx(fields: String) {
        #expect(Self.decodeRefusal(fields) != nil)
    }

    // MARK: - Known issues (PM-n)

    /// OpenAI's `seed` is any integer; a negative one (a common "random" spelling) fails the strict decode and
    /// the repair, so the whole request is a 400 instead of serving with or without a seed.
    @Test func aNegativeSeedFailsTheRequest() {
        withKnownIssue("PM-1: a negative seed fails the whole request (UInt64 decode)") {
            #expect(Self.decodeRefusal(#""seed":-1"#) == nil)
        }
    }

    /// `max_completion_tokens` (OpenAI's newer spelling of `max_tokens`) is read only for blind bodies; a
    /// coordinator body carrying only it is served with the default output budget.
    @Test func maxCompletionTokensAloneIsIgnored() throws {
        let s = try Self.served(#""max_completion_tokens":77"#)
        #expect(s.inbound.extensions.maxCompletionTokens == 77)
        withKnownIssue("PM-2: max_completion_tokens is ignored outside blind bodies") {
            #expect(s.translated.max_tokens == 77)
        }
    }

    /// `n` is not decoded: `n: 2` serves one choice instead of two or a 400.
    @Test func nAboveOneIsIgnored() {
        withKnownIssue("PM-3: n > 1 is neither honored nor refused") {
            #expect(Self.decodeRefusal(#""n":2"#) != nil)
        }
    }
}
