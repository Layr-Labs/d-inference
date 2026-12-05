import Foundation
import MLXLMServer
import Testing
@testable import ProviderCore

/// `DARKBLOOM_PROVIDER_SCALAR_MARKERS`: the provider's splitters and filters
/// find, hold and cut markers by Unicode scalar. A prepend mark (U+0600) joins
/// a marker's `<` into one Character and a combining mark (U+0301) its `>`;
/// by scalar the marker is still read and the mark stays on its own side.
@Suite("Provider markers by scalar")
struct ProviderScalarMarkersTests {
    static func scalars(_ text: String) -> [Unicode.Scalar] { Array(text.unicodeScalars) }

    /// `text` as one chunk, or one scalar per chunk.
    static func chunks(_ text: String, perScalar: Bool) -> [String] {
        perScalar ? text.unicodeScalars.map { String($0) } : [text]
    }

    @Test func theHelpersCompareByScalar() {
        let text = "a\u{0600}<|message|>\u{0301}b"
        let range = ProviderScalarMarkers.range(of: "<|message|>", in: text)
        #expect(range != nil)
        if let range {
            #expect(Self.scalars(ProviderScalarMarkers.prefix(text, upTo: range.lowerBound)) == Self.scalars("a\u{0600}"))
            #expect(Self.scalars(ProviderScalarMarkers.suffix(text, from: range.upperBound)) == Self.scalars("\u{0301}b"))
        }
        #expect(text.range(of: "<|message|>") == nil, "a Character search misses it")
        let multi = "x<y<z"
        #expect(ProviderScalarMarkers.lastRange(of: "<", in: multi).map {
            multi.unicodeScalars.distance(from: multi.unicodeScalars.startIndex, to: $0.lowerBound)
        } == 3)
        #expect(ProviderScalarMarkers.hasSuffix("x\u{0600}<|start|>", "<|start|>"))
        #expect(ProviderScalarMarkers.hasPrefix("<tool_call>\u{0301}{", "<tool_call>"))
        #expect(ProviderScalarMarkers.heldSuffixLength(of: "x\u{0600}</th", markers: ["</think>"]) == 4)
        #expect(ProviderScalarMarkers.heldSuffixLength(of: "x\u{0600}", markers: ["</think>"]) == 0)
    }

    @Test func theSwitchParsesAndIsForwarded() {
        let key = ProviderScalarMarkers.environmentKey
        #expect(key == "DARKBLOOM_PROVIDER_SCALAR_MARKERS")
        #expect(ProviderScalarMarkers.enabled(in: [:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!ProviderScalarMarkers.enabled(in: [key: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    /// GPT-OSS: an answer starting with a combining mark in the chunk of
    /// `<|message|>` keeps its `final <|constrain|>json` header rewritten to
    /// `final`; switched off, the Character search missed the marker.
    @Test(arguments: [1, 2, 7, 4096])
    func harmonyReadsTheMessageMarkerBesideAMark(width: Int) {
        let output = "<|channel|>analysis<|message|>Need JSON.<|end|><|start|>assistant"
            + "<|channel|>final <|constrain|>json<|message|>\u{0301}{\"a\":1}<|return|>"
        func filtered(_ on: Bool) -> String {
            var filter = ProviderScalarMarkers.$override.withValue(on) { HarmonyFinalHeaderFilter() }
            let units = Array(output.unicodeScalars)
            var text = ""
            for start in stride(from: 0, to: units.count, by: width) {
                var chunk = String.UnicodeScalarView()
                chunk.append(contentsOf: units[start..<min(units.count, start + width)])
                text += filter.ingest(String(chunk))
            }
            return text + filter.finish()
        }
        let on = filtered(true)
        #expect(on.range(of: "<|channel|>final<|message|>\u{0301}{\"a\":1}", options: .literal) != nil, "\(on.debugDescription)")
        if width == 4096 {
            #expect(filtered(false).range(of: "final <|constrain|>json<|message|>", options: .literal) != nil)
        }
    }

    /// Diffusion Gemma: a prepend mark before `<channel|>`, or a combining
    /// mark after it, ends the thought there.
    @Test func diffusionGemmaReadsTheCloseBesideAMark() {
        let cases: [(text: String, reasoning: String, content: String)] = [
            ("<|channel>thought\nplan\u{0600}<channel|>Answer.", "plan\u{0600}", "Answer."),
            ("<|channel>thought\nplan<channel|>\u{0301}Answer.", "plan", "\u{0301}Answer."),
        ]
        for item in cases {
            for perScalar in [false, true] {
                var splitter = ProviderScalarMarkers.$override.withValue(true) { DiffusionGemmaChannelSplitter() }
                var pieces: [ParsedReasoning] = []
                for chunk in Self.chunks(item.text, perScalar: perScalar) { pieces += splitter.parse(chunk) }
                pieces += splitter.finish()
                let label = "\(item.text.debugDescription) perScalar \(perScalar)"
                #expect(Self.scalars(pieces.compactMap(\.reasoningContent).joined()) == Self.scalars(item.reasoning), "\(label)")
                #expect(Self.scalars(pieces.map(\.content).joined()) == Self.scalars(item.content), "\(label)")
            }
        }
        var off = ProviderScalarMarkers.$override.withValue(false) { DiffusionGemmaChannelSplitter() }
        let missed = off.parse(cases[0].text) + off.finish()
        #expect(missed.map(\.content).joined().isEmpty, "switched off, the answer stays in the thought")
    }

    /// Nemotron Super: `</think>` split right after a prepend mark is still
    /// found, streamed in any chunking and in a complete output.
    @Test func nemotronSuperReadsTheCloseBesideAMark() {
        let text = "x\u{0600}</think>Answer."
        for chunks in [["x\u{0600}<", "/think>Answer."], Self.chunks(text, perScalar: true), [text]] {
            var channel = ProviderScalarMarkers.$override.withValue(true) {
                NemotronSuperReasoningChannel(controls: .init())
            }
            var pieces: [ParsedReasoning] = []
            for chunk in chunks { pieces += channel.stream(chunk) }
            pieces += channel.finishStream()
            #expect(Self.scalars(pieces.compactMap(\.reasoningContent).joined()) == Self.scalars("x\u{0600}"), "\(chunks)")
            #expect(pieces.map(\.content).joined() == "Answer.", "\(chunks)")
        }
        let complete = ProviderScalarMarkers.$override.withValue(true) {
            NemotronSuperReasoningChannel(controls: .init())
        }.complete(text)
        #expect(complete.content == "Answer.")
        var off = ProviderScalarMarkers.$override.withValue(false) { NemotronSuperReasoningChannel(controls: .init()) }
        let missed = off.stream("x\u{0600}<") + off.stream("/think>Answer.") + off.finishStream()
        #expect(missed.map(\.content).joined().isEmpty, "switched off, the split close is missed")
    }

    /// GPT-OSS recovery at the end of generation: an `<|end|>` after a prepend
    /// mark closes the analysis, so no call is read from it; a mark elsewhere
    /// leaves the call readable.
    @Test func gptOSSRecoverySeesAnEndBesideAMark() throws {
        let prepared = try GPTOSSToolCallRecoveryTests.prepared([GPTOSSToolCallRecoveryTests.giftTool])
        let call = " to=functions.set_order_gift_message<|channel|>commentary json<|message|>{\"gift_message\":null}"
        let closed = "<|channel|>analysis<|message|>Need it\u{0600}<|end|>" + call
        let open = "<|channel|>analysis<|message|>Need it\u{0301}" + call
        let closedOn = ProviderScalarMarkers.$override.withValue(true) {
            GPTOSSToolCallRecovery.analysisCall(closed, prepared: prepared)
        }
        let openOn = ProviderScalarMarkers.$override.withValue(true) {
            GPTOSSToolCallRecovery.analysisCall(open, prepared: prepared)
        }
        let closedOff = ProviderScalarMarkers.$override.withValue(false) {
            GPTOSSToolCallRecovery.analysisCall(closed, prepared: prepared)
        }
        #expect(closedOn == nil, "the analysis closed")
        #expect(openOn?.function.name == "set_order_gift_message")
        #expect(closedOff != nil, "switched off, the end after U+0600 was missed")
    }

    /// The router at a cut: held text that starts with `<tool_call>` and then
    /// a combining mark still opens a frame, so the cut ends `length`.
    @Test func theRouterReadsAStartTagBesideAMarkAtACut() throws {
        let (request, prepared) = try StrictToolFixture.prepared(StrictToolFixture.body(tools: StrictToolFixture.order))
        let handler = try #require(try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: "qwen3_5", streamToolCalls: true))
        let router = NativeToolStreamRouter(handler: handler, requiresToolCall: false, nativePrefix: nil)
        let held = "<tool_call>\u{0301}\n<function=place_order>"
        let on = ProviderScalarMarkers.$override.withValue(true) { router.opensFrame(held) }
        let plain = ProviderScalarMarkers.$override.withValue(true) { router.opensFrame("  <tool_call>\n<function=x>") }
        let off = ProviderScalarMarkers.$override.withValue(false) { router.opensFrame(held) }
        #expect(on)
        #expect(plain)
        #expect(!off, "switched off, the start tag beside the mark was missed")
    }

    /// The loop guard's think state: a close next to a mark still closes.
    @Test func theThinkStateReadsMarkersBesideAMark() {
        let text = "a<think>b\u{0600}</think>c"
        let on = ProviderScalarMarkers.$override.withValue(true) {
            GenerationLoopExitThinkingPolicy.endsInside(text, open: "<think>", close: "</think>")
        }
        let off = ProviderScalarMarkers.$override.withValue(false) {
            GenerationLoopExitThinkingPolicy.endsInside(text, open: "<think>", close: "</think>")
        }
        #expect(!on, "closed")
        #expect(off, "switched off, the close after a prepend mark was missed")
    }
}
