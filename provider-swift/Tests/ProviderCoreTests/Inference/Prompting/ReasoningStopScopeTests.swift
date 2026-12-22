// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("Reasoning stop scope")
struct ReasoningStopScopeTests {
    private func run(_ output: String, stops: [String], scope: CBv2StopStringScope?) -> String {
        let holdback = StopHoldback(stopStrings: stops, scope: scope)
        let scan = holdback.ingest(output)
        return scan.stopped ? scan.text : scan.text + holdback.flush()
    }

    @Test("think parsers exclude reasoning and tool calls from where the prompt left off")
    func thinkParsers() {
        for parser in [ReasoningParserFormat.qwen3, .deepseekR1] {
            #expect(
                ReasoningStopScope.scope(reasoningParser: parser, reasoningPrefix: "<think>", parsesToolCalls: true)
                    == CBv2StopStringScope(
                        excluding: [ReasoningStopScope.think, ReasoningStopScope.thinkToolCall],
                        startingInside: true))
            for prefix in ["<think></think>", nil] {
                #expect(
                    ReasoningStopScope.scope(reasoningParser: parser, reasoningPrefix: prefix, parsesToolCalls: true)
                        == CBv2StopStringScope(
                            excluding: [ReasoningStopScope.think, ReasoningStopScope.thinkToolCall]))
            }
        }
    }

    @Test("Gemma 4 excludes its thought channel and tool calls")
    func gemma() {
        #expect(
            ReasoningStopScope.scope(reasoningParser: .gemma4, reasoningPrefix: nil, parsesToolCalls: true)
                == CBv2StopStringScope(excluding: [
                    .init(opener: "<|channel>", closers: ["<channel|>"]),
                    .init(opener: "<|tool_call>", closers: ["<tool_call|>"]),
                ]))
    }

    @Test("without declared tools a literal tool tag in an answer is text, so stops still apply")
    func toolTagsWithoutTools() {
        let qwen = ReasoningStopScope.scope(reasoningParser: .qwen3, reasoningPrefix: nil, parsesToolCalls: false)
        #expect(qwen == CBv2StopStringScope(excluding: [ReasoningStopScope.think]))
        #expect(
            run("Use the <tool_call> tag. Close it. Done.", stops: ["."], scope: qwen)
                == "Use the <tool_call> tag")
        let gemma = ReasoningStopScope.scope(reasoningParser: .gemma4, reasoningPrefix: nil, parsesToolCalls: false)
        #expect(gemma == CBv2StopStringScope(excluding: [ReasoningStopScope.gemmaThought]))
        #expect(
            run("Use the <|tool_call> tag. Close it. Done.", stops: ["."], scope: gemma)
                == "Use the <|tool_call> tag")
        // Reasoning still never matches, with or without tools.
        #expect(
            run("<think>One. Two.</think>Three. Four.", stops: ["."], scope: qwen)
                == "<think>One. Two.</think>Three")
    }

    @Test("with declared tools a stop never cuts a tool frame")
    func toolTagsWithTools() {
        let qwen = ReasoningStopScope.scope(reasoningParser: .qwen3, reasoningPrefix: nil, parsesToolCalls: true)
        #expect(
            run("<tool_call>{\"a\": \"b.c\"}</tool_call>Done. More.", stops: ["."], scope: qwen)
                == "<tool_call>{\"a\": \"b.c\"}</tool_call>Done")
    }

    @Test("Harmony keeps the model's scope; no parser keeps whole-output matching")
    func otherParsers() {
        for parser in [ReasoningParserFormat.harmony, ReasoningParserFormat.none, nil] {
            for parsesToolCalls in [true, false] {
                #expect(
                    ReasoningStopScope.scope(
                        reasoningParser: parser, reasoningPrefix: "<think>", parsesToolCalls: parsesToolCalls) == nil)
            }
        }
    }

    @Test("a stop in a Qwen thinking prompt's reasoning no longer ends the request")
    func qwenThinking() {
        // The template prefilled "<think>\n"; the model writes "\n\n" after "</think>".
        let output =
            "Capital of Australia. Canberra.\n\nKeep it short.\n</think>\n\n"
            + "The capital of Australia is Canberra.\n\nIt is in the ACT."
        let scope = ReasoningStopScope.scope(reasoningParser: .qwen3, reasoningPrefix: "<think>", parsesToolCalls: true)
        #expect(run(output, stops: ["."], scope: nil) == "Capital of Australia")
        #expect(
            run(output, stops: ["."], scope: scope)
                == "Capital of Australia. Canberra.\n\nKeep it short.\n</think>\n\n"
                + "The capital of Australia is Canberra")
        #expect(
            run(output, stops: ["\n\n"], scope: scope)
                == "Capital of Australia. Canberra.\n\nKeep it short.\n</think>\n\n"
                + "The capital of Australia is Canberra.")
    }

    /// The scheduler's routes: the native channel splitter (any prefix, MiMo's
    /// empty one included) and the SDK's think parser after a closed seed keep a
    /// `<think>` after answer text as text; the undecided parser opens a
    /// thought at any `<think>`, and after an open seed every reader reopens one.
    @Test("the thought opens only before the answer where the route's reader says so")
    func thoughtOpensOnlyBeforeAnswerFollowsTheRoute() {
        let closed = ReasoningPromptProbe.thinkOpen + ReasoningPromptProbe.thinkClose
        let open = ReasoningPromptProbe.thinkOpen
        for (native, seed) in [(closed, closed), (closed, nil), ("", nil), (nil, closed)] as [(String?, String?)] {
            #expect(ReasoningStopScope.thoughtOpensOnlyBeforeAnswer(nativePrefix: native, reasoningPrefix: seed),
                    "\(String(describing: native)) \(String(describing: seed))")
        }
        for (native, seed) in [(nil, nil), (open, open), (nil, open)] as [(String?, String?)] {
            #expect(!ReasoningStopScope.thoughtOpensOnlyBeforeAnswer(nativePrefix: native, reasoningPrefix: seed),
                    "\(String(describing: native)) \(String(describing: seed))")
        }
    }

    /// A stop after a `<think>` the answer writes matches through it; a stop in a
    /// thought the output opens first still does not, and call frames are
    /// skipped as before.
    @Test("a think span that opens only before the answer")
    func leadingThink() {
        for parser in [ReasoningParserFormat.qwen3, .deepseekR1] {
            for tools in [true, false] {
                let scope = ReasoningStopScope.scope(reasoningParser: parser, reasoningPrefix: "<think></think>",
                    parsesToolCalls: tools, thoughtOpensOnlyBeforeAnswer: true)
                #expect(scope == CBv2StopStringScope(excluding: tools
                    ? [ReasoningStopScope.leadingThink, ReasoningStopScope.thinkToolCall]
                    : [ReasoningStopScope.leadingThink]))
            }
        }
        let leading = ReasoningStopScope.scope(reasoningParser: .qwen3, reasoningPrefix: "<think></think>",
            parsesToolCalls: true, thoughtOpensOnlyBeforeAnswer: true)
        let anywhere = ReasoningStopScope.scope(reasoningParser: .qwen3, reasoningPrefix: "<think></think>",
            parsesToolCalls: true)
        let tagged = "Wrap it in a <think> tag. Done."
        #expect(run(tagged, stops: ["."], scope: leading) == "Wrap it in a <think> tag")
        #expect(run(tagged, stops: ["."], scope: anywhere) == tagged, "before: the tag hid the rest of the answer")
        for scope in [leading, anywhere] {
            #expect(run("\n<think>One. Two.</think>Three. Four.", stops: ["."], scope: scope)
                == "\n<think>One. Two.</think>Three")
            #expect(run("<tool_call>{\"a\": \"b.c\"}</tool_call>Done. More.", stops: ["."], scope: scope)
                == "<tool_call>{\"a\": \"b.c\"}</tool_call>Done")
        }
        // The other parsers ignore it.
        for parser in [ReasoningParserFormat.gemma4, .harmony, ReasoningParserFormat.none] {
            #expect(ReasoningStopScope.scope(reasoningParser: parser, reasoningPrefix: nil, parsesToolCalls: true,
                thoughtOpensOnlyBeforeAnswer: true)
                == ReasoningStopScope.scope(reasoningParser: parser, reasoningPrefix: nil, parsesToolCalls: true))
        }
    }

    @Test("a stop in a Gemma 4 thought no longer ends the request")
    func gemmaThinking() {
        let output =
            "<|channel>thought\nCapital of Australia. Canberra.\n\nKeep it short.<channel|>"
            + "The capital of Australia is Canberra.\n\nIt is in the ACT."
        let scope = ReasoningStopScope.scope(reasoningParser: .gemma4, reasoningPrefix: nil, parsesToolCalls: true)
        #expect(run(output, stops: ["."], scope: nil) == "<|channel>thought\nCapital of Australia")
        #expect(
            run(output, stops: ["\n\n"], scope: scope)
                == "<|channel>thought\nCapital of Australia. Canberra.\n\nKeep it short.<channel|>"
                + "The capital of Australia is Canberra.")
    }
}
