// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore
@testable import ProviderCoreFoundation

/// A `<think>` family (Qwen 3.5 – 3.8, Qwen4) with `logprobs` on and its
/// reasoning RETURNED: the thought's entries never reach `logprobs.content`
/// (`ReturnedThoughtLogprobs`), so the first content chunk carries the
/// answer's entries only. The switch off restores today's entries; families
/// whose entries ride the reasoning frames keep them.
@Suite("Returned-thought logprobs")
struct ReturnedThoughtLogprobsTests {
    static func entries(_ tokens: [String]) -> [SSETokenLogprob] {
        tokens.map {
            SSETokenLogprob(
                token: $0, logprob: -1, bytes: Array($0.utf8).map(Int.init),
                topLogprobs: [.init(token: $0, logprob: -1, bytes: Array($0.utf8).map(Int.init))])
        }
    }

    /// The scheduler's filter for a `<think>` request that returns its reasoning.
    static func returnedFilter(startsInThought: Bool, on: Bool = true, covers: Bool = false, thinkSpan: Bool = true)
        -> WithheldReasoningLogprobs?
    {
        WithheldReasoningLogprobs.forRequest(
            withholdsReasoning: false, logprobs: true, inklingChannels: false,
            startsInThought: startsInThought, thinkSpanReasoning: thinkSpan, coversReasoning: covers,
            filtersReturnedThought: on)
    }

