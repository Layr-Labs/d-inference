// Copyright © 2026 Eigen Labs.

import Foundation
import Jinja

/// Default-on fast path for the native Gemma 4 chat renderer
/// (`DARKBLOOM_GEMMA4_NATIVE_ENCODER_FAST_RENDER`; `=0` restores the parent renderer). It produces the exact bytes
/// of `Gemma4NativeChatEncoder`'s parent `Renderer` for every prompt shape:
/// the same value bridge (Swift dynamic-type cast order, sorted keys, Jinja
/// `Value` conversion and errors), the same turn/tool/channel grammar and the
/// same `dictsort` comparator. The parent path is untouched and runs whenever
/// the switch is off or the native encoder itself is off.
enum Gemma4NativeChatFastEncoder {
    static func render(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?,
        bosToken: String?
    ) throws -> String {
        var context: [String: FValue] = [:]
        if let additionalContext {
            context.reserveCapacity(additionalContext.count)
            for (key, value) in additionalContext {
                context[key] = try FValue(any: value)
            }
        }
        let effectiveMessages: FValue
        if let override = context["messages"] {
            effectiveMessages = override
        } else {
            effectiveMessages = try FValue(any: messages)
        }
        let toolsValue: FValue
        if let override = context["tools"] {
            toolsValue = override
        } else if let tools {
            toolsValue = try FValue(any: tools)
        } else {
            toolsValue = .undefined
        }
        let effectiveBos: FValue
        if let bosToken {
            effectiveBos = .string(bosToken)
        } else if let fromContext = context["bos_token"] {
            effectiveBos = fromContext
        } else {
            effectiveBos = .undefined
        }
        var renderer = FastRenderer(
            messages: effectiveMessages,
            tools: toolsValue,
            enableThinking: context["enable_thinking"] ?? .undefined,
            addGenerationPrompt: context["add_generation_prompt"] ?? .boolean(true),
            bosToken: effectiveBos)
        try renderer.render()
        return renderer.output
    }
}

// MARK: - Value model

/// A mirror of the parent `GValue` with exact `==` and `isEquivalent`
/// semantics; exact-type fast paths leave every other dynamic type on the
/// parent cast sequence.
enum FObjectOrdering: Equatable {
    case sortedKeys
    case canonicalUnsorted
    case preserved
}

