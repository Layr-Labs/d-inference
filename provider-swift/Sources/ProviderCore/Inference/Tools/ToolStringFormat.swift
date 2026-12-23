// Copyright © 2026 Eigen Labs.
//
// The string formats OpenRouter's tool-call validator asserts
// (`@cfworker/json-schema`, ported in `CfworkerFormat`), as deterministic byte
// automata the call grammars spell (`ToolCallSchemaGuard`, TC 0.11.0).

import Foundation

/// A `format` the call grammars spell. Each one's automaton admits a subset of
/// what `CfworkerFormat` accepts, so a value the grammar writes passes
/// OpenRouter's check (`ToolStringFormatTests` samples every automaton against
/// the port), but for `email` and `hostname`, whose length limits are left to
/// the check (`ToolCallSchemaGuard`): counted, every position would be a
/// distinct grammar state, which Gemma's token masks pay for per position.
/// Where the subset is narrower than the format it leaves out spellings models
/// practically never write; each case says which. `regex` (a JavaScript regex
/// that compiles) is not regular and is not spelled.
enum ToolStringFormat: String, CaseIterable, Sendable {
    /// Exact: `YYYY-MM-DD`, days per month, February 29 in leap years only.
    case date
    /// `HH:MM:SS`, an optional fraction of 1–9 digits, and `Z` or an offset.
    /// No leap second (`:60`).
    case time
    /// `date`, `T`/`t`/space, `time`.
    case dateTime = "date-time"
    /// ISO 8601 durations as cfworker spells them; each number 1–9 digits.
    case duration
    /// A URI cfworker accepts with a common scheme (`uriSchemes`, either
    /// letter case) and no bracketed IP-literal host. The scheme list keeps a
    /// model that starts a bare host (`kai.dev`, which is no URI) from being
    /// held in the scheme's own characters, where it can only loop: its first
    /// letter is refused unless a listed scheme starts with it, so it writes
    /// `https://kai.dev`.
    case uri
    /// Every URI reference cfworker accepts but a bracketed IP-literal host.
    case uriReference = "uri-reference"
    /// RFC 6570 templates; literal text, `%XX` and expressions, any UTF-8.
    case uriTemplate = "uri-template"
    /// `http`, `https` or `ftp` with a dotted host name ending in a letter
    /// top-level label, an optional 2–5 digit port and a path of printable
    /// ASCII. No user info, IP address or non-ASCII host.
    case url
    /// An unquoted local part (dots inside only) and a `hostname`. No quoted
    /// local part or address literal; the 64-byte local part is the check's.
    case email
    /// Labels of alphanumerics and inner hyphens; the 63-byte label and
    /// 253-byte name limits are the check's.
    case hostname
    /// Exact.
    case ipv4
    /// Eight groups, or `::` with at most seven. No embedded IPv4 tail.
    case ipv6
    /// Exact, either letter case.
    case uuid
    /// RFC 6901; reference tokens of printable ASCII but `<`, and any
    /// non-ASCII UTF-8.
    case jsonPointer = "json-pointer"
    /// Exact.
    case jsonPointerURIFragment = "json-pointer-uri-fragment"
    /// A non-negative integer of at most 9 digits, then `#` or a `jsonPointer`.
    case relativeJSONPointer = "relative-json-pointer"

    /// What the grammars hold a string with `format` to: a spelled format, or
    /// nil when `format` asserts nothing on OpenRouter's validator (a name
    /// outside its table). `regex` throws: asserted there, never spelled here.
    static func spelled(_ format: String) throws -> ToolStringFormat? {
        if let spelled = ToolStringFormat(rawValue: format) { return spelled }
        if format == "regex" { throw ToolConstraintSchemaError.unsupported("format regex is not spelled") }
        return nil
    }

    var automaton: ToolStringFormatAutomaton { ToolStringFormatAutomaton.cached(self) }
}

/// A deterministic byte automaton; state 0 starts. Every state reaches an
/// accepting one, so a grammar following it never dead-ends.
struct ToolStringFormatAutomaton: Sendable {
    struct Transition: Sendable {
        let range: ClosedRange<UInt8>
        let target: Int32
    }

    static let start: Int32 = 0
    /// Per state: its transitions, ascending and disjoint.
    let transitions: [[Transition]]
    let accepting: [Bool]
    /// Per state: the fewest bytes to an accepting state.
    let distances: [Int32]

