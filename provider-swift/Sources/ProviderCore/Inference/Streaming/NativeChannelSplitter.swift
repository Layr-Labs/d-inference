import Foundation
import MLXLMCommon
import MLXLMServer

/// Bounded native think-channel lexer. Tool frames are opaque argument data:
/// reasoning markers within them are never interpreted as channel controls.
/// Conversely, tool frames inside reasoning remain reasoning, not invocations.
///
/// Content-state `</think>` handling follows the vendor-documented Nemotron
/// parser (vLLM `nemotron_v3`, which reuses the qwen3 parser-engine config):
/// when explicitly enabled, a close already in content is absorbed and the text
/// before it stays content. It is never reinterpreted as a reasoning boundary,
/// except for frames held after a closed thought (`holdsFramesAfterThought`).
///
/// A thought opens only where one can start: from the prompt (`<think>`), or
/// with a `<think>` before any other output (framing whitespace aside,
/// `ToolChoiceEnforcementPolicy.isFramingWhitespace`; a stray close that
/// `absorbStrayThinkClose` drops is no output). Once answer text or a call
/// frame has left with no thought opened, a `<think>` is the answer's own
/// text (an answer that writes about the tag), and so is every think marker
/// after it (`thinkMarkersAreText`). After a thought that opened, every rule
/// above stays as it was, a later `<think>` reopening reasoning included.
struct NativeChannelSplitter {
    private enum State { case content, reasoning, tool(end: String) }
    private var state: State
    private var buffer = ""
    private let protectToolFrames: Bool
    private let qwenStructuredFrames: Bool
    private var toolScanner: Qwen35ToolFrameScanner?
    private let flintFrames: Bool
    /// GLM frames: a thought that never closes promotes its trailing GLM
    /// calls (`GLM5ToolSuffix.trailingCalls`).
    private let glmFrames: Bool
    private let tools: [[String: any Sendable]]?
    private var flintScanner: FlintToolFrameScanner?
    private let preserveInnerReasoningSpans: Bool
    private let absorbStrayThinkClose: Bool
    /// `heldFrames`: content from the first tool frame after a closed
    /// thought, held until a stray `</think>` or the end of output.
    private let holdsFramesAfterThought: Bool
    private var closedThought = false
    private var heldFrames: String?
    private var promotesTrailingCalls: Bool
    /// The open thought's text (kept only with `promotesTrailingCalls`).
    private var openThought = ""
    private var innerReasoningDepth = 0
    /// The prompt left a thought open, or the output opened one.
    private var thoughtOpened: Bool
    /// Output other than framing whitespace left before any thought opened.
    private var answerStarted = false
    /// The answer wrote a `<think>` after such output with no thought opened:
    /// no think marker is a marker for the rest of the output.
    private var thinkMarkersAreText = false
    /// Markers found, held and cut by scalar (`searchesByScalar`), fixed for
    /// the stream when the splitter is made.
    private let byScalar = NativeChannelSplitter.searchesByScalar
    private(set) var reasoningNestingLimitExceeded = false
    static let maximumInnerReasoningDepth = 32

    /// Markers found, held and cut by scalar (`ProviderScalarMarkers`): a
    /// prepend mark (U+0600) before a marker's `<`, or a combining mark after
    /// its `>`, neither hides the marker nor moves across it.
    static var searchesByScalar: Bool { ProviderScalarMarkers.isEnabled }

    static func scalarRange(of marker: String, in text: String, from start: String.Index? = nil)
        -> Range<String.Index>?
    {
        ProviderScalarMarkers.range(of: marker, in: text, from: start)
    }

    /// The buffer before `index`, cut on the scalar view when searching by scalar.
    private func bufferPrefix(upTo index: String.Index) -> String {
        byScalar ? String(buffer.unicodeScalars[..<index]) : String(buffer[..<index])
    }

    /// Drops the buffer before `index`, on the scalar view when searching by scalar.
    private mutating func dropBuffer(upTo index: String.Index) {
        if byScalar {
            buffer = String(buffer.unicodeScalars[index...])
        } else {
            buffer.removeSubrange(buffer.startIndex..<index)
        }
    }
    var bufferedCharacterCount: Int {
        buffer.count + (toolScanner?.bufferedCharacterCount ?? 0)
            + (flintScanner?.bufferedCharacterCount ?? 0)
    }