enum FValue: Equatable {
    case undefined
    case null
    case boolean(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([FValue])
    case object([(String, FValue)], ordering: FObjectOrdering)

    static func == (lhs: FValue, rhs: FValue) -> Bool {
        switch (lhs, rhs) {
        case (.undefined, .undefined), (.null, .null): return true
        case let (.boolean(a), .boolean(b)): return a == b
        case let (.int(a), .int(b)): return a == b
        case let (.double(a), .double(b)): return a == b
        case let (.string(a), .string(b)): return a == b
        case let (.array(a), .array(b)): return a == b
        case let (.object(a, ao), .object(b, bo)):
            let left = Self.canonicalPairs(a, ao)
            let right = Self.canonicalPairs(b, bo)
            guard left.count == right.count else { return false }
            for index in left.indices where left[index].0 != right[index].0 || left[index].1 != right[index].1 {
                return false
            }
            return true
        default: return false
        }
    }

    /// The pair order the parent `GValue` stores: Swift dictionaries sorted by
    /// key `<`, Jinja objects in member order.
    static func canonicalPairs(
        _ pairs: [(String, FValue)], _ ordering: FObjectOrdering
    ) -> [(String, FValue)] {
        switch ordering {
        case .sortedKeys, .preserved: return pairs
        case .canonicalUnsorted: return pairs.sorted { $0.0 < $1.0 }
        }
    }

    init(any value: Any?) throws {
        guard let value else {
            self = .null
            return
        }
        let exactType = type(of: value)
        if exactType == String.self {
            self = .string(value as! String)
            return
        }
        if exactType == Int.self {
            self = .int(value as! Int)
            return
        }
        if exactType == Bool.self {
            self = .boolean(value as! Bool)
            return
        }
        if exactType == Double.self {
            self = .double(value as! Double)
            return
        }
        if exactType == Float.self {
            self = .double(Double(value as! Float))
            return
        }
        if exactType == [String: any Sendable].self {
            let dictionary = value as! [String: any Sendable]
            if dictionary.isEmpty {
                self = .object([], ordering: .sortedKeys)
                return
            }
            var pairs: [(String, FValue)] = []
            pairs.reserveCapacity(dictionary.count)
            for (key, entry) in dictionary {
                pairs.append((key, try FValue(any: entry)))
            }
            self = .object(pairs, ordering: .canonicalUnsorted)
            return
        }
        if exactType == [any Sendable].self {
            let array = value as! [any Sendable]
            var items: [FValue] = []
            items.reserveCapacity(array.count)
            for item in array {
                items.append(try FValue(any: item))
            }
            self = .array(items)
            return
        }
        if let jinja = value as? Value {
            switch jinja {
            case .null: self = .null
            case .undefined: self = .undefined
            case .boolean(let flag): self = .boolean(flag)
            case .int(let number): self = .int(number)
            case .double(let number): self = .double(number)
            case .string(let text): self = .string(text)
            case .array(let items): self = .array(try items.map { try FValue(jinjaValue: $0) })
            case .object(let members):
                let pairs = try members.map { ($0.key, try FValue(jinjaValue: $0.value)) }
                self = .object(pairs, ordering: Self.isKeySorted(pairs) ? .sortedKeys : .preserved)
            case .function, .macro:
                throw Gemma4NativeChatEncoderError.unsupported("callable value")
            }
            return
        }
        if let text = value as? String {
            self = .string(text)
            return
        }
        if let number = value as? Int {
            self = .int(number)
            return
        }
        if let number = value as? Double {
            self = .double(number)
            return
        }
        if let number = value as? Float {
            self = .double(Double(number))
            return
        }
        if let flag = value as? Bool {
            self = .boolean(flag)
            return
        }
        if let dictionary = value as? [String: any Sendable] {
            self = .object(try Self.objectPairs(dictionary), ordering: .canonicalUnsorted)
            return
        }
        if let dictionary = value as? [String: Any?] {
            var pairs: [(String, FValue)] = []
            pairs.reserveCapacity(dictionary.count)
            for (key, entry) in dictionary {
                if let entry {
                    pairs.append((key, try FValue(any: entry)))
                } else {
                    pairs.append((key, .null))
                }
            }
            self = .object(pairs, ordering: .canonicalUnsorted)
            return
        }
        if let dictionary = value as? NSDictionary {
            var pairs: [(String, FValue)] = []
            var stringKeyCount = 0
            for key in dictionary.allKeys {
                if key is String { stringKeyCount += 1 }
            }
            guard stringKeyCount == dictionary.count else {
                throw Gemma4NativeChatEncoderError.unsupported("non-string dictionary key")
            }
            pairs.reserveCapacity(dictionary.count)
            for (key, entry) in dictionary {
                guard let stringKey = key as? String else {
                    throw Gemma4NativeChatEncoderError.unsupported("non-string dictionary key")
                }
                pairs.append((stringKey, try FValue(any: entry)))
            }
            self = .object(pairs, ordering: .canonicalUnsorted)
            return
        }
        if let array = value as? [any Sendable] {
            self = .array(try array.map { try FValue(any: $0) })
            return
        }
        if let array = value as? [Any?] {
            self = .array(try array.map { try FValue(any: $0) })
            return
        }
        if let array = value as? NSArray {
            self = .array(try array.map { try FValue(any: $0) })
            return
        }
        throw Gemma4NativeChatEncoderError.unsupported("unsupported value type \(type(of: value))")
    }

    init(jinjaValue value: Value) throws {
        switch value {
        case .null: self = .null
        case .undefined: self = .undefined
        case .boolean(let flag): self = .boolean(flag)
        case .int(let number): self = .int(number)
        case .double(let number): self = .double(number)
        case .string(let text): self = .string(text)
        case .array(let items): self = .array(try items.map { try FValue(jinjaValue: $0) })
        case .object(let members):
            let pairs = try members.map { ($0.key, try FValue(jinjaValue: $0.value)) }
            self = .object(pairs, ordering: Self.isKeySorted(pairs) ? .sortedKeys : .preserved)
        case .function, .macro:
            throw Gemma4NativeChatEncoderError.unsupported("callable value")
        }
    }

    private static func objectPairs(_ dictionary: [String: any Sendable]) throws -> [(String, FValue)] {
        var pairs: [(String, FValue)] = []
        pairs.reserveCapacity(dictionary.count)
        for (key, entry) in dictionary {
            pairs.append((key, try FValue(any: entry)))
        }
        return pairs
    }

    private static func isKeySorted(_ pairs: [(String, FValue)]) -> Bool {
        guard pairs.count > 1 else { return true }
        for index in 1..<pairs.count where !(pairs[index - 1].0 < pairs[index].0) {
            return false
        }
        return true
    }

    // MARK: Properties

    var isString: Bool {
        if case .string = self { return true }
        return false
    }

    var isBoolean: Bool {
        if case .boolean = self { return true }
        return false
    }

    var isNumber: Bool {
        switch self {
        case .int, .double: return true
        default: return false
        }
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    var isObject: Bool {
        if case .object = self { return true }
        return false
    }

    var isArray: Bool {
        if case .array = self { return true }
        return false
    }

    var isSequence: Bool {
        switch self {
        case .array, .string: return true
        default: return false
        }
    }

    var isTruthy: Bool {
        switch self {
        case .undefined, .null: return false
        case .boolean(let flag): return flag
        case .int(let number): return number != 0
        case .double(let number): return number != 0
        case .string(let text): return !text.isEmpty
        case .array(let items): return !items.isEmpty
        case .object(let pairs, _): return !pairs.isEmpty
        }
    }

    var arrayValue: [FValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    /// `Value.description` in swift-jinja.
    var description: String {
        switch self {
        case .undefined, .null: return ""
        case .boolean(let flag): return flag ? "true" : "false"
        case .int(let number): return String(number)
        case .double(let number): return String(number)
        case .string(let text): return text
        case .array(let items):
            return "[" + items.map { item in
                if case .string(let text) = item { return "'\(text)'" }
                return item.description
            }.joined(separator: ", ") + "]"
        case .object(let pairs, let ordering):
            return "{" + Self.canonicalPairs(pairs, ordering).map { "\($0.0): \($0.1.description)" }.joined(separator: ", ") + "}"
        }
    }

    private func objectIndex(_ key: String, in pairs: [(String, FValue)], ordering: FObjectOrdering) -> Int? {
        guard ordering == .sortedKeys else {
            for index in pairs.indices where pairs[index].0 == key { return index }
            return nil
        }
        var low = 0
        var high = pairs.count
        while low < high {
            let mid = (low + high) >> 1
            let candidate = pairs[mid].0
            if candidate == key { return mid }
            if candidate < key {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return nil
    }

    /// Object key lookup for `value['key']`: undefined when absent or not an object.
    func subscriptKey(_ key: String) -> FValue {
        guard case .object(let pairs, let ordering) = self else { return .undefined }
        guard let index = objectIndex(key, in: pairs, ordering: ordering) else { return .undefined }
        return pairs[index].1
    }

    /// Object `.get(key)` (default null in swift-jinja): null when absent.
    func getKey(_ key: String) -> FValue {
        guard case .object(let pairs, let ordering) = self else { return .null }
        guard let index = objectIndex(key, in: pairs, ordering: ordering) else { return .null }
        return pairs[index].1
    }

    func containsKey(_ key: String) -> Bool {
        guard case .object(let pairs, let ordering) = self else { return false }
        return objectIndex(key, in: pairs, ordering: ordering) != nil
    }

    /// Array/string subscript for template indexing.
    func subscriptIndex(_ index: Int) -> FValue {
        switch self {
        case .array(let items):
            guard index >= 0, index < items.count else { return .undefined }
            return items[index]
        case .string(let text):
            guard index >= 0 else { return .undefined }
            let characters = Array(text)
            guard index < characters.count else { return .undefined }
            return .string(String(characters[index]))
        default:
            return .undefined
        }
    }

    func isEquivalent(to other: FValue) -> Bool {
        switch (self, other) {
        case (.undefined, .undefined), (.null, .null): return true
        case let (.boolean(a), .boolean(b)): return a == b
        case let (.int(a), .int(b)): return a == b
        case let (.double(a), .double(b)): return a == b
        case let (.int(a), .double(b)): return Double(a) == b
        case let (.double(a), .int(b)): return a == Double(b)
        case let (.string(a), .string(b)): return a == b
        case let (.array(a), .array(b)): return a == b
        case let (.object(a, ao), .object(b, bo)):
            let left = Self.canonicalPairs(a, ao)
            let right = Self.canonicalPairs(b, bo)
            guard left.count == right.count else { return false }
            for index in left.indices where left[index].0 != right[index].0 || left[index].1 != right[index].1 {
                return false
            }
            return true
        default: return false
        }
    }

    func equalsString(_ text: String) -> Bool {
        if case .string(let value) = self { return value == text }
        return false
    }

    func isContainedIn(_ collection: FValue) -> Bool {
        switch collection {
        case .undefined, .null: return false
        case .array(let items): return items.contains { $0.isEquivalent(to: self) }
        case .string(let text):
            guard case .string(let substring) = self else { return false }
            if substring.isEmpty { return true }
            return text.contains(substring)
        case .object(let pairs, _):
            guard case .string(let key) = self else { return false }
            return pairs.contains { $0.0 == key }
        default: return false
        }
    }

    /// Jinja `dictsort` (default case-insensitive key ordering).
    func dictsorted() -> [(String, FValue)] {
        guard case .object(let pairs, let ordering) = self else { return [] }
        if pairs.count < 2 { return pairs }
        if let fast = FastKeyOrder.sorted(pairs) { return fast }
        return Self.canonicalPairs(pairs, ordering).sorted { a, b in
            a.0.localizedCaseInsensitiveCompare(b.0) == .orderedAscending
        }
    }
}

// MARK: - Case-insensitive key ordering

/// For keys of ASCII letters, digits and `_` whose lowercased forms are
/// unique, the process locale's `localizedCaseInsensitiveCompare` is the
/// collation rank order probed once from the locale itself. Any other key,
/// locale ordering tie or probe mismatch keeps the parent comparator.
enum FastKeyOrder {
    private static let invalidRank: UInt8 = 255

    private static let rankTable: [UInt8]? = buildRankTable()

    private static func buildRankTable() -> [UInt8]? {
        let allowed = Array("abcdefghijklmnopqrstuvwxyz0123456789_".utf8)
        let singles = allowed.map { String(UnicodeScalar($0)) }
        var order = Array(allowed.indices)
        order.sort { lhs, rhs in
            singles[lhs].localizedCaseInsensitiveCompare(singles[rhs]) == .orderedAscending
        }
        var table = [UInt8](repeating: invalidRank, count: 256)
        for (rank, index) in order.enumerated() {
            let byte = allowed[index]
            table[Int(byte)] = UInt8(rank)
            let upperByte = byte >= 97 && byte <= 122 ? byte - 32 : byte
            if singles[order[rank]].localizedCaseInsensitiveCompare(singles[order[rank]].uppercased()) != .orderedSame {
                return nil
            }
            if upperByte != byte,
                singles[order[rank]].localizedCaseInsensitiveCompare(String(UnicodeScalar(upperByte))) != .orderedSame
            {
                return nil
            }
        }
        // Rank order must be strict (no two distinct lowercase characters
        // collate equal) and case-insensitive.
        for lhsIndex in 0..<allowed.count {
            for rhsIndex in 0..<allowed.count where lhsIndex < rhsIndex {
                let lhs = singles[order[lhsIndex]]
                let rhs = singles[order[rhsIndex]]
                if lhs.localizedCaseInsensitiveCompare(rhs) != .orderedAscending { return nil }
                if lhs.localizedCaseInsensitiveCompare(rhs.uppercased()) != .orderedAscending { return nil }
                if lhs.uppercased().localizedCaseInsensitiveCompare(rhs) != .orderedAscending { return nil }
            }
        }
        // Multi-character samples must compose lexicographically by rank.
        let samples = [
            "a", "A", "z", "Z", "i", "I", "0", "9", "_", "a_b", "ab", "a_0", "0_a", "_a",
            "a_", "__", "a__b", "a1z", "A1Z", "field_000", "field_001", "Field_000",
        ]
        for lhs in samples {
            for rhs in samples {
                guard let expected = compareByRank(lhs, rhs, table: table) else { return nil }
                let actual = lhs.localizedCaseInsensitiveCompare(rhs)
                let wanted: ComparisonResult =
                    expected < 0 ? .orderedAscending : (expected > 0 ? .orderedDescending : .orderedSame)
                if actual != wanted { return nil }
            }
        }
        return table
    }

    private static func rank(_ byte: UInt8, table: [UInt8]) -> UInt8? {
        let folded = byte >= 65 && byte <= 90 ? byte + 32 : byte
        let value = table[Int(folded)]
        return value == invalidRank ? nil : value
    }

    private static func foldedBytes(_ text: String, table: [UInt8]) -> [UInt8]? {
        let bytes = text.utf8
        guard !bytes.isEmpty else { return nil }
        var folded: [UInt8] = []
        folded.reserveCapacity(bytes.count)
        for byte in bytes {
            guard let value = rank(byte, table: table) else { return nil }
            folded.append(value)
        }
        return folded
    }

    private static func compareByRank(_ lhs: String, _ rhs: String, table: [UInt8]) -> Int? {
        guard let left = foldedBytes(lhs, table: table), let right = foldedBytes(rhs, table: table) else {
            return nil
        }
        if left == right { return 0 }
        return left.lexicographicallyPrecedes(right) ? -1 : 1
    }

    static func sorted(_ pairs: [(String, FValue)]) -> [(String, FValue)]? {
        guard let table = rankTable, pairs.count > 1 else { return nil }
        var folded: [[UInt8]] = []
        folded.reserveCapacity(pairs.count)
        for pair in pairs {
            guard let bytes = foldedBytes(pair.0, table: table) else { return nil }
            folded.append(bytes)
        }
        var indices = Array(pairs.indices)
        indices.sort { lhs, rhs in folded[lhs].lexicographicallyPrecedes(folded[rhs]) }
        for index in 1..<indices.count where folded[indices[index]] == folded[indices[index - 1]] {
            return nil
        }
        return indices.map { pairs[$0] }
    }
}

// MARK: - Renderer

struct FastRenderer {
    let messages: FValue
    let tools: FValue
    let enableThinking: FValue
    let addGenerationPrompt: FValue
    let bosToken: FValue
    var output = ""

    private enum MessageType: Equatable {
        case none
        case think
        case tool
        case toolCall
        case toolResponse
        case image
        case audio
        case video
    }

    init(
        messages: FValue, tools: FValue, enableThinking: FValue,
        addGenerationPrompt: FValue, bosToken: FValue
    ) {
        self.messages = messages
        self.tools = tools
        self.enableThinking = enableThinking
        self.addGenerationPrompt = addGenerationPrompt
        self.bosToken = bosToken
    }

    private static let whitespaceAndNewlines = CharacterSet.whitespacesAndNewlines

    /// `String.trimmingCharacters(in: .whitespacesAndNewlines)` with an
    /// unchanged boundary short-circuit: a first and last scalar outside the
    /// set cannot be trimmed.
    private static func trimmed(_ text: String) -> String {
        guard let first = text.unicodeScalars.first, let last = text.unicodeScalars.last else {
            return ""
        }
        if !whitespaceAndNewlines.contains(first), !whitespaceAndNewlines.contains(last) {
            return text
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// ASCII uppercase is a locale-independent byte map; any non-ASCII text
    /// stays on Foundation's `uppercased()`.
    static func uppercased(_ text: String) -> String {
        var allASCII = true
        var needsUppercase = false
        for byte in text.utf8 {
            if byte >= 128 {
                allASCII = false
                break
            }
            if byte >= 97 && byte <= 122 { needsUppercase = true }
        }
        guard allASCII else { return text.uppercased() }
        guard needsUppercase else { return text }
        var bytes = Array(text.utf8)
        for index in bytes.indices where bytes[index] >= 97 && bytes[index] <= 122 {
            bytes[index] -= 32
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static let channelClose: [UInt8] = Array("<channel|>".utf8)
    private static let channelOpen: [UInt8] = Array("<|channel>".utf8)

    private static func find(_ pattern: [UInt8], in buffer: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> Int? {
        let count = pattern.count
        guard end - start >= count else { return nil }
        let last = end - count
        let first = pattern[0]
        var index = start
        while index <= last {
            if buffer[index] == first {
                var matched = true
                var offset = 1
                while offset < count {
                    if buffer[index + offset] != pattern[offset] {
                        matched = false
                        break
                    }
                    offset += 1
                }
                if matched { return index }
            }
            index += 1
        }
        return nil
    }

    /// Byte-exact port of the template's `strip_thinking` macro:
    /// split on `<channel|>`, keep each part's prefix before `<|channel>`,
    /// join, trim.
    private static func strippedThinking(_ text: String) -> String {
        for byte in text.utf8 where byte >= 128 {
            return strippedThinkingNonASCII(text)
        }
        if let result = text.utf8.withContiguousStorageIfAvailable({ buffer in
            strippedThinking(buffer: buffer)
        }) {
            return result
        }
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBufferPointer { strippedThinking(buffer: $0) }
    }

    /// The parent string path for non-ASCII text: `components(separatedBy:)`
    /// matches Character sequences, which a combining mark or emoji sequence
    /// next to a marker absorbs (`|>` + combining acute is one Character).
    private static func strippedThinkingNonASCII(_ text: String) -> String {
        var result = ""
        for part in text.components(separatedBy: "<channel|>") {
            if part.contains("<|channel>") {
                result += part.components(separatedBy: "<|channel>")[0]
            } else {
                result += part
            }
        }
        return trimmed(result)
    }

    private static func strippedThinking(buffer: UnsafeBufferPointer<UInt8>) -> String {
        let length = buffer.count
        let close = channelClose
        let open = channelOpen
        guard find(close, in: buffer, from: 0, to: length) != nil
            || find(open, in: buffer, from: 0, to: length) != nil
        else {
            return trimmed(String(decoding: buffer, as: UTF8.self))
        }
        var output: [UInt8] = []
        output.reserveCapacity(length)
        var cursor = 0
        var scan = 0
        while let separator = find(close, in: buffer, from: scan, to: length) {
            appendSegment(buffer, from: cursor, to: separator, open: open, into: &output)
            cursor = separator + close.count
            scan = cursor
        }
        appendSegment(buffer, from: cursor, to: length, open: open, into: &output)
        return trimmed(String(decoding: output, as: UTF8.self))
    }

    private static func appendSegment(
        _ buffer: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int,
        open: [UInt8], into output: inout [UInt8]
    ) {
        if let openIndex = find(open, in: buffer, from: start, to: end) {
            output.append(contentsOf: buffer[start..<openIndex])
        } else {
            output.append(contentsOf: buffer[start..<end])
        }
    }

    mutating func render() throws {
        output.reserveCapacity(512)
        let messageList = messages.arrayValue ?? []
        let thinkingTruthy = enableThinking != .undefined && enableThinking.isTruthy
        let first = messageList.first ?? .undefined
        let firstRole = first.subscriptKey("role")
        let firstIsSystem =
            firstRole.equalsString("system") || firstRole.equalsString("developer")

        // 1. BOS.
        append(bosToken.description)

        // Roles of the loop messages after the optional leading system turn.
        let loopStart = firstIsSystem ? 1 : 0
        let loopCount = messageList.count - loopStart
        var roles: [FValue] = []
        roles.reserveCapacity(loopCount)
        for index in loopStart..<messageList.count {
            roles.append(messageList[index].subscriptKey("role"))
        }

        // 2. System / tool definitions block.
        var previous: MessageType = .none
        if thinkingTruthy || tools.isTruthy || firstIsSystem {
            append("<|turn>system\n")
            if thinkingTruthy {
                append("<|think|>\n")
                previous = .think
            }
            if firstIsSystem {
                let content = first.subscriptKey("content")
                if content.isString {
                    append(trim(content))
                } else if content.isSequence, let items = content.arrayValue {
                    for item in items {
                        append(trim(item.subscriptKey("text")))
                        append(" ")
                    }
                }
            }
            if tools.isTruthy {
                guard let toolList = tools.arrayValue else {
                    throw Gemma4NativeChatEncoderError.unsupported("tools is not an array")
                }
                for tool in toolList {
                    append("<|tool>")
                    append(Self.trimmed(try functionDeclaration(tool)))
                    append("<tool|>")
                }
                previous = .tool
            }
            append("<turn|>\n")
        }

        // 3. Last user message index.
        var lastUserIndex = -1
        for index in 0..<loopCount where roles[index].equalsString("user") {
            lastUserIndex = index
        }

        // 4. Message loop.
        var lastNonToolRole: FValue = .null
        for index in 0..<loopCount {
            let messageRole = roles[index]
            if messageRole.equalsString("tool") { continue }
            let message = messageList[loopStart + index]
            previous = .none
            let role: FValue =
                messageRole.equalsString("assistant") ? .string("model") : messageRole
            let roleIsModel = role.equalsString("model")

            // Continuation detection: the nearest preceding non-tool role.
            let previousNonToolRole = lastNonToolRole
            let continueSameModelTurn =
                roleIsModel && previousNonToolRole.equalsString("assistant")
            if !continueSameModelTurn {
                append("<|turn>")
                append(role.description)
                append("\n")
            }

            // Reasoning / reasoning_content channel.
            let reasoning = message.getKey("reasoning")
            let thinkingText = reasoning.isTruthy ? reasoning : message.getKey("reasoning_content")
            let toolCalls = message.getKey("tool_calls")
            if thinkingText.isTruthy && index > lastUserIndex && toolCalls.isTruthy {
                append("<|channel>thought\n")
                append(thinkingText.description)
                append("\n<channel|>")
            }

            // Tool calls.
            var callList: [FValue] = []
            if toolCalls.isTruthy {
                guard let calls = toolCalls.arrayValue else {
                    throw Gemma4NativeChatEncoderError.unsupported("tool_calls is not an array")
                }
                callList = calls
                for call in calls {
                    let function = call.subscriptKey("function")
                    append("<|tool_call>call:")
                    append(function.subscriptKey("name").description)
                    append("{")
                    let arguments = function.subscriptKey("arguments")
                    if arguments.isObject {
                        var firstArgument = true
                        for (key, value) in arguments.dictsorted() {
                            if !firstArgument { append(",") }
                            firstArgument = false
                            append(key)
                            append(":")
                            try appendFormatArgument(value, escapeKeys: false, depth: 0)
                        }
                    } else if arguments.isString {
                        append(arguments.description)
                    }
                    append("}<tool_call|>")
                }
                previous = .toolCall
            }

            // Tool responses.
            var toolResponseEmitted = false
            let toolResponses = message.getKey("tool_responses")
            if toolResponses.isTruthy {
                guard let responses = toolResponses.arrayValue else {
                    throw Gemma4NativeChatEncoderError.unsupported("tool_responses is not an array")
                }
                for response in responses {
                    let rawName = response.subscriptKey("name")
                    let name: FValue = rawName == .undefined ? .string("unknown") : rawName
                    try appendToolResponseBlock(
                        toolName: name, response: response.subscriptKey("response"), depth: 0)
                    toolResponseEmitted = true
                    previous = .toolResponse
                }
            } else if toolCalls.isTruthy {
                let calls = callList
                var k = index + 1
                while k < loopCount {
                    guard roles[k].equalsString("tool") else { break }
                    let follow = messageList[loopStart + k]
                    var toolName = follow.getKey("name")
                    if toolName == .undefined { toolName = .string("unknown") }
                    for call in calls {
                        if call.getKey("id").isEquivalent(to: follow.getKey("tool_call_id")) {
                            toolName = call.subscriptKey("function").subscriptKey("name")
                        }
                    }
                    let toolBody = follow.getKey("content")
                    if toolBody.isString {
                        try appendToolResponseBlock(toolName: toolName, response: toolBody, depth: 0)
                    } else if toolBody.isArray, let parts = toolBody.arrayValue {
                        var text = ""
                        for part in parts {
                            if part.getKey("type").equalsString("text") {
                                let value = part.getKey("text")
                                if value != .undefined {
                                    text += value.description
                                }
                            }
                        }
                        try appendToolResponseBlock(
                            toolName: toolName, response: .string(text), depth: 0)
                    } else {
                        try appendToolResponseBlock(toolName: toolName, response: toolBody, depth: 0)
                    }
                    toolResponseEmitted = true
                    previous = .toolResponse
                    k += 1
                }
            }

            lastNonToolRole = messageRole

            // Captured content.
            var captured = ""
            let content = message.subscriptKey("content")
            if content.isString {
                if roleIsModel {
                    captured = try stripThinking(content)
                } else {
                    captured = trim(content)
                }
            } else if content.isSequence, let items = content.arrayValue {
                for item in items {
                    let type = item.subscriptKey("type")
                    if type.equalsString("text") {
                        let text = item.subscriptKey("text")
                        if roleIsModel {
                            captured += try stripThinking(text)
                        } else {
                            captured += trim(text)
                        }
                    } else if type.equalsString("image") {
                        captured += "<|image|>"
                        previous = .image
                    } else if type.equalsString("audio") {
                        captured += "<|audio|>"
                        previous = .audio
                    } else if type.equalsString("video") {
                        captured += "<|video|>"
                        previous = .video
                    }
                }
            }
            append(captured)
            let hasContent = !Self.trimmed(captured).isEmpty

            if previous == .toolCall && !toolResponseEmitted {
                append("<|tool_response>")
            } else if !(toolResponseEmitted && !hasContent) {
                append("<turn|>\n")
            }
        }

        // 5. Generation prompt.
        if addGenerationPrompt.isTruthy {
            if previous != .toolResponse && previous != .toolCall {
                append("<|turn>model\n")
                let thinkingEnabled = enableThinking != .undefined && enableThinking.isTruthy
                if !thinkingEnabled {
                    append("<|channel>thought\n<channel|>")
                }
            }
        }
    }

    // MARK: - Primitive operations

    private mutating func append(_ text: String) {
        output.append(text)
    }

    /// Jinja `| trim`: non-strings render as empty.
    private func trim(_ value: FValue) -> String {
        guard case .string(let text) = value else { return "" }
        return Self.trimmed(text)
    }

    /// Jinja `| upper`: requires a string.
    private func upper(_ value: FValue) throws -> String {
        guard case .string(let text) = value else {
            throw Gemma4NativeChatEncoderError.unsupported("upper filter requires string")
        }
        return Self.uppercased(text)
    }

    private func checkDepth(_ depth: Int) throws {
        if depth > Gemma4NativeChatEncoder.maximumDepth {
            throw Gemma4NativeChatEncoderError.unsupported("schema nesting exceeds limit")
        }
    }

    /// `format_argument(argument, escape_keys)` from the normalized template
    /// (`argument is none` renders `null`).
    private mutating func appendFormatArgument(
        _ argument: FValue, escapeKeys: Bool, depth: Int
    ) throws {
        try checkDepth(depth)
        switch argument {
        case .null:
            append("null")
        case .string(let text):
            append("<|\"|>")
            append(text)
            append("<|\"|>")
        case .boolean(let flag):
            append(flag ? "true" : "false")
        case .object:
            append("{")
            var first = true
            for (key, value) in argument.dictsorted() {
                if !first { append(",") }
                first = false
                if escapeKeys {
                    append("<|\"|>")
                    append(key)
                    append("<|\"|>")
                } else {
                    append(key)
                }
                append(":")
                try appendFormatArgument(value, escapeKeys: escapeKeys, depth: depth + 1)
            }
            append("}")
        case .array(let items):
            append("[")
            var first = true
            for item in items {
                if !first { append(",") }
                first = false
                try appendFormatArgument(item, escapeKeys: escapeKeys, depth: depth + 1)
            }
            append("]")
        case .undefined, .int, .double:
            append(argument.description)
        }
    }

    private mutating func appendToolResponseBlock(
        toolName: FValue, response: FValue, depth: Int
    ) throws {
        try checkDepth(depth)
        append("<|tool_response>")
        if response.isObject {
            append("response:")
            append(toolName.description)
            append("{")
            var first = true
            for (key, value) in response.dictsorted() {
                if !first { append(",") }
                first = false
                append(key)
                append(":")
                try appendFormatArgument(value, escapeKeys: false, depth: depth + 1)
            }
            append("}")
        } else {
            append("response:")
            append(toolName.description)
            append("{value:")
            try appendFormatArgument(response, escapeKeys: false, depth: depth + 1)
            append("}")
        }
        append("<tool_response|>")
    }

    private func stripThinking(_ value: FValue) throws -> String {
        guard case .string(let text) = value else {
            throw Gemma4NativeChatEncoderError.unsupported("strip_thinking requires string")
        }
        return Self.strippedThinking(text)
    }

    // MARK: - Tool declarations

    private func functionDeclaration(_ tool: FValue) throws -> String {
        var renderer = FastDeclarationRenderer()
        try renderer.appendFunctionDeclaration(tool, depth: 0)
        return renderer.output
    }
}

/// Declaration-rendering helpers mirroring the parent `CopyRenderer`.
struct FastDeclarationRenderer {
    var output = ""

    private static let standardKeys: Set<String> = [
        "description", "type", "properties", "required", "nullable",
    ]

    mutating func append(_ text: String) { output.append(text) }

    mutating func appendFormatArgument(_ argument: FValue, escapeKeys: Bool, depth: Int) throws {
        try checkDepth(depth)
        switch argument {
        case .null:
            append("null")
        case .string(let text):
            append("<|\"|>")
            append(text)
            append("<|\"|>")
        case .boolean(let flag):
            append(flag ? "true" : "false")
        case .object:
            append("{")
            var first = true
            for (key, value) in argument.dictsorted() {
                if !first { append(",") }
                first = false
                if escapeKeys {
                    append("<|\"|>")
                    append(key)
                    append("<|\"|>")
                } else {
                    append(key)
                }
                append(":")
                try appendFormatArgument(value, escapeKeys: escapeKeys, depth: depth + 1)
            }
            append("}")
        case .array(let items):
            append("[")
            var first = true
            for item in items {
                if !first { append(",") }
                first = false
                try appendFormatArgument(item, escapeKeys: escapeKeys, depth: depth + 1)
            }
            append("]")
        case .undefined, .int, .double:
            append(argument.description)
        }
    }

    private func checkDepth(_ depth: Int) throws {
        if depth > Gemma4NativeChatEncoder.maximumDepth {
            throw Gemma4NativeChatEncoderError.unsupported("schema nesting exceeds limit")
        }
    }

    mutating func appendFunctionDeclaration(_ tool: FValue, depth: Int) throws {
        try checkDepth(depth)
        let function = tool.subscriptKey("function")
        append("declaration:")
        append(function.subscriptKey("name").description)
        append("{description:<|\"|>")
        append(function.subscriptKey("description").description)
        append("<|\"|>")
        let params = function.subscriptKey("parameters")
        if params.isTruthy {
            append(",parameters:{")
            let properties = params.subscriptKey("properties")
            if properties.isTruthy {
                append("properties:{")
                try appendFormatParameters(properties: properties, filterKeys: false, depth: depth + 1)
                append("},")
            }
            let required = params.subscriptKey("required")
            if required.isTruthy {
                append("required:[")
                try appendStringList(required, commaAfterEach: true)
                append("],")
            }
            let typeValue = params.subscriptKey("type")
            if typeValue.isTruthy {
                append("type:<|\"|>")
                append(try upper(typeValue))
                append("<|\"|>}")
            }
        }
        if function.containsKey("response") {
            let response = function.subscriptKey("response")
            append(",response:{")
            let description = response.subscriptKey("description")
            if description.isTruthy {
                append("description:<|\"|>")
                append(description.description)
                append("<|\"|>,")
            }
            let responseType = try upper(response.subscriptKey("type"))
            if responseType == "OBJECT" {
                append("type:<|\"|>")
                append(responseType)
                append("<|\"|>}")
            }
        }
        append("}")
    }

    private mutating func appendFormatParameters(
        properties: FValue, filterKeys: Bool, depth: Int
    ) throws {
        try checkDepth(depth)
        var foundFirst = false
        for (key, value) in properties.dictsorted() {
            if filterKeys && Self.standardKeys.contains(key) { continue }
            if foundFirst { append(",") }
            foundFirst = true
            var addComma = false
            append(key)
            append(":{")
            let description = value.subscriptKey("description")
            if description.isTruthy {
                append("description:<|\"|>")
                append(description.description)
                append("<|\"|>")
                addComma = true
            }
            let upperType = try upper(value.subscriptKey("type"))
            if upperType == "STRING" {
                let enumValue = value.subscriptKey("enum")
                if enumValue.isTruthy {
                    if addComma { append(",") } else { addComma = true }
                    append("enum:")
                    try appendFormatArgument(enumValue, escapeKeys: true, depth: depth + 1)
                }
            } else if upperType == "ARRAY" {
                let items = value.subscriptKey("items")
                if items.isObject && items.isTruthy {
                    if addComma { append(",") } else { addComma = true }
                    append("items:{")
                    var foundItem = false
                    for (itemKey, itemValue) in items.dictsorted() {
                        if itemValue.isNull { continue }
                        if foundItem { append(",") }
                        foundItem = true
                        if itemKey == "properties" {
                            append("properties:{")
                            if itemValue.isObject {
                                try appendFormatParameters(
                                    properties: itemValue, filterKeys: false, depth: depth + 1)
                            }
                            append("}")
                        } else if itemKey == "required" {
                            append("required:[")
                            try appendStringList(itemValue, commaAfterEach: false)
                            append("]")
                        } else if itemKey == "type" {
                            if itemValue.isString {
                                append("type:")
                                let itemType = try upper(itemValue)
                                try appendFormatArgument(
                                    .string(itemType), escapeKeys: true, depth: depth + 1)
                            } else {
                                append("type:")
                                let mapped = try upperMap(itemValue)
                                try appendFormatArgument(
                                    .array(mapped.map { .string($0) }), escapeKeys: true, depth: depth + 1)
                            }
                        } else {
                            append(itemKey)
                            append(":")
                            try appendFormatArgument(itemValue, escapeKeys: true, depth: depth + 1)
                        }
                    }
                    append("}")
                }
            }
            if value.subscriptKey("nullable").isTruthy {
                if addComma { append(",") } else { addComma = true }
                append("nullable:true")
            }
            if upperType == "OBJECT" {
                let propertiesValue = value.subscriptKey("properties")
                if propertiesValue != .undefined && propertiesValue.isObject {
                    if addComma { append(",") } else { addComma = true }
                    append("properties:{")
                    try appendFormatParameters(
                        properties: propertiesValue, filterKeys: false, depth: depth + 1)
                    append("}")
                } else if value.isObject {
                    if addComma { append(",") } else { addComma = true }
                    append("properties:{")
                    try appendFormatParameters(
                        properties: value, filterKeys: true, depth: depth + 1)
                    append("}")
                }
                let required = value.subscriptKey("required")
                if required.isTruthy {
                    if addComma { append(",") } else { addComma = true }
                    append("required:[")
                    try appendStringList(required, commaAfterEach: true)
                    append("]")
                }
            }
            if addComma { append(",") } else { addComma = true }
            append("type:<|\"|>")
            append(upperType)
            append("<|\"|>}")
        }
    }

    private mutating func appendStringList(_ value: FValue, commaAfterEach: Bool) throws {
        guard let items = value.arrayValue else {
            throw Gemma4NativeChatEncoderError.unsupported("expected iterable list")
        }
        for (offset, item) in items.enumerated() {
            append("<|\"|>")
            append(item.description)
            append("<|\"|>")
            if offset != items.count - 1 { append(",") }
        }
    }

    private func upperMap(_ value: FValue) throws -> [String] {
        guard let items = value.arrayValue else {
            throw Gemma4NativeChatEncoderError.unsupported("map upper requires sequence")
        }
        var result: [String] = []
        result.reserveCapacity(items.count)
        for item in items {
            guard case .string(let text) = item else {
                throw Gemma4NativeChatEncoderError.unsupported("upper filter requires string")
            }
            result.append(FastRenderer.uppercased(text))
        }
        return result
    }

    private func upper(_ value: FValue) throws -> String {
        guard case .string(let text) = value else {
            throw Gemma4NativeChatEncoderError.unsupported("upper filter requires string")
        }
        return FastRenderer.uppercased(text)
    }
}