    init(transitions: [[Transition]], accepting: [Bool]) {
        self.transitions = transitions
        self.accepting = accepting
        var distances = accepting.map { $0 ? Int32(0) : Int32.max }
        var changed = true
        while changed {
            changed = false
            for (state, row) in transitions.enumerated() {
                for transition in row where distances[Int(transition.target)] != .max
                    && distances[Int(transition.target)] + 1 < distances[state] {
                    distances[state] = distances[Int(transition.target)] + 1
                    changed = true
                }
            }
        }
        self.distances = distances
    }

    var stateCount: Int { transitions.count }

    /// Bytes a value may take before a grammar holds it to a shortest way to
    /// its end (`closing`): a model that wanted to write something the format
    /// cannot spell (a `null` the declaration refuses) can otherwise repeat a
    /// byte the format loops on until its budget ends.
    static let closingLength = 256

    /// `next`, only along a shortest way to an accepting state.
    func closing(_ state: Int32, _ byte: UInt8) -> Int32? {
        guard let target = next(state, byte), distances[Int(target)] < distances[Int(state)] else { return nil }
        return target
    }

    func next(_ state: Int32, _ byte: UInt8) -> Int32? {
        for transition in transitions[Int(state)] {
            if byte < transition.range.lowerBound { return nil }
            if byte <= transition.range.upperBound { return transition.target }
        }
        return nil
    }

    func accepts(_ state: Int32) -> Bool { accepting[Int(state)] }

    func matches(_ bytes: some Sequence<UInt8>) -> Bool {
        var state = Self.start
        for byte in bytes {
            guard let next = next(state, byte) else { return false }
            state = next
        }
        return accepts(state)
    }

    // MARK: - Cache

    private enum Language: Hashable {
        case format(ToolStringFormat)
        case integers(minimum: Int?, maximum: Int?, orNull: Bool)
        case gemmaIntegers(minimum: Int?, maximum: Int?)
    }

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var built: [Language: ToolStringFormatAutomaton] = [:]
        /// Bounded: integer ranges are per declaration.
        static let maximumEntries = 256
    }

    private static let cache = Cache()

    private static func cached(_ language: Language, build: (inout FormatNFA) -> FormatNFA.Piece)
        -> ToolStringFormatAutomaton
    {
        cache.lock.withLock {
            if let built = cache.built[language] { return built }
            var nfa = FormatNFA()
            let piece = build(&nfa)
            let built = nfa.determinized(piece)
            if cache.built.count >= Cache.maximumEntries { cache.built.removeAll() }
            cache.built[language] = built
            return built
        }
    }

    static func cached(_ format: ToolStringFormat) -> ToolStringFormatAutomaton {
        cached(.format(format)) { $0.language(format) }
    }

    /// The most magnitude an integer automaton spells: 18 digits, as the
    /// call grammars' plain integers.
    static let integerMagnitudeLimit = 999_999_999_999_999_999

    /// JSON integers from `minimum` to `maximum` (nil: open, up to 18 digits),
    /// spelled canonically (no `+`, leading zero or `-0`); with `orNull`, also
    /// `null`. The bounds must admit some integer.
    static func integers(minimum: Int?, maximum: Int?, orNull: Bool = false) -> ToolStringFormatAutomaton {
        let limit = integerMagnitudeLimit
        let low = minimum.map { max($0, -limit) }
        let high = maximum.map { min($0, limit) }
        return cached(.integers(minimum: low, maximum: high, orNull: orNull)) { nfa in
            nfa.compactDigitRanges = ToolIntegerRanges.compact
            let integers = nfa.integers(minimum: low, maximum: high)
            return orNull ? nfa.choice([integers, nfa.literal("null")]) : integers
        }
    }

    #if DEBUG
    /// Tests only: `integers` built anew either way, and the size of its NFA.
    static func integersForTesting(minimum: Int?, maximum: Int?, orNull: Bool = false, compact: Bool)
        -> (automaton: ToolStringFormatAutomaton, nfaStates: Int)
    {
        var nfa = FormatNFA()
        nfa.compactDigitRanges = compact
        var piece = nfa.integers(minimum: minimum, maximum: maximum)
        if orNull { piece = nfa.choice([piece, nfa.literal("null")]) }
        return (nfa.determinized(piece), nfa.edges.count)
    }
    #endif

    static func gemmaIntegers(minimum: Int?, maximum: Int?) -> ToolStringFormatAutomaton {
        guard GemmaToolFastPath.enabled else { return integers(minimum: minimum, maximum: maximum) }
        let low = minimum.map { max($0, -integerMagnitudeLimit) }
        let high = maximum.map { min($0, integerMagnitudeLimit) }
        return cached(.gemmaIntegers(minimum: low, maximum: high)) { nfa in
            nfa.compactDigitRanges = true
            return nfa.integers(minimum: low, maximum: high)
        }
    }
}