    /// `promotesTrailingCalls`: a thought that never closes and ends in
    /// complete `<tool_call>` frames (whitespace only between and after them)
    /// was the model calling from inside it, a known Qwen 3.5 failure mode;
    /// at the end of the output those frames are also returned as content,
    /// so they parse as calls. A frame followed by more thought, or by
    /// `</think>`, stays reasoning, and so does a thought the token limit cut
    /// off (`outputReachedTokenLimit`).
    ///
    /// `holdsFramesAfterThought` (with `absorbStrayThinkClose`): a model that
    /// closes its thought, writes tool frames as a draft, keeps thinking and
    /// closes the thought again was still thinking. Content from the first
    /// frame after a closed thought is held; a stray `</think>` makes the held
    /// text reasoning, so its frames never become calls. At the end of the
    /// output the held text is content.
    init(prefix: String, protectToolFrames: Bool, qwenStructuredFrames: Bool = false, flintFrames: Bool = false,
         glmFrames: Bool = false, tools: [[String: any Sendable]]? = nil,
         preserveInnerReasoningSpans: Bool = false, absorbStrayThinkClose: Bool = false,
         holdsFramesAfterThought: Bool = false, promotesTrailingCalls: Bool = false) {
        state = prefix == "<think>" ? .reasoning : .content
        thoughtOpened = prefix == "<think>"
        self.protectToolFrames = protectToolFrames
        self.qwenStructuredFrames = qwenStructuredFrames
        self.flintFrames = flintFrames
        self.glmFrames = glmFrames
        self.tools = tools
        self.preserveInnerReasoningSpans = preserveInnerReasoningSpans
        self.absorbStrayThinkClose = absorbStrayThinkClose
        self.holdsFramesAfterThought = holdsFramesAfterThought && absorbStrayThinkClose
        self.promotesTrailingCalls = promotesTrailingCalls
    }

    mutating func parse(_ text: String) -> [ParsedReasoning] {
        guard !reasoningNestingLimitExceeded else { return [] }
        buffer += text
        return drain(final: false)
    }

    mutating func finish() -> [ParsedReasoning] {
        guard !reasoningNestingLimitExceeded else { return [] }
        var pieces = drain(final: true)
        if let held = heldFrames {
            heldFrames = nil
            append(held, reasoning: false, to: &pieces)
        }
        toolScanner = nil
        flintScanner = nil
        if promotesTrailingCalls, case .reasoning = state,
            let calls = glmFrames ? GLM5ToolSuffix.trailingCalls(in: openThought, tools: tools)
                : Self.trailingCalls(in: openThought, tools: tools) {
            pieces.append(.init(content: calls, reasoningContent: nil))
        }
        openThought = ""
        return pieces
    }

    /// The engine stopped at the token limit: a thought it cut off ends
    /// undecided, so none of its frames is promoted.
    mutating func outputReachedTokenLimit() {
        promotesTrailingCalls = false
    }

    /// The complete `<tool_call>` frames that end `thought`, with the
    /// whitespace between them, or nil. Frames are read left to right as the
    /// Qwen tool parser frames content: one opens at a `<tool_call>` whose
    /// payload starts a call (`opensCall`), ends where the parser's own
    /// scanner ends it (JSON strings and XML parameter values are opaque, so a
    /// tag inside an argument is not a frame), and counts only if it parses
    /// with a declared name (any name without `tools`); any other
    /// `<tool_call>` is read as a mention. A frame that never closes holds the
    /// rest of the thought. The work is bounded by a fixed multiple of the
    /// thought's length; past that bound nothing is promoted.
    static func trailingCalls(in thought: String, tools: [[String: any Sendable]]? = nil) -> String? {
        let scalars = thought.unicodeScalars
        let byScalar = searchesByScalar
        let parser = Qwen35ToolCallParser(startTag: "<tool_call>", endTag: "</tool_call>")
        var budget = 16 * scalars.count + 4_096
        var frames: [Range<String.Index>] = []
        var from = thought.startIndex
        while let open = byScalar ? scalarRange(of: "<tool_call>", in: thought, from: from)
            : thought.range(of: "<tool_call>", range: from..<thought.endIndex) {
            from = open.upperBound
            guard opensCall(byScalar ? Substring(scalars[open.upperBound...]) : thought[open.upperBound...])
            else { continue }
            var scanner = Qwen35ToolFrameScanner(endTag: "</tool_call>")
            var index = open.upperBound
            var frameEnd: String.Index?
            while index < thought.endIndex, budget > 0 {
                budget -= 1
                let next = scalars.index(after: index)
                if scanner.consume(scalars[index]) { frameEnd = next; break }
                index = next
            }
            guard budget > 0, let close = frameEnd else { break }
            let frame = byScalar ? String(scalars[open.lowerBound..<close]) : String(thought[open.lowerBound..<close])
            budget -= 2 * frame.unicodeScalars.count
            if parser.parse(content: frame, tools: tools) != nil {
                frames.append(open.lowerBound..<close)
                from = close
            }
        }
        guard budget > 0 else { return nil }
        var start: String.Index?
        var end = thought.endIndex
        for frame in frames.reversed() {
            if byScalar {
                // From a scalar position: step back by scalar, so a mark between
                // two frames is not trimmed as part of a whitespace Character.
                while end > thought.startIndex, scalars[scalars.index(before: end)].properties.isWhitespace {
                    end = scalars.index(before: end)
                }
            } else {
                while end > thought.startIndex, thought[thought.index(before: end)].isWhitespace {
                    end = thought.index(before: end)
                }
            }
            guard frame.upperBound == end else { break }
            start = frame.lowerBound
            end = frame.lowerBound
        }
        return start.map { byScalar ? String(thought.unicodeScalars[$0...]) : String(thought[$0...]) }
    }

