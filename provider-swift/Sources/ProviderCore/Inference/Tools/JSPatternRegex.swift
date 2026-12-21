// Copyright © 2026 Eigen Labs.
//
// JSON Schema `pattern` as OpenRouter's tool-call validator decides it:
// `@cfworker/json-schema` runs `new RegExp(pattern, "u").test(value)` for
// `pattern`, `patternProperties` and `propertyNames` (TESTAUDIT D7-L1). This
// is a backtracking-free subset of JavaScript's `u`-mode syntax, compiled to a
// Thompson NFA and simulated over Unicode code points, so an untrusted schema
// cannot make a check expensive.

import Foundation

/// JavaScript `u`-mode regular expressions, a subset, decided without
/// backtracking (`DARKBLOOM_TOOL_PATTERN_REGEX`).
///
/// Supported: literals and escapes (`\f \n \r \t \v \0 \cX \xHH \uHHHH`, a
/// surrogate pair of `\u` escapes, `\u{...}`, the syntax characters and `/`);
/// `.` (any code point but a line terminator: no `s` flag); classes `[...]`
/// with ranges and negation; `\d \D \w \W \s \S` (ASCII digits and word
/// characters; JavaScript's white space and line terminators); `\b \B` (ASCII
/// word boundary); `^ $` (the input's ends: no `m` flag); alternation;
/// capturing and `(?:...)` groups; `* + ? {n} {n,} {n,m}`, greedy or lazy
/// (laziness does not change `test`).
///
/// Anything else is outside the subset and undecided (nil): backreferences,
/// lookaround, named groups, `\p{...}`, modifiers, and every pattern `u` mode
/// refuses as a syntax error (cfworker's `new RegExp` throws on it, so the
/// schema itself is broken). So is a pattern past `maxPatternScalars`, one that
/// compiles past `maxInstructions` or `maxEmits`, a check past its step
/// budget (`maxSteps`), and a check in a cancelled task.
///
/// Without backreferences and lookaround, whether JavaScript's backtracking
/// finds a match at some start is whether the input has a substring in the
/// pattern's regular language (its empty-iteration check prunes only
/// iterations a match never needs), so the NFA's verdict is JavaScript's.
///
/// Opt-in, as `DARKBLOOM_TOOL_ARGUMENT_FORMATS` is: deciding a pattern turns
/// a call that misses it from served into refused, so it stays off until
/// QUAL measures it. On: `1`, `true`, `yes`, `on`. Unset or anything else:
/// only literal patterns are decided, as before. Read once per process; the
/// LaunchAgent forwards it.
enum JSPatternRegex {
    static let environmentKey = "DARKBLOOM_TOOL_PATTERN_REGEX"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["1", "true", "yes", "on"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }

    static let maxPatternScalars = 1_024
    static let maxInstructions = 2_048
    /// Nodes the compiler may visit for one pattern: a repeated body can visit
    /// many nodes for each instruction it adds (`(?:()()a){1000}`).
    static let maxEmits = 16 * maxInstructions
    /// Input code points (plus one) times instructions, for one check.
    static let maxSteps = 4_000_000

    /// Whether `new RegExp(pattern, "u").test(value)` is true, or nil when the
    /// pattern is outside the subset or the check is past its bounds.
    static func test(_ pattern: String, _ value: String) -> Bool? {
        var steps = maxSteps
        return test(pattern, value, steps: &steps)
    }

    /// `test`, charged to `steps`, a budget shared by the checks of one
    /// verdict: each check pays its pattern's compilation (`Compiled.cost`,
    /// cached or not) and its run, and one that does not fit in what is left
    /// is undecided.
    static func test(_ pattern: String, _ value: String, steps: inout Int) -> Bool? {
        guard steps > 0 else { return nil }
        let compiled = cache.compiled(for: pattern)
        guard compiled.cost <= steps else {
            steps = 0
            return nil
        }
        steps -= compiled.cost
        guard let program = compiled.program else { return nil }
        return program.test(value.unicodeScalars.map(\.value), steps: &steps)
    }

    /// A pattern's program (nil outside the subset) and the work compiling it
    /// took: code points parsed and nodes emitted.
    struct Compiled: Sendable {
        let program: Program?
        let cost: Int
    }