// MARK: - Construction

/// A Thompson NFA under construction. A `Piece` is used once; builders make a
/// fresh one per use.
private struct FormatNFA {
    var compactDigitRanges = false
    struct Piece {
        let start: Int
        let end: Int
    }

    private(set) var edges: [[(range: ClosedRange<UInt8>, target: Int)]] = []
    private(set) var epsilons: [[Int]] = []

    mutating func state() -> Int {
        edges.append([])
        epsilons.append([])
        return edges.count - 1
    }

    mutating func link(_ from: Int, _ to: Int) { epsilons[from].append(to) }

    mutating func edge(_ from: Int, _ ranges: [ClosedRange<UInt8>], _ to: Int) {
        for range in ranges { edges[from].append((range, to)) }
    }

    mutating func one(_ ranges: [ClosedRange<UInt8>]) -> Piece {
        let piece = Piece(start: state(), end: state())
        edge(piece.start, ranges, piece.end)
        return piece
    }

    mutating func one(of characters: String) -> Piece { one(Self.ranges(characters)) }

    /// `text` exactly; `caseless`: either case of each ASCII letter.
    mutating func literal(_ text: String, caseless: Bool = false) -> Piece {
        sequence(text.utf8.map { byte in
            caseless && Self.isLetter(byte) ? one([byte | 0x20 ... byte | 0x20, byte & ~0x20 ... byte & ~0x20])
                : one([byte ... byte])
        })
    }

    mutating func sequence(_ pieces: [Piece]) -> Piece {
        let start = state()
        var current = start
        for piece in pieces {
            link(current, piece.start)
            current = piece.end
        }
        return Piece(start: start, end: current)
    }

    mutating func choice(_ pieces: [Piece]) -> Piece {
        let piece = Piece(start: state(), end: state())
        for alternative in pieces {
            link(piece.start, alternative.start)
            link(alternative.end, piece.end)
        }
        return piece
    }

    mutating func optional(_ piece: Piece) -> Piece {
        let wrapper = Piece(start: state(), end: state())
        link(wrapper.start, piece.start)
        link(piece.end, wrapper.end)
        link(wrapper.start, wrapper.end)
        return wrapper
    }

    /// `make` repeated `minimum` to `maximum` times (nil: unbounded).
    mutating func repeating(_ minimum: Int, _ maximum: Int?, _ make: (inout FormatNFA) -> Piece) -> Piece {
        let start = state()
        var current = start
        for _ in 0 ..< minimum {
            let piece = make(&self)
            link(current, piece.start)
            current = piece.end
        }
        let end = state()
        link(current, end)
        if let maximum {
            for _ in minimum ..< max(minimum, maximum) {
                let piece = make(&self)
                link(current, piece.start)
                current = piece.end
                link(current, end)
            }
        } else {
            let piece = make(&self)
            link(current, piece.start)
            link(piece.end, current)
        }
        return Piece(start: start, end: end)
    }

    mutating func star(_ make: (inout FormatNFA) -> Piece) -> Piece { repeating(0, nil, make) }
    mutating func plus(_ make: (inout FormatNFA) -> Piece) -> Piece { repeating(1, nil, make) }

    // MARK: Character classes

    static let digit: [ClosedRange<UInt8>] = [0x30 ... 0x39]
    static let hex: [ClosedRange<UInt8>] = [0x30 ... 0x39, 0x41 ... 0x46, 0x61 ... 0x66]
    static let letter: [ClosedRange<UInt8>] = [0x41 ... 0x5A, 0x61 ... 0x7A]
    static let alnum: [ClosedRange<UInt8>] = digit + letter