    /// Whether a `<tool_call>`'s payload starts a call as the Qwen parser
    /// reads one: `<function=NAME>` (a name shorter than 256 scalars) and then
    /// a parameter or the function's close, or a JSON object (`{` and then a
    /// key, `}`, or the redundant outer brace the JSON parser also accepts). A
    /// mention fails here at once, so it costs nothing of the budget.
    private static func opensCall(_ payload: Substring) -> Bool {
        var scalars = payload.unicodeScalars.drop { $0.properties.isWhitespace }
        if scalars.first == "{" {
            scalars = scalars.dropFirst().drop { $0.properties.isWhitespace }
            return scalars.first == "\"" || scalars.first == "}" || scalars.first == "{"
        }
        guard scalars.starts(with: "<function=".unicodeScalars) else { return false }
        scalars = scalars.dropFirst("<function=".unicodeScalars.count)
        guard let angle = scalars.prefix(256).firstIndex(of: ">") else { return false }
        let name = scalars[..<angle]
        guard !name.isEmpty, !name.contains(where: { $0.properties.isWhitespace }) else { return false }
        let body = scalars[scalars.index(after: angle)...].drop { $0.properties.isWhitespace }
        return body.starts(with: "<parameter=".unicodeScalars) || body.starts(with: "</function>".unicodeScalars)
    }

