// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// Fixed framing of a Qwen 3.5 call, as its chat template renders one:
/// `<tool_call>\n<function=NAME>\n<parameter=KEY>\nVALUE\n</parameter>\n…`
/// `</function>\n</tool_call>`. Nemotron 3.5 renders the same frame, and its
/// parser also reads a bare `<function=NAME>…</function>` frame.
enum QwenStrictToolFraming: Int8, Hashable, Sendable {
    /// After the function name's `>`, and after a text value's `</parameter>`
    /// (when `QwenStrictToolMarkers.closesValuesInContext` is off).
    case lineBreak
    /// `<parameter=`, entered after its first two bytes.
    case parameterOpen
    /// After a parameter name's `>`.
    case valueOpen
    /// After a complete choice or JSON value, entered after its line break.
    case valueClose
    /// `</function>\n</tool_call>`, entered after its first two bytes.
    case callClose
    /// `</function>`, the close of a bare frame, entered after its first two bytes.
    case bareCallClose

    var bytes: [UInt8] {
        switch self {
        case .lineBreak, .valueOpen: Self.lineBreakBytes
        case .parameterOpen: Self.parameterOpenBytes
        case .valueClose: QwenStrictToolSchema.valueClose
        case .callClose: Self.callCloseBytes
        case .bareCallClose: Self.bareCallCloseBytes
        }
    }

    private static let lineBreakBytes: [UInt8] = [10]
    private static let parameterOpenBytes = Array("<parameter=".utf8)
    private static let callCloseBytes = Array("</function>\n</tool_call>".utf8)
    private static let bareCallCloseBytes = Array("</function>".utf8)
}

/// The spellings each span of a call watches, built once per constraint,
/// and whether a second call may follow the first.
struct QwenStrictToolMarkers: Sendable {
    /// A text value: its closing tag ends it; any other is refused. With
    /// `closesValuesInContext`, only the others: `QwenValueCloseWatch` decides
    /// where the value ends.
    let text: [[UInt8]]
    /// A JSON value: every one is refused, `</parameter>` included.
    let value: [[UInt8]]
    /// `parallel_tool_calls: false`: no call opens after one closed.
    let singleCall: Bool
    /// Text outside calls: `<tool_call>` opens a call, and where the parser
    /// also reads a bare frame (Nemotron), so does `<function=`.
    let content: [[UInt8]]
    /// `text` and `value` inside a bare frame, which `</function>` also ends
    /// for the parser: no value may spell it there.
    let bareText: [[UInt8]]
    let bareValue: [[UInt8]]
    /// The last bytes of the `content` markers: a piece holding none of them
    /// cannot complete one.
    let contentFinals: Set<UInt8>
    /// A forced choice (`required` or named): outside reasoning only framing
    /// whitespace and call frames, and the answer ends only after a call.
    let requiresCall: Bool
    /// `QwenXMLValueClose` (`DARKBLOOM_QWEN_VALUE_CLOSE`), as the call parser
    /// reads a value: a text value's `</parameter>` closes it only before
    /// optional whitespace and `<parameter=` or `</function>`
    /// (`QwenValueCloseWatch`); anywhere else it is value text. Off, its first
    /// `</parameter>` closes it, as before.
    let closesValuesInContext: Bool
    /// `QwenToolWhitespaceCap` (`DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP`): a run of
    /// whitespace the parser skips (between JSON tokens of a held value, after
    /// a complete one, before a forced call, between `<tool_call>` and
    /// `<function=`) holds at most `QwenStrictToolBoundary.maximumWhitespaceRun`
    /// bytes. Off, as before, any number.
    let capsWhitespace: Bool

    init(forbidding markers: [[UInt8]], singleCall: Bool = false, bareFunctionCalls: Bool = false,
         requiresCall: Bool = false, closesValuesInContext: Bool = false, capsWhitespace: Bool = false) {
        let closedByTag = markers + [QwenStrictToolBoundary.parameterClose]
        text = closesValuesInContext ? markers : closedByTag
        value = closedByTag + QwenStrictToolBoundary.surrogateEscapes
        self.closesValuesInContext = closesValuesInContext
        self.capsWhitespace = capsWhitespace
        self.singleCall = singleCall
        self.requiresCall = requiresCall
        content = bareFunctionCalls ? [QwenStrictToolBoundary.callOpen, QwenStrictToolBoundary.functionOpen]
            : [QwenStrictToolBoundary.callOpen]
        bareText = text + [QwenStrictToolBoundary.functionClose]
        bareValue = value + [QwenStrictToolBoundary.functionClose]
        contentFinals = Set(content.compactMap(\.last))
    }
}

