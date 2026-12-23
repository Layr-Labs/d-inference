// Copyright © 2026 Eigen Labs.

import Foundation

/// `DARKBLOOM_TOOL_INTEGER_RANGES`: on unless an off word (`0`, `off`,
/// `false`, `no`). The automaton of a declared integer range
/// (`ToolStringFormatAutomaton.integers`) shares the suffixes any digit may
/// follow, as Gemma's always did (`GemmaToolFastPath`). Without it the
/// construction doubles with every digit: a range open on one side (`minimum`
/// 0 alone) took about 6 s and 1.1 GB, under the lock every request with tools
/// takes. The automaton is the same either way: minimal, numbered from its start.
enum ToolIntegerRanges {
    static let environmentKey = "DARKBLOOM_TOOL_INTEGER_RANGES"
    static let compact = !ToolOutputLeniencySwitch.isOff(ProcessInfo.processInfo.environment[environmentKey])
}