    static func isLetter(_ byte: UInt8) -> Bool { (0x41 ... 0x5A).contains(byte) || (0x61 ... 0x7A).contains(byte) }

    static func ranges(_ characters: String) -> [ClosedRange<UInt8>] { characters.utf8.map { $0 ... $0 } }

    /// Printable ASCII (`0x20`–`0x7E`) but `excluded`.
    static func printable(excluding excluded: String) -> [ClosedRange<UInt8>] {
        let refused = Set(excluded.utf8)
        return (0x20 ... 0x7E).filter { !refused.contains($0) }.map { $0 ... $0 }
    }

    /// One well-formed multi-byte UTF-8 scalar (no surrogates, no overlongs).
    mutating func nonASCIIScalar() -> Piece {
        let tails: [[ClosedRange<UInt8>]] = [
            [0xC2 ... 0xDF, 0x80 ... 0xBF],
            [0xE0 ... 0xE0, 0xA0 ... 0xBF, 0x80 ... 0xBF],
            [0xE1 ... 0xEC, 0x80 ... 0xBF, 0x80 ... 0xBF],
            [0xED ... 0xED, 0x80 ... 0x9F, 0x80 ... 0xBF],
            [0xEE ... 0xEF, 0x80 ... 0xBF, 0x80 ... 0xBF],
            [0xF0 ... 0xF0, 0x90 ... 0xBF, 0x80 ... 0xBF, 0x80 ... 0xBF],
            [0xF1 ... 0xF3, 0x80 ... 0xBF, 0x80 ... 0xBF, 0x80 ... 0xBF],
            [0xF4 ... 0xF4, 0x80 ... 0x8F, 0x80 ... 0xBF, 0x80 ... 0xBF],
        ]
        return choice(tails.map { bytes in sequence(bytes.map { one([$0]) }) })
    }

    mutating func percentEncoded() -> Piece { sequence([literal("%"), one(Self.hex), one(Self.hex)]) }

    /// Two digits spelling one of `values` (each 0–99).
    mutating func twoDigits(_ values: [Int]) -> Piece {
        choice(values.map { literal(String(format: "%02d", $0)) })
    }

    mutating func digits(_ minimum: Int, _ maximum: Int) -> Piece {
        repeating(minimum, maximum) { $0.one(Self.digit) }
    }

    // MARK: Integers

    /// Digit strings of one length from `low` to `high` (zeros may lead).
    mutating func digitRange(_ low: ArraySlice<UInt8>, _ high: ArraySlice<UInt8>) -> Piece {
        guard let first = low.first, let last = high.first else { return sequence([]) }
        let lowRest = low.dropFirst()
        let highRest = high.dropFirst()
        // Every first digit in this interval admits every suffix of this
        // length. Avoid expanding two copies of the same suffix at each depth.
        // `naturals` has already enforced width and the leading-zero rule.
        if compactDigitRanges, lowRest.allSatisfy({ $0 == 0x30 }), highRest.allSatisfy({ $0 == 0x39 }) {
            return sequence([one([first ... last]), digits(lowRest.count, lowRest.count)])
        }
        if first == last { return sequence([one([first ... first]), digitRange(lowRest, highRest)]) }
        let nines = ArraySlice(repeating: UInt8(0x39), count: lowRest.count)
        let zeros = ArraySlice(repeating: UInt8(0x30), count: highRest.count)
        var pieces = [sequence([one([first ... first]), digitRange(lowRest, nines)])]
        if first + 1 < last {
            pieces.append(sequence([one([first + 1 ... last - 1]), digits(lowRest.count, lowRest.count)]))
        }
        pieces.append(sequence([one([last ... last]), digitRange(zeros, highRest)]))
        return choice(pieces)
    }

    /// Non-negative integers from `low` to `high`, without a leading zero.
    mutating func naturals(_ low: Int, _ high: Int) -> Piece {
        let lowDigits = String(low).count
        let highDigits = String(high).count
        var pieces: [Piece] = []
        for length in lowDigits ... max(lowDigits, highDigits) {
            let floor = length == 1 ? 0 : Int(pow(10, Double(length - 1)))
            let ceiling = length >= 19 ? Int.max : Int(pow(10, Double(length))) - 1
            let lower = max(low, floor)
            let upper = min(high, ceiling)
            guard lower <= upper else { continue }
            pieces.append(digitRange(ArraySlice(String(lower).utf8), ArraySlice(String(upper).utf8)))
        }
        return choice(pieces)
    }