/// Interned parse position of a Qwen 3.5 response under the strict-tool
/// grammar. Reasoning and text outside calls are free and only watched for
/// the marker that leaves them; inside a call every byte follows the call
/// framing and the declared schemas. No reasoning, text or argument body is
/// accumulated.
struct QwenStrictToolBoundary: Hashable {
    enum Step: Hashable {
        /// Prompt-opened reasoning, free until `</think>`.
        case reasoning
        /// Free text, until `<tool_call>` opens a call.
        case content
        /// After `<tool_call>`: whitespace, then the bytes of `<function=`
        /// matched so far. Another byte is not a call the parser can read, so
        /// the answer goes on as text, as without a grammar; `{` (the JSON
        /// dialect) and a non-ASCII byte (Unicode whitespace the parser would
        /// skip) are refused.
        case opening(Int8)
        case fixed(QwenStrictToolFraming, Int16)
        /// The function name typed so far.
        case name([UInt8])
        /// Between parameters; true after a `<`.
        case between(Bool)
        /// The parameter name typed so far.
        case key([UInt8])
        /// A text value, until `</parameter>` (in context, `valueClose`).
        case text
        /// A choice value and its closing framing, typed so far.
        case choice([UInt8])
        /// A `format` value: its automaton's state (`ToolStringFormatAutomaton`)
        /// and the bytes written, saturating at its closing length.
        case format(Int32, Int16)
        case json(FlintJSONState)
    }

    static let thinkClose = Array("</think>".utf8)
    static let callOpen = Array("<tool_call>".utf8)
    static let parameterClose = Array("</parameter>".utf8)
    static let functionOpen = Array("<function=".utf8)
    static let functionClose = Array("</function>".utf8)
    /// Whitespace the parser skips between `<tool_call>` and `<function=`.
    static func isOpeningWhitespace(_ byte: UInt8) -> Bool { (9...13).contains(byte) || byte == 32 }
    /// Refused right after `<tool_call>`: the JSON dialect, and a non-ASCII
    /// byte, which could be whitespace the parser would skip.
    static func isRefusedAfterCallMarker(_ byte: UInt8) -> Bool { byte == 123 || byte >= 0x80 }
    private static let reasoningMarkers = [thinkClose]
    /// `\uD800`…`\uDFFF`: the parser's JSONSerialization refuses a lone
    /// surrogate escape, which would leave the whole value a string, so a JSON
    /// value never writes one (a character outside the BMP is written as is).
    static let surrogateEscapes: [[UInt8]] = "dD".utf8.flatMap { first in
        "89abcdefABCDEF".utf8.map { second in [92, 117, first, second] }
    }

    private(set) var step: Step
    private(set) var window: [UInt8] = []
    private(set) var tool: Int16 = -1
    private(set) var parameter: Int16 = -1
    private(set) var seen = FlintJSONPropertySet()
    /// A call closed earlier in this answer.
    private(set) var closedCall = false
    /// The open call is a bare `<function=` frame, closed by `</function>` alone.
    private(set) var bare = false
    /// A text value's close in context (`QwenStrictToolMarkers.closesValuesInContext`).
    private(set) var valueClose = QwenValueCloseWatch()

    /// The run of skipped whitespace just written (`QwenStrictToolMarkers.capsWhitespace`);
    /// always 0 uncapped.
    private(set) var whitespace: Int8 = 0

    /// Consecutive whitespace bytes a capped run holds, as a capped JSON
    /// answer's (`JSONAnswerBoundary.maximumWhitespaceRun`): room for any
    /// indentation, while a model reaching for a refused byte (text after a
    /// number) cannot fill its budget with blanks instead of closing the value.
    static let maximumWhitespaceRun = JSONAnswerBoundary.maximumWhitespaceRun

    /// Counts `byte` into the capped run when `skipped` (whitespace the parser
    /// skips), else ends the run; false once a run would pass the cap.
    private mutating func countWhitespace(_ skipped: Bool, markers: QwenStrictToolMarkers) -> Bool {
        guard markers.capsWhitespace else { return true }
        guard skipped else {
            whitespace = 0
            return true
        }
        guard Int(whitespace) < Self.maximumWhitespaceRun else { return false }
        whitespace += 1
        return true
    }

    init(reasoning: Bool) { step = reasoning ? .reasoning : .content }

    /// Reasoning or text outside calls, whatever partial marker it holds.
    var isOutsideCalls: Bool {
        switch step {
        case .reasoning, .content: true
        default: false
        }
    }

    /// After `<tool_call>`, before its function name.
    var isOpening: Bool {
        if case .opening = step { return true }
        return false
    }

    /// Outside calls: an end of the answer may be sampled here.
    var isFree: Bool {
        switch step {
        case .reasoning, .content, .opening: true
        default: false
        }
    }

    /// Draft only ordinary text, never a partial marker or a call opening.
    var isFreeSpan: Bool {
        guard window.isEmpty else { return false }
        switch step {
        case .reasoning, .content: return true
        default: return false
        }
    }

