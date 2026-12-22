// Copyright © 2026 Eigen Labs.

import MLXLMCommon

/// Additional positive assertions on the received Inkling tool declaration.
/// An anchored ASCII range with a fixed count needs no regex engine.
enum InklingArgumentPattern {
    static func rejects(_ call: ToolCall, schema: MLXLMCommon.JSONValue) -> Bool {
        guard case .object(let root) = schema, root["$ref"] == nil,
            case .object(let properties)? = root["properties"]
        else { return false }
        switch root["$schema"] {
        case nil, .string("https://json-schema.org/draft/2020-12/schema"),
            .string("https://json-schema.org/draft/2019-09/schema"),
            .string("http://json-schema.org/draft-07/schema#"):
            break
        default:
            return false
        }
        return call.function.arguments.contains { name, argument in
            guard case .string(let value) = argument,
                case .object(let property)? = properties[name],
                property["$ref"] == nil, property["$schema"] == nil,
                case .string(let pattern)? = property["pattern"],
                // Swift schema dictionaries can collapse canonically equivalent
                // keys. These ASCII identifiers have unique scalar spellings.
                name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 })
            else { return false }
            return rejects(value, pattern: pattern)
        }
    }

    /// Recognize only ^[A-Z]{n}$, ^[a-z]{n}$ and ^[0-9]{n}$ with a
    /// canonical decimal count of 1...128. Keep oversized inputs undecided,
    /// as in the provider's literal-pattern validator.
    private static func rejects(_ value: String, pattern: String) -> Bool {
        let bytes = pattern.utf8
        guard (10...12).contains(bytes.count), bytes.suffix(2).elementsEqual("}$".utf8) else { return false }
        let range: ClosedRange<UInt8>
        if bytes.starts(with: "^[A-Z]{".utf8) {
            range = 65...90
        } else if bytes.starts(with: "^[a-z]{".utf8) {
            range = 97...122
        } else if bytes.starts(with: "^[0-9]{".utf8) {
            range = 48...57
        } else {
            return false
        }
        let digits = bytes.dropFirst(7).dropLast(2)
        guard digits.first != 48, digits.allSatisfy({ (48...57).contains($0) }) else { return false }
        let count = digits.reduce(0) { $0 * 10 + Int($1 - 48) }
        guard count <= 128, value.utf8.count <= 16 * 1024 else { return false }
        // Some schema validators allow $ before a final line terminator.
        // Leave that dialect-sensitive boundary to the caller's validator.
        switch value.unicodeScalars.last?.value {
        case 10, 13, 0x2028, 0x2029: return false
        default: break
        }
        return value.utf8.count != count || !value.utf8.allSatisfy(range.contains)
    }
}