    mutating func integers(minimum: Int?, maximum: Int?) -> Piece {
        let limit = ToolStringFormatAutomaton.integerMagnitudeLimit
        let low = minimum ?? -limit
        let high = maximum ?? limit
        var pieces: [Piece] = []
        if low <= -1 {
            // `-` and a magnitude from -min(high, -1) to -low.
            let smallest = -min(high, -1)
            if smallest <= -low { pieces.append(sequence([literal("-"), naturals(smallest, -low)])) }
        }
        if high >= max(low, 0) { pieces.append(naturals(max(low, 0), high)) }
        return choice(pieces)
    }

    // MARK: Formats

    mutating func language(_ format: ToolStringFormat) -> Piece {
        switch format {
        case .date: date()
        case .time: time()
        case .dateTime: sequence([date(), one(of: "Tt "), time()])
        case .duration: duration()
        case .uri: uri(schemeRequired: true)
        case .uriReference: uri(schemeRequired: false)
        case .uriTemplate: uriTemplate()
        case .url: url()
        case .email:
            sequence([
                plus { $0.one(Self.emailText) },
                star { $0.sequence([$0.literal("."), $0.plus { $0.one(Self.emailText) }]) },
                literal("@"), hostname(),
            ])
        case .hostname: hostname()
        case .ipv4: ipv4()
        case .ipv6: ipv6()
        case .uuid: uuid()
        case .jsonPointer: jsonPointer()
        case .jsonPointerURIFragment: jsonPointerURIFragment()
        case .relativeJSONPointer:
            sequence([
                choice([literal("0"), sequence([one([0x31 ... 0x39]), digits(0, 8)])]),
                choice([literal("#"), jsonPointer()]),
            ])
        }
    }

    /// A leap year is one of 24 two-digit endings other than `00` divisible
    /// by 4 after any century, or `00` after a century divisible by 4.
    private mutating func date() -> Piece {
        let quarters = Array(stride(from: 0, through: 96, by: 4))
        let others = (0 ..< 100).filter { $0 % 4 != 0 }
        let leapYear = choice([
            sequence([twoDigits(Array(0 ..< 100)), twoDigits(quarters.filter { $0 != 0 })]),
            sequence([twoDigits(quarters), literal("00")]),
        ])
        let commonYear = choice([
            sequence([twoDigits(Array(0 ..< 100)), twoDigits(others)]),
            sequence([twoDigits(others), literal("00")]),
        ])
        return choice([
            sequence([leapYear, literal("-"), monthAndDay(leap: true)]),
            sequence([commonYear, literal("-"), monthAndDay(leap: false)]),
        ])
    }

    private mutating func monthAndDay(leap: Bool) -> Piece {
        choice((1 ... 12).map { month in
            let days = month == 2 ? (leap ? 29 : 28) : [4, 6, 9, 11].contains(month) ? 30 : 31
            return sequence([twoDigits([month]), literal("-"), twoDigits(Array(1 ... days))])
        })
    }

    private mutating func time() -> Piece {
        sequence([
            twoDigits(Array(0 ... 23)), literal(":"), twoDigits(Array(0 ... 59)), literal(":"),
            twoDigits(Array(0 ... 59)),
            optional(sequence([literal("."), digits(1, 9)])),
            choice([
                one(of: "Zz"),
                sequence([one(of: "+-"), twoDigits(Array(0 ... 23)), literal(":"), twoDigits(Array(0 ... 59))]),
            ]),
        ])
    }

    private mutating func duration() -> Piece {
        func number(_ nfa: inout FormatNFA, _ unit: String) -> Piece {
            nfa.sequence([nfa.digits(1, 9), nfa.literal(unit)])
        }
        // `\d+H(\d+M(\d+S)?)?|\d+M(\d+S)?|\d+S` and its date counterpart.
        func units(_ nfa: inout FormatNFA, _ names: [String]) -> Piece {
            nfa.choice(names.indices.map { first in
                var tail: Piece?
                for name in names[(first + 1)...].reversed() {
                    let unit = number(&nfa, name)
                    tail = nfa.optional(tail.map { nfa.sequence([unit, $0]) } ?? unit)
                }
                let head = number(&nfa, names[first])
                return tail.map { nfa.sequence([head, $0]) } ?? head
            })
        }
        func timePart(_ nfa: inout FormatNFA) -> Piece {
            nfa.sequence([nfa.literal("T"), units(&nfa, ["H", "M", "S"])])
        }
        return sequence([
            literal("P"),
            choice([
                number(&self, "W"),
                sequence([units(&self, ["Y", "M", "D"]), optional(timePart(&self))]),
                timePart(&self),
            ]),
        ])
    }