    /// Free spans whose bytes can only be refused by completing a marker:
    /// reasoning, text, text values (every marker ends in `>`). Not a text
    /// value right after its `</parameter>`: `<parameter=` (ending in `=`) may
    /// close it there, and the key after it is held.
    var isOpaqueSpan: Bool {
        switch step {
        case .reasoning, .content: true
        case .text: !valueClose.isPending
        default: false
        }
    }

    /// A text value right after its `</parameter>` (and any whitespace and
    /// continuation bytes since), while `QwenValueCloseWatch` decides whether
    /// it closed the value (`QwenStrictToolConstraint.valueCloseFinals`).
    func isPendingValueClose(_ markers: QwenStrictToolMarkers) -> Bool {
        guard markers.closesValuesInContext, case .text = step else { return false }
        return valueClose.isPending
    }

    var inJSONStringBody: Bool {
        if case .json(let state) = step { return state.inStringBody }
        return false
    }

    mutating func consume(_ byte: UInt8, schema: QwenStrictToolSchema, markers: QwenStrictToolMarkers) -> Bool {
        switch step {
        case .reasoning:
            if Self.advance(&window, with: byte, markers: Self.reasoningMarkers) != nil {
                window = []
                step = .content
            }
            return true
        case .content:
            if markers.requiresCall {
                // Only framing whitespace and a call marker, byte by byte.
                let skipped = window.isEmpty && Self.isOpeningWhitespace(byte)
                guard countWhitespace(skipped, markers: markers) else { return false }
                if skipped { return true }
                window.append(byte)
                guard markers.content.contains(where: { $0.starts(with: window) }) else { return false }
                guard let marker = markers.content.first(where: { $0 == window }) else { return true }
                guard !(markers.singleCall && closedCall) else { return false }
                window = []
                if marker == Self.functionOpen {
                    bare = true
                    step = .name([])
                } else {
                    step = .opening(0)
                }
                return true
            }
            if let marker = Self.advance(&window, with: byte, markers: markers.content) {
                guard !(markers.singleCall && closedCall) else { return false }
                window = []
                if marker == Self.functionOpen {
                    bare = true
                    step = .name([])
                } else {
                    step = .opening(0)
                }
            }
            return true
        case .opening(let matched):
            let skipped = matched == 0 && Self.isOpeningWhitespace(byte)
            // Forced, only whitespace or `<function=` may follow, so the run is
            // capped; otherwise any other byte is text again, as unheld.
            if markers.requiresCall, !countWhitespace(skipped, markers: markers) { return false }
            if skipped { return true }
            if byte == Self.functionOpen[Int(matched)] {
                step = Int(matched) + 1 == Self.functionOpen.count ? .name([]) : .opening(matched + 1)
                return true
            }
            if matched == 0, Self.isRefusedAfterCallMarker(byte) { return false }
            // A forced choice never turns a call opening back into text.
            if markers.requiresCall { return false }
            // Text again, watched from the bytes after `<tool_call>` on.
            step = .content
            for previous in Self.functionOpen.prefix(Int(matched)) {
                _ = Self.advance(&window, with: previous, markers: markers.content)
            }
            return consume(byte, schema: schema, markers: markers)
        case .fixed(let framing, let offset):
            let bytes = framing.bytes
            guard bytes[Int(offset)] == byte else { return false }
            if Int(offset) + 1 < bytes.count {
                step = .fixed(framing, offset + 1)
            } else {
                complete(framing, schema: schema)
            }
            return true
        case .name(let prefix):
            if byte == 62 {
                guard let index = schema.tools.firstIndex(where: { $0.name == prefix }) else { return false }
                tool = Int16(index)
                seen = FlintJSONPropertySet()
                step = .fixed(.lineBreak, 0)
                return true
            }
            let extended = prefix + [byte]
            guard schema.tools.contains(where: { $0.name.starts(with: extended) }) else { return false }
            step = .name(extended)
            return true
        case .between(let afterAngle):
            let declared = schema.tools[Int(tool)]
            guard afterAngle else {
                guard byte == 60 else { return false }
                step = .between(true)
                return true
            }
            if byte == 112, declared.parameters.indices.contains(where: { !seen.contains($0) }) {
                step = .fixed(.parameterOpen, 2)
                return true
            }
            if byte == 47, seen.isSuperset(of: declared.required) {
                step = .fixed(bare ? .bareCallClose : .callClose, 2)
                return true
            }
            return false
        case .key(let prefix):
            let parameters = schema.tools[Int(tool)].parameters
            if byte == 62 {
                guard let index = parameters.indices.first(where: { !seen.contains($0) && parameters[$0].name == prefix })
                else { return false }
                seen.insert(index)
                parameter = Int16(index)
                step = .fixed(.valueOpen, 0)
                return true
            }
            let extended = prefix + [byte]
            guard parameters.indices.contains(where: { !seen.contains($0) && parameters[$0].name.starts(with: extended) })
            else { return false }
            step = .key(extended)
            return true
        case .text where markers.closesValuesInContext:
            switch valueClose.consume(byte) {
            case .parameter:
                // `</parameter>`, whitespace, `<parameter=`: the parser reads a
                // close and the next key, so the key must be one still open.
                guard schema.tools[Int(tool)].parameters.indices.contains(where: { !seen.contains($0) }) else {
                    return false
                }
                closeTextValue()
                step = .key([])
                return true
            case .function:
                // `</parameter>`, whitespace, `</function>`: the call's close.
                guard seen.isSuperset(of: schema.tools[Int(tool)].required) else { return false }
                closeTextValue()
                if bare {
                    complete(.bareCallClose, schema: schema)
                } else {
                    step = .fixed(.callClose, Int16(Self.functionClose.count))
                }
                return true
            case nil:
                // Value text, `</parameter>` too: only the other markers are refused.
                return Self.advance(&window, with: byte, markers: bare ? markers.bareText : markers.text) == nil
            }
        case .text:
            guard let marker = Self.advance(&window, with: byte, markers: bare ? markers.bareText : markers.text) else {
                return true
            }
            guard marker == Self.parameterClose else { return false }
            window = []
            parameter = -1
            step = .fixed(.lineBreak, 0)
            return true
        case .choice(let prefix):
            guard case .choice(let spellings) = schema.tools[Int(tool)].parameters[Int(parameter)].value else {
                return false
            }
            let extended = prefix + [byte]
            guard spellings.contains(where: { $0.starts(with: extended) }) else { return false }
            if spellings.contains(extended) {
                parameter = -1
                step = .between(false)
            } else {
                step = .choice(extended)
            }
            return true
        case .format(let state, let written):
            guard case .format(let automaton) = schema.tools[Int(tool)].parameters[Int(parameter)].value else {
                return false
            }
            // No spelled format holds `<` or a line break: the value can spell
            // no marker, and its first line break, once whole, starts the close.
            if byte == 10, automaton.accepts(state) {
                window = []
                whitespace = 0
                step = .fixed(.valueClose, 1)
                return true
            }
            let closing = Int(written) >= ToolStringFormatAutomaton.closingLength
            guard let next = closing ? automaton.closing(state, byte) : automaton.next(state, byte) else { return false }
            step = .format(next, closing ? written : written + 1)
            return true
        case .json(var state):
            guard case .json(let grammar) = schema.tools[Int(tool)].parameters[Int(parameter)].value else {
                return false
            }
            if byte == 10, state.isComplete(grammar) {
                window = []
                whitespace = 0
                step = .fixed(.valueClose, 1)
                return true
            }
            // A value may never spell a marker, the tag that ends it, or a
            // surrogate escape; its skipped whitespace runs are capped.
            guard Self.advance(&window, with: byte, markers: bare ? markers.bareValue : markers.value) == nil,
                  countWhitespace(FlintJSONState.whitespace(byte) && !state.isInStringContent(grammar),
                                  markers: markers),
                  state.consume(byte, grammar: grammar) else { return false }
            step = .json(state)
            return true
        }
    }

