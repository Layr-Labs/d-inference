// Copyright © 2026 Eigen Labs.

import Foundation
import MLX
import MLXLMCommon

/// `DARKBLOOM_TRUTHFUL_AUX_BUDGET` (OPEN #13, F-a): the heartbeat's token
/// budget (`active_token_budget_max`, `active_token_budget_used`,
/// `kv_bytes_per_token`) prices what the engine's admission charges, the
/// model's target auxiliary buffers included. Qwen4-35B-A3B's QSA indexer
/// envelope (`cbv2TargetAuxiliaryAllocationSpecs`: per QSA layer, float32 raw
/// keys, positions and pooled keys in 8 allocations of 8,192-token blocks plus
/// 8,192 tokens of padding) is 53,120 B per token the bridge's own price left
/// out: a 64 GB Mac reported ~0.52M tokens while admission refused anything
/// over ~0.21M, so the coordinator's budget gate kept routing it requests it
/// must refuse (capacity refusals, failover, derating). With it on, the
/// reported budget never exceeds what admission admits and falls short of it
/// by less than one allocation block. A model without target auxiliary
/// buffers reports exactly what it did. Off (`0`, `false`, `no`, `off`): the
/// bridge's own price, as before. On by default; read once per process; the
/// LaunchAgent forwards it.
enum TruthfulAuxBudget {
    static let environmentKey = "DARKBLOOM_TRUTHFUL_AUX_BUDGET"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }
}

/// A model's target auxiliary buffers as the engine's admission charges them
/// (`CBv2TargetAuxiliaryAdmission`), in `CBv2AuxiliaryAllocationProjection`'s
/// own linear bound: `bytes(n) <= n * bytesPerToken + slackBytes` for every
/// `n`, where each buffer rounds at most `granularity - 1 + padding` rows up
/// and its allocator adds at most the policy's maximum extra.
struct TargetAuxiliaryCharge: Equatable, Sendable {
    let bytesPerToken: Int
    let slackBytes: Int

    static let zero = TargetAuxiliaryCharge(bytesPerToken: 0, slackBytes: 0)

    init(bytesPerToken: Int, slackBytes: Int) {
        self.bytesPerToken = max(0, bytesPerToken)
        self.slackBytes = max(0, slackBytes)
    }

    /// `.zero` for no buffers. Nil when a buffer is partitioned (its unit
    /// bound is the SDK's own), a spec is invalid, the allocator's maximum
    /// extra is unknown, or the arithmetic overflows: the heartbeat then keeps
    /// the bridge's own price.
    init?(specs: [CBv2AuxiliaryAllocationSpec], maximumExtraBytes: Int?) {
        guard !specs.isEmpty else {
            self = .zero
            return
        }
        guard let overhead = maximumExtraBytes, overhead >= 0 else { return nil }
        var rate = 0
        var slack = 0
        for spec in specs {
            guard !spec.partitioned, spec.bytesPerToken > 0, spec.allocationCount > 0,
                spec.tokenGranularity > 0, spec.tokenPadding >= 0 else { return nil }
            let (all, allOverflow) = spec.bytesPerToken.multipliedReportingOverflow(by: spec.allocationCount)
            let (rows, rowsOverflow) = spec.tokenPadding.addingReportingOverflow(spec.tokenGranularity - 1)
            let (rounding, roundingOverflow) = rows.multipliedReportingOverflow(by: spec.bytesPerToken)
            let (extra, extraOverflow) = rounding.addingReportingOverflow(overhead)
            let (extraAll, extraAllOverflow) = extra.multipliedReportingOverflow(by: spec.allocationCount)
            let (nextRate, rateOverflow) = rate.addingReportingOverflow(all)
            let (nextSlack, slackOverflow) = slack.addingReportingOverflow(extraAll)
            guard !(allOverflow || rowsOverflow || roundingOverflow || extraOverflow || extraAllOverflow
                || rateOverflow || slackOverflow) else { return nil }
            rate = nextRate
            slack = nextSlack
        }
        self.init(bytesPerToken: rate, slackBytes: slack)
    }

    /// `tokens * bytesPerToken + slackBytes`: what one request of `tokens`
    /// tokens may hold in these buffers. Zero for zero tokens; nil on overflow.
    func bytes(forTokens tokens: Int) -> Int? {
        guard tokens > 0, bytesPerToken > 0 || slackBytes > 0 else { return tokens >= 0 ? 0 : nil }
        let (perToken, overflow) = tokens.multipliedReportingOverflow(by: bytesPerToken)
        let (total, totalOverflow) = perToken.addingReportingOverflow(slackBytes)
        return overflow || totalOverflow ? nil : total
    }
}

extension EngineV2Bridge {
    /// What the heartbeat prices beside `kvBytesPerToken` and
    /// `maximumRequestOverheadBytes()` (`TruthfulAuxBudget`): the target
    /// auxiliary charge, or nothing (the bridge's own price) when off.
    nonisolated var heartbeatAuxiliaryCharge: TargetAuxiliaryCharge {
        TruthfulAuxBudget.enabled ? targetAuxiliaryCharge : .zero
    }

    /// The heartbeat's `active_token_budget_max`: what `capacityBytes` holds
    /// after the worst-case overhead of every prospective request, at
    /// `bytesPerToken`. Zero when the price or the arithmetic is unknown or the
    /// slot serves no request.
    nonisolated static func heartbeatTokenBudgetMax(
        capacityBytes: Int, prospectiveRequests: Int, requestOverheadBytes: Int?, bytesPerToken: Int,
        servingConcurrency: Int
    ) -> Int64 {
        guard servingConcurrency > 0, bytesPerToken > 0, let overhead = requestOverheadBytes else { return 0 }
        let (bytes, overflow) = overhead.multipliedReportingOverflow(by: max(0, prospectiveRequests))
        guard !overflow else { return 0 }
        return Int64(max(0, capacityBytes - bytes) / bytesPerToken)
    }
}
