import Foundation

/// `DARKBLOOM_PROVIDER_SCALAR_MARKERS`: the provider's stream splitters and
/// filters find, hold and cut their markers by Unicode scalar. That covers
/// `NativeChannelSplitter` (`<think>`, `</think>`, `<tool_call>`,
/// `<function=`, frame end tags), `HarmonyFinalHeaderFilter` and
/// `GPTOSSToolCallRecovery` (Harmony `<|channel|>`, `<|message|>`, `<|end|>`
/// and the other controls), `DiffusionGemmaChannelSplitter` (`<channel|>`),
/// `NemotronSuperReasoningChannel` (`</think>`), the router's checks of held
/// frame text at a cut, and the loop guard's think state.
///
/// A Swift Character joins a prepend scalar (U+0600–0605, U+06DD, U+070F,
/// U+0890–0891, U+08E2, U+110BD, U+110CD) with the `<` after it, and an Extend
/// scalar (a combining mark, ZWJ/ZWNJ, VS16, an emoji modifier) or a
/// SpacingMark with the `>` before it. A Character search
/// (`range(of:)` without `.literal`, `hasPrefix`, `hasSuffix`, `contains`, a
/// Character suffix held back) then misses a marker next to such a scalar:
/// the answer stays in the reasoning, or a header or a call is not read. By
/// scalar the marker is found, and the mark stays on its own side: a prepend
/// mark with the text before, an Extend scalar with the text after.
///
/// `0`, `false`, `no` or `off` restores every Character search. Read once per
/// process; the LaunchAgent forwards it; tests set `override`. Each splitter
/// fixes the setting when it is made.
enum ProviderScalarMarkers {
    static let environmentKey = "DARKBLOOM_PROVIDER_SCALAR_MARKERS"
    static let enabledInProcess = enabled(in: ProcessInfo.processInfo.environment)

    static func enabled(in environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var isEnabled: Bool { override ?? enabledInProcess }

    /// The first occurrence of `marker` in `text` at or after `start`,
    /// compared scalar by scalar; its bounds are scalar positions.
    static func range(of marker: String, in text: String, from start: String.Index? = nil) -> Range<String.Index>? {
        let needle = Array(marker.unicodeScalars)
        guard let first = needle.first else { return nil }
        let view = text.unicodeScalars
        var index = start ?? view.startIndex
        while index < view.endIndex {
            if view[index] == first {
                var probe = index
                var matched = 0
                while matched < needle.count, probe < view.endIndex, view[probe] == needle[matched] {
                    probe = view.index(after: probe)
                    matched += 1
                }
                if matched == needle.count { return index..<probe }
            }
            index = view.index(after: index)
        }
        return nil
    }

    /// The last occurrence of `marker` in `text`, compared scalar by scalar.
    static func lastRange(of marker: String, in text: String) -> Range<String.Index>? {
        var found: Range<String.Index>?
        var from = text.startIndex
        while let next = range(of: marker, in: text, from: from) {
            found = next
            from = text.unicodeScalars.index(after: next.lowerBound)
        }
        return found
    }

    /// Whether `text` starts with `marker`, scalar by scalar.
    static func hasPrefix<S: StringProtocol>(_ text: S, _ marker: String) -> Bool {
        text.unicodeScalars.starts(with: marker.unicodeScalars)
    }

    /// Whether `text` ends with `marker`, scalar by scalar.
    static func hasSuffix<S: StringProtocol>(_ text: S, _ marker: String) -> Bool {
        let tail = Array(marker.unicodeScalars)
        let scalars = text.unicodeScalars
        guard scalars.count >= tail.count else { return false }
        return scalars.suffix(tail.count).elementsEqual(tail)
    }

    /// The length in scalars of the longest proper prefix of one of `markers`
    /// that ends `text`: what a splitter holds back until the next chunk.
    static func heldSuffixLength<S: StringProtocol>(of text: S, markers: [String]) -> Int {
        let scalars = Array(text.unicodeScalars)
        let maximum = min(scalars.count, (markers.map { $0.unicodeScalars.count }.max() ?? 1) - 1)
        guard maximum > 0 else { return 0 }
        for count in (1...maximum).reversed() {
            let suffix = scalars.suffix(count)
            if markers.contains(where: { $0.unicodeScalars.starts(with: suffix) }) { return count }
        }
        return 0
    }

    /// `text` before the scalar position `index`, cut on the scalar view.
    static func prefix(_ text: String, upTo index: String.Index) -> String {
        String(text.unicodeScalars[..<index])
    }

    /// `text` from the scalar position `index`, cut on the scalar view.
    static func suffix(_ text: String, from index: String.Index) -> String {
        String(text.unicodeScalars[index...])
    }

    /// `text` without its last `count` scalars.
    static func droppingLast(_ text: String, scalars count: Int) -> String {
        String(text.unicodeScalars.dropLast(count))
    }

    /// The last `count` scalars of `text`.
    static func last(_ text: String, scalars count: Int) -> String {
        String(text.unicodeScalars.suffix(count))
    }
}
