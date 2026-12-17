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

    // MARK: - Fixed (PM-1, PM-2)

    /// OpenAI's `seed` is any integer. A negative one (a common "random" spelling) failed the strict decode and
    /// the repair, so the whole request was a 400 (PM-1). It is now its bit pattern (`SeedAnyInteger`): served,
    /// and the same seed gives the same sampler seed.
    @Test(arguments: [("-1", UInt64.max), ("-42", UInt64(bitPattern: -42)), ("7", 7)])
    func aNegativeSeedIsServedAsItsBitPattern(seed: String, expected: UInt64) throws {
        let refusal = SeedAnyInteger.$override.withValue(true) { Self.decodeRefusal(#""seed":\#(seed)"#) }
        #expect(refusal == nil)
        let served = try SeedAnyInteger.$override.withValue(true) { try Self.served(#""seed":\#(seed)"#) }
        #expect(served.inbound.request.seed == expected)
        #expect(served.inbound.extensions.samplingOverrides?.seed == expected)
        #expect(served.sampling.seed == expected)
    }

    /// Switched off, a negative seed is a 400, as before; a seed outside `Int64` and `UInt64`, or one that is
    /// not an integer, is a 400 either way.
    @Test func aSeedTheSwitchCannotReadIsStillA400() {
        let off = SeedAnyInteger.$override.withValue(false) { Self.decodeRefusal(#""seed":-1"#) }
        #expect(off != nil)
        for seed in ["-9223372036854775809", "18446744073709551616", "1.5"] {
            let refusal = SeedAnyInteger.$override.withValue(true) { Self.decodeRefusal(#""seed":\#(seed)"#) }
            #expect(refusal != nil, "seed \(seed)")
        }
    }

    /// `max_completion_tokens` (OpenAI's newer spelling of `max_tokens`) was read only for blind bodies, so a
    /// coordinator body carrying only it was served with the default output budget (PM-2). It is now the
    /// limit, and with `max_tokens` the smaller wins (`MaxCompletionTokens`). A body with no limit translates
    /// to none (`translate` keeps `max_tokens` as it is; the bridge applies the default later).
    @Test(arguments: [
        (#""max_completion_tokens":77"#, 77), (#""max_tokens":100,"max_completion_tokens":50"#, 50),
        (#""max_tokens":50,"max_completion_tokens":100"#, 50), (#""max_completion_tokens":0"#, nil),
    ] as [(String, Int?)])
    func maxCompletionTokensIsTheLimit(fields: String, limit: Int?) throws {
        let s = try MaxCompletionTokens.$override.withValue(true) { try Self.served(fields) }
        #expect(s.translated.max_tokens == limit)
        #expect(s.inbound.request.maxTokens == limit)
    }

    /// Switched off, the coordinator path reads only `max_tokens`, as before.
    @Test func switchedOffMaxCompletionTokensIsIgnored() throws {
        let alone = try MaxCompletionTokens.$override.withValue(false) { try Self.served(#""max_completion_tokens":77"#) }
        #expect(alone.inbound.extensions.maxCompletionTokens == 77)
        #expect(alone.translated.max_tokens == nil)
        let both = try MaxCompletionTokens.$override.withValue(false) {
            try Self.served(#""max_tokens":100,"max_completion_tokens":50"#)
        }
        #expect(both.translated.max_tokens == 100)
    }

    // MARK: - Known issues (PM-n)

    /// `n` is not decoded: `n: 2` serves one choice instead of two or a 400.
    @Test func nAboveOneIsIgnored() {
        withKnownIssue("PM-3: n > 1 is neither honored nor refused") {
            #expect(Self.decodeRefusal(#""n":2"#) != nil)
        }
    }
}
