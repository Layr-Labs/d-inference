// Copyright © 2026 Eigen Labs.

import Foundation
import Logging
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
/// must refuse (capacity refusals, failover, derating). The drafter's request
/// state is charged too: as the engine charges it beside target buffers (a
/// partitioned envelope for a drafter that declares no geometry, 4x its bytes
/// under Metal), not at the bridge's once-per-token rate. With it on, an idle
/// slot's reported budget does not exceed the admit/refuse boundary of one
/// request, and falls short of it by one allocation block plus each other
/// free row's fixed state. A model without target auxiliary
/// buffers reports exactly what it did, and so does every model but
/// Qwen4-35B-A3B (`covers`). Off (`0`, `false`, `no`, `off`): the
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

    /// The model types whose heartbeat prices the target auxiliary buffers:
    /// Qwen4-35B-A3B's (`ToolArgumentGrammar.defaultModelTypes`). Flash-Next
    /// (`qwen4_exp`) declares the same QSA envelope (its 12 QSA layers) but
    /// reports the bridge's own price, as in build 21.
    static let modelTypes: Set<String> = ToolArgumentGrammar.defaultModelTypes

    /// Whether a slot of `modelType` passes its target auxiliary specs to the heartbeat.
    static func covers(modelType: String?) -> Bool {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return modelTypes.contains(type)
    }

    /// `DARKBLOOM_INKLING_TRUTHFUL_BUDGET=1`: the same for Inkling 2, whose
    /// target declares no buffers. The engine charges its DSpark drafter's
    /// undeclared request state 4x under Metal (155,648 B per token in all,
    /// where the bridge's own price is 63,488), so an idle Mac reported room
    /// for more than twice the tokens it admits. Reporting only: what the Mac
    /// reserves and admits is unchanged. Off unless `1`, `true`, `yes` or
    /// `on`; needs `enabled`; read when the slot is built.
    static let inklingEnvironmentKey = "DARKBLOOM_INKLING_TRUTHFUL_BUDGET"

    /// Whether a slot of `modelType` reports its drafter's charge although the
    /// target declares no buffers.
    static func coversLoneDrafter(modelType: String?, environment: [String: String]) -> Bool {
        let raw = environment[inklingEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["1", "true", "yes", "on"].contains(raw ?? "") && Inkling2PromptContract.applies(modelType: modelType)
    }

    /// The serve log's copy of a slot's first token budget (stderr, as
    /// `SDKFeatureDefaults.slotLogger`): the slot factory's own info sink is
    /// the unified log on the local server. Figures only.
    static let slotLogger = Logging.Logger(label: "darkbloom.TruthfulAuxBudget")

    static func slotLine(modelId: String, slot: BackendSlotCapacity, auxiliaryBytesPerToken: Int) -> String {
        "engine_v2: \(modelId) token budget active_token_budget_max=\(slot.activeTokenBudgetMax) "
            + "kv_bytes_per_token=\(slot.kvBytesPerToken) max_concurrency=\(slot.maxConcurrency) "
            + "target_auxiliary_bytes_per_token=\(auxiliaryBytesPerToken) priced=\(enabled)"
    }
}

/// What the engine's admission charges a request beyond the bridge's own
/// price, for a target that declares auxiliary buffers
/// (`CBv2TargetAuxiliaryAllocationProviding`): `bytes(n) <= n * bytesPerToken
/// + slackBytes`, added to the bridge's `kvBytesPerToken` and request overhead.
///
/// The engine (`CBv2TargetAuxiliaryAdmission.apply`) charges the target's
/// buffers and the drafter's request state through one
/// `CBv2AuxiliaryAllocationProjection`. A drafter that declares no allocation
/// geometry (Qwen4's inline MTP) is charged as a one-byte partitioned envelope
/// of `requestStateBytesPerToken` allocations, each byte bound by the
/// allocator's worst unit ratio: 4 bytes per byte under Metal's 16 KiB pages.
/// This is the projection's linear bound (`linearBytesPerToken`,
/// `linearSlackBytes`, internal to the SDK) over those same buffers; the
/// drafter's state the bridge already prices once per token is subtracted.
public struct TargetAuxiliaryCharge: Equatable, Sendable {
    public let bytesPerToken: Int
    public let slackBytes: Int

    public static let zero = TargetAuxiliaryCharge(bytesPerToken: 0, slackBytes: 0)

    init(bytesPerToken: Int, slackBytes: Int) {
        self.bytesPerToken = max(0, bytesPerToken)
        self.slackBytes = max(0, slackBytes)
    }

