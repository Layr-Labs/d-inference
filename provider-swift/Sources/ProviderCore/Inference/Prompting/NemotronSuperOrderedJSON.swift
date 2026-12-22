import Foundation
import Jinja

/// Strict, bounded RFC 8259 parser that keeps object member order.
///
/// The pinned Super template iterates tool schemas and tool-call arguments in
/// request order (Python dictionaries preserve it); Foundation and
/// `Jinja.Value(any:)` do not. Duplicate keys keep their first position and
/// the last value, as Python's `json.loads` does. Integers outside `Int`,
/// lone surrogates and non-standard literals are refused rather than altered.
enum NemotronSuperOrderedJSON {
    enum Failure: Error, Equatable { case invalid, limit }

    static let maximumDepth = 64

    static func parse(_ text: String) throws -> Value {
        try parse(Data(text.utf8))
    }

    static func parse(_ data: Data) throws -> Value {
        try data.withUnsafeBytes { bytes in
            var parser = Parser(bytes: bytes)
            parser.skipWhitespace()
            let value = try parser.value(depth: 0)
            parser.skipWhitespace()
            guard parser.index == parser.bytes.count else { throw Failure.invalid }
            return value
        }
    }

    /// One member of a top-level object, parsed as by ``parse(_:)``; nil when
    /// absent, and a repeated key keeps its last value. Other members are only
    /// scanned for their extent, so their numbers and nesting are not held to
    /// this parser's limits: callers have already decoded the document.
    /// The document is read in place, never copied: the other members cost
    /// their top-level key and a bracket stack as deep as their nesting, so
    /// a large body (inline media) costs one pass over its bytes.
    static func member(_ key: String, of data: Data) throws -> Value? {
        try data.withUnsafeBytes { bytes in
            var parser = Parser(bytes: bytes)
            parser.skipWhitespace()
            let value = try parser.member(key)
            parser.skipWhitespace()
            guard parser.index == parser.bytes.count else { throw Failure.invalid }
            return value
        }
    }

    /// The member names of a top-level object, in the order the document
    /// lists them (a repeated name each time). Values are only scanned for
    /// their extent, as ``member(_:of:)`` scans the members it skips.
    static func memberNames(of data: Data) throws -> [String] {
        try data.withUnsafeBytes { bytes in
            var parser = Parser(bytes: bytes)
            parser.skipWhitespace()
            let names = try parser.memberNames()
            parser.skipWhitespace()
            guard parser.index == parser.bytes.count else { throw Failure.invalid }
            return names
        }
    }

    /// Inspect only the names on the wrapped function's declaration path.
    /// Unrelated schema values do not need to fit a Jinja number or dictionary.
    static func hasSingleFunctionPropertyCollision(in data: Data) -> Bool {
        guard data.count <= ToolSchemaNormalization.maxNormalizationBytes else { return false }
        return data.withUnsafeBytes { bytes in
            var parser = Parser(bytes: bytes)
            // Foundation accepts a UTF-8 BOM on the enclosing document.
            if bytes.starts(with: [0xef, 0xbb, 0xbf]) { parser.index = 3 }
            let path = ["tools", "function", "parameters", "properties"]
            return (try? parser.collidingProperties(path: path[...])) == true
        }
    }

    /// Reads bytes it does not own: it lives only inside `withUnsafeBytes`,
    /// and every value it returns copies what it keeps.
    private struct Parser {
        let bytes: UnsafeRawBufferPointer
        var index = 0

        init(bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

        mutating func skipWhitespace() {
            while index < bytes.count {
                switch bytes[index] {
                case 0x20, 0x09, 0x0A, 0x0D: index += 1
                default: return
                }
            }
        }

        mutating func value(depth: Int) throws -> Value {
            guard depth <= NemotronSuperOrderedJSON.maximumDepth else { throw Failure.limit }
            guard index < bytes.count else { throw Failure.invalid }
            switch bytes[index] {
            case UInt8(ascii: "{"): return try object(depth: depth)
            case UInt8(ascii: "["): return try array(depth: depth)
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try literal("true"); return .boolean(true)
            case UInt8(ascii: "f"): try literal("false"); return .boolean(false)
            case UInt8(ascii: "n"): try literal("null"); return .null
            default: return try number()
            }
        }

        mutating func member(_ key: String) throws -> Value? {
            guard index < bytes.count, bytes[index] == UInt8(ascii: "{"),
                case .object(let members) = try object(depth: 0, parsing: { $0 == key })
            else { throw Failure.invalid }
            return members[key]
        }

        mutating func memberNames() throws -> [String] {
            guard consume(UInt8(ascii: "{")) else { throw Failure.invalid }
            var names: [String] = []
            skipWhitespace()
            if consume(UInt8(ascii: "}")) { return names }
            while true {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw Failure.invalid }
                names.append(try string())
                skipWhitespace()
                guard consume(UInt8(ascii: ":")) else { throw Failure.invalid }
                try skipValue()
                skipWhitespace()
                if consume(UInt8(ascii: ",")) { continue }
                guard consume(UInt8(ascii: "}")) else { throw Failure.invalid }
                return names
            }
        }