    /// Compiles `pattern`, uncached (`cache` keeps recent compilations).
    static func compiled(_ pattern: String) -> Compiled {
        let scalars = Array(pattern.unicodeScalars)
        guard scalars.count <= maxPatternScalars else { return Compiled(program: nil, cost: 1) }
        var parser = Parser(scalars: scalars)
        var compiler = Compiler()
        var program: Program?
        if let node = try? parser.parsePattern(), (try? compiler.emit(node)) != nil {
            compiler.instructions.append(.match)
            program = Program(instructions: compiler.instructions, sets: compiler.sets)
        }
        return Compiled(program: program, cost: scalars.count + compiler.emits + 1)
    }

    // MARK: - Code point sets

    /// Sorted, disjoint, non-adjacent closed ranges of code points.
    struct CodePointSet: Hashable, Sendable {
        var ranges: [ClosedRange<UInt32>]

        static let empty = CodePointSet(ranges: [])
        static let all = CodePointSet(ranges: [0 ... 0x10FFFF])
        static let digits = CodePointSet(ranges: [0x30 ... 0x39])
        static let word = CodePointSet(ranges: [0x30 ... 0x39, 0x41 ... 0x5A, 0x5F ... 0x5F, 0x61 ... 0x7A])
        /// JavaScript's `WhiteSpace` and `LineTerminator` (`CfworkerFormat.isJSSpace`).
        static let space = CodePointSet(ranges: [
            0x09 ... 0x0D, 0x20 ... 0x20, 0xA0 ... 0xA0, 0x1680 ... 0x1680, 0x2000 ... 0x200A,
            0x2028 ... 0x2029, 0x202F ... 0x202F, 0x205F ... 0x205F, 0x3000 ... 0x3000, 0xFEFF ... 0xFEFF,
        ])
        /// `.` without the `s` flag: anything but a line terminator.
        static let dot = CodePointSet(ranges: [0x0A ... 0x0A, 0x0D ... 0x0D, 0x2028 ... 0x2029]).complement

        static func single(_ value: UInt32) -> CodePointSet { CodePointSet(ranges: [value ... value]) }

        var complement: CodePointSet {
            var result: [ClosedRange<UInt32>] = []
            var next: UInt32 = 0
            for range in ranges {
                if range.lowerBound > next { result.append(next ... range.lowerBound - 1) }
                next = range.upperBound + 1
            }
            if next <= 0x10FFFF { result.append(next ... 0x10FFFF) }
            return CodePointSet(ranges: result)
        }

        func union(_ other: CodePointSet) -> CodePointSet {
            let sorted = (ranges + other.ranges).sorted { $0.lowerBound < $1.lowerBound }
            var merged: [ClosedRange<UInt32>] = []
            for range in sorted {
                if let last = merged.last, range.lowerBound <= last.upperBound &+ 1 {
                    merged[merged.count - 1] = last.lowerBound ... max(last.upperBound, range.upperBound)
                } else {
                    merged.append(range)
                }
            }
            return CodePointSet(ranges: merged)
        }

        func contains(_ value: UInt32) -> Bool {
            var low = 0, high = ranges.count - 1
            while low <= high {
                let middle = (low + high) / 2
                let range = ranges[middle]
                if value < range.lowerBound {
                    high = middle - 1
                } else if value > range.upperBound {
                    low = middle + 1
                } else {
                    return true
                }
            }
            return false
        }
    }

    // MARK: - Syntax

    enum Assertion: Equatable, Sendable { case start, end, wordBoundary, notWordBoundary }

    indirect enum Node: Equatable {
        case empty
        case set(CodePointSet)
        case sequence([Node])
        case alternation([Node])
        case repetition(Node, min: Int, max: Int?)
        case assertion(Assertion)
    }

    /// Outside the subset, or a `u`-mode syntax error.
    struct Unsupported: Error {}

    /// A recursive-descent parser for `u`-mode syntax (ECMAScript `Pattern[+UnicodeMode]`).
    struct Parser {
        let scalars: [Unicode.Scalar]
        var index = 0
        var depth = 0
        static let maxDepth = 64
        /// A count above this is outside the subset (it cannot compile within `maxInstructions` anyway).
        static let maxCount = 100_000

        init(scalars: [Unicode.Scalar]) { self.scalars = scalars }

        var peek: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

        func peek(_ offset: Int) -> Unicode.Scalar? {
            index + offset < scalars.count ? scalars[index + offset] : nil
        }

        mutating func advance() { index += 1 }