    /// `.zero` when the target declares no buffers (the engine adds nothing),
    /// unless `pricesLoneDrafter`: then the drafter's own charge, less the
    /// rounding and padding the bridge's request overhead already holds.
    /// Nil, so the heartbeat keeps the bridge's own price, when the
    /// allocator's geometry is unknown, a spec is invalid, the drafter's state
    /// is bounded (`boundedDrafter`: the engine prices it another way), or the
    /// arithmetic overflows.
    init?(
        targetSpecs: [CBv2AuxiliaryAllocationSpec], drafterBytesPerToken: Int,
        drafterTokenGranularity: Int, drafterTokenPadding: Int,
        drafterSpecs: [CBv2AuxiliaryAllocationSpec]?, boundedDrafter: Bool,
        pricesLoneDrafter: Bool = false, policy: AllocationFootprintPolicy?
    ) {
        guard !targetSpecs.isEmpty || pricesLoneDrafter else {
            self = .zero
            return
        }
        guard !boundedDrafter, drafterBytesPerToken >= 0, let policy,
            let extra = policy.maximumExtraBytes, extra >= 0 else { return nil }
        let drafts = drafterBytesPerToken == 0 ? [] : (drafterSpecs ?? [CBv2AuxiliaryAllocationSpec(
            bytesPerToken: 1, allocationCount: drafterBytesPerToken,
            tokenGranularity: drafterTokenGranularity, tokenPadding: drafterTokenPadding,
            partitioned: true)])
        var rate = 0
        var slack = 0
        for spec in targetSpecs + drafts {
            guard spec.bytesPerToken > 0, spec.allocationCount > 0,
                spec.tokenGranularity > 0, spec.tokenPadding >= 0,
                let unit = spec.partitioned
                    ? Self.maximumBytesPerUnit(spec.bytesPerToken, policy: policy) : spec.bytesPerToken
            else { return nil }
            let (all, allOverflow) = unit.multipliedReportingOverflow(by: spec.allocationCount)
            let (rows, rowsOverflow) = spec.tokenPadding.addingReportingOverflow(spec.tokenGranularity - 1)
            let (rounding, roundingOverflow) = rows.multipliedReportingOverflow(by: unit)
            let (bound, boundOverflow) = rounding.addingReportingOverflow(spec.partitioned ? 0 : extra)
            let (bounds, boundsOverflow) = bound.multipliedReportingOverflow(by: spec.allocationCount)
            let (nextRate, rateOverflow) = rate.addingReportingOverflow(all)
            let (nextSlack, slackOverflow) = slack.addingReportingOverflow(bounds)
            guard !(allOverflow || rowsOverflow || roundingOverflow || boundOverflow || boundsOverflow
                || rateOverflow || slackOverflow) else { return nil }
            rate = nextRate
            slack = nextSlack
        }
        if targetSpecs.isEmpty {
            let (rows, rowsOverflow) = drafterTokenPadding.addingReportingOverflow(drafterTokenGranularity - 1)
            let (held, heldOverflow) = rows.multipliedReportingOverflow(by: drafterBytesPerToken)
            guard !rowsOverflow, !heldOverflow else { return nil }
            slack -= min(slack, max(0, held))
        }
        self.init(bytesPerToken: rate - min(rate, drafterBytesPerToken), slackBytes: slack)
    }

    /// The most bytes one `unit`-byte piece of a partitioned buffer may
    /// occupy, however its pieces share or split allocations: the SDK's
    /// `CBv2AuxiliaryAllocationProjection.maximumBytesPerUnit` (internal),
    /// the same scan over the same public policy.
    static func maximumBytesPerUnit(_ unit: Int, policy: AllocationFootprintPolicy) -> Int? {
        guard unit > 0, let extra = policy.maximumExtraBytes else { return nil }
        var count = 1
        var best = unit
        while best == unit || count <= extra / (best - unit) {
            let (logical, overflow) = count.multipliedReportingOverflow(by: unit)
            guard !overflow, let bytes = policy.upperBound(byteCount: logical) else { return nil }
            let (rounded, roundedOverflow) = (bytes / count).addingReportingOverflow(bytes % count == 0 ? 0 : 1)
            guard !roundedOverflow else { return nil }
            best = max(best, rounded)
            if extra == 0 { return best }
            let (next, nextOverflow) = count.addingReportingOverflow(1)
            guard !nextOverflow else { return nil }
            count = next
        }
        return best
    }

    /// `tokens * bytesPerToken + slackBytes`: what one request of `tokens`
    /// tokens may hold beyond the bridge's price. Zero for zero tokens; nil on
    /// overflow.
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
    /// after the worst-case overhead of every prospective request and, when
    /// there is one, the next request's target auxiliary slack, at
    /// `bytesPerToken`. Zero when the price or the arithmetic is unknown or the
    /// slot serves no request.
    ///
    /// The slack is held back once, not per prospective row: an accepted
    /// request's own slack is in `active_token_budget_used` (its committed
    /// bytes), and the coordinator admits each request against
    /// `max - used - queued`, so only the next request's slack is still owed.
    /// Per row, an idle 64 GB Mac's eight rows would hold back ~7 GB, and its
    /// budget would read ~130K tokens against an admission boundary of ~208K.
    nonisolated static func heartbeatTokenBudgetMax(
        capacityBytes: Int, prospectiveRequests: Int, requestOverheadBytes: Int?,
        nextRequestSlackBytes: Int = 0, bytesPerToken: Int, servingConcurrency: Int
    ) -> Int64 {
        guard servingConcurrency > 0, bytesPerToken > 0, let overhead = requestOverheadBytes else { return 0 }
        let rows = max(0, prospectiveRequests)
        let (bytes, overflow) = overhead.multipliedReportingOverflow(by: rows)
        let (held, heldOverflow) = bytes.addingReportingOverflow(rows > 0 ? max(0, nextRequestSlackBytes) : 0)
        guard !overflow, !heldOverflow else { return 0 }
        return Int64(max(0, capacityBytes - held) / bytesPerToken)
    }
}