        /// `parsing` selects the members to decode; the others are skipped.
        private mutating func object(depth: Int, parsing: (String) -> Bool = { _ in true }) throws -> Value {
            var members = OrderedDictionary<String, Value>()
            try readObject { parser, key in
                if parsing(key) {
                    members[key] = try parser.value(depth: depth + 1)
                } else { try parser.skipValue() }
            }
            return .object(members)
        }

        /// The visitor consumes exactly one value. Every occurrence of a
        /// repeated member is visited before a caller chooses how to store it.
        private mutating func readObject(allowTrailingComma: Bool = false,
            _ visit: (inout Parser, String) throws -> Void) throws {
            guard consume(UInt8(ascii: "{")) else { throw Failure.invalid }
            skipWhitespace()
            if consume(UInt8(ascii: "}")) { return }
            while true {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw Failure.invalid }
                let key = try string()
                skipWhitespace()
                guard consume(UInt8(ascii: ":")) else { throw Failure.invalid }
                skipWhitespace()
                try visit(&self, key)
                skipWhitespace()
                if consume(UInt8(ascii: ",")) {
                    skipWhitespace()
                    if allowTrailingComma, consume(UInt8(ascii: "}")) { return }
                    continue
                }
                guard consume(UInt8(ascii: "}")) else { throw Failure.invalid }
                return
            }
        }