        mutating func parsePattern() throws -> Node {
            let node = try parseDisjunction()
            // A `)` with no group open.
            guard index == scalars.count else { throw Unsupported() }
            return node
        }

        mutating func parseDisjunction() throws -> Node {
            depth += 1
            defer { depth -= 1 }
            guard depth <= Self.maxDepth else { throw Unsupported() }
            var alternatives = [try parseAlternative()]
            while peek == "|" {
                advance()
                alternatives.append(try parseAlternative())
            }
            return alternatives.count == 1 ? alternatives[0] : .alternation(alternatives)
        }

        mutating func parseAlternative() throws -> Node {
            var terms: [Node] = []
            while let scalar = peek, scalar != "|", scalar != ")" {
                terms.append(try parseTerm())
            }
            switch terms.count {
            case 0: return .empty
            case 1: return terms[0]
            default: return .sequence(terms)
            }
        }

        mutating func parseTerm() throws -> Node {
            switch peek {
            case "^":
                advance()
                try refuseQuantifier()
                return .assertion(.start)
            case "$":
                advance()
                try refuseQuantifier()
                return .assertion(.end)
            case "\\" where peek(1) == "b" || peek(1) == "B":
                let boundary = peek(1) == "b"
                index += 2
                try refuseQuantifier()
                return .assertion(boundary ? .wordBoundary : .notWordBoundary)
            default:
                return try parseQuantifier(try parseAtom())
            }
        }

        /// `u` mode refuses a quantifier on an assertion.
        func refuseQuantifier() throws {
            if let scalar = peek, "*+?{".unicodeScalars.contains(scalar) { throw Unsupported() }
        }

        mutating func parseAtom() throws -> Node {
            guard let scalar = peek else { throw Unsupported() }
            switch scalar {
            case ".":
                advance()
                return .set(.dot)
            case "[":
                return .set(try parseClass())
            case "(":
                advance()
                if peek == "?" {
                    // Only `(?:`; lookaround, named groups and modifiers are outside the subset.
                    guard peek(1) == ":" else { throw Unsupported() }
                    index += 2
                }
                let inner = try parseDisjunction()
                guard peek == ")" else { throw Unsupported() }
                advance()
                return inner
            case "\\":
                advance()
                return try parseAtomEscape()
            case "*", "+", "?", "{", "}", "]", ")", "|":
                // Nothing to repeat, or a lone bracket: syntax errors in `u` mode.
                throw Unsupported()
            default:
                advance()
                return .set(.single(scalar.value))
            }
        }

        mutating func parseQuantifier(_ atom: Node) throws -> Node {
            let bounds: (min: Int, max: Int?)
            switch peek {
            case "*":
                advance()
                bounds = (0, nil)
            case "+":
                advance()
                bounds = (1, nil)
            case "?":
                advance()
                bounds = (0, 1)
            case "{":
                advance()
                let minimum = try parseCount()
                if peek == "}" {
                    advance()
                    bounds = (minimum, minimum)
                } else if peek == "," {
                    advance()
                    if peek == "}" {
                        advance()
                        bounds = (minimum, nil)
                    } else {
                        let maximum = try parseCount()
                        guard peek == "}", minimum <= maximum else { throw Unsupported() }
                        advance()
                        bounds = (minimum, maximum)
                    }
                } else {
                    throw Unsupported()
                }
            default:
                return atom
            }
            if peek == "?" { advance() }
            return .repetition(atom, min: bounds.min, max: bounds.max)
        }

        /// Decimal digits, saturating past `maxCount`.
        mutating func parseCount() throws -> Int {
            var value = 0
            var digits = 0
            while let scalar = peek, ("0" ... "9").contains(scalar) {
                value = min(value * 10 + Int(scalar.value - 0x30), Self.maxCount + 1)
                digits += 1
                advance()
            }
            guard digits > 0 else { throw Unsupported() }
            return value
        }

        mutating func parseAtomEscape() throws -> Node {
            guard let scalar = peek else { throw Unsupported() }
            advance()
            switch scalar {
            case "d": return .set(.digits)
            case "D": return .set(CodePointSet.digits.complement)
            case "w": return .set(.word)
            case "W": return .set(CodePointSet.word.complement)
            case "s": return .set(.space)
            case "S": return .set(CodePointSet.space.complement)
            case "0":
                // `\0` followed by a digit is a legacy octal escape, refused in `u` mode.
                if let next = peek, ("0" ... "9").contains(next) { throw Unsupported() }
                return .set(.single(0))
            default:
                // Backreferences (`\1`, `\k<name>`), `\p{...}` and the rest throw here.
                return .set(.single(try characterEscape(scalar, inClass: false)))
            }
        }

