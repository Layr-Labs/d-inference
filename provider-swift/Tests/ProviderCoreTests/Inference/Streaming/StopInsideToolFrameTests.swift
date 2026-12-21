// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// A client stop string inside an open tool-call frame never produces an error
/// frame: stops do not apply inside frames (the parent's rule). The engine's
/// stop matcher (`StopHoldback`, one per row, shared by streamed and collected
/// responses) skips the spans its scope excludes.
/// - Scheduler families (Qwen 3.5–3.8, Qwen4, Nemotron, GLM-5.3, MiMo, Flint:
///   `<tool_call>` frames, the `qwen3` reasoning parser) already get
///   `ReasoningStopScope.scope`, which excludes `<think>` and, when the request
///   parses tool calls, `<tool_call>` … `</tool_call>`. Gemma 4 excludes its
///   `<|tool_call>` frames; GPT-OSS matches stops only in its final channel.
/// - Nemotron Super's owner submitted past the scheduler with no scope: a stop
///   inside its frame cut it, and the owner refused the unterminated frame
///   (`malformedToolFrame`, an error frame). It now gets the same scope
///   (`ReasoningStopScope.nemotronSuper`, `DARKBLOOM_SUPER_STOP_SCOPE`).
@Suite("Stop strings never cut an open tool-call frame")
struct StopInsideToolFrameTests {
    /// What the row releases for `chunks` under `scope` (special tokens arrive whole).
    static func released(_ chunks: [String], stops: [String], scope: CBv2StopStringScope?) -> (text: String, stopped: Bool) {
        let holdback = StopHoldback(stopStrings: stops, scope: scope)
        var text = ""
        for chunk in chunks {
            let scan = holdback.ingest(chunk)
            text += scan.text
            if scan.stopped { return (text, true) }
        }
        return (text + holdback.flush(), false)
    }

    /// A Qwen4 thinking answer that calls a tool, then says a word after the frame.
    static let qwenCall = ["Plan the call.", "</think>", "\n\n", "<tool_call>", "\n<function=get_", "weather>\n",
                           "<parameter=city>\nPar", "is\n</parameter>\n</function>", "\n", "</tool_call>"]

    /// Inside the arguments, inside the function name, spanning the frame's close, right after `</function>`.
    static let insideTheFrame = ["Paris", "get_weather", "</function>\n</tool_call>", "is\n</parameter>",
                                 "</function>\n", "<parameter=city>"]

    static let qwenScope = ReasoningStopScope.scope(
        reasoningParser: .qwen3, reasoningPrefix: ReasoningPromptProbe.thinkOpen, parsesToolCalls: true)

    @Test(arguments: insideTheFrame)
    func aQwenStopInsideTheFrameDoesNotApply(stop: String) {
        let (text, stopped) = Self.released(Self.qwenCall, stops: [stop], scope: Self.qwenScope)
        #expect(!stopped, "\(stop.debugDescription)")
        #expect(text == Self.qwenCall.joined(), "the frame is released whole")
    }

    /// Outside the frame, a stop still ends the answer; inside the reasoning it does not.
    @Test func aQwenStopOutsideTheFrameStillApplies() {
        let chunks = Self.qwenCall + ["\nDone. ", "STOP here"]
        let (text, stopped) = Self.released(chunks, stops: ["STOP", "Plan"], scope: Self.qwenScope)
        #expect(stopped)
        #expect(text == Self.qwenCall.joined() + "\nDone. ")
    }

    /// With no tools the request parses no frame: a literal `<tool_call>` is answer text, and stops apply to it.
    @Test func withoutToolsAFrameIsTextAndStopsApply() {
        let textScope = ReasoningStopScope.scope(
            reasoningParser: .qwen3, reasoningPrefix: ReasoningPromptProbe.thinkOpen, parsesToolCalls: false)
        let (text, stopped) = Self.released(Self.qwenCall, stops: ["Paris"], scope: textScope)
        #expect(stopped && text.hasSuffix("<parameter=city>\n"))
    }

    @Test(arguments: ["Paris", "get_weather", "<tool_call|>"])
    func aGemmaStopInsideTheFrameDoesNotApply(stop: String) {
        let chunks = ["<|tool_call>", "call:get_weather{city:<|\"|>Par", "is<|\"|>}", "<tool_call|>"]
        let scope = ReasoningStopScope.scope(reasoningParser: .gemma4, reasoningPrefix: nil, parsesToolCalls: true)
        let (text, stopped) = Self.released(chunks, stops: [stop], scope: scope)
        #expect(!stopped && text == chunks.joined(), "\(stop)")
    }

    /// GPT-OSS matches stops only in its final channel; a call is in the commentary channel.
    @Test func aGPTOSSStopInACommentaryCallDoesNotApply() {
        let chunks = ["<|channel|>commentary to=functions.get_weather <|constrain|>json", "<|message|>",
                      "{\"city\":\"Paris\"}", "<|call|>"]
        let (text, stopped) = Self.released(chunks, stops: ["Paris"],
                                            scope: GPTOSSHarmonyTemplateFix.finalChannelStopScope)
        #expect(!stopped && text == chunks.joined())
    }

    // MARK: - Nemotron Super's owner

