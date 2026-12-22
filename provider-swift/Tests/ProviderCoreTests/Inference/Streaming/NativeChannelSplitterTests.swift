import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("Native channel boundary fidelity")
struct NativeChannelSplitterTests {
    @Test func qwenArgumentWrappersRemainContentWithBoundedIncrementalState() {
        for payload in [
            #"{"name":"f","arguments":{"text":"literal <tool_call>x</tool_call> <think>y</think> \\\"quote"}}"#,
            "<function=f><parameter=text>literal <tool_call>x</tool_call> <think>y</think> </function></parameter></function>",
        ] {
            let frame = "<tool_call>" + payload + "</tool_call>"
            for width in [1, 2, 7, frame.count] {
                // A thought that opened before the frame may reopen after it, so the
                // frame's end is seen by the markers read after it.
                var splitter = NativeChannelSplitter(prefix: "<think>", protectToolFrames: true,
                    qwenStructuredFrames: true)
                let characters = Array(frame)
                var pieces = splitter.parse("plan</think>")
                for offset in stride(from: 0, to: characters.count, by: width) {
                    pieces += splitter.parse(String(characters[offset..<min(offset + width, characters.count)]))
                    #expect(splitter.bufferedCharacterCount <= 13)
                }
                pieces += splitter.parse("<think>actual thought</think>answer") + splitter.finish()
                #expect(pieces.map(\.content).joined() == frame + "answer")
                #expect(pieces.compactMap(\.reasoningContent).joined() == "planactual thought")
                #expect(splitter.bufferedCharacterCount == 0)
            }
        }
    }

    @Test func ordinaryThinkSemanticsMatchExistingParserAcrossChunkWidths() {
        // Default behavior remains the shared parser contract. Nemotron's
        // explicitly selected stray-close rule is covered separately below, and
        // a `<think>` after answer text with no thought opened, which the
        // native splitter keeps as text, in `ThinkMarkerInAnswerTests`.
        let corpus: [(String, [String])] = [
            ("<think>", ["Plain answer.", "Reason Ω</think>Answer", "A<think>B</think>C<think>unfinished</thi"]),
            ("<think></think>", ["Plain answer.", "Reason Ω</think>Answer", "<think>B</think>C<think>unfinished</thi"]),
        ]
        for (prefix, texts) in corpus {
            for text in texts {
                for width in [1, 2, 9, 128] {
                    var reference = StreamingReasoningParser(format: .qwen3)
                    _ = reference.parse(prefix)
                    var native = NativeChannelSplitter(prefix: prefix, protectToolFrames: false)
                    var expected: [ParsedReasoning] = [], actual: [ParsedReasoning] = []
                    let characters = Array(text)
                    for start in stride(from: 0, to: characters.count, by: width) {
                        let chunk = String(characters[start..<min(characters.count, start + width)])
                        expected += reference.parse(chunk)
                        actual += native.parse(chunk)
                        #expect(native.bufferedCharacterCount < 14)
                    }
                    expected += reference.finish(); actual += native.finish()
                    #expect(expected.map(\.content).joined() == actual.map(\.content).joined())
                    #expect(expected.compactMap(\.reasoningContent).joined() == actual.compactMap(\.reasoningContent).joined())
                }
            }
        }
    }

    @Test func strayCloseInContentIsAbsorbedAndPrecedingTextStaysContent() {
        // Shape observed natively: prompt ends `<think></think>`, model emits a
        // preamble, a stray close and a tool call. Vendor parser (vLLM
        // nemotron_v3): preamble is content, `</think>` dropped, frame intact.
        let text = "I need the current weather.</think>\n<tool_call>\n<function=get_current_weather>\n<parameter=location>\nBoston, MA\n</parameter>\n</function>\n</tool_call>\n"
        let expected = text.replacingOccurrences(of: "</think>", with: "")
        for width in [1, 3, 7, 64, 4096] {
            var splitter = NativeChannelSplitter(prefix: "<think></think>", protectToolFrames: true,
                absorbStrayThinkClose: true)
            var pieces: [ParsedReasoning] = []
            let characters = Array(text)
            for start in stride(from: 0, to: characters.count, by: width) {
                pieces += splitter.parse(String(characters[start..<min(characters.count, start + width)]))
                #expect(splitter.bufferedCharacterCount < 14)
            }
            pieces += splitter.finish()
            #expect(pieces.map(\.content).joined() == expected)
            #expect(pieces.compactMap(\.reasoningContent).isEmpty)
            #expect(splitter.bufferedCharacterCount == 0)
        }
    }

    @Test func duplicateCloseAfterRealReasoningIsAbsorbed() {
        var splitter = NativeChannelSplitter(prefix: "<think>", protectToolFrames: false,
            absorbStrayThinkClose: true)
        let pieces = splitter.parse("thinking</think>answer</think> more") + splitter.finish()
        #expect(pieces.compactMap(\.reasoningContent).joined() == "thinking")
        #expect(pieces.map(\.content).joined() == "answer more")
    }