    private mutating func closeTextValue() {
        window = []
        valueClose = QwenValueCloseWatch()
        parameter = -1
    }

    private mutating func complete(_ framing: QwenStrictToolFraming, schema: QwenStrictToolSchema) {
        switch framing {
        case .lineBreak:
            step = .between(false)
        case .parameterOpen:
            step = .key([])
        case .valueOpen:
            switch schema.tools[Int(tool)].parameters[Int(parameter)].value {
            case .text: step = .text
            case .choice: step = .choice([])
            case .format: step = .format(ToolStringFormatAutomaton.start, 0)
            case .json(let grammar): step = .json(FlintJSONState(grammar: grammar))
            }
        case .valueClose:
            parameter = -1
            step = .between(false)
        case .callClose, .bareCallClose:
            tool = -1
            seen = FlintJSONPropertySet()
            closedCall = true
            bare = false
            step = .content
        }
    }

    /// Keeps the longest window suffix that still starts a marker and returns
    /// a marker this byte completed, however the output was split into tokens.
    private static func advance(_ window: inout [UInt8], with byte: UInt8, markers: [[UInt8]]) -> [UInt8]? {
        window.append(byte)
        while !window.isEmpty && !markers.contains(where: { $0.starts(with: window) }) {
            window.removeFirst()
        }
        return markers.first { window.count >= $0.count && window.suffix($0.count).elementsEqual($0) }
    }
}

/// Where a text value stands against its close as the call parser reads it
/// (`QwenXMLValueClose`, `DARKBLOOM_QWEN_VALUE_CLOSE`): the first
/// `</parameter>` followed by ASCII whitespace (space, tab, LF, CR; any
/// count, none included) and then `<parameter=` or `</function>`. Any other
/// byte after a `</parameter>` (VT, FF and every non-ASCII byte too) leaves it
/// value text, watched again from there, so a value may hold `</parameter>`
/// anywhere but before such a continuation. The template always writes
/// `\n</parameter>\n` and then one of the two.
struct QwenValueCloseWatch: Hashable, Sendable {
    enum Close: Equatable { case parameter, function }

