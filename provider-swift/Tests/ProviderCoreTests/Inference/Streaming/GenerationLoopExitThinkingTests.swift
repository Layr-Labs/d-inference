// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// ASCII bytes plus Gemma 4's turn and thought markers, each one special token.
struct GemmaThoughtTestTokenizer: MLXLMCommon.Tokenizer {
    static let channelOpen = 1000
    static let channelClose = 1001
    static let turnClose = 1002
    static let eos = 1003
    static let specials: [(String, Int)] = [
        ("<|channel>", 1000), ("<channel|>", 1001), ("<turn|>", 1002), ("<eos>", 1003), ("<|turn>", 1004),
    ]

    var markers = Self.specials

    static func tokens(_ text: String, markers: [(String, Int)] = specials) -> [Int] {
        let bytes = Array(text.utf8)
        var ids: [Int] = []
        var index = 0
        while index < bytes.count {
            if let marker = markers.first(where: { bytes[index...].starts(with: Array($0.0.utf8)) }) {
                ids.append(marker.1)
                index += marker.0.utf8.count
            } else {
                ids.append(Int(bytes[index]))
                index += 1
            }
        }
        return ids
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { Self.tokens(text, markers: markers) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.compactMap(convertIdToToken).joined()
    }
    func convertTokenToId(_ token: String) -> Int? { markers.first { $0.0 == token }?.1 }
    func convertIdToToken(_ id: Int) -> String? {
        if let marker = markers.first(where: { $0.1 == id }) { return marker.0 }
        guard (0..<128).contains(id), let scalar = UnicodeScalar(id) else { return nil }
        return String(Character(scalar))
    }
    var bosToken: String? { nil }
    var eosToken: String? { "<eos>" }
    var unknownToken: String? { nil }
    /// The served Gemma 4 template's shape with thinking on: the model turn
    /// is open and the model opens its own thought.
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        Self.tokens("<|turn>user\nhi<turn|>\n<|turn>model\n", markers: markers)
    }
}

@Suite("Loop guard: ending a repeating thought")
struct GenerationLoopExitThinkingTests {
    private func gemmaExit(startsInside: Bool = false) -> GenerationLoopExitThinking {
        GenerationLoopExitThinking(
            openMarker: "<|channel>", closeMarker: "<channel|>", exitTokens: [GemmaThoughtTestTokenizer.channelClose],
            exitText: "<channel|>", startsInside: startsInside, record: GenerationLoopExitRecord())
    }

    private func loopGuard(_ exit: GenerationLoopExitThinking?) -> GenerationLoopGuard {
        GenerationLoopGuard(
            modelType: "gemma4", toolCallMarkers: GenerationLoopGuardPolicy.genericToolCallMarkers,
            exitThinking: exit)
    }

    /// Window 7's Gemma q63: one 19-token clause, verbatim.
    private func clause(_ count: Int) -> [(String, [Int])] {
        let block = Array(900..<919)
        return (0..<count).map { ("w", [block[$0 % block.count]]) }
    }

    /// Feeds until the guard fires; returns the detection and every token fed.
    private func run(
        _ deltas: [(String, [Int])], into loopGuard: inout GenerationLoopGuard
    ) -> (GenerationLoopDetector.Detection?, [Int]) {
        var fed: [Int] = []
        for (text, tokens) in deltas {
            fed += tokens
            if let detection = loopGuard.observe(text: text, tokens: tokens) { return (detection, fed) }
        }
        return (nil, fed)
    }

    @Test("a loop inside the thought asks to end the thought, and every token is kept")
    func loopInsideThought() {
        let exit = gemmaExit()
        var loopGuard = loopGuard(exit)
        let opening: [(String, [Int])] = [("<|channel>", [1000]), ("thought\n", [116, 10])]
        let (detection, fed) = run(opening + clause(8_000), into: &loopGuard)
        #expect(detection != nil)
        #expect(loopGuard.endsThought)
        #expect(exit.record.requested == detection)
        // The in-flight deltas after the stop are kept too: the answer resumes after them.
        var all = fed
        for (text, tokens) in clause(3) {
            all += tokens
            #expect(loopGuard.observe(text: text, tokens: tokens) == nil)
        }
        #expect(exit.record.generatedTokens == all)
    }