    /// The schemes a `uri` may start with.
    static let uriSchemes = [
        "http", "https", "ftp", "ftps", "sftp", "mailto", "file", "urn", "tel", "sms", "data", "ws", "wss",
        "git", "ssh", "s3", "gs", "ipfs", "magnet", "ldap", "telnet", "geo", "spotify", "slack", "vscode",
    ]

    /// cfworker's `URI_PATTERN` (scheme required: one of `uriSchemes`) or
    /// `URIREF` (any scheme, or none), without the bracketed IP-literal host.
    private mutating func uri(schemeRequired: Bool) -> Piece {
        let pathCharacters = "-._~!$&'()*+,;=:@"
        func pathCharacter(_ nfa: inout FormatNFA) -> Piece {
            nfa.choice([nfa.one(Self.alnum + Self.ranges(pathCharacters)), nfa.percentEncoded()])
        }
        func segments(_ nfa: inout FormatNFA) -> Piece {
            nfa.star { $0.sequence([$0.literal("/"), $0.star(pathCharacter)]) }
        }
        func scheme(_ nfa: inout FormatNFA) -> Piece {
            nfa.sequence([nfa.one(Self.letter), nfa.star { $0.one(Self.alnum + Self.ranges("+-.")) }, nfa.literal(":")])
        }
        let authority = sequence([
            literal("//"),
            optional(sequence([
                star { $0.choice([$0.one(Self.alnum + Self.ranges("-._~!$&'()*+,;=:")), $0.percentEncoded()]) },
                literal("@"),
            ])),
            star { $0.choice([$0.one(Self.alnum + Self.ranges("-._~!$&'()*+,;=")), $0.percentEncoded()]) },
            optional(sequence([literal(":"), star { $0.one(Self.digit) }])),
            segments(&self),
        ])
        let absolute = sequence([literal("/"), optional(sequence([plus(pathCharacter), segments(&self)]))])
        let rootless = sequence([plus(pathCharacter), segments(&self)])
        let hierarchy = choice([authority, absolute, rootless])
        func queryCharacter(_ nfa: inout FormatNFA) -> Piece {
            nfa.choice([nfa.one(Self.alnum + Self.ranges(pathCharacters + "/?")), nfa.percentEncoded()])
        }
        let listed = choice(Self.uriSchemes.map { sequence([literal($0, caseless: true), literal(":")]) })
        return sequence([
            schemeRequired ? listed : optional(scheme(&self)),
            schemeRequired ? hierarchy : optional(hierarchy),
            optional(sequence([literal("?"), star(queryCharacter)])),
            optional(sequence([literal("#"), star(queryCharacter)])),
        ])
    }

    private mutating func uriTemplate() -> Piece {
        func variableCharacter(_ nfa: inout FormatNFA) -> Piece {
            nfa.choice([nfa.one(Self.alnum + Self.ranges("_")), nfa.percentEncoded()])
        }
        func specification(_ nfa: inout FormatNFA) -> Piece {
            nfa.sequence([
                nfa.plus(variableCharacter),
                nfa.star { $0.sequence([$0.literal("."), $0.plus(variableCharacter)]) },
                nfa.optional(nfa.choice([
                    nfa.sequence([nfa.literal(":"), nfa.one([0x31 ... 0x39]), nfa.digits(0, 3)]),
                    nfa.literal("*"),
                ])),
            ])
        }
        return star { nfa in
            nfa.choice([
                nfa.one(Self.printable(excluding: " \"<>%\\^`{|}")),
                nfa.nonASCIIScalar(),
                nfa.percentEncoded(),
                nfa.sequence([
                    nfa.literal("{"),
                    nfa.optional(nfa.one(of: "+#./;?&=,!@|")),
                    specification(&nfa),
                    nfa.star { $0.sequence([$0.literal(","), specification(&$0)]) },
                    nfa.literal("}"),
                ]),
            ])
        }
    }