    /// A request whose reasoning is NOT a `<think>` span builds no
    /// filter with the switch ON, byte-identical to today: Gemma 4 (its parser,
    /// or diffusion Gemma's native channels), GPT-OSS (Harmony), MiMo (native
    /// channels) and a request with no reasoning parser.
    @Test func nonThinkFamiliesBuildNoFilterWithTheSwitchOn() {
        #expect(Self.returnedFilter(startsInThought: false, on: true, thinkSpan: false) == nil)
        let cases: [(ReasoningParserFormat?, Bool, Bool)] = [
            (.gemma4, false, false), (.qwen3, true, false), (.harmony, false, false), (.qwen3, false, true),
            (nil, false, false),
        ]
        for (parser, gemma, mimo) in cases {
            let think = WithheldReasoningLogprobs.thinkSpanReasoning(
                parser: parser, nativeGemmaChannels: gemma, nativeMiMoChannels: mimo)
            #expect(!think, "\(String(describing: parser)) gemma \(gemma) mimo \(mimo)")
            #expect(
                WithheldReasoningLogprobs.forRequest(
                    withholdsReasoning: false, logprobs: true, inklingChannels: false, startsInThought: false,
                    thinkSpanReasoning: think, filtersReturnedThought: true) == nil)
        }
        #expect(WithheldReasoningLogprobs.thinkSpanReasoning(parser: .qwen3, nativeGemmaChannels: false, nativeMiMoChannels: false))
        #expect(WithheldReasoningLogprobs.thinkSpanReasoning(parser: .deepseekR1, nativeGemmaChannels: false, nativeMiMoChannels: false))
    }

    @Test func aThoughtOpenedByThePromptLeavesNoEntryOnTheFirstContentChunk() throws {
        var filter = try #require(Self.returnedFilter(startsInThought: true))
        // The thought streams first; the answer's first chunk follows the close.
        let thought = filter.visible(Self.entries(["The", " user", " says", " hi", "."]))
        let close = filter.visible(Self.entries(["</think>"]))
        let firstContent = filter.visible(Self.entries(["\n\n", "Hello"]))
        #expect(thought.isEmpty)
        #expect(close.isEmpty)
        #expect(firstContent.map(\.token) == ["\n\n", "Hello"])
    }

    @Test func aThoughtTheModelOpensIsDroppedToo() throws {
        var filter = try #require(Self.returnedFilter(startsInThought: false))
        let out = filter.visible(Self.entries(["<think>", "x", "y", "</think>", "Hi", " there"]))
        #expect(out.map(\.token) == ["Hi", " there"])
    }

    @Test func markersSpelledFromOrdinaryTokensAreRead() throws {
        var filter = try #require(Self.returnedFilter(startsInThought: false))
        let out = filter.visible(Self.entries(["<", "think", ">", "a", "</", "think", ">", "B"]))
        #expect(out.map(\.token) == ["B"])
    }

    @Test func anAnswerWithoutAThoughtKeepsEveryEntry() throws {
        var filter = try #require(Self.returnedFilter(startsInThought: false))
        let tokens = ["The", " sky", " is", " blue", "."]
        #expect(filter.visible(Self.entries(tokens)).map(\.token) == tokens)
    }

    @Test func theSwitchOffRestoresTodaysEntries() {
        #expect(Self.returnedFilter(startsInThought: true, on: false) == nil)
        #expect(Self.returnedFilter(startsInThought: false, on: false) == nil)
    }

    @Test func entriesThatRideTheReasoningFramesAreUnchanged() {
        #expect(Self.returnedFilter(startsInThought: true, covers: true) == nil)
        #expect(Self.returnedFilter(startsInThought: false, covers: true) == nil)
    }

    @Test func withheldReasoningIsFilteredWhateverTheSwitch() throws {
        for on in [true, false] {
            for covers in [true, false] {
                var filter = try #require(
                    WithheldReasoningLogprobs.forRequest(
                        withholdsReasoning: true, logprobs: true, inklingChannels: false, startsInThought: true,
                        coversReasoning: covers, filtersReturnedThought: on))
                #expect(filter.visible(Self.entries(["a", "</think>", "B"])).map(\.token) == ["B"])
            }
        }
    }

    @Test func noLogprobsNoFilterAndInklingKeepsItsOwn() throws {
        #expect(
            WithheldReasoningLogprobs.forRequest(
                withholdsReasoning: false, logprobs: false, inklingChannels: false, startsInThought: true) == nil)
        let inkling = try #require(
            WithheldReasoningLogprobs.forRequest(
                withholdsReasoning: false, logprobs: true, inklingChannels: true, startsInThought: false,
                coversReasoning: false, filtersReturnedThought: false))
        guard case .inkling(_) = inkling else {
            Issue.record("an Inkling request must keep the Inkling filter")
            return
        }
    }

    /// Qwen with thinking on: the prompt ends with `<think>` and the raw-text
    /// route has no native seed, so the think parser's seed starts the filter
    /// inside the thought. A withholding request keeps the native seed alone.
    @Test func thePromptsOpenThoughtStartsTheFilterInside() {
        let open = ReasoningPromptProbe.thinkOpen
        #expect(WithheldReasoningLogprobs.startsInThought(nativePrefix: open, parserSeed: nil, withholdsReasoning: false))
        #expect(WithheldReasoningLogprobs.startsInThought(nativePrefix: nil, parserSeed: open, withholdsReasoning: false))
        #expect(!WithheldReasoningLogprobs.startsInThought(nativePrefix: nil, parserSeed: open, withholdsReasoning: true))
        #expect(!WithheldReasoningLogprobs.startsInThought(
            nativePrefix: nil, parserSeed: open + "</think>", withholdsReasoning: false))
        #expect(!WithheldReasoningLogprobs.startsInThought(
            nativePrefix: open + "</think>", parserSeed: open, withholdsReasoning: false))
        #expect(!WithheldReasoningLogprobs.startsInThought(nativePrefix: nil, parserSeed: nil, withholdsReasoning: false))
    }

    @Test func theSwitchIsOnUnlessAnOffWord() {
        for value in [nil, "", "1", "on", "true", "yes", "anything"] as [String?] {
            #expect(ReturnedThoughtLogprobs.isEnabled(value), "\(value ?? "nil")")
        }
        for value in ["0", "false", "no", "off", " OFF ", "False"] {
            #expect(!ReturnedThoughtLogprobs.isEnabled(value), "\(value)")
        }
        #expect(ReturnedThoughtLogprobs.environmentKey == "DARKBLOOM_LOGPROBS_RETURNED_THOUGHT_FILTER")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ReturnedThoughtLogprobs.environmentKey))
    }

    /// The returned-thought filter is Qwen4-35B-A3B's only, by model type
    /// (`ReturnedThoughtLogprobs.modelTypes`): every other `<think>` family, and
    /// Inkling 2, Flash-Next and the native-channel families, are out.
    @Test func onlyQwen4A3BDropsAReturnedThought() {
        #expect(ReturnedThoughtLogprobs.modelTypes == ["qwen4_moe", "qwen4_moe_text"])
        for type in ["qwen4_moe", "qwen4_moe_text", " Qwen4_MoE_Text "] {
            #expect(ReturnedThoughtLogprobs.applies(toModelType: type), "\(type)")
            #expect(MultiModelBatchSchedulerEngine.returnedThoughtSpanReasoning(modelType: type, parser: .qwen3), "\(type)")
        }
        let others: [String?] = [
            nil, "qwen3_5", "qwen3_5_moe", "prism_hadamard_qwen35", "nemotron_h", "gpt_oss", "gemma4",
            "diffusion_gemma", "mimo_v2", "glm5_next", "qwen4_exp", Inkling2ModelIdentity.modelType,
            Inkling2ModelIdentity.textModelType, Inkling2ModelIdentity.visionModelType,
        ]
        for type in others {
            #expect(!ReturnedThoughtLogprobs.applies(toModelType: type), "\(type ?? "nil")")
            #expect(!MultiModelBatchSchedulerEngine.returnedThoughtSpanReasoning(modelType: type, parser: .qwen3),
                "\(type ?? "nil")")
        }
        // Qwen4 whose reasoning is not a `<think>` span: none either.
        #expect(!MultiModelBatchSchedulerEngine.returnedThoughtSpanReasoning(modelType: "qwen4_moe", parser: nil))
    }

    /// A Qwen 3.5 family that RETURNS its thought keeps the thought's entries
    /// with the switch on: no filter is built, as before the filter existed.
    @Test func aQwen3FamilyReturningItsThoughtKeepsItsEntries() {
        for type in ["qwen3_5", "qwen3_5_moe", "prism_hadamard_qwen35", "nemotron_h"] {
            let span = MultiModelBatchSchedulerEngine.returnedThoughtSpanReasoning(modelType: type, parser: .qwen3)
            for startsInThought in [true, false] {
                #expect(
                    WithheldReasoningLogprobs.forRequest(
                        withholdsReasoning: false, logprobs: true, inklingChannels: false,
                        startsInThought: startsInThought, thinkSpanReasoning: span, filtersReturnedThought: true)
                        == nil, "\(type)")
            }
        }
    }

    /// A Qwen 3.5 request that WITHHOLDS its reasoning (`reasoning.exclude`) is
    /// still filtered: the withheld term, not the returned-thought one, builds it.
    @Test func aWithholdingQwen3RequestIsStillFiltered() throws {
        let span = MultiModelBatchSchedulerEngine.returnedThoughtSpanReasoning(modelType: "qwen3_5_moe", parser: .qwen3)
        #expect(!span)
        var filter = try #require(
            WithheldReasoningLogprobs.forRequest(
                withholdsReasoning: true, logprobs: true, inklingChannels: false, startsInThought: false,
                thinkSpanReasoning: span, filtersReturnedThought: true))
        let out = filter.visible(Self.entries(["<think>", "x", "y", "</think>", "Hi", " there"]))
        #expect(out.map(\.token) == ["Hi", " there"])
    }
}