        /// `CharacterEscape[+UnicodeMode]`, the scalar after the backslash consumed.
        mutating func characterEscape(_ scalar: Unicode.Scalar, inClass: Bool) throws -> UInt32 {
            switch scalar {
            case "f": return 0x0C
            case "n": return 0x0A
            case "r": return 0x0D
            case "t": return 0x09
            case "v": return 0x0B
            case "c":
                guard let letter = peek, ("a" ... "z").contains(letter) || ("A" ... "Z").contains(letter) else {
                    throw Unsupported()
                }
                advance()
                return letter.value % 32
            case "x":
                guard let high = peek.flatMap(Self.hexValue), let low = peek(1).flatMap(Self.hexValue) else {
                    throw Unsupported()
                }
                index += 2
                return high * 16 + low
            case "u":
                return try parseUnicodeEscape()
            case "^", "$", "\\", ".", "*", "+", "?", "(", ")", "[", "]", "{", "}", "|", "/":
                return scalar.value
            case "-" where inClass:
                return scalar.value
            default:
                throw Unsupported()
            }
        }

        /// `\uHHHH` (a lead surrogate joined with a following `\uHHHH` trail
        /// surrogate) or `\u{H...}`, the `\u` consumed.
        mutating func parseUnicodeEscape() throws -> UInt32 {
            if peek == "{" {
                advance()
                var value: UInt32 = 0
                var digits = 0
                while let digit = peek.flatMap(Self.hexValue) {
                    value = min(value * 16 + digit, 0x110000)
                    digits += 1
                    advance()
                }
                guard digits > 0, peek == "}", value <= 0x10FFFF else { throw Unsupported() }
                advance()
                return value
            }
            guard let lead = hex4(at: index) else { throw Unsupported() }
            index += 4
            if (0xD800 ... 0xDBFF).contains(lead), peek == "\\", peek(1) == "u",
               let trail = hex4(at: index + 2), (0xDC00 ... 0xDFFF).contains(trail) {
                index += 6
                return 0x10000 + ((lead - 0xD800) << 10) + (trail - 0xDC00)
            }
            return lead
        }

        func hex4(at start: Int) -> UInt32? {
            guard start + 4 <= scalars.count else { return nil }
            var value: UInt32 = 0
            for offset in 0 ..< 4 {
                guard let digit = Self.hexValue(scalars[start + offset]) else { return nil }
                value = value * 16 + digit
            }
            return value
        }

        static func hexValue(_ scalar: Unicode.Scalar) -> UInt32? {
            switch scalar {
            case "0" ... "9": return scalar.value - 0x30
            case "a" ... "f": return scalar.value - 0x61 + 10
            case "A" ... "F": return scalar.value - 0x41 + 10
            default: return nil
            }
        }

        enum ClassAtom { case scalar(UInt32), set(CodePointSet) }

        /// `[...]`, at the `[`.
        mutating func parseClass() throws -> CodePointSet {
            advance()
            var negated = false
            if peek == "^" {
                negated = true
                advance()
            }
            var set = CodePointSet.empty
            while true {
                guard let scalar = peek else { throw Unsupported() }
                if scalar == "]" {
                    advance()
                    break
                }
                let first = try parseClassAtom()
                if peek == "-", let after = peek(1), after != "]" {
                    advance()
                    let second = try parseClassAtom()
                    // `u` mode refuses a class escape as a range end, and a range out of order.
                    guard case .scalar(let low) = first, case .scalar(let high) = second, low <= high else {
                        throw Unsupported()
                    }
                    set = set.union(CodePointSet(ranges: [low ... high]))
                } else {
                    switch first {
                    case .scalar(let value): set = set.union(.single(value))
                    case .set(let members): set = set.union(members)
                    }
                }
            }
            return negated ? set.complement : set
        }

