import Foundation
import Testing
@testable import ProviderCore

/// The SDK reads its switches from the process, and launchd starts the
/// installed service without them unless `LaunchAgent` forwards them. A switch
/// only the SDK knows works in every lab run and never on a user's Mac.
/// `ServiceEnvironmentReachTests` reads `provider-swift/Sources`; this suite
/// reads the SDK: a new switch there is forwarded, or stands in `labOnly` with
/// the reason why it is not.
@Suite struct SDKSwitchReachTests {
    /// SDK switches that stay in the lab, each with its reason.
    static let labOnly: [String: String] = [
        "DARKBLOOM_GEMMA4_MTP_GRAMMAR_STEP_MASKS":
            "the slower way of DARKBLOOM_GEMMA_MTP_JSON_DRAFTS, for comparison; that switch turns both off",
        "DARKBLOOM_QWEN4_MTP_DENSE_HISTORY":
            "Qwen4's draft model over its whole history, for comparison; it takes too much memory after a pause",
    ]

    /// The switches the SDK had before this rule and the app does not forward,
    /// one a line. The file only gets shorter: to take a line out, forward the
    /// switch or delete it in the SDK, and lower `olderAtMost`.
    static let olderFile = "sdk-switches-not-forwarded.txt"
    static let olderAtMost = 781

    /// SDK files that put switch names together from parts. The scan cannot see
    /// those names, so a new switch is spelled in full and none is added here.
    static let composers: Set<String> = [
        "Inkling2NVFP4Scales5.swift", "Qwen4ExpBatchedHeadpack.swift", "Qwen4ExpBatchedSparseQSA.swift",
        "Qwen4ExpEnvironment.swift", "Qwen4ExpKernelProfile.swift", "Qwen4ExpLongTopK.swift",
        "Qwen4ExpPairAttention.swift", "Qwen4ExpPrefillMoEAhead.swift", "Qwen4ExpPromptExpertForms.swift",
        "Qwen4ExpScore3.swift", "Qwen4ExpSmallRows.swift",
    ]

    // MARK: - The scan

    struct Found {
        /// A switch, with the files that spell it.
        var keys: [String: Set<String>] = [:]
        var composers: Set<String> = []
        var files = 0

        /// An opening quote and the name after it. Held here so one scan
        /// compiles it once.
        private let literal = #/"(DARKBLOOM_[A-Z0-9_]*)/#

        /// Comments and messages that only mention a switch do not count.
        mutating func add(source: String, file: String) {
            for line in source.split(separator: "\n") where line.contains("\"DARKBLOOM_") {
                for match in line.matches(of: literal) {
                    if line[..<match.range.lowerBound].contains("//") { break }
                    let name = String(match.output.1)
                    let rest = line[match.range.upperBound...]
                    if rest.hasPrefix("\\(") || (rest.hasPrefix("\"") && name.hasSuffix("_")) {
                        composers.insert(file)
                    } else if rest.hasPrefix("\"") {
                        keys[name, default: []].insert(file)
                    }
                }
            }
        }
    }

    static func scan() throws -> Found {
        let folder = ShippedSwitchReaderTests.root.appendingPathComponent("libs/mlx-swift-lm/Libraries")
        let files = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        let start = Data("\"DARKBLOOM_".utf8)
        var found = Found()
        for case let url as URL in files where url.pathExtension == "swift" {
            found.files += 1
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard data.range(of: start) != nil else { continue }
            found.add(source: String(decoding: data, as: UTF8.self), file: url.lastPathComponent)
        }
        return found
    }

    static func older() throws -> [String] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(olderFile)
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    // MARK: - The audit

    /// Read by the SDK, and neither forwarded nor declared anywhere.
    static func unreachable(
        read: Set<String>, forwarded: Set<String> = LaunchAgent.forwardedEnvKeys,
        declared: Set<String> = Set(LaunchAgent.unforwardedEnvKeys.keys), labOnly: Set<String> = Set(labOnly.keys),
        older: Set<String>
    ) -> [String] {
        read.subtracting(forwarded).subtracting(declared).subtracting(labOnly).subtracting(older).sorted()
    }

