// Copyright © 2026 Eigen Labs.

import Foundation
import Testing

@testable import ProviderCore

/// `DARKBLOOM_TOOL_INTEGER_RANGES` (`ToolIntegerRanges`): the compact
/// construction of an integer range gives the automaton of the expanded one,
/// state for state, at a size that does not double per digit.
@Suite("Tool integer ranges: the same automaton without the doubling")
struct ToolIntegerRangesTests {
    #if DEBUG
    private static let limit = ToolStringFormatAutomaton.integerMagnitudeLimit

    private func isSame(_ a: ToolStringFormatAutomaton, _ b: ToolStringFormatAutomaton) -> Bool {
        a.accepting == b.accepting && a.distances == b.distances
            && a.transitions.map { $0.map(\.range) } == b.transitions.map { $0.map(\.range) }
            && a.transitions.map { $0.map(\.target) } == b.transitions.map { $0.map(\.target) }
    }

    /// Bounds around each change of length and of a leading digit, up to seven
    /// digits, either sign, with and without `null`.
    @Test func bothConstructionsGiveTheSameAutomaton() throws {
        var edges: Set<Int> = [0, 1, 2, 5, 9, 13, 42, 87, 255, 256, 1_999, 2_000, 4_321, 65_535, 700_001]
        for power in [10, 100, 1_000, 10_000, 100_000, 1_000_000] { edges.formUnion([power - 1, power, power + 1]) }
        let bounds = (edges.map { -$0 } + edges).sorted()
        var random = UInt64(113)
        var compared = 0
        for low in bounds {
            for high in bounds where high >= low {
                random ^= random << 13; random ^= random >> 7; random ^= random << 17
                guard random % 5 == 0 || low == 0 || high == 0 else { continue }
                let null = random % 3 == 0
                let compact = ToolStringFormatAutomaton.integersForTesting(minimum: low, maximum: high, orNull: null, compact: true)
                let expanded = ToolStringFormatAutomaton.integersForTesting(minimum: low, maximum: high, orNull: null, compact: false)
                try #require(isSame(compact.automaton, expanded.automaton), "\(low) to \(high), null \(null)")
                compared += 1
            }
        }
        #expect(compared > 400)
    }

    /// Open and very wide ranges, too large for the expanded construction in a
    /// test: integers near the bounds and at every length, judged by arithmetic.
    @Test func anOpenRangeAdmitsExactlyItsIntegers() {
        let ranges: [(Int?, Int?)] = [
            (0, nil), (1, nil), (nil, nil), (nil, 0), (nil, -1), (100, nil), (0, 9_007_199_254_740_991),
            (-9_007_199_254_740_991, 9_007_199_254_740_991), (123_456_789_012_345_678, nil), (-1, 999_999_999_999_999_998),
        ]
        for (minimum, maximum) in ranges {
            let automaton = ToolStringFormatAutomaton.integersForTesting(minimum: minimum, maximum: maximum, compact: true).automaton
            let low = minimum ?? -Self.limit
            let high = maximum ?? Self.limit
            var values: Set<Int> = [7, -7, Self.limit, -Self.limit]
            for bound in [low, high, 0] {
                for step in -12 ... 12 { values.insert(min(max(bound + step, -Self.limit), Self.limit)) }
            }
            var power = 10
            while power <= Self.limit / 10 {
                for value in [power - 1, power, power + 1] { values.formUnion([value, -value]) }
                power *= 10
            }
            for value in values {
                #expect(automaton.matches(String(value).utf8) == (low ... high).contains(value), "\(value) in \(low) to \(high)")
            }
            for text in ["", "-", "-0", "00", "01", "+1", "1.0", "1e3", " 1", "1 ", "null", "1000000000000000000", "-1000000000000000000"] {
                #expect(!automaton.matches(text.utf8), "\(text)")
            }
        }
    }

    /// The wait was the construction's size, which doubled per digit.
    @Test func theConstructionStaysSmall() {
        let bounds: [Int?] = [nil, 0, 1, 5, 99, 123_456_789, 9_007_199_254_740_991, 123_456_789_012_345_678]
        for low in bounds + [-1, -123_456_789_012_345_678] {
            for high in bounds where (high ?? Self.limit) >= (low ?? -Self.limit) {
                let states = ToolStringFormatAutomaton.integersForTesting(minimum: low, maximum: high, compact: true).nfaStates
                #expect(states < 10_000, "\(low ?? -Self.limit) to \(high ?? Self.limit): \(states)")
            }
        }
        let compact = ToolStringFormatAutomaton.integersForTesting(minimum: 0, maximum: 999_999_999, compact: true).nfaStates
        let expanded = ToolStringFormatAutomaton.integersForTesting(minimum: 0, maximum: 999_999_999, compact: false).nfaStates
        #expect(expanded > 20 * compact, "expanded \(expanded), compact \(compact)")
    }
    #endif

    @Test func theSwitchIsOnUnlessAnOffWordAndReachesTheLaunchdJob() {
        #expect(ToolIntegerRanges.environmentKey == "DARKBLOOM_TOOL_INTEGER_RANGES")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolIntegerRanges.environmentKey))
        #expect(ToolIntegerRanges.compact
            == !ToolOutputLeniencySwitch.isOff(ProcessInfo.processInfo.environment[ToolIntegerRanges.environmentKey]))
    }
}