        mutating func collidingProperties(path: ArraySlice<String>) throws -> Bool {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: "{") else {
                try skipValue()
                return false
            }
            var found = false
            var names = Set<String>()
            try readObject(allowTrailingComma: true) { parser, key in
                guard let expected = path.first else {
                    let insertion = names.insert(key)
                    if !insertion.inserted && !insertion.memberAfterInsert.utf8.elementsEqual(key.utf8) {
                        found = true
                    }
                    try parser.skipValue()
                    return
                }
                guard key == expected else { try parser.skipValue(); return }
                if expected == "tools" {
                    let start = parser.index
                    if parser.consume(UInt8(ascii: "[")) {
                        parser.skipWhitespace()
                        if parser.consume(UInt8(ascii: "]")) { return }
                        let hit = try parser.collidingProperties(path: path.dropFirst())
                        parser.skipWhitespace()
                        // The inbound decoder accepts a trailing comma.
                        if parser.consume(UInt8(ascii: ",")) { parser.skipWhitespace() }
                        if parser.consume(UInt8(ascii: "]")) {
                            found = found || hit
                            return
                        }
                    }
                    parser.index = start
                    try parser.skipValue()
                } else if try parser.collidingProperties(path: path.dropFirst()) {
                    found = true
                }
            }
            return found
        }

        /// Advances past one value without decoding it. Brackets are matched
        /// on an explicit stack, so no nesting can exhaust the call stack.
        private mutating func skipValue() throws {
            var closers: [UInt8] = []
            repeat {
                skipWhitespace()
                guard index < bytes.count else { throw Failure.invalid }
                let byte = bytes[index]
                switch byte {
                case UInt8(ascii: "{"): closers.append(UInt8(ascii: "}")); index += 1
                case UInt8(ascii: "["): closers.append(UInt8(ascii: "]")); index += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    guard closers.popLast() == byte else { throw Failure.invalid }
                    index += 1
                case UInt8(ascii: ","), UInt8(ascii: ":"):
                    guard !closers.isEmpty else { throw Failure.invalid }
                    index += 1
                case UInt8(ascii: "\""):
                    try skipString()
                default:
                    // A number or literal runs to the next delimiter.
                    repeat { index += 1 } while index < bytes.count && !Self.isDelimiter(bytes[index])
                }
            } while !closers.isEmpty
        }

        private mutating func skipString() throws {
            index += 1
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "\""): index += 1; return
                case UInt8(ascii: "\\"): index += 2
                case ..<0x20: throw Failure.invalid
                default: index += 1
                }
            }
            throw Failure.invalid
        }

        private static func isDelimiter(_ byte: UInt8) -> Bool {
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: ","), UInt8(ascii: ":"), UInt8(ascii: "\""),
                UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: "["), UInt8(ascii: "]"):
                return true
            default:
                return false
            }
        }

        private mutating func array(depth: Int) throws -> Value {
            index += 1
            var items: [Value] = []
            skipWhitespace()
            if consume(UInt8(ascii: "]")) { return .array(items) }
            while true {
                skipWhitespace()
                items.append(try value(depth: depth + 1))
                skipWhitespace()
                if consume(UInt8(ascii: ",")) { continue }
                guard consume(UInt8(ascii: "]")) else { throw Failure.invalid }
                return .array(items)
            }
        }

        private mutating func string() throws -> String {
            index += 1
            var scalars = String.UnicodeScalarView()
            var start = index
            func flush(_ end: Int) throws {
                guard start < end else { return }
                // `String(bytes:encoding:)` would drop a leading U+FEFF. Decode
                // exactly and refuse bytes the decoder had to replace.
                let segment = bytes[start..<end]
                let text = String(decoding: segment, as: UTF8.self)
                guard text.utf8.elementsEqual(segment) else { throw Failure.invalid }
                scalars.append(contentsOf: text.unicodeScalars)
            }
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\"") {
                    try flush(index)
                    index += 1
                    return String(scalars)
                }
                guard byte >= 0x20 else { throw Failure.invalid }
                guard byte == UInt8(ascii: "\\") else { index += 1; continue }
                try flush(index)
                index += 1
                guard index < bytes.count else { throw Failure.invalid }
                let escape = bytes[index]
                index += 1
                switch escape {
                case UInt8(ascii: "\""): scalars.append("\"")
                case UInt8(ascii: "\\"): scalars.append("\\")
                case UInt8(ascii: "/"): scalars.append("/")
                case UInt8(ascii: "b"): scalars.append("\u{08}")
                case UInt8(ascii: "f"): scalars.append("\u{0C}")
                case UInt8(ascii: "n"): scalars.append("\n")
                case UInt8(ascii: "r"): scalars.append("\r")
                case UInt8(ascii: "t"): scalars.append("\t")
                case UInt8(ascii: "u"): scalars.append(try unicodeEscape())
                default: throw Failure.invalid
                }
                start = index
            }
            throw Failure.invalid
        }

        private mutating func unicodeEscape() throws -> Unicode.Scalar {
            let high = try hexQuad()
            if (0xD800...0xDBFF).contains(high) {
                guard consume(UInt8(ascii: "\\")), consume(UInt8(ascii: "u")) else { throw Failure.invalid }
                let low = try hexQuad()
                guard (0xDC00...0xDFFF).contains(low),
                    let scalar = Unicode.Scalar(0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00))
                else { throw Failure.invalid }
                return scalar
            }
            guard let scalar = Unicode.Scalar(high) else { throw Failure.invalid }
            return scalar
        }

        private mutating func hexQuad() throws -> UInt32 {
            guard index + 4 <= bytes.count,
                let text = String(bytes: bytes[index..<index + 4], encoding: .ascii),
                text.allSatisfy(\.isHexDigit), let value = UInt32(text, radix: 16)
            else { throw Failure.invalid }
            index += 4
            return value
        }

        private mutating func number() throws -> Value {
            let start = index
            _ = consume(UInt8(ascii: "-"))
            guard index < bytes.count else { throw Failure.invalid }
            if bytes[index] == UInt8(ascii: "0") {
                index += 1
            } else {
                guard digits() > 0 else { throw Failure.invalid }
            }
            var integral = true
            if consume(UInt8(ascii: ".")) {
                integral = false
                guard digits() > 0 else { throw Failure.invalid }
            }
            if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
                integral = false
                index += 1
                if !consume(UInt8(ascii: "+")) { _ = consume(UInt8(ascii: "-")) }
                guard digits() > 0 else { throw Failure.invalid }
            }
            let text = String(decoding: bytes[start..<index], as: UTF8.self)
            if integral {
                guard let value = Int(text) else { throw Failure.limit }
                return .int(value)
            }
            guard let value = Double(text) else { throw Failure.invalid }
            return .double(value)
        }

        private mutating func digits() -> Int {
            let start = index
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                index += 1
            }
            return index - start
        }

        private mutating func literal(_ word: String) throws {
            let expected = Array(word.utf8)
            guard index + expected.count <= bytes.count,
                Array(bytes[index..<index + expected.count]) == expected
            else { throw Failure.invalid }
            index += expected.count
        }

        private mutating func consume(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }
    }
}