    static let parameterClose = Array("</parameter>".utf8)
    static let parameterOpen = Array("<parameter=".utf8)
    static let functionClose = Array("</function>".utf8)

    /// Bytes of `</parameter>` matched; its length once complete.
    private(set) var closeMatched: Int8 = 0
    /// After `</parameter>` and its whitespace: bytes of the continuation
    /// matched, its shared `<` included.
    private(set) var continuation: Int8 = 0
    /// The continuation, once its second byte decides it: 1 `<parameter=`,
    /// 2 `</function>`; 0 before.
    private(set) var branch: Int8 = 0

    static func isWhitespace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }

    /// Right after a `</parameter>`: the next bytes decide whether it closed the value.
    var isPending: Bool { Int(closeMatched) == Self.parameterClose.count }

    /// The close `byte` completes, if any; the watch then starts over.
    mutating func consume(_ byte: UInt8) -> Close? {
        guard isPending else {
            advanceClose(byte)
            return nil
        }
        if continuation == 0 {
            if Self.isWhitespace(byte) { return nil }
            guard byte == Self.parameterOpen[0] else {
                self = Self()
                return nil
            }
            continuation = 1
            return nil
        }
        if branch == 0 {
            if byte == Self.parameterOpen[1] {
                branch = 1
            } else if byte == Self.functionClose[1] {
                branch = 2
            } else {
                return diverge(byte)
            }
        }
        let target = branch == 1 ? Self.parameterOpen : Self.functionClose
        guard target[Int(continuation)] == byte else { return diverge(byte) }
        continuation += 1
        guard Int(continuation) == target.count else { return nil }
        let close: Close = branch == 1 ? .parameter : .function
        self = Self()
        return close
    }

    /// The continuation broke off: its bytes and `byte` are value text, where
    /// another `</parameter>` may already have begun (`</p`).
    private mutating func diverge(_ byte: UInt8) -> Close? {
        let target = branch == 1 ? Self.parameterOpen : Self.functionClose
        let text = Array(target.prefix(Int(continuation))) + [byte]
        self = Self()
        for byte in text { advanceClose(byte) }
        return nil
    }

    /// `</parameter>` holds one `<`, its first byte: a mismatch restarts there.
    private mutating func advanceClose(_ byte: UInt8) {
        if Self.parameterClose[Int(closeMatched)] == byte {
            closeMatched += 1
        } else {
            closeMatched = byte == Self.parameterClose[0] ? 1 : 0
        }
    }
}

/// Constrains the arguments of every call a Qwen 3.5 answer opens to the
/// declared schemas (`QwenStrictToolSchema`), and nothing else: reasoning and
/// text stay free, an answer may end wherever it could before, and `auto`
/// still lets the model choose whether to call. Inside a call the function
/// must be declared, each parameter is declared and at most once, required
/// ones come before `</function>`, and each value is one the parser reads as
/// a schema-valid argument. Per-request and host-only, like
/// `JSONAnswerConstraint`, whose vocabulary and interning it shares.
///
/// Should the interned states ever run out, the constraint releases the rest
/// of the answer to free sampling (as before the grammar) instead of failing
/// it.
final class QwenStrictToolConstraint: CBv2FreeSpanTokenConstraint, @unchecked Sendable {
    let mode = CBv2TokenConstraintMode.auto
    let maxTokens: Int
    let initialState = 0
    let fallbackTokenID: Int
    let schema: QwenStrictToolSchema
    let startsInReasoning: Bool
    /// Reasoning and text outside calls are sampled with no mask at all
    /// (`leavesUnmasked`), exactly as without the grammar: only a call frame
    /// is held (`ToolArgumentGrammar`).
    let unmaskedOutsideCalls: Bool
    private let vocabulary: JSONAnswerVocabulary
    private let markers: QwenStrictToolMarkers
    /// Stop tokens sampled outside calls end the answer, as without a grammar.
    private let freeStops: [Int]
    private let lock = NSLock()
    private var states: [QwenStrictToolBoundary]
    private var stateIndex: [QwenStrictToolBoundary: Int]
    private var allowedCache: [(state: Int, tokens: [Int])] = []
    /// Opaque-span masks by refused pieces and whether stops are allowed.
    private var broadMasks: [(rejected: Set<Int>, free: Bool, tokens: [Int])] = []
    /// A call's opening masks by bytes of `<function=` matched: nothing else
    /// of an opening state changes what it admits. At most ten entries.
    private var openingMasks: [Int: [Int]] = [:]
    private var releasedMask: [Int]?
    /// `QwenValueCloseFastMask`: a text value pending its close is masked by
    /// simulating only `valueCloseCandidates`. Decided by the model type where
    /// the constraint is built (`QwenStrictToolGrammar.build`).
    let fastValueCloseMask: Bool
    /// Pieces holding a byte that can refuse one in a pending close
    /// (`valueCloseFinals`), ascending; built on first use. Caller holds `lock`.
    private var valueCloseCandidateIDs: [Int]?
    static let maximumStates = 32_768
    private static let maximumMaskEntries = 8
    /// After resource exhaustion every later token is free (`releasedState`).
    static let releasedState = Int.max