    private mutating func url() -> Piece {
        func label(_ nfa: inout FormatNFA) -> Piece {
            nfa.sequence([
                nfa.plus { $0.one(Self.alnum) },
                nfa.star { $0.sequence([$0.literal("-"), $0.plus { $0.one(Self.alnum) }]) },
            ])
        }
        return sequence([
            choice([
                sequence([literal("http", caseless: true), optional(literal("s", caseless: true))]),
                literal("ftp", caseless: true),
            ]),
            literal("://"),
            label(&self),
            star { $0.sequence([$0.literal("."), label(&$0)]) },
            literal("."),
            repeating(2, nil) { $0.one(Self.letter) },
            optional(sequence([literal(":"), digits(2, 5)])),
            optional(sequence([literal("/"), star { $0.one(Self.printable(excluding: " \"<>\\")) }])),
        ])
    }

    /// An email local part's unquoted characters but the dot.
    static let emailText = alnum + ranges("!#$%&'*+/=?^_`{|}~-")

    /// cfworker's `HOSTNAME` labels: alphanumerics and inner hyphens.
    private mutating func hostname() -> Piece {
        func label(_ nfa: inout FormatNFA) -> Piece {
            nfa.sequence([
                nfa.one(Self.alnum),
                nfa.optional(nfa.sequence([nfa.star { $0.one(Self.alnum + Self.ranges("-")) }, nfa.one(Self.alnum)])),
            ])
        }
        return sequence([label(&self), star { $0.sequence([$0.literal("."), label(&$0)]) }])
    }

    private mutating func ipv4() -> Piece {
        func octet(_ nfa: inout FormatNFA) -> Piece {
            nfa.choice([
                nfa.sequence([nfa.literal("25"), nfa.one([0x30 ... 0x35])]),
                nfa.sequence([nfa.literal("2"), nfa.one([0x30 ... 0x34]), nfa.one(Self.digit)]),
                nfa.sequence([nfa.optional(nfa.one(of: "01")), nfa.one(Self.digit), nfa.optional(nfa.one(Self.digit))]),
            ])
        }
        return sequence([octet(&self), literal("."), octet(&self), literal("."), octet(&self), literal("."),
                         octet(&self)])
    }

    private mutating func ipv6() -> Piece {
        func group(_ nfa: inout FormatNFA) -> Piece { nfa.repeating(1, 4) { $0.one(Self.hex) } }
        var full: [Piece] = []
        for _ in 0 ..< 7 { full.append(sequence([group(&self), literal(":")])) }
        full.append(group(&self))
        var forms = [sequence(full)]
        for before in 0 ... 7 {
            for after in 0 ... (7 - before) {
                var pieces: [Piece] = []
                for _ in 0 ..< before { pieces.append(sequence([group(&self), literal(":")])) }
                if before == 0 { pieces.append(literal(":")) }
                if after == 0 { pieces.append(literal(":")) }
                for _ in 0 ..< after { pieces.append(sequence([literal(":"), group(&self)])) }
                forms.append(sequence(pieces))
            }
        }
        return choice(forms)
    }

    private mutating func uuid() -> Piece {
        var pieces: [Piece] = []
        for (index, count) in [8, 4, 4, 4, 12].enumerated() {
            if index > 0 { pieces.append(literal("-")) }
            pieces.append(repeating(count, count) { $0.one(Self.hex) })
        }
        return sequence(pieces)
    }

    private mutating func jsonPointer() -> Piece {
        star { nfa in
            nfa.sequence([
                nfa.literal("/"),
                nfa.star {
                    $0.choice([
                        $0.one(Self.printable(excluding: "~/<")), $0.nonASCIIScalar(),
                        $0.sequence([$0.literal("~"), $0.one(of: "01")]),
                    ])
                },
            ])
        }
    }

    private mutating func jsonPointerURIFragment() -> Piece {
        sequence([
            literal("#"),
            star { nfa in
                nfa.sequence([
                    nfa.literal("/"),
                    nfa.star {
                        $0.choice([
                            $0.one(Self.alnum + Self.ranges("_-.!$&'()*+,;:=@")), $0.percentEncoded(),
                            $0.sequence([$0.literal("~"), $0.one(of: "01")]),
                        ])
                    },
                ])
            },
        ])
    }