    static func superPrompt(thinking: Bool) -> [Int] {
        QwenByteTestTokenizer.tokens("<|im_start|>assistant\n" + (thinking ? "<think>\n" : "<think></think>"))
    }

    /// A Super thinking answer whose call a stop would cut: the frame Super writes, then its end.
    static let superCall = ["Need weather.\n", "</think>", "\n", "<tool_call>",
                            "\n<function=get_weather>\n<parameter=city>\nPar", "is\n</parameter>\n</function>\n",
                            "</tool_call>"]

    @Test(arguments: insideTheFrame)
    func aSuperStopInsideTheFrameNeitherCutsItNorFailsTheRequest(stop: String) throws {
        let scope = SuperStopScope.$override.withValue(true) {
            ReasoningStopScope.nemotronSuper(
                promptTokens: Self.superPrompt(thinking: true), declaresTools: true, tokenizer: QwenByteTestTokenizer())
        }
        #expect(scope == Self.qwenScope, "the scheduler's scope for a thinking prompt that parses tool calls")
        let (text, stopped) = Self.released(Self.superCall, stops: [stop], scope: scope)
        #expect(!stopped)
        var output = try NemotronSuperLocalOutput(plan: NemotronSuperStreamedToolCallTests.plan(), streaming: false)
        _ = try output.append(text)
        let result = try output.finish().result
        #expect(result.calls.map(\.function.name) == ["get_weather"])
    }

    /// Switched off (no scope, as before): the stop cuts the frame, and the owner refuses the unterminated frame.
    @Test func switchedOffASuperStopInsideTheFrameFailsTheRequest() throws {
        let scope = SuperStopScope.$override.withValue(false) {
            ReasoningStopScope.nemotronSuper(
                promptTokens: Self.superPrompt(thinking: true), declaresTools: true, tokenizer: QwenByteTestTokenizer())
        }
        #expect(scope == nil)
        let (text, stopped) = Self.released(Self.superCall, stops: ["Paris"], scope: scope)
        #expect(stopped)
        var output = try NemotronSuperLocalOutput(plan: NemotronSuperStreamedToolCallTests.plan(), streaming: false)
        _ = try output.append(text)
        #expect(throws: NemotronSuperLocalOutput.Failure.malformedToolFrame) { try output.finish() }
    }

    /// A Super prompt with thinking off starts in the answer, where Super's
    /// channel never opens a thought, so its think span opens only before
    /// answer text (`ThinkTagStopScopeTests`); one without tools parses no frame.
    @Test func theSuperScopeFollowsThePromptAndTheTools() {
        let off = SuperStopScope.$override.withValue(true) {
            ReasoningStopScope.nemotronSuper(
                promptTokens: Self.superPrompt(thinking: false), declaresTools: true, tokenizer: QwenByteTestTokenizer())
        }
        #expect(off == ReasoningStopScope.scope(
            reasoningParser: .qwen3, reasoningPrefix: ReasoningPromptProbe.thinkOpen + ReasoningPromptProbe.thinkClose,
            parsesToolCalls: true, thoughtOpensOnlyBeforeAnswer: true))
        let noTools = SuperStopScope.$override.withValue(true) {
            ReasoningStopScope.nemotronSuper(
                promptTokens: Self.superPrompt(thinking: true), declaresTools: false, tokenizer: QwenByteTestTokenizer())
        }
        #expect(noTools == ReasoningStopScope.scope(
            reasoningParser: .qwen3, reasoningPrefix: ReasoningPromptProbe.thinkOpen, parsesToolCalls: false))
    }

    /// Diffusion Gemma (the native block engine) gets the request's scope with
    /// `NativeBlockStopScope` on; off, none, as before. Other engines always do.
    @Test func theNativeBlockEngineGetsTheScopeOnlyWithTheSwitchOn() {
        let gemma = ReasoningStopScope.scope(reasoningParser: .gemma4, reasoningPrefix: nil, parsesToolCalls: true)
        let on = NativeBlockStopScope.$override.withValue(true) {
            EngineV2Bridge.engineStopScope(nativeBlock: true, requested: gemma, slotDefault: nil)
        }
        #expect(on == gemma)
        let off = NativeBlockStopScope.$override.withValue(false) {
            (EngineV2Bridge.engineStopScope(nativeBlock: true, requested: gemma, slotDefault: nil),
             EngineV2Bridge.engineStopScope(nativeBlock: false, requested: gemma, slotDefault: nil),
             EngineV2Bridge.engineStopScope(nativeBlock: false, requested: nil, slotDefault: Self.qwenScope))
        }
        #expect(off.0 == nil && off.1 == gemma && off.2 == Self.qwenScope)
        let key = NativeBlockStopScope.environmentKey
        #expect(key == "DARKBLOOM_NATIVE_BLOCK_STOP_SCOPE" && NativeBlockStopScope.isEnabled([:]))
        #expect(!NativeBlockStopScope.isEnabled([key: "0"]))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    @Test func theSwitchIsOnUnlessSetOffAndIsForwarded() {
        let key = SuperStopScope.environmentKey
        #expect(key == "DARKBLOOM_SUPER_STOP_SCOPE")
        #expect(SuperStopScope.isEnabled([:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!SuperStopScope.isEnabled([key: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }
}