    init(schema: QwenStrictToolSchema, vocabulary: JSONAnswerVocabulary, forbidding markers: [[UInt8]],
         startsInReasoning: Bool, allowsParallelCalls: Bool = true, bareFunctionCalls: Bool = false,
         unmaskedOutsideCalls: Bool = false, requiresCall: Bool = false,
         closesValuesInContext: Bool = QwenXMLValueClose.isEnabled,
         capsWhitespace: Bool = QwenToolWhitespaceCap.enabled,
         fastValueCloseMask: Bool = QwenValueCloseFastMask.covers(modelType: nil), maxTokens: Int) throws {
        guard maxTokens > 0 else {
            throw ToolConstraintSchemaError.invalid("strict tool grammars require a positive output budget")
        }
        self.schema = schema
        self.vocabulary = vocabulary
        self.unmaskedOutsideCalls = unmaskedOutsideCalls
        // Unmasked text can always open another call; `parallel_tool_calls:
        // false` then keeps the first, as without the grammar.
        self.markers = QwenStrictToolMarkers(forbidding: markers,
                                             singleCall: !allowsParallelCalls && !unmaskedOutsideCalls,
                                             bareFunctionCalls: bareFunctionCalls,
                                             requiresCall: requiresCall && !unmaskedOutsideCalls,
                                             closesValuesInContext: closesValuesInContext,
                                             capsWhitespace: capsWhitespace)
        self.startsInReasoning = startsInReasoning
        self.maxTokens = maxTokens
        self.fastValueCloseMask = fastValueCloseMask
        fallbackTokenID = vocabulary.fallbackTokenID
        freeStops = vocabulary.stopTokenIDs.filter { vocabulary.pieces.indices.contains($0) }.sorted()
        let initial = QwenStrictToolBoundary(reasoning: startsInReasoning)
        states = [initial]
        stateIndex = [initial: 0]
    }

    func allowedTokenIDs(state: Int, remainingTokens: Int) -> [Int] {
        lock.lock(); defer { lock.unlock() }
        guard remainingTokens > 0 else { return [] }
        if state == Self.releasedState {
            if let releasedMask { return releasedMask }
            let mask = Self.merged(vocabulary.pieceTokenIDs, freeStops)
            releasedMask = mask
            return mask
        }
        guard states.indices.contains(state) else { return [] }
        if let index = allowedCache.firstIndex(where: { $0.state == state }) {
            let entry = allowedCache.remove(at: index)
            allowedCache.append(entry)
            return entry.tokens
        }
        let boundary = states[state]
        var allowed: [Int]
        if markers.requiresCall, case .reasoning = boundary.step {
            // Forced: reasoning stays free, but the answer cannot end in it.
            allowed = broadAllowed(boundary, free: false)
        } else if markers.requiresCall, boundary.isFree {
            // Forced: framing whitespace and call markers, and an end only
            // after a call closed.
            allowed = vocabulary.acceptedTokens(from: boundary) {
                $0.consume($1, schema: schema, markers: markers)
            }
            if canStop(boundary) { allowed = Self.merged(allowed, freeStops) }
        } else if case .opening(let matched) = boundary.step {
            if let mask = openingMasks[Int(matched)] {
                allowed = mask
            } else {
                allowed = openingMask(boundary, matched: Int(matched))
                openingMasks[Int(matched)] = allowed
            }
        } else if broadCandidates(boundary) != nil {
            // Opaque spans: only sensitive pieces can be refused, so the rest
            // of the vocabulary is admitted without simulation. Outside calls
            // an answer may also end.
            allowed = broadAllowed(boundary, free: boundary.isFree)
        } else if fastValueCloseMask, boundary.isPendingValueClose(markers) {
            // A text value right after its `</parameter>`: only a piece holding
            // a byte that ends something (`valueCloseFinals`) can be refused;
            // every other piece keeps the value or the pending whitespace going.
            // Inside a call, where no answer ends.
            allowed = broadAllowed(boundary, free: false, candidates: valueCloseCandidates())
        } else {
            // Structural positions are inside calls, where no answer ends.
            allowed = vocabulary.acceptedTokens(from: boundary) {
                $0.consume($1, schema: schema, markers: markers)
            }
        }
        if allowedCache.count == Self.maximumMaskEntries { allowedCache.removeFirst() }
        allowedCache.append((state, allowed))
        return allowed
    }