    static func frame(_ text: String) -> String {
        "<tool_call>\n<function=post>\n<parameter=text>\n\(text)\n</parameter>\n</function>\n</tool_call>"
    }

    /// Lightning's shape: the thought closes early, draft frames and more
    /// thought follow, a second `</think>` closes it, then the real calls.
    static let draftThenCalls = "Same two calls as before. Probably something like:\n\n</think>\n\n"
        + frame("A") + "\n" + frame("B") + "\n\n\n\nBut keep each value exact.\n\nThus two calls.\n\n</think>\n\n"
        + frame("A") + "\n" + frame("B")

    @Test func framesBeforeASecondCloseStayReasoning() {
        let draft = Self.frame("A") + "\n" + Self.frame("B") + "\n\n\n\nBut keep each value exact.\n\nThus two calls.\n\n"
        for width in [1, 3, 7, 64, 4096] {
            var splitter = NativeChannelSplitter(prefix: "<think>", protectToolFrames: true,
                absorbStrayThinkClose: true, holdsFramesAfterThought: true)
            var pieces: [ParsedReasoning] = []
            let characters = Array(Self.draftThenCalls)
            for start in stride(from: 0, to: characters.count, by: width) {
                pieces += splitter.parse(String(characters[start..<min(characters.count, start + width)]))
            }
            pieces += splitter.finish()
            #expect(pieces.compactMap(\.reasoningContent).joined()
                == "Same two calls as before. Probably something like:\n\n" + draft)
            #expect(pieces.map(\.content).joined() == "\n\n\n\n" + Self.frame("A") + "\n" + Self.frame("B"))
        }
    }

    @Test func framesAfterAClosedThoughtAreContentWithoutASecondClose() {
        let text = "thought</think>\n" + Self.frame("A") + "\nDone."
        var splitter = NativeChannelSplitter(prefix: "<think>", protectToolFrames: true,
            absorbStrayThinkClose: true, holdsFramesAfterThought: true)
        let pieces = splitter.parse(text) + splitter.finish()
        #expect(pieces.compactMap(\.reasoningContent).joined() == "thought")
        #expect(pieces.map(\.content).joined() == "\n" + Self.frame("A") + "\nDone.")
    }

    @Test func framesStayContentWhereNoFrameIsHeld() {
        // Without the hold (other families), or without a closed thought
        // (a closed prompt), a stray close keeps the frames before it.
        let text = "</think>\n" + Self.frame("A") + "\nmore</think>\n" + Self.frame("B")
        for (prefix, holds) in [("<think>", false), ("<think></think>", true)] {
            var splitter = NativeChannelSplitter(prefix: prefix, protectToolFrames: true,
                absorbStrayThinkClose: true, holdsFramesAfterThought: holds)
            let pieces = splitter.parse(text) + splitter.finish()
            let content = "\n" + Self.frame("A") + "\nmore\n" + Self.frame("B")
            #expect(pieces.map(\.content).joined() == content)
            #expect(pieces.compactMap(\.reasoningContent).joined().isEmpty)
        }
    }

    @Test func closeMarkerInsideToolFrameStaysOpaque() {
        var splitter = NativeChannelSplitter(prefix: "<think></think>", protectToolFrames: true,
            absorbStrayThinkClose: true)
        let text = "<tool_call>\n<function=echo>\n<parameter=text>\nliteral </think> inside\n</parameter>\n</function>\n</tool_call>"
        let pieces = splitter.parse(text) + splitter.finish()
        #expect(pieces.map(\.content).joined() == text)
        #expect(pieces.compactMap(\.reasoningContent).isEmpty)
    }

    @Test func bareToolArgumentsAreOpaqueAndBufferIsBounded() {
        var splitter = NativeChannelSplitter(prefix: "<think></think>", protectToolFrames: true)
        let text = "<function=write><parameter=text>" + String(repeating: "x", count: 65536)
            + "<think>literal</think></parameter></function>"
        let pieces = splitter.parse(text) + splitter.finish()
        #expect(pieces.map(\.content).joined() == text)
        #expect(pieces.compactMap(\.reasoningContent).isEmpty)
        #expect(splitter.bufferedCharacterCount == 0)
    }

    @Test func unclosedToolFrameDrainsPayloadIncrementally() {
        var splitter = NativeChannelSplitter(prefix: "<think></think>", protectToolFrames: true)
        let payload = "<tool_call>" + String(repeating: "credential-sentinel ", count: 8192)
        let pieces = splitter.parse(payload)
        #expect(pieces.map(\.content).joined() == payload)
        #expect(pieces.compactMap(\.reasoningContent).isEmpty)
        #expect(splitter.bufferedCharacterCount <= "</tool_call>".count - 1)
        #expect(splitter.finish().map(\.content).joined().isEmpty)
        #expect(splitter.bufferedCharacterCount == 0)
    }

    // MARK: - Markers by scalar (`DARKBLOOM_PROVIDER_SCALAR_MARKERS`)

    /// Every native-split configuration: plain think splitting, Qwen 3.x/4 and
    /// MiMo structured frames, Flint, GLM, Nemotron (stray-close absorption,
    /// held frames) and preserved inner spans.
    static let families: [(name: String, frames: Bool, make: @Sendable (String) -> NativeChannelSplitter)] = [
        ("plain", false, { NativeChannelSplitter(prefix: $0, protectToolFrames: false) }),
        ("qwen", true, { NativeChannelSplitter(prefix: $0, protectToolFrames: true, qwenStructuredFrames: true) }),
        ("flint", false, { NativeChannelSplitter(prefix: $0, protectToolFrames: true, flintFrames: true) }),
        ("glm", true, { NativeChannelSplitter(prefix: $0, protectToolFrames: true, glmFrames: true) }),
        ("nemotron", true, { NativeChannelSplitter(prefix: $0, protectToolFrames: true,
            absorbStrayThinkClose: true, holdsFramesAfterThought: true) }),
        ("inner spans", true, { NativeChannelSplitter(prefix: $0, protectToolFrames: true,
            preserveInnerReasoningSpans: true) }),
    ]

    /// `text` split whole or one scalar per chunk, under the scalar switch `byScalar`.
    static func split(_ text: String, prefix: String, perScalar: Bool, byScalar: Bool = true,
                      make: (String) -> NativeChannelSplitter) -> (content: String, reasoning: String) {
        var splitter = ProviderScalarMarkers.$override.withValue(byScalar) { make(prefix) }
        var pieces: [ParsedReasoning] = []
        if perScalar {
            for scalar in text.unicodeScalars { pieces += splitter.parse(String(scalar)) }
        } else {
            pieces += splitter.parse(text)
        }
        pieces += splitter.finish()
        return (pieces.map(\.content).joined(), pieces.compactMap(\.reasoningContent).joined())
    }

    static func scalars(_ text: String) -> [Unicode.Scalar] { Array(text.unicodeScalars) }

    /// A prepend mark (U+0600) before a marker's `<`, or a combining mark
    /// (U+0301) after its `>`, joins them into one Character. By scalar the
    /// marker is still found, whole or one scalar per chunk, and the mark
    /// stays on its own side.
    @Test func marksBesideAMarkerNeitherHideItNorCrossIt() {
        let cases: [(prefix: String, text: String, content: String, reasoning: String)] = [
            ("<think>", "Weigh.\u{0600}</think>Answer.", "Answer.", "Weigh.\u{0600}"),
            ("<think>", "Weigh.</think>\u{0301}Answer.", "\u{0301}Answer.", "Weigh."),
            ("<think>", "Weigh.</think>Hi\u{0600}<think>plan</think>\u{0301}Answer.", "Hi\u{0600}\u{0301}Answer.",
                "Weigh.plan"),
        ]
        for family in Self.families {
            for item in cases {
                for perScalar in [false, true] {
                    let label = "\(family.name) \(item.text.debugDescription) perScalar \(perScalar)"
                    let out = Self.split(item.text, prefix: item.prefix, perScalar: perScalar, make: family.make)
                    #expect(Self.scalars(out.content) == Self.scalars(item.content), "\(label): \(out.content.debugDescription)")
                    #expect(Self.scalars(out.reasoning) == Self.scalars(item.reasoning), "\(label): \(out.reasoning.debugDescription)")
                }
            }
        }
    }

    /// A tool frame after a prepend mark, ended by a combining mark: the frame
    /// is found, so a `<think>` inside its argument stays opaque content, and
    /// the text keeps every scalar.
    @Test func aFrameBesideMarksStaysAFrame() {
        let text = "Hi\u{0600}<tool_call>\n<function=f>\n<parameter=a>\nx<think>y\n</parameter>\n</function>\n</tool_call>\u{0301}Done"
        for family in Self.families where family.frames {
            for perScalar in [false, true] {
                let out = Self.split(text, prefix: "<think></think>", perScalar: perScalar, make: family.make)
                #expect(Self.scalars(out.content) == Self.scalars(text), "\(family.name) perScalar \(perScalar): \(out.content.debugDescription)")
                #expect(out.reasoning.isEmpty, "\(family.name) perScalar \(perScalar): \(out.reasoning.debugDescription)")
            }
        }
    }

    /// Switched off, the Character search misses the close after a prepend
    /// mark, as before: the answer stays in the thought.
    @Test func theScalarSwitchRestoresTheCharacterSearch() {
        let out = Self.split("Weigh.\u{0600}</think>Answer.", prefix: "<think>", perScalar: false, byScalar: false,
            make: Self.families[0].make)
        #expect(out.content.isEmpty)
        #expect(out.reasoning.unicodeScalars.contains("A"))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ProviderScalarMarkers.environmentKey))
    }
}
