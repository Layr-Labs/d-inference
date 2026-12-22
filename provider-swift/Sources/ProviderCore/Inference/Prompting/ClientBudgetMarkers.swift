// Copyright © 2026 Eigen Labs.
//
// Claude Code sends a per-request `<total_tokens>N tokens left</total_tokens>`
// marker inside a system message. N changes every turn and nothing reads the
// marker, so leaving it in the prompt invalidates prefix-cache hashes from
// that point on. Mirrors the coordinator prompt sidecar (`normalize.rs`).

import Foundation

enum ClientBudgetMarkers {
    private static let prefix = Array("<total_tokens>".utf8)
    private static let suffix = Array(" tokens left</total_tokens>".utf8)

    /// A system/developer message whose string content is whitespace-only
    /// after a marker was removed; such a turn is dropped after stripping.
    static func dropsMarkerOnlyMessage(role: String, content: String) -> Bool {
        guard role == "system" || role == "developer" else { return false }
        let stripped = strip(content)
        return stripped != content && stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Remove every `\n{0,2}<total_tokens>\d+ tokens left</total_tokens>` match.
    static func strip(_ text: String) -> String {
        guard text.contains("<total_tokens>") else { return text }
        let bytes = Array(text.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var cursor = 0
        var search = 0

        while search + prefix.count <= bytes.count,
              let start = find(prefix, in: bytes, from: search) {
            var after = start + prefix.count
            let digitsStart = after
            while after < bytes.count, bytes[after] >= 48, bytes[after] <= 57 { after += 1 }
            guard after > digitsStart, matches(suffix, in: bytes, at: after) else {
                search = start + prefix.count
                continue
            }
            let end = after + suffix.count
            var newlineStart = start
            var removed = 0
            while removed < 2, newlineStart > cursor, bytes[newlineStart - 1] == 0x0A {
                newlineStart -= 1
                removed += 1
            }
            output.append(contentsOf: bytes[cursor..<newlineStart])
            cursor = end
            search = end
        }

        output.append(contentsOf: bytes[cursor...])
        return String(decoding: output, as: UTF8.self)
    }

    private static func find(_ needle: [UInt8], in bytes: [UInt8], from start: Int) -> Int? {
        var probe = start
        while probe + needle.count <= bytes.count {
            if matches(needle, in: bytes, at: probe) { return probe }
            probe += 1
        }
        return nil
    }

    private static func matches(_ needle: [UInt8], in bytes: [UInt8], at offset: Int) -> Bool {
        guard offset + needle.count <= bytes.count else { return false }
        for index in needle.indices where bytes[offset + index] != needle[index] {
            return false
        }
        return true
    }
}
