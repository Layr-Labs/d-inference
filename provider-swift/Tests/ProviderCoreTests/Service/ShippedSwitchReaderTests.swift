import Foundation
import Testing
@testable import ProviderCore

/// A switch this build turns on for its users does nothing, without a word,
/// when no source reads it: a typo, or an SDK pin without the code behind it.
/// `SDKChipScopedDefaultsTests` proves that each one can be turned off in an
/// installed service; these tests read the sources of the provider, the SDK
/// and MLX and prove that each one has a reader.
@Suite struct ShippedSwitchReaderTests {
    /// Keys the SDK builds from parts, with the literal its reader spells.
    static let composed = [
        "DARKBLOOM_INKLING2_EXPERT_WTILE_DOWN": #""DARKBLOOM_INKLING2_EXPERT_WTILE_" + projection"#,
        "DARKBLOOM_INKLING2_EXPERT_WTILE_UP": #""DARKBLOOM_INKLING2_EXPERT_WTILE_" + projection"#,
        "DARKBLOOM_QWEN4_PFMOE_AHEAD_DOWN": #""PFMOE_AHEAD_DOWN""#,
        "DARKBLOOM_QWEN4_PFMOE_AHEAD_UP": #""PFMOE_AHEAD_UP""#,
        "DARKBLOOM_QWEN4_SMALL_MIXER_2": #""DARKBLOOM_QWEN4_SMALL_MIXER_\(rows)""#,
        "DARKBLOOM_QWEN4_SMALL_MIXER_3": #""DARKBLOOM_QWEN4_SMALL_MIXER_\(rows)""#,
    ]

    /// Files that list, describe or forward switches: spelling a key there reads nothing.
    static let lists = [
        "SDKFeatureDefaults", "KillSwitches", "ProviderSwitch", "LaunchAgent",
    ]

    /// Keys the provider itself reads in one of those files, with the code that does.
    static let readInLists = [
        "DARKBLOOM_GEMMA_MTP_JSON_DRAFTS": (file: "SDKFeatureDefaults.swift", code: "environment[gemmaJSONDraftsKey]"),
    ]

    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL

    /// Every switch some start of this build turns on.
    static var shipped: Set<String> {
        Set(SDKFeatureDefaults.shippingProfiles.values.flatMap(\.keys))
            .union(SDKFeatureDefaults.onByDefault).union(SDKFeatureDefaults.m5UltraOnly)
            .union(SDKFeatureDefaults.m3UltraOnly).union(SDKFeatureDefaults.inklingDrafterKeys)
            .union(SDKFeatureDefaults.inklingPackingKeys)
    }

    /// The keys whose literal no line of code spells. Comments do not count.
    static func unread(
        _ keys: Set<String>, composed: [String: String] = composed,
        readInLists: [String: (file: String, code: String)] = readInLists
    ) throws -> [String] {
        var open = Dictionary(uniqueKeysWithValues: keys.map { ($0, Data((composed[$0] ?? "\"\($0)\"").utf8)) })
        let folders = ["provider-swift/Sources", "libs/mlx-swift-lm/Libraries", "libs/mlx-swift/Source"]
        for folder in folders {
            let files = try #require(
                FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let url as URL in files where ["swift", "cpp", "h", "mm"].contains(url.pathExtension) {
                if open.isEmpty { return [] }
                let name = url.lastPathComponent
                let isList = lists.contains { name.hasPrefix($0) || name.hasSuffix("\($0).swift") }
                if isList, !readInLists.values.contains(where: { $0.file == name }) { continue }
                let source = try Data(contentsOf: url, options: .mappedIfSafe)
                let read = open.filter { key, spelled in
                    var literal = spelled
                    if isList {
                        guard let reader = readInLists[key], reader.file == name else { return false }
                        literal = Data(reader.code.utf8)
                    }
                    var from = source.startIndex
                    while let hit = source.range(of: literal, in: from..<source.endIndex) {
                        let start = source[..<hit.lowerBound].lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? source.startIndex
                        let before = String(decoding: source[start..<hit.lowerBound], as: UTF8.self)
                        if !before.contains("//") { return true }
                        from = hit.upperBound
                    }
                    return false
                }
                for key in read.keys { open[key] = nil }
            }
        }
        return open.keys.sorted()
    }

    @Test func everyShippedSwitchHasAReader() throws {
        #expect(Self.shipped.count > 90)
        let unread = try Self.unread(Self.shipped)
        #expect(unread.isEmpty, "on in this build, read by nothing: \(unread.joined(separator: ", "))")
        #expect(Set(Self.composed.keys).isSubset(of: Self.shipped))
        #expect(Set(Self.readInLists.keys).isSubset(of: Self.shipped))
    }

    @Test func aSwitchWithoutAReaderIsNamed() throws {
        #expect(try Self.unread(["DARKBLOOM_QWEN4_MTP_GRAMMAR_ALONE", "DARKBLOOM_QWEN4_NO_SUCH_SWITCH"])
            == ["DARKBLOOM_QWEN4_NO_SUCH_SWITCH"])
        // Without its table a built key counts as unread, so the table is what names it.
        #expect(try Self.unread(["DARKBLOOM_QWEN4_SMALL_MIXER_2"], composed: [:]) == ["DARKBLOOM_QWEN4_SMALL_MIXER_2"])
        let gemma = "DARKBLOOM_GEMMA_MTP_JSON_DRAFTS"
        #expect(try Self.unread([gemma], readInLists: [:]) == [gemma])
        #expect(try Self.unread([gemma], readInLists: [gemma: ("SDKFeatureDefaults.swift", "environment[noSuchKey]")]) == [gemma])
    }
}