    // MARK: Subset construction

    /// The deterministic automaton of `piece`, minimized, every state live.
    func determinized(_ piece: Piece) -> ToolStringFormatAutomaton {
        var cuts: Set<Int> = [0, 256]
        for list in edges {
            for edge in list {
                cuts.insert(Int(edge.range.lowerBound))
                cuts.insert(Int(edge.range.upperBound) + 1)
            }
        }
        let bounds = cuts.sorted()
        let classes = zip(bounds, bounds.dropFirst()).map { UInt8($0) ... UInt8($1 - 1) }

        func closure(_ seeds: [Int]) -> [Int] {
            var seen = Set(seeds)
            var stack = seeds
            while let state = stack.popLast() {
                for next in epsilons[state] where seen.insert(next).inserted { stack.append(next) }
            }
            return seen.sorted()
        }

        var sets = [closure([piece.start])]
        var index: [[Int]: Int] = [sets[0]: 0]
        var table: [[Int?]] = []
        var cursor = 0
        while cursor < sets.count {
            let set = sets[cursor]
            var row: [Int?] = []
            row.reserveCapacity(classes.count)
            for range in classes {
                var targets: [Int] = []
                for state in set {
                    for edge in edges[state] where edge.range.contains(range.lowerBound) { targets.append(edge.target) }
                }
                guard !targets.isEmpty else {
                    row.append(nil)
                    continue
                }
                let next = closure(targets)
                if let known = index[next] {
                    row.append(known)
                } else {
                    index[next] = sets.count
                    row.append(sets.count)
                    sets.append(next)
                }
            }
            table.append(row)
            cursor += 1
        }
        let accepting = sets.map { $0.contains(piece.end) }
        return Self.minimized(table: table, accepting: accepting, classes: classes)
    }

    /// Moore's partition refinement over the live states, renumbered from the
    /// start (state 0) in breadth-first order, with adjacent classes merged.
    private static func minimized(table: [[Int?]], accepting: [Bool], classes: [ClosedRange<UInt8>])
        -> ToolStringFormatAutomaton
    {
        // Live: some accepting state is reachable.
        var live = accepting
        var changed = true
        while changed {
            changed = false
            for state in table.indices where !live[state] {
                if table[state].contains(where: { $0.map { live[$0] } ?? false }) {
                    live[state] = true
                    changed = true
                }
            }
        }
        let row: (Int) -> [Int?] = { state in table[state].map { target in target.flatMap { live[$0] ? $0 : nil } } }
        var block = table.indices.map { accepting[$0] ? 1 : 0 }
        var blockCount = 0
        while true {
            var signatures: [[Int]: Int] = [:]
            var next = Array(repeating: 0, count: table.count)
            for state in table.indices where live[state] {
                let signature = [block[state]] + row(state).map { $0.map { block[$0] } ?? -1 }
                if let known = signatures[signature] {
                    next[state] = known
                } else {
                    next[state] = signatures.count
                    signatures[signature] = signatures.count
                }
            }
            block = next
            if signatures.count == blockCount { break }
            blockCount = signatures.count
        }
        // Renumber blocks breadth-first from the start's.
        var number: [Int: Int32] = [block[0]: 0]
        var representative = [0]
        var cursor = 0
        var transitions: [[ToolStringFormatAutomaton.Transition]] = []
        while cursor < representative.count {
            let state = representative[cursor]
            var out: [ToolStringFormatAutomaton.Transition] = []
            for (range, target) in zip(classes, row(state)) {
                guard let target else { continue }
                let id: Int32
                if let known = number[block[target]] {
                    id = known
                } else {
                    id = Int32(representative.count)
                    number[block[target]] = id
                    representative.append(target)
                }
                if let last = out.last, last.target == id, Int(last.range.upperBound) + 1 == Int(range.lowerBound) {
                    out[out.count - 1] = .init(range: last.range.lowerBound ... range.upperBound, target: id)
                } else {
                    out.append(.init(range: range, target: id))
                }
            }
            transitions.append(out)
            cursor += 1
        }
        return ToolStringFormatAutomaton(transitions: transitions, accepting: representative.map { accepting[$0] })
    }
}
