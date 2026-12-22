// Copyright © 2026 Eigen Labs.

import Foundation

/// Reads the captured bytes of a tokenizer's JSON files (`LocalTokenizerLoader.loadVerified`).
///
/// `JSONSerialization` drops U+FEFF from every string and key, written raw or as `\uFEFF`. Gemma 4 spells vocabulary
/// entries with it, so "\u{FEFF}#" took the key of "#" and left the id of "#" without text: a generated "#" vanished,
/// and a table that needs every entry could not be built. Here a private-use character the file does not contain
/// stands in for U+FEFF while it is parsed. A file without U+FEFF is parsed as it is, and one refused before still is.
enum CapturedTokenizerJSON {
    /// The object in `data`, or nil when its root is not one or no character is free to stand in.
    static func object(_ data: Data) throws -> [NSString: Any]? {
        var hasMark = false
        var used = Set<UInt16>()
        scan(data) { _, character in
            guard let character else { return }
            if character == mark { hasMark = true } else { used.insert(character) }
        }
        guard hasMark else { return try JSONSerialization.jsonObject(with: data) as? [NSString: Any] }
        guard let standIn = privateUse.first(where: { !used.contains($0) }) else { return nil }
        var bytes = Data(capacity: data.count)
        let replacement = Data(String(utf16CodeUnits: [standIn], count: 1).utf8)
        scan(data) { source, character in
            if character == mark { bytes.append(replacement) } else { bytes.append(contentsOf: source) }
        }
        let text = (standIn: String(utf16CodeUnits: [standIn], count: 1), mark: String(utf16CodeUnits: [mark], count: 1))
        return restored(try JSONSerialization.jsonObject(with: bytes), text.standIn, text.mark) as? [NSString: Any]
    }

    private static let mark: UInt16 = 0xFEFF
    private static let privateUse: ClosedRange<UInt16> = 0xE000 ... 0xF8FF

    /// Visits `data` piece by piece, naming U+FEFF and private-use characters, raw or escaped. An escaped backslash is
    /// one piece, so `\\ufeff` is text and not an escape. A byte-order mark at the start of the file is left alone.
    private static func scan(_ data: Data, visit: (Slice<UnsafeRawBufferPointer>, UInt16?) -> Void) {
        data.withUnsafeBytes { bytes in
            var plain = 0
            var index = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
            func emit(_ length: Int, _ character: UInt16) {
                if plain < index { visit(bytes[plain ..< index], nil) }
                visit(bytes[index ..< index + length], character)
                index += length
                plain = index
            }
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\\") {
                    if index + 5 < bytes.count, bytes[index + 1] == UInt8(ascii: "u"),
                        let value = UInt16(String(decoding: bytes[index + 2 ..< index + 6], as: UTF8.self), radix: 16),
                        value == mark || privateUse.contains(value)
                    {
                        emit(6, value)
                    } else {
                        index += 2
                    }
                } else if byte == 0xEE || byte == 0xEF, index + 2 < bytes.count,
                    bytes[index + 1] & 0xC0 == 0x80, bytes[index + 2] & 0xC0 == 0x80
                {
                    let value = UInt16(byte & 0x0F) << 12 | UInt16(bytes[index + 1] & 0x3F) << 6 | UInt16(bytes[index + 2] & 0x3F)
                    if value == mark || privateUse.contains(value) { emit(3, value) } else { index += 3 }
                } else {
                    index += 1
                }
            }
            if plain < bytes.count { visit(bytes[plain ..< bytes.count], nil) }
        }
    }

    private static func restored(_ value: Any, _ standIn: String, _ mark: String) -> Any {
        func text(_ value: NSString) -> NSString {
            guard value.range(of: standIn, options: .literal).location != NSNotFound else { return value }
            return value.replacingOccurrences(
                of: standIn, with: mark, options: .literal, range: NSRange(location: 0, length: value.length)) as NSString
        }
        if let string = value as? NSString { return text(string) }
        if let array = value as? [Any] { return array.map { restored($0, standIn, mark) } }
        guard let object = value as? [NSString: Any] else { return value }
        return Dictionary(uniqueKeysWithValues: object.map { (text($0.key), restored($0.value, standIn, mark)) })
    }
}
