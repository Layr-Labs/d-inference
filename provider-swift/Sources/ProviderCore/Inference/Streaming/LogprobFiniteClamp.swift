// Copyright © 2026 Eigen Labs.

import Foundation
import Logging

/// `DARKBLOOM_LOGPROB_FINITE_CLAMP`: on (the default), a logprob that is not a
/// finite number (-inf, +inf or NaN, in an entry or a `top_logprobs`
/// alternative) is written as -9999.0, OpenAI's convention, wherever logprobs
/// are serialized. JSON has no such numbers: the SDK's encoder would fail the
/// frame, and `JSONSerialization` raises an exception the process can't catch.
/// Raw logprobs come from the unmasked distribution, so a constraint never
/// produces -inf; this guards against a model's non-finite logits. Each
/// clamped value is counted by kind; a provider log line carries the counts
/// only (no token text, bytes or neighbours, as `EngineV2Logprobs` requires)
/// when the total reaches 1, 10, 100, ...
/// Off (`0`, `false`, `no`, `off`, trimmed, any case): values pass unchanged.
/// Read once per process; the LaunchAgent forwards it.
enum LogprobFiniteClamp {
    static let environmentKey = "DARKBLOOM_LOGPROB_FINITE_CLAMP"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])
    /// OpenAI's value for a token outside the distribution.
    static let floor: Float = -9999.0
    static let logger = Logger(label: "darkbloom.logprobs.finite-clamp")

    static func isEnabled(_ value: String?) -> Bool {
        let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// `value` when finite (or when the clamp is off); otherwise `floor`, counted.
    static func finite(_ value: Float, enabled: Bool = enabled) -> Float {
        guard enabled, !value.isFinite else { return value }
        record(value.isNaN ? .nan : value < 0 ? .negativeInfinity : .positiveInfinity)
        return floor
    }

    enum Kind: Int, CaseIterable, Sendable { case negativeInfinity, positiveInfinity, nan }

    /// Values clamped by this process so far, all kinds.
    static var clampedCount: Int { counter.counts.reduce(0, +) }

    private static let counter = Counter()

    private static func record(_ kind: Kind) {
        let counts = counter.increment(kind)
        let total = counts.reduce(0, +)
        var mark = 1
        while mark < total { mark *= 10 }
        guard mark == total else { return }
        logger.warning("logprobs: clamped non-finite values to -9999.0", metadata: [
            "neg_inf": "\(counts[Kind.negativeInfinity.rawValue])",
            "pos_inf": "\(counts[Kind.positiveInfinity.rawValue])",
            "nan": "\(counts[Kind.nan.rawValue])",
        ])
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var values = [0, 0, 0]
        var counts: [Int] { lock.lock(); defer { lock.unlock() }; return values }
        func increment(_ kind: Kind) -> [Int] {
            lock.lock(); defer { lock.unlock() }
            values[kind.rawValue] += 1
            return values
        }
    }
}