    @Test("a loop in the answer, after the thought closed, still ends the row as before")
    func loopInAnswer() {
        let exit = gemmaExit()
        var loopGuard = loopGuard(exit)
        let thought: [(String, [Int])] = [("<|channel>", [1000]), ("thought\nok", [116, 10, 111]), ("<channel|>", [1001])]
        let (detection, _) = run(thought + clause(8_000), into: &loopGuard)
        #expect(detection != nil)
        #expect(!loopGuard.endsThought)
        #expect(exit.record.requested == nil)
    }

    @Test("markers split across deltas are followed")
    func splitMarkers() {
        let exit = gemmaExit()
        var opened = loopGuard(exit)
        let (inside, _) = run([("<|chan", [60, 124]), ("nel>thought\n", [99, 10])] + clause(8_000), into: &opened)
        #expect(inside != nil)
        #expect(opened.endsThought)

        var closed = loopGuard(gemmaExit())
        let split: [(String, [Int])] = [("<|channel>", [1000]), ("thought\n<chan", [116, 10]), ("nel|>", [62])]
        let (outside, _) = run(split + clause(8_000), into: &closed)
        #expect(outside != nil)
        #expect(!closed.endsThought)
    }

    @Test("a prompt that opened the thought starts inside it")
    func startsInside() {
        let exit = gemmaExit(startsInside: true)
        var loopGuard = loopGuard(exit)
        let (detection, _) = run(clause(8_000), into: &loopGuard)
        #expect(detection != nil)
        #expect(loopGuard.endsThought)
        #expect(exit.record.requested != nil)
    }

    @Test("without the exit, the guard keeps ending the row")
    func withoutExit() {
        var loopGuard = loopGuard(nil)
        let (detection, _) = run([("<|channel>", [1000])] + clause(8_000), into: &loopGuard)
        #expect(detection != nil)
        #expect(!loopGuard.endsThought)
    }

    @Test("a tool call turns the guard off: no stop and no exit")
    func toolCallDisarms() {
        let exit = gemmaExit()
        var loopGuard = loopGuard(exit)
        let call: [(String, [Int])] = [("<|channel>", [1000]), ("<|tool_call>", [48])]
        let (detection, _) = run(call + clause(8_000), into: &loopGuard)
        #expect(detection == nil)
        #expect(exit.record.requested == nil)
    }

    // MARK: Policy

    private static let tokenizer = GemmaThoughtTestTokenizer()
    private static let prompt = GemmaThoughtTestTokenizer.tokens("<|turn>user\nhi<turn|>\n<|turn>model\n")

    private func resolve(
        _ modelType: String?, tokenizer: GemmaThoughtTestTokenizer = Self.tokenizer, prompt: [Int] = Self.prompt,
        logprobs: Bool = false,
        setting: GenerationLoopExitThinkingPolicy.Setting =
            .modelTypes(GenerationLoopExitThinkingPolicy.defaultModelTypes)
    ) -> GenerationLoopExitThinking? {
        GenerationLoopExitThinkingPolicy.resolve(
            modelType: modelType, tokenizer: tokenizer, promptTokens: prompt, logprobs: logprobs, setting: setting)
    }

    @Test("on by default for Gemma 4, with its close marker as the exit; not for families without a listed marker")
    func defaultModelTypes() throws {
        for modelType in ["gemma4", "gemma4_text", "GEMMA4"] {
            let exit = try #require(resolve(modelType), "\(modelType)")
            #expect(exit.exitTokens == [GemmaThoughtTestTokenizer.channelClose])
            #expect(exit.exitText == "<channel|>")
            #expect(!exit.startsInside)
        }
        // (`gpt_oss` has a marker since its Harmony exit: `GenerationLoopExitThinkingHarmonyTests`.)
        for modelType in ["qwen4_exp", "nemotron_h", "glm5_next", "mimo_v2", "diffusion_gemma", "llama"] {
            #expect(resolve(modelType) == nil, "\(modelType)")
        }
        #expect(resolve(nil) == nil)
    }