        mutating func parseClassAtom() throws -> ClassAtom {
            guard let scalar = peek else { throw Unsupported() }
            advance()
            guard scalar == "\\" else { return .scalar(scalar.value) }
            guard let escaped = peek else { throw Unsupported() }
            advance()
            switch escaped {
            case "d": return .set(.digits)
            case "D": return .set(CodePointSet.digits.complement)
            case "w": return .set(.word)
            case "W": return .set(CodePointSet.word.complement)
            case "s": return .set(.space)
            case "S": return .set(CodePointSet.space.complement)
            case "b": return .scalar(0x08)
            case "0":
                if let next = peek, ("0" ... "9").contains(next) { throw Unsupported() }
                return .scalar(0)
            default:
                return .scalar(try characterEscape(escaped, inClass: true))
            }
        }
    }

    // MARK: - Program

    enum Instruction: Equatable, Sendable {
        case set(Int)
        case split(Int, Int)
        case jump(Int)
        case assertion(Assertion)
        case match
    }

    struct Compiler {
        var instructions: [Instruction] = []
        var sets: [CodePointSet] = []
        var setIndex: [CodePointSet: Int] = [:]
        var emits = 0

        mutating func emit(_ node: Node) throws {
            emits += 1
            guard instructions.count <= JSPatternRegex.maxInstructions, emits <= JSPatternRegex.maxEmits
            else { throw Unsupported() }
            switch node {
            case .empty:
                break
            case .set(let set):
                let index: Int
                if let known = setIndex[set] {
                    index = known
                } else {
                    index = sets.count
                    sets.append(set)
                    setIndex[set] = index
                }
                instructions.append(.set(index))
            case .sequence(let nodes):
                for node in nodes { try emit(node) }
            case .assertion(let assertion):
                instructions.append(.assertion(assertion))
            case .alternation(let alternatives):
                var jumps: [Int] = []
                for (offset, alternative) in alternatives.enumerated() {
                    if offset < alternatives.count - 1 {
                        let split = instructions.count
                        instructions.append(.split(split + 1, -1))
                        try emit(alternative)
                        jumps.append(instructions.count)
                        instructions.append(.jump(-1))
                        instructions[split] = .split(split + 1, instructions.count)
                    } else {
                        try emit(alternative)
                    }
                }
                for jump in jumps { instructions[jump] = .jump(instructions.count) }
            case .repetition(let body, let minimum, let maximum):
                guard minimum <= JSPatternRegex.maxInstructions,
                      (maximum ?? minimum) - minimum <= JSPatternRegex.maxInstructions
                else { throw Unsupported() }
                for _ in 0 ..< minimum {
                    let start = instructions.count
                    try emit(body)
                    // A body that adds no instruction (`()`, `a{0}`) adds none again.
                    if instructions.count == start { break }
                }
                if let maximum {
                    for _ in minimum ..< maximum {
                        let split = instructions.count
                        instructions.append(.split(split + 1, -1))
                        try emit(body)
                        instructions[split] = .split(split + 1, instructions.count)
                    }
                } else {
                    let split = instructions.count
                    instructions.append(.split(split + 1, -1))
                    try emit(body)
                    instructions.append(.jump(split))
                    instructions[split] = .split(split + 1, instructions.count)
                }
            }
            guard instructions.count <= JSPatternRegex.maxInstructions else { throw Unsupported() }
        }
    }

    /// What the zero-width assertions see at a position.
    struct Context {
        var atStart: Bool
        var atEnd: Bool
        var wordBefore: Bool
        var wordAfter: Bool

        init(at position: Int, _ input: [UInt32]) {
            atStart = position == 0
            atEnd = position == input.count
            wordBefore = position > 0 && CodePointSet.word.contains(input[position - 1])
            wordAfter = position < input.count && CodePointSet.word.contains(input[position])
        }

        /// Between the two UTF-16 halves of an astral code point.
        init(insidePair: Void) {
            atStart = false
            atEnd = false
            wordBefore = false
            wordAfter = false
        }
    }

    /// A compiled pattern: a Thompson NFA, simulated breadth-first.
    struct Program: Sendable {
        let instructions: [Instruction]
        let sets: [CodePointSet]