    /// An opaque span's mask: every piece but the sensitive ones it refuses,
    /// and the stops when the answer may end here. `candidates` are the only
    /// pieces that can be refused (default: the span's `broadCandidates`); the
    /// mask depends only on which of them are and on `free`, so masks are
    /// shared by that key. Caller holds `lock`.
    private func broadAllowed(_ boundary: QwenStrictToolBoundary, free: Bool, candidates: [Int]? = nil) -> [Int] {
        let sensitive = candidates ?? broadCandidates(boundary) ?? []
        let rejected = Set(sensitive.filter { transition(boundary, token: $0) == nil })
        if let index = broadMasks.firstIndex(where: { $0.rejected == rejected && $0.free == free }) {
            let mask = broadMasks.remove(at: index)
            broadMasks.append(mask)
            return mask.tokens
        }
        var allowed = rejected.isEmpty ? vocabulary.pieceTokenIDs
            : vocabulary.pieceTokenIDs.filter { !rejected.contains($0) }
        if free { allowed = Self.merged(allowed, freeStops) }
        if broadMasks.count == Self.maximumMaskEntries { broadMasks.removeFirst() }
        broadMasks.append((rejected, free, allowed))
        return allowed
    }

    /// Whether the answer may end in `boundary`: outside calls, and for a
    /// forced choice only in text after a call closed.
    private func canStop(_ boundary: QwenStrictToolBoundary) -> Bool {
        guard boundary.isFree else { return false }
        guard markers.requiresCall else { return true }
        if case .content = boundary.step { return boundary.closedCall && boundary.window.isEmpty }
        return false
    }

    /// The allowed set depends on the budget only through `remainingTokens > 0`,
    /// and interned state ids are never reused, so the CBv2 sampler may keep one
    /// uploaded device mask per state.
    func maskCacheKey(state: Int, remainingTokens: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard remainingTokens > 0, state == Self.releasedState || states.indices.contains(state) else { return nil }
        return state
    }

    /// `allowedTokenIDs` has no observable effect beyond its result, and
    /// `nextState` interns only host-confirmed tokens.
    var allowsChainedDecode: Bool { true }

    func isFreeSpan(state: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return states.indices.contains(state) && freeSpan(states[state])
    }

    /// Forced text outside calls is held (whitespace and call markers), so
    /// only its reasoning is a free span. Caller holds `lock`.
    private func freeSpan(_ boundary: QwenStrictToolBoundary) -> Bool {
        guard boundary.isFreeSpan else { return false }
        if markers.requiresCall, case .content = boundary.step { return false }
        return true
    }

    /// Preview a copy: discarded proposals must not intern states or release
    /// the grammar. A token touching a marker is protected even when its final
    /// bytes return to the same free state.
    func isFreeSpanContinuation(state: Int, tokenID: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard states.indices.contains(state), freeSpan(states[state]),
              vocabulary.pieces.indices.contains(tokenID),
              !vocabulary.stopTokenIDs.contains(tokenID) else { return false }
        let piece = vocabulary.pieces[tokenID]
        guard !piece.isEmpty else { return false }
        let boundary = states[state]
        var next = boundary
        for byte in piece {
            guard next.consume(byte, schema: schema, markers: markers), freeSpan(next) else { return false }
        }
        return next == boundary
    }

    func nextState(state: Int, tokenID: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        if unmaskedOutsideCalls, tokenID >= 0, unmasked(state) {
            // Any id can be sampled here: one with no bytes of its own (an
            // added token outside the pinned pieces) leaves the state as is.
            if vocabulary.stopTokenIDs.contains(tokenID) { return -1 }
            if state == Self.releasedState { return Self.releasedState }
            if !vocabulary.pieces.indices.contains(tokenID) || vocabulary.pieces[tokenID].isEmpty { return state }
        }
        guard vocabulary.pieces.indices.contains(tokenID) else { return nil }
        if state == Self.releasedState {
            return vocabulary.stopTokenIDs.contains(tokenID) ? -1 : Self.releasedState
        }
        guard states.indices.contains(state) else { return nil }
        let boundary = states[state]
        if vocabulary.stopTokenIDs.contains(tokenID) { return canStop(boundary) ? -1 : nil }
        guard let next = transition(boundary, token: tokenID) else { return nil }
        if let known = stateIndex[next] { return known }
        guard states.count < Self.maximumStates else { return Self.releasedState }
        states.append(next)
        stateIndex[next] = states.count - 1
        return states.count - 1
    }

    /// This grammar, from its start, to read over the generated text.
    func replay() -> QwenStrictToolReplay {
        QwenStrictToolReplay(schema: schema, markers: markers,
                             boundary: QwenStrictToolBoundary(reasoning: startsInReasoning))
    }

    var cachedStateCount: Int { lock.lock(); defer { lock.unlock() }; return states.count }