    @Test("DARKBLOOM_LOOP_EXIT_THINKING turns it off or names the model types")
    func environmentOverride() {
        let key = GenerationLoopExitThinkingPolicy.environmentKey
        let defaults = GenerationLoopExitThinkingPolicy.Setting.modelTypes(
            GenerationLoopExitThinkingPolicy.defaultModelTypes)
        #expect(GenerationLoopExitThinkingPolicy.setting(environment: [:]) == defaults)
        #expect(GenerationLoopExitThinkingPolicy.setting(environment: [key: "on"]) == defaults)
        #expect(GenerationLoopExitThinkingPolicy.setting(environment: [key: "0"]) == .off)
        #expect(GenerationLoopExitThinkingPolicy.setting(environment: [key: "off"]) == .off)
        let listed = GenerationLoopExitThinkingPolicy.setting(environment: [key: " gemma4_text , qwen3_5 "])
        #expect(listed == .modelTypes(["gemma4_text", "qwen3_5"]))
        #expect(resolve("gemma4", setting: .off) == nil)
        #expect(resolve("gemma4", setting: listed) == nil)
        #expect(resolve("gemma4_text", setting: listed) != nil)
        // A listed family without a known marker stays off.
        #expect(resolve("llama", setting: .modelTypes(["llama"])) == nil)
    }

    @Test("never with logprobs, and never without the marker token")
    func logprobsAndMissingMarker() {
        #expect(resolve("gemma4", logprobs: true) == nil)
        var without = Self.tokenizer
        without.markers.removeAll { $0.0 == "<channel|>" }
        #expect(resolve("gemma4", tokenizer: without) == nil)
    }

    @Test("the prompt's tail decides whether output starts inside the thought")
    func promptTail() {
        // The probe reads the last 8 prompt tokens; this tokenizer spells text byte by byte.
        let primed = GemmaThoughtTestTokenizer.tokens("<|turn>model\n<|channel>")
        let closed = GemmaThoughtTestTokenizer.tokens("<|turn>model\n<|channel><channel|>")
        #expect(resolve("gemma4", prompt: primed)?.startsInside == true)
        #expect(resolve("gemma4", prompt: closed)?.startsInside == false)
        #expect(resolve("gemma4", prompt: Self.prompt)?.startsInside == false)
    }

    // MARK: The `</think>` families