    @Test func everySDKSwitchReachesTheServiceOrSaysWhyNot() throws {
        let found = try Self.scan()
        #expect(found.files > 300, "found only \(found.files) SDK sources")
        let read = Set(found.keys.keys)
        #expect(read.count > 1_000, "found only \(read.count) switches")
        let older = try Self.older()
        let missing = Self.unreachable(read: read, older: Set(older))
        #expect(missing.isEmpty, """
            read by the SDK and never set on an installed Mac. Add each to LaunchAgentForwardingRegistry (a \
            shipping-profile default does that by itself), or to labOnly here with the reason it stays in the lab: \
            \(missing.map { "\($0) (\(found.keys[$0, default: []].sorted().joined(separator: ", ")))" })
            """)
        #expect(found.composers.subtracting(Self.composers).isEmpty, """
            builds a switch's name from parts, which hides it from this scan; spell the name in full: \
            \(found.composers.subtracting(Self.composers).sorted())
            """)
        #expect(Self.composers.subtracting(found.composers).isEmpty, "no longer builds names; take it out of composers")
    }

    @Test func theListsOnlyNameSwitchesThatNeedThem() throws {
        let read = Set(try Self.scan().keys.keys)
        let forwarded = LaunchAgent.forwardedEnvKeys
        let older = try Self.older()
        #expect(older == Set(older).sorted(), "\(Self.olderFile) has a line twice or out of order")
        #expect(older.count <= Self.olderAtMost, "\(Self.olderFile) only gets shorter; a new switch belongs in labOnly")
        let gone = Set(older).union(Self.labOnly.keys).subtracting(read).sorted()
        #expect(gone.isEmpty, "the SDK does not read it any more; take the line out: \(gone)")
        let settled = Set(older).union(Self.labOnly.keys).intersection(forwarded).sorted()
        #expect(settled.isEmpty, "forwarded now; take the line out: \(settled)")
        #expect(Set(older).isDisjoint(with: Self.labOnly.keys))
        let reasonless = Self.labOnly.filter { $0.value.split(separator: " ").count < 4 }.keys.sorted()
        #expect(reasonless.isEmpty, "needs a reason, in a sentence: \(reasonless)")
    }

    // MARK: - The scan sees what it should

    @Test func aNewSwitchIsNamedUntilItIsForwardedOrDeclared() throws {
        let new = "DARKBLOOM_QWEN4_SWITCH_NOBODY_FORWARDS"
        let forwarded = try #require(LaunchAgent.forwardedEnvKeys.sorted().first)
        #expect(Self.unreachable(read: [new, forwarded], older: []) == [new])
        #expect(Self.unreachable(read: [new], labOnly: [new], older: []).isEmpty)
        #expect(Self.unreachable(read: [new], forwarded: [new], older: []).isEmpty)
        #expect(Self.unreachable(read: [new], older: [new]).isEmpty)
    }

    @Test func commentsAndMessagesReadNothingAndPartsAreFound() {
        var found = Found()
        found.add(source: """
            /// Turn it off with `"DARKBLOOM_A"`.
            let a = environment["DARKBLOOM_B"] == "1" // not "DARKBLOOM_C"
            print("DARKBLOOM_D is off")
            """, file: "Plain.swift")
        #expect(Set(found.keys.keys) == ["DARKBLOOM_B"] && found.composers.isEmpty)
        found.add(source: #"let a = environment["DARKBLOOM_E_\(rows)"]"#, file: "Interpolated.swift")
        found.add(source: #"let b = environment["DARKBLOOM_F_" + name]"#, file: "Joined.swift")
        #expect(found.composers == ["Interpolated.swift", "Joined.swift"])
        #expect(Set(found.keys.keys) == ["DARKBLOOM_B"])
    }
}