    /// Reasoning and text outside calls (and a released grammar), when the
    /// constraint leaves them unmasked: the sampler draws them with no mask.
    func leavesUnmasked(state: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return unmaskedOutsideCalls && unmasked(state)
    }

    /// Caller holds `lock`.
    private func unmasked(_ state: Int) -> Bool {
        state == Self.releasedState || (states.indices.contains(state) && states[state].isOutsideCalls)
    }

    /// After `<tool_call>` most pieces leave the opening at their first byte
    /// that is not whitespace (the answer goes on as free text), so only pieces
    /// that keep matching `<function=`, or that could complete a marker later,
    /// are simulated; the rest are decided by that byte.
    private func openingMask(_ boundary: QwenStrictToolBoundary, matched: Int) -> [Int] {
        let open = QwenStrictToolBoundary.functionOpen
        var allowed: [Int] = []
        allowed.reserveCapacity(vocabulary.pieceTokenIDs.count + freeStops.count)
        for id in vocabulary.pieceTokenIDs {
            let piece = vocabulary.pieces[id]
            var index = 0
            if matched == 0 {
                while index < piece.count, QwenStrictToolBoundary.isOpeningWhitespace(piece[index]) { index += 1 }
                if index == piece.count {
                    allowed.append(id)
                    continue
                }
            }
            let byte = piece[index]
            let keepsOpening = byte == open[matched]
            if !keepsOpening, matched == 0, QwenStrictToolBoundary.isRefusedAfterCallMarker(byte) { continue }
            // A piece that leaves the opening is text again; it can be refused
            // only by completing a content marker, so only one holding a
            // marker's last byte (`>`, and `=` where bare frames open calls)
            // is simulated.
            if keepsOpening || piece[index...].contains(where: markers.contentFinals.contains) {
                if transition(boundary, token: id) != nil { allowed.append(id) }
            } else {
                allowed.append(id)
            }
        }
        // Ascending already: pieces are listed in id order.
        return Self.merged(allowed, freeStops)
    }

    /// Two ascending lists of distinct ids as one.
    private static func merged(_ lhs: [Int], _ rhs: [Int]) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(lhs.count + rhs.count)
        var i = 0, j = 0
        while i < lhs.count || j < rhs.count {
            if j == rhs.count || (i < lhs.count && lhs[i] < rhs[j]) {
                result.append(lhs[i]); i += 1
            } else {
                result.append(rhs[j]); j += 1
            }
        }
        return result
    }

    /// The bytes that can refuse a piece while a text value's close is pending:
    /// `=` of `<parameter=` (no key left open), `>` of `</function>` (a required
    /// parameter missing), and the last byte of every marker a value is watched
    /// for (`text`, and `bareText` inside a bare frame). A piece holding none of
    /// them only extends the value, or the pending whitespace and continuation
    /// (`QwenValueCloseWatch.consume` returns nil for it), and completes no
    /// marker, so it is admitted.
    var valueCloseFinals: Set<UInt8> {
        var finals = Set((markers.text + markers.bareText).compactMap(\.last))
        if let last = QwenValueCloseWatch.parameterOpen.last { finals.insert(last) }
        if let last = QwenValueCloseWatch.functionClose.last { finals.insert(last) }
        return finals
    }

    /// `QwenValueCloseGrammar` and `QwenToolWhitespaceCap` as this constraint
    /// was built (decided by the model type in `QwenStrictToolGrammar.build`).
    var closesValuesInContext: Bool { markers.closesValuesInContext }
    var capsWhitespace: Bool { markers.capsWhitespace }

    /// Whether `state` is a text value pending its close, the state
    /// `fastValueCloseMask` masks (tests).
    func isPendingValueClose(state: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return states.indices.contains(state) && states[state].isPendingValueClose(markers)
    }

    /// Caller holds `lock`.
    private func valueCloseCandidates() -> [Int] {
        if let valueCloseCandidateIDs { return valueCloseCandidateIDs }
        let finals = valueCloseFinals
        let candidates = vocabulary.pieceTokenIDs.filter { vocabulary.pieces[$0].contains(where: finals.contains) }
        valueCloseCandidateIDs = candidates
        return candidates
    }

    /// Reasoning, text and text values are opaque until a marker; JSON string
    /// bodies are opaque until a quote, escape, control byte or marker.
    private func broadCandidates(_ boundary: QwenStrictToolBoundary) -> [Int]? {
        if boundary.isOpaqueSpan { return vocabulary.reasoningSensitive }
        return boundary.inJSONStringBody ? vocabulary.stringSensitive : nil
    }

    private func transition(_ boundary: QwenStrictToolBoundary, token: Int) -> QwenStrictToolBoundary? {
        let piece = vocabulary.pieces[token]
        guard !piece.isEmpty else { return nil }
        var next = boundary
        for byte in piece {
            guard next.consume(byte, schema: schema, markers: markers) else { return nil }
        }
        return next
    }
}