    private static let qwen = QwenByteTestTokenizer()
    private static let qwenThinking = QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: true))

    /// The 35B family alone in a list set on the Mac (its proven builds, Qwen 3.5 35B and Qwen 3.6 35B).
    private static let qwenOn = GenerationLoopExitThinkingPolicy.Setting.modelTypes(["qwen3_5_moe"])

    private func qwenExit(_ modelType: String = "qwen3_5_moe",
                          setting: GenerationLoopExitThinkingPolicy.Setting = Self.qwenOn) -> GenerationLoopExitThinking? {
        GenerationLoopExitThinkingPolicy.resolve(
            modelType: modelType, tokenizer: Self.qwen, promptTokens: Self.qwenThinking, logprobs: false,
            setting: setting)
    }

    @Test("Qwen 3.5/3.6 end the thought as their template does: `\\n</think>\\n\\n`, the marker as its own token")
    func qwenFamilies() throws {
        for modelType in ["qwen3_5", "qwen3_5_moe"] {
            let exit = try #require(GenerationLoopExitThinkingPolicy.resolve(
                modelType: modelType, tokenizer: Self.qwen, promptTokens: Self.qwenThinking, logprobs: false,
                setting: .modelTypes([modelType])), "\(modelType)")
            #expect(exit.exitText == "\n</think>\n\n")
            #expect(exit.exitTokens == [10, 248069, 10, 10])
            #expect(exit.closeToken == 248069)
            // The served template opens the thought in the prompt.
            #expect(exit.startsInside)
        }
        // Both families are on by default. By default the scheduler keeps the
        // exit to the builds the A/B proved (the 9B, the 35B, Qwen 3.6), not
        // Qwen 3.8 27B (`qwen3_5`). A list set on the Mac
        // names the families it turns on.
        let defaults = GenerationLoopExitThinkingPolicy.setting(environment: [:])
        #expect(qwenExit("qwen3_5_moe", setting: defaults) != nil)
        #expect(qwenExit("qwen3_5", setting: defaults) != nil)
        #expect(qwenExit("qwen3_5_moe") != nil)
        #expect(qwenExit("qwen3_5") == nil)
        // A prompt whose earlier turns closed their thoughts still opens this one.
        let history = QwenByteTestTokenizer.tokens("<|im_start|>user\nhi<|im_end|>\n<|im_start|>assistant\n"
            + "<think>\nok\n</think>\n\nhello<|im_end|>\n<|im_start|>user\nmore<|im_end|>\n"
            + "<|im_start|>assistant\n<think>\n")
        #expect(GenerationLoopExitThinkingPolicy.resolve(
            modelType: "qwen3_5_moe", tokenizer: Self.qwen, promptTokens: history, logprobs: false,
            setting: Self.qwenOn)?.startsInside == true)
        let closed = QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false))
        #expect(GenerationLoopExitThinkingPolicy.resolve(
            modelType: "qwen3_5_moe", tokenizer: Self.qwen, promptTokens: closed, logprobs: false,
            setting: Self.qwenOn)?.startsInside == false)
        // Qwen 3.8 (`qwen4_exp`) is not listed: its thought loops are rare in production.
        #expect(qwenExit("qwen4_exp") == nil)
        // The env list still turns Qwen's off and keeps Gemma's.
        let gemmaOnly = GenerationLoopExitThinkingPolicy.setting(
            environment: [GenerationLoopExitThinkingPolicy.environmentKey: "gemma4,gemma4_text"])
        #expect(GenerationLoopExitThinkingPolicy.resolve(
            modelType: "qwen3_5_moe", tokenizer: Self.qwen, promptTokens: Self.qwenThinking, logprobs: false,
            setting: gemmaOnly) == nil)
        #expect(resolve("gemma4", setting: gemmaOnly) != nil)
    }

    @Test("Qwen's exit takes the builds the A/B proved; another build only when a list set on the Mac names it")
    func qwenProvenBuilds() {
        typealias Policy = GenerationLoopExitThinkingPolicy
        let defaults = Policy.setting(environment: [:])
        #expect(Policy.setting(environment: [Policy.environmentKey: "on"]) == defaults)
        #expect(!Policy.keepsLength(modelType: "qwen3_5", modelID: "Qwen3.5-9B", setting: defaults))
        #expect(!Policy.keepsLength(modelType: "qwen3_5_moe", modelID: "qwen3.5-35b-a3b", setting: defaults))
        // Qwen 3.6 35B is proven too (QWEN36-EXIT's GPQA A/B, 0.10.14).
        #expect(!Policy.keepsLength(
            modelType: "qwen3_5_moe", modelID: "qwen3.6-35b-a3b-vl-mtp-mxfp8", setting: defaults))
        // The same families' other builds: another Qwen 3.6 build, Qwen 3.8 27B, another 9B build.
        #expect(Policy.keepsLength(
            modelType: "qwen3_5_moe", modelID: "qwen3.6-35b-a3b-other-build", setting: defaults))
        for id in ModelRuntimeRequirements.qwen38ConcreteModelIDs {
            #expect(Policy.keepsLength(modelType: "qwen3_5", modelID: id, setting: defaults), "\(id)")
        }
        #expect(Policy.keepsLength(
            modelType: "qwen3_5", modelID: "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp", setting: defaults))
        // A build counts only with its own `model_type`.
        #expect(Policy.keepsLength(modelType: "qwen3_5_moe", modelID: "Qwen3.5-9B", setting: defaults))
        // Gemma's and GPT-OSS's exits take every build.
        #expect(!Policy.keepsLength(
            modelType: "gemma4", modelID: "mlx-community/gemma-4-26B-A4B-it-qat-4bit", setting: defaults))
        #expect(!Policy.keepsLength(modelType: "gpt_oss", modelID: "gpt-oss-20b", setting: defaults))
        // A list that only names families keeps Qwen to its proven builds, whatever else it adds.
        let families = Policy.setting(environment: [Policy.environmentKey: "qwen3_5,qwen3_5_moe,nemotron_h_omni"])
        #expect(Policy.keepsLength(modelType: "qwen3_5", modelID: "EigenLabs/Qwen3.8-27B-4bit-mtp", setting: families))
        #expect(!Policy.keepsLength(modelType: "qwen3_5", modelID: "Qwen3.5-9B", setting: families))
        // A list adds a build by a case-insensitive part of its id; a family's own name is not an id part.
        let named = Policy.setting(environment: [Policy.environmentKey: "qwen3_5,qwen3_5_moe,Qwen3.8-27B"])
        for id in ModelRuntimeRequirements.qwen38ConcreteModelIDs {
            #expect(!Policy.keepsLength(modelType: "qwen3_5", modelID: id, setting: named), "\(id)")
        }
        #expect(!Policy.keepsLength(modelType: "qwen3_5_moe", modelID: "qwen3.6-35b-a3b-vl-mtp-mxfp8", setting: named))
        // Entries shaped like a `model_type` name no build, even when they are part of every id.
        let generic = Policy.setting(environment: [Policy.environmentKey: "qwen3_5,qwen3_5_moe,qwen3,qwen,mtp,4bit"])
        for id in ModelRuntimeRequirements.qwen38ConcreteModelIDs {
            #expect(Policy.keepsLength(modelType: "qwen3_5", modelID: id, setting: generic), "\(id)")
        }
        let qwen36 = "qwen3.6-35b-a3b-vl-mtp-mxfp8"
        #expect(!Policy.keepsLength(modelType: "qwen3_5_moe", modelID: qwen36, setting: generic))
        #expect(Policy.keepsLength(modelType: "qwen3_5_moe", modelID: "qwen3.6-35b-a3b-other-build", setting: generic))
        // Each separator makes an id part: `-` alone, `/` alone.
        let dashed = Policy.setting(environment: [Policy.environmentKey: "qwen3_5_moe,35b-a3b-vl"])
        #expect(!Policy.keepsLength(modelType: "qwen3_5_moe", modelID: qwen36, setting: dashed))
        let slashed = Policy.setting(environment: [Policy.environmentKey: "qwen3_5,EigenLabs/"])
        for id in ModelRuntimeRequirements.qwen38ConcreteModelIDs {
            #expect(!Policy.keepsLength(modelType: "qwen3_5", modelID: id, setting: slashed), "\(id)")
        }
        // A named build without its family stays off: the family's list entry turns the exit on.
        let buildOnly = Policy.setting(environment: [Policy.environmentKey: "qwen3.6"])
        #expect(qwenExit("qwen3_5_moe", setting: buildOnly) == nil)
    }

    @Test("a Qwen thought that loops asks to end the thought; a loop after `</think>` does not")
    func qwenGuard() throws {
        var inThought = GenerationLoopGuard(
            modelType: "qwen3_5_moe", toolCallMarkers: GenerationLoopGuardPolicy.genericToolCallMarkers,
            exitThinking: try #require(qwenExit()))
        let (thoughtStop, _) = run(clause(8_000), into: &inThought)
        #expect(thoughtStop != nil)
        #expect(inThought.endsThought)

        var inAnswer = GenerationLoopGuard(
            modelType: "qwen3_5_moe", toolCallMarkers: GenerationLoopGuardPolicy.genericToolCallMarkers,
            exitThinking: try #require(qwenExit()))
        let closing: [(String, [Int])] = [("ok\n", [111, 107, 10]), ("</think>", [248069]), ("\n\n", [10, 10])]
        let (answerStop, _) = run(closing + clause(8_000), into: &inAnswer)
        #expect(answerStop != nil)
        #expect(!inAnswer.endsThought)
    }

    @Test("a Qwen thought the model opens itself, after a thinking-off prompt, can be ended; a split `</think>` closes it")
    func qwenChannelEdges() throws {
        let closedPrompt = QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false))
        let exit = try #require(GenerationLoopExitThinkingPolicy.resolve(
            modelType: "qwen3_5_moe", tokenizer: Self.qwen, promptTokens: closedPrompt, logprobs: false,
            setting: Self.qwenOn))
        #expect(!exit.startsInside)
        var reopened = GenerationLoopGuard(
            modelType: "qwen3_5_moe", toolCallMarkers: GenerationLoopGuardPolicy.genericToolCallMarkers, exitThinking: exit)
        let (inside, _) = run([("<think>", [248068]), ("\n", [10])] + clause(8_000), into: &reopened)
        #expect(inside != nil)
        #expect(reopened.endsThought)

        var split = GenerationLoopGuard(
            modelType: "qwen3_5_moe", toolCallMarkers: GenerationLoopGuardPolicy.genericToolCallMarkers,
            exitThinking: try #require(qwenExit()))
        let pieces: [(String, [Int])] = [("ok\n</thi", [111, 107, 10, 60, 47, 116, 104, 105]), ("nk>\n\n", [110, 107, 62, 10, 10])]
        let (outside, _) = run(pieces + clause(8_000), into: &split)
        #expect(outside != nil)
        #expect(!split.endsThought)
    }

    /// As the native channel splitter reads it (`ThinkMarkerInAnswerTests`): a
    /// `<think>` after answer text, with no thought opened, is the answer's, so
    /// a loop after it ends the row as `length` instead of injecting a close
    /// into the answer. A `<think>` before the answer, or after a thought that
    /// opened, still opens one.
    @Test("a `<think>` the answer writes opens no thought; one before the answer or after a thought does")
    func qwenThinkTagInAnswer() throws {
        let closedPrompt = QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false))
        let closed = try #require(GenerationLoopExitThinkingPolicy.resolve(
            modelType: "qwen3_5_moe", tokenizer: Self.qwen, promptTokens: closedPrompt, logprobs: false,
            setting: Self.qwenOn))
        let opened = try #require(qwenExit())
        #expect(closed.opensOnlyBeforeAnswer && opened.opensOnlyBeforeAnswer)
        func ends(_ deltas: [(String, [Int])], exit: GenerationLoopExitThinking) -> Bool {
            var loopGuard = GenerationLoopGuard(
                modelType: "qwen3_5_moe", toolCallMarkers: GenerationLoopGuardPolicy.genericToolCallMarkers,
                exitThinking: exit)
            let (stop, _) = run(deltas + clause(8_000), into: &loopGuard)
            #expect(stop != nil)
            return loopGuard.endsThought
        }
        let open: (String, [Int]) = ("<think>", [248068]), close: (String, [Int]) = ("</think>", [248069])
        let answer: (String, [Int]) = ("Use", [85, 115, 101])
        let split: [(String, [Int])] = [(" `", [32, 96]), ("<", [60]), ("th", [116, 104]), ("ink>", [105, 110, 107, 62])]
        let sampled: [(String, [Int])] = [(" `<", [32, 96, 60]), ("think>", [116, 104, 105, 110, 107, 62])]
        for tag in [[(" `", [32, 96]), open], split, sampled] {
            #expect(!ends([answer] + tag + [("`", [96])], exit: closed), "\(tag)")
            #expect(!ends([answer] + tag + [close, ("\n", [10])], exit: closed), "\(tag) then a close")
        }
        #expect(ends([("\n\n", [10, 10]), open, ("\n", [10])], exit: closed), "framing whitespace, then the tag")
        #expect(ends([close, ("\n", [10]), open, ("\n", [10])], exit: closed), "a stray close, then the tag")
        #expect(ends([open, ("ok", [111, 107]), close, answer, open], exit: closed), "after the output's thought")
        #expect(ends([("ok", [111, 107]), close, answer, open], exit: opened), "after the prompt's thought")
    }

    @Test("a `</think>` whose text has not arrived yet keeps the stop a length: in the stopping delta or after it")
    func qwenCloseTheTextHasNotShown() throws {
        // The stopping delta carries the close token, but the detokenizer has
        // not released its text yet: the row is not stopped inside its thought.
        let held = try #require(qwenExit())
        var stopping = GenerationLoopGuard(
            modelType: "qwen3_5_moe", toolCallMarkers: GenerationLoopGuardPolicy.genericToolCallMarkers, exitThinking: held)
        var fired: GenerationLoopDetector.Detection?
        for (index, (text, tokens)) in clause(8_000).enumerated() {
            // Every delta from the 4,096th on could be the one that fires.
            let closing = index >= 4_095 ? tokens + [248069] : tokens
            if let detection = stopping.observe(text: text, tokens: closing) { fired = detection; break }
        }
        #expect(fired != nil)
        #expect(!stopping.endsThought)
        #expect(held.record.requested == nil)

        // After the stop: `</think>` spelled as ordinary pieces (no close
        // token) still closes the thought, in the text the guard follows.
        let after = try #require(qwenExit())
        var spelled = GenerationLoopGuard(
            modelType: "qwen3_5_moe", toolCallMarkers: GenerationLoopGuardPolicy.genericToolCallMarkers, exitThinking: after)
        let (stop, _) = run(clause(8_000), into: &spelled)
        #expect(stop != nil)
        #expect(spelled.endsThought)
        #expect(!after.record.closedAfterStop)
        #expect(spelled.observe(text: "\n</", tokens: [10, 1_000]) == nil)
        #expect(spelled.observe(text: "think>\n\nB", tokens: [1_001, 1_002, 66]) == nil)
        #expect(after.record.closedAfterStop)
    }

    @Test("the exit's tokens must spell its text: a tokenizer that adds a prefix gets no exit")
    func exitTokensSpellTheText() {
        struct Prefixing: MLXLMCommon.Tokenizer {
            let inner = QwenByteTestTokenizer()
            func encode(text: String, addSpecialTokens: Bool) -> [Int] {
                [248044] + inner.encode(text: text, addSpecialTokens: addSpecialTokens)
            }
            func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
                inner.decode(tokenIds: tokenIds, skipSpecialTokens: skipSpecialTokens)
            }
            func convertTokenToId(_ token: String) -> Int? { inner.convertTokenToId(token) }
            func convertIdToToken(_ id: Int) -> String? { inner.convertIdToToken(id) }
            var bosToken: String? { nil }
            var eosToken: String? { inner.eosToken }
            var unknownToken: String? { nil }
            func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                additionalContext: [String: any Sendable]?) throws -> [Int] {
                try inner.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
            }
        }
        #expect(GenerationLoopExitThinkingPolicy.resolve(
            modelType: "qwen3_5_moe", tokenizer: Prefixing(), promptTokens: Self.qwenThinking, logprobs: false,
            setting: Self.qwenOn) == nil)
    }

    @Test("darkbloom start passes the loop guard's and the exit's switches to the launchd daemon")
    func launchdPassthrough() {
        for key in [GenerationLoopExitThinkingPolicy.environmentKey, GenerationLoopGuardPolicy.environmentKey] {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0", "\(key)")
        }
    }

    @Test("a row the strict-tool grammar constrains keeps its guard, not the exit: the answer would run unconstrained")
    func strictToolRowKeepsItsLength() throws {
        let body = #"{"model":"qwen3.5-35b-a3b","messages":[{"role":"user","content":"hi"}],"max_tokens":512,"#
            + #""tools":[{"type":"function","function":{"name":"get_time","strict":true,"parameters":{"type":"object","#
            + #""properties":{"city":{"type":"string"}},"required":["city"],"additionalProperties":false}}}]}"#
        let raw = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(body.utf8))
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self,
            from: ToolSchemaNormalization.ensureParameterTypes(in: Data(body.utf8)))
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "qwen3_5_moe")
        prepared.declaredTools = raw.tools
        let constraint = try #require(QwenStrictToolGrammar.constraint(
            prepared: prepared, request: request, parser: .qwen35, tokenizer: TokenizerHandle(Self.qwen),
            modelType: "qwen3_5_moe", defaultMaxTokens: 512, stopTokenIDs: [248_044, 248_046],
            promptTokens: Self.qwenThinking, runsTokenConstraints: true, setting: .models(["qwen3_5_moe"]),
            allTools: false))
        let exit = try #require(qwenExit())
        let constrained = try #require(GenerationLoopGuardPolicy.resolve(
            modelType: "qwen3_5_moe", request: request, prepared: prepared, tokenConstraint: constraint,
            setting: .modelTypes(["qwen3_5_moe"]), exitThinking: exit))
        #expect(constrained.exitThinking == nil)
        let free = try #require(GenerationLoopGuardPolicy.resolve(
            modelType: "qwen3_5_moe", request: request, prepared: prepared, tokenConstraint: nil,
            setting: .modelTypes(["qwen3_5_moe"]), exitThinking: exit))
        #expect(free.exitThinking?.record === exit.record)
    }

    @Test("the guard's policy carries the exit to the guard")
    func guardPolicyCarriesTheExit() throws {
        let request = OpenAIChatCompletionRequest(
            model: "m", messages: [.init(role: .user, content: .text("hi"))], maxTokens: 131_072)
        let exit = gemmaExit()
        let loopGuard = try #require(GenerationLoopGuardPolicy.resolve(
            modelType: "gemma4", request: request,
            prepared: try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4"),
            tokenConstraint: nil, setting: .modelTypes(["gemma4"]), exitThinking: exit))
        #expect(loopGuard.exitThinking?.record === exit.record)
    }
}