    private mutating func drain(final: Bool) -> [ParsedReasoning] {
        var result: [ParsedReasoning] = []
        while !buffer.isEmpty {
            if var scanner = flintScanner {
                var end: String.Index?
                for index in buffer.unicodeScalars.indices {
                    if scanner.consume(buffer.unicodeScalars[index]) {
                        end = buffer.unicodeScalars.index(after: index)
                        break
                    }
                }
                if let end {
                    append(bufferPrefix(upTo: end), reasoning: false, to: &result)
                    dropBuffer(upTo: end)
                    flintScanner = nil
                    state = .content
                    continue
                }
                append(buffer, reasoning: false, to: &result)
                buffer = ""
                flintScanner = final ? nil : scanner
                break
            }
            if var scanner = toolScanner {
                var end: String.Index?
                for index in buffer.unicodeScalars.indices {
                    if scanner.consume(buffer.unicodeScalars[index]) {
                        end = buffer.unicodeScalars.index(after: index)
                        break
                    }
                }
                if let end {
                    append(bufferPrefix(upTo: end), reasoning: false, to: &result)
                    dropBuffer(upTo: end)
                    toolScanner = nil
                    state = .content
                    continue
                }
                append(buffer, reasoning: false, to: &result)
                buffer = ""
                toolScanner = final ? nil : scanner
                break
            }
            let markers: [String]
            let reasoning: Bool
            switch state {
            case .content:
                var contentMarkers = thinkMarkersAreText ? [] : ["<think>"]
                if absorbStrayThinkClose, !thinkMarkersAreText { contentMarkers.append("</think>") }
                if protectToolFrames { contentMarkers += ["<tool_call>", "<function="] }
                markers = contentMarkers
                reasoning = false
            case .reasoning:
                markers = preserveInnerReasoningSpans ? ["<think>", "</think>"] : ["</think>"]
                reasoning = true
            case .tool(let end):
                markers = [end]
                reasoning = false
            }
            let found = markers.compactMap { marker -> (String, Range<String.Index>)? in
                (byScalar ? Self.scalarRange(of: marker, in: buffer) : buffer.range(of: marker)).map { (marker, $0) }
            }.min { $0.1.lowerBound < $1.1.lowerBound }
            if let (marker, range) = found {
                switch state {
                case .content:
                    append(bufferPrefix(upTo: range.lowerBound), reasoning: false, to: &result)
                    if marker == "<think>", answerStarted, !thoughtOpened {
                        // The answer writes the tag itself: its text, byte for byte.
                        thinkMarkersAreText = true
                        append(marker, reasoning: false, to: &result)
                    } else if marker == "<think>" {
                        state = .reasoning
                        openThought = ""
                        thoughtOpened = true
                    } else if marker == "</think>" {
                        // Stray close after a prompt-side `<think></think>` (or a
                        // duplicate close): drop the marker, stay in content.
                        if let held = heldFrames {
                            heldFrames = nil
                            append(held, reasoning: true, to: &result)
                        }
                    } else {
                        if holdsFramesAfterThought, closedThought, heldFrames == nil { heldFrames = "" }
                        append(marker, reasoning: false, to: &result)
                        state = .tool(end: marker == "<tool_call>" ? "</tool_call>" : "</function>")
                        if qwenStructuredFrames && marker == "<tool_call>" {
                            toolScanner = Qwen35ToolFrameScanner()
                        } else if flintFrames && marker == "<tool_call>" {
                            flintScanner = FlintToolFrameScanner(tools: tools)
                        }
                    }
                case .reasoning:
                    if preserveInnerReasoningSpans && marker == "<think>" {
                        // An explicit inner span never promotes its example tool
                        // text to invocations. Preserve both literal delimiters.
                        guard innerReasoningDepth < Self.maximumInnerReasoningDepth else {
                            reasoningNestingLimitExceeded = true
                            buffer = ""
                            return result
                        }
                        innerReasoningDepth += 1
                        append(bufferPrefix(upTo: range.upperBound), reasoning: true, to: &result)
                    } else if preserveInnerReasoningSpans && innerReasoningDepth > 0 {
                        innerReasoningDepth -= 1
                        append(bufferPrefix(upTo: range.upperBound), reasoning: true, to: &result)
                    } else {
                        append(bufferPrefix(upTo: range.lowerBound), reasoning: true, to: &result)
                        state = .content
                        openThought = ""
                        closedThought = true
                    }
                case .tool:
                    append(bufferPrefix(upTo: range.upperBound), reasoning: false, to: &result)
                    state = .content
                }
                dropBuffer(upTo: range.upperBound)
            } else {
                var keep = 0
                if !final, byScalar {
                    // A marker's proper prefix at the end, by scalar.
                    let scalars = Array(buffer.unicodeScalars)
                    let maximum = min(scalars.count, (markers.map { $0.unicodeScalars.count }.max() ?? 1) - 1)
                    if maximum > 0 {
                        for count in (1...maximum).reversed() {
                            let suffix = scalars.suffix(count)
                            if markers.contains(where: { $0.unicodeScalars.starts(with: suffix) }) { keep = count; break }
                        }
                    }
                } else if !final {
                    let maximum = min(buffer.count, (markers.map(\.count).max() ?? 1) - 1)
                    if maximum > 0 {
                        for count in (1...maximum).reversed() {
                            let suffix = String(buffer.suffix(count))
                            if markers.contains(where: { $0.hasPrefix(suffix) }) { keep = count; break }
                        }
                    }
                }
                let split = byScalar
                    ? buffer.unicodeScalars.index(buffer.unicodeScalars.endIndex, offsetBy: -keep)
                    : buffer.index(buffer.endIndex, offsetBy: -keep)
                append(bufferPrefix(upTo: split), reasoning: reasoning, to: &result)
                buffer = byScalar ? String(buffer.unicodeScalars[split...]) : String(buffer[split...])
                break
            }
        }
        return result
    }

    private mutating func append(_ text: String, reasoning: Bool, to result: inout [ParsedReasoning]) {
        guard !text.isEmpty else { return }
        // Any output other than framing whitespace, a call frame's included,
        // starts the answer while no thought has opened. The token readers
        // (`ReasoningSpanCounter`, `WithheldReasoningLogprobsFilter`) and the
        // loop guard (`GenerationLoopGuard`) follow the same rule.
        if !reasoning, !thoughtOpened, !answerStarted, !ToolChoiceEnforcementPolicy.isFramingWhitespace(text) {
            answerStarted = true
        }
        if !reasoning, heldFrames != nil {
            heldFrames! += text
            return
        }
        if reasoning && promotesTrailingCalls { openThought += text }
        result.append(.init(content: reasoning ? "" : text, reasoningContent: reasoning ? text : nil))
    }
}