        /// `RegExp.prototype.test` without the `g`/`y` flags: a match at any start.
        ///
        /// V8 and JavaScriptCore also try a start between the two UTF-16 halves
        /// of an astral code point (`/\B/u.exec("a😀").index` is 2). There every
        /// zero-width assertion sees no start, no end and no word character on
        /// either side, and nothing can be consumed (`/\B./u` does not match
        /// there), so such a start matches only through zero-width steps.
        ///
        /// The check is charged to `budget` before it runs: nil when it costs
        /// more than is left (or than `maxSteps`), or when the task is
        /// cancelled while it runs.
        func test(_ input: [UInt32], steps budget: inout Int) -> Bool? {
            let cost = (input.count + 1).multipliedReportingOverflow(by: instructions.count)
            guard !cost.overflow, cost.partialValue <= min(budget, JSPatternRegex.maxSteps) else { return nil }
            budget -= cost.partialValue
            var current = ThreadSet(capacity: instructions.count)
            var next = ThreadSet(capacity: instructions.count)
            var stack: [Int] = []
            if input.contains(where: { $0 > 0xFFFF }),
               add(0, Context(insidePair: ()), into: &current, stack: &stack) {
                return true
            }
            current.clear()
            for position in 0 ... input.count {
                if Task.isCancelled { return nil }
                if add(0, Context(at: position, input), into: &current, stack: &stack) { return true }
                guard position < input.count else { break }
                let scalar = input[position]
                let after = Context(at: position + 1, input)
                next.clear()
                for slot in 0 ..< current.count {
                    let pc = current.dense[slot]
                    guard case .set(let index) = instructions[pc], sets[index].contains(scalar) else { continue }
                    if add(pc + 1, after, into: &next, stack: &stack) { return true }
                }
                swap(&current, &next)
            }
            return false
        }

        /// Adds `pc`'s epsilon closure in `context`; true when it reaches `match`.
        func add(_ pc: Int, _ context: Context, into threads: inout ThreadSet, stack: inout [Int]) -> Bool {
            stack.removeAll(keepingCapacity: true)
            stack.append(pc)
            while let pc = stack.popLast() {
                guard threads.insert(pc) else { continue }
                switch instructions[pc] {
                case .match:
                    return true
                case .jump(let target):
                    stack.append(target)
                case .split(let first, let second):
                    stack.append(second)
                    stack.append(first)
                case .assertion(let assertion):
                    if holds(assertion, context) { stack.append(pc + 1) }
                case .set:
                    break
                }
            }
            return false
        }

        func holds(_ assertion: Assertion, _ context: Context) -> Bool {
            switch assertion {
            case .start: context.atStart
            case .end: context.atEnd
            case .wordBoundary: context.wordBefore != context.wordAfter
            case .notWordBoundary: context.wordBefore == context.wordAfter
            }
        }
    }

    /// A sparse set of instruction indices, cleared in O(1).
    struct ThreadSet {
        var dense: [Int]
        var sparse: [Int]
        var count = 0

        init(capacity: Int) {
            dense = Array(repeating: 0, count: capacity)
            sparse = Array(repeating: 0, count: capacity)
        }

        mutating func clear() { count = 0 }

        /// Inserts `pc`; false when it was already present.
        mutating func insert(_ pc: Int) -> Bool {
            let slot = sparse[pc]
            if slot < count, dense[slot] == pc { return false }
            sparse[pc] = count
            dense[count] = pc
            count += 1
            return true
        }
    }

    // MARK: - Cache

    /// The compilations of the most recent `capacity` patterns. One caller
    /// compiles a pattern; concurrent callers for it wait for that result.
    final class ProgramCache: @unchecked Sendable {
        private enum Entry {
            case compiling
            case compiled(Compiled)
        }

        private let condition = NSCondition()
        private var entries: [String: Entry] = [:]
        private var order: [String] = []
        private let compile: @Sendable (String) -> Compiled
        let capacity: Int

        init(capacity: Int, compile: @escaping @Sendable (String) -> Compiled = JSPatternRegex.compiled) {
            self.capacity = capacity
            self.compile = compile
        }

        func compiled(for pattern: String) -> Compiled {
            condition.lock()
            defer { condition.unlock() }
            while true {
                switch entries[pattern] {
                case .compiled(let compiled)?:
                    return compiled
                case .compiling?:
                    condition.wait()
                case nil:
                    entries[pattern] = .compiling
                    condition.unlock()
                    let compiled = compile(pattern)
                    condition.lock()
                    entries[pattern] = .compiled(compiled)
                    order.append(pattern)
                    if order.count > capacity { entries.removeValue(forKey: order.removeFirst()) }
                    condition.broadcast()
                    return compiled
                }
            }
        }
    }

    static let cache = ProgramCache(capacity: 256)
}
