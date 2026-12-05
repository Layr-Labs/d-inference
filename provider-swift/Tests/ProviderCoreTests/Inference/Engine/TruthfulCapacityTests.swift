// Copyright © 2026 Eigen Labs.

import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import ProviderCore

/// OPEN #13: a request that fits the listed window but not this Mac's
/// admission. F-a (`TruthfulAuxBudget`): the heartbeat's token budget prices
/// the target auxiliary buffers the engine's admission charges (Qwen4's QSA
/// indexer envelope), so the coordinator's budget gate stops routing such
/// requests here. F-b (`ExceedsNodeReason`): when one still arrives, the
/// could-never-fit refusal reads `request_exceeds_node`.
@Suite("Truthful capacity: the heartbeat budget and the could-never-fit reason")
struct TruthfulCapacityTests {
    /// Qwen4-35B-A3B's QSA indexer envelope (`Qwen4ExpAuxiliaryAllocation`): per
    /// QSA layer (10), float32 raw keys (128 × 4 B), int64 positions (3 × 8 B)
    /// and pooled keys (512 / 4 B), each in 8 allocations of 8,192-token
    /// blocks with 8,192 tokens of padding.
    static let qwen4Specs = (0 ..< 10).flatMap { _ in
        [512, 24, 128].map {
            CBv2AuxiliaryAllocationSpec(bytesPerToken: $0, allocationCount: 8, tokenGranularity: 8192, tokenPadding: 8192)
        }
    }
    /// Its 10 QSA layers' K/V: 2 KV heads × 256, bf16.
    static let qwen4Kinds = (0 ..< 10).map { _ in
        CBv2LayerKind(attention: .full, headDim: 256, kvHeads: 2, queryHeads: 16)
    }
    static let kvBytesPerToken = 10 * 2 * 2 * 256 * 2
    /// Three live GDN generations (30 layers of 32 × 128 × 128 fp32 state, about 64 MiB).
    static let fixedRequestBytes = 3 * (64 << 20)

    // MARK: - F-a: the heartbeat's token budget

    @Test func qwen4sChargeIsTheProjectionsLinearBound() throws {
        let extra = 16_384
        let charge = try #require(TargetAuxiliaryCharge(specs: Self.qwen4Specs, maximumExtraBytes: extra))
        #expect(charge.bytesPerToken == 10 * (512 + 24 + 128) * 8)
        #expect(charge.bytesPerToken == 53_120)
        #expect(charge.slackBytes == 10 * 8 * ((8192 + 8191) * (512 + 24 + 128) + 3 * extra))
        #expect(charge.bytes(forTokens: 0) == 0)
        #expect(charge.bytes(forTokens: 1_000) == 1_000 * 53_120 + charge.slackBytes)
        // No buffers: nothing, whatever the allocator; a partitioned buffer's unit bound is the SDK's own.
        #expect(TargetAuxiliaryCharge(specs: [], maximumExtraBytes: nil) == .zero)
        #expect(TargetAuxiliaryCharge(specs: Self.qwen4Specs, maximumExtraBytes: nil) == nil)
        #expect(TargetAuxiliaryCharge(specs: [CBv2AuxiliaryAllocationSpec(bytesPerToken: 1, partitioned: true)],
                                      maximumExtraBytes: extra) == nil)
    }

    /// Against the SDK's own ledger built from the same Qwen4 specs and this
    /// Mac's allocator policy: the reported budget is admitted, and it falls
    /// short of the admit/refuse boundary by less than one allocation block.
    /// Off, the bridge's own price reported 2-3 times what admission takes.
    @Test(arguments: [19.1, 47.9, 76.7, 134.3])
    func theHeartbeatBudgetIsAdmissionsBoundary(budgetGiB: Double) throws {
        let policy = try #require(Memory.allocationFootprintPolicy())
        let charge = try #require(TargetAuxiliaryCharge(specs: Self.qwen4Specs,
                                                        maximumExtraBytes: policy.maximumExtraBytes))
        var config = AdmissionV2.Config(
            watermarkFraction: 0, elementBytes: 2, layerElementBytes: nil,
            fixedBytesPerRequest: Self.fixedRequestBytes, auxiliaryBytesPerToken: charge.bytesPerToken)
        config.auxiliaryAllocationProjection = try #require(
            CBv2AuxiliaryAllocationProjection(policy: policy, buffers: Self.qwen4Specs))
        let capacity = Int(budgetGiB * Double(1 << 30))
        let admission = AdmissionV2(layerKinds: Self.qwen4Kinds, bytesCapacity: capacity, config: config)
        let admissible = admission.admissibleBytesCapacity
        func admits(_ tokens: Int) -> Bool { admission.allocatedBytes(forTokens: tokens) <= admissible }
        var low = 0, high = 16 << 20
        while low < high {
            let middle = (low + high + 1) / 2
            if admits(middle) { low = middle } else { high = middle - 1 }
        }
        let boundary = low
        let reported = Int(EngineV2Bridge.heartbeatTokenBudgetMax(
            capacityBytes: admissible, prospectiveRequests: 1,
            requestOverheadBytes: Self.fixedRequestBytes + charge.slackBytes,
            bytesPerToken: Self.kvBytesPerToken + charge.bytesPerToken, servingConcurrency: 1))
        #expect(reported > 0 && admits(reported), "\(budgetGiB) GiB: reported \(reported)")
        // One 8,192-token block, plus the allocator's extra on each of the 240 allocations.
        let price = Self.kvBytesPerToken + charge.bytesPerToken
        let tolerance = 8_192 + (240 * (policy.maximumExtraBytes ?? 0) + price - 1) / price
        #expect(reported <= boundary && boundary - reported < tolerance,
                "\(budgetGiB) GiB: reported \(reported), boundary \(boundary)")
        let before = Int(EngineV2Bridge.heartbeatTokenBudgetMax(
            capacityBytes: admissible, prospectiveRequests: 1, requestOverheadBytes: Self.fixedRequestBytes,
            bytesPerToken: Self.kvBytesPerToken, servingConcurrency: 1))
        #expect(before > 2 * boundary && !admits(before), "\(budgetGiB) GiB: before \(before), boundary \(boundary)")
    }

    /// A bridge whose model declares no target auxiliary buffers reports
    /// exactly what it did, the switch on or off; Qwen4's are priced on.
    @Test func theHeartbeatPricesTargetBuffersOnlyWhereTheModelHasThem() async throws {
        let capacity = 20 << 30
        let qwen4 = try #require(TargetAuxiliaryCharge(specs: Self.qwen4Specs, maximumExtraBytes: 16_384))
        for charge in [TargetAuxiliaryCharge.zero, qwen4] {
            let bridge = EngineV2Bridge(
                engine: FixedCapacityEngine(bytes: capacity), modelId: "m",
                tokenizer: TokenizerHandle(StubBridgeTokenizer()), eosTokenIds: [],
                kvBytesPerToken: Self.kvBytesPerToken, fixedRequestBytes: Self.fixedRequestBytes,
                targetAuxiliaryCharge: charge)
            let now = ContinuousClock.now
            let on = await TruthfulAuxBudget.$override.withValue(true) { await bridge.backendSlotCapacity(now: now) }
            let off = await TruthfulAuxBudget.$override.withValue(false) { await bridge.backendSlotCapacity(now: now) }
            let rows = Int64(on.maxConcurrency)
            #expect(rows > 0 && on.maxConcurrency == off.maxConcurrency)
            #expect(off.kvBytesPerToken == Int64(Self.kvBytesPerToken))
            #expect(off.activeTokenBudgetMax
                    == (Int64(capacity) - rows * Int64(Self.fixedRequestBytes)) / Int64(Self.kvBytesPerToken))
            if charge == .zero {
                #expect(on.kvBytesPerToken == off.kvBytesPerToken)
                #expect(on.activeTokenBudgetMax == off.activeTokenBudgetMax)
                #expect(on.activeTokenBudgetUsed == off.activeTokenBudgetUsed)
            } else {
                let price = Int64(Self.kvBytesPerToken + charge.bytesPerToken)
                #expect(on.kvBytesPerToken == price)
                #expect(on.activeTokenBudgetMax
                        == (Int64(capacity) - rows * Int64(Self.fixedRequestBytes + charge.slackBytes)) / price)
                #expect(on.activeTokenBudgetMax < off.activeTokenBudgetMax / 2)
            }
            await bridge.shutdown()
        }
    }

    @Test func theBudgetSwitchIsOnUnlessSetOffAndIsForwarded() {
        let key = TruthfulAuxBudget.environmentKey
        #expect(key == "DARKBLOOM_TRUTHFUL_AUX_BUDGET")
        #expect(TruthfulAuxBudget.isEnabled([:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!TruthfulAuxBudget.isEnabled([key: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }
}

/// F-b in TESTAUDIT's served error matrix: the frame a could-never-fit
/// refusal sends, both settings.
extension ServedErrorMatrixTests {
    /// The engine's could-never-fit refusal (its figures name the slot's whole
    /// admissible capacity) and the owner's exceeds-idle words: on,
    /// `request_exceeds_node`; off, as before. Code `capacity`, rejection
    /// reason `kv_headroom` and the local API's 503 either way.
    @Test(arguments: [true, false])
    func aCouldNeverFitRefusalIsRequestExceedsNode(_ enabled: Bool) {
        let neverFits = MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(
            "token_budget_exhausted: request requires 28454158336 tokens but only 20508148940 available")
        let exceedsIdle = MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(OwnerMemoryWait.exceedsIdleRefusal)
        for (error, before) in [(neverFits, InferenceErrorReason.requestExceedsNodeBudget),
                                (exceedsIdle, InferenceErrorReason.tokenBudgetExhausted)] {
            let failure = ExceedsNodeReason.$override.withValue(enabled) {
                ProviderLoop.sanitizedInferenceFailure(from: error, phase: .generation)
            }
            #expect(failure.code == .capacity)
            #expect(failure.errorReason == (enabled ? .requestExceedsNode : before), "\(error)")
            #expect(failure.errorReason.flatMap(CapacityRejectionReason.init(errorReason:))
                    == (enabled || before != .tokenBudgetExhausted ? .kvHeadroom : .tokenBudget))
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 503)
        }
    }

    /// Busy refusals, which free as running requests end, keep their reasons.
    @Test func busyRefusalsKeepTheirReasons() {
        for (message, reason) in [
            ("token_budget_exhausted: request requires 4096 tokens " + EngineV2Bridge.sharedKVNoHeadroom,
             InferenceErrorReason.requestExceedsNodeBudget),
            (OwnerMemoryWait.busyRefusal, .tokenBudgetExhausted),
            ("no room", .tokenBudgetExhausted),
            ("token_budget_exhausted: request queue full", .queueFull),
        ] {
            let failure = ExceedsNodeReason.$override.withValue(true) {
                ProviderLoop.sanitizedInferenceFailure(
                    from: MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(message), phase: .generation)
            }
            #expect(failure.code == .capacity && failure.errorReason == reason, "\(message)")
        }
    }

    @Test func theReasonSwitchIsOnUnlessSetOffAndIsForwarded() {
        let key = ExceedsNodeReason.environmentKey
        #expect(key == "DARKBLOOM_EXCEEDS_NODE_REASON")
        #expect(ExceedsNodeReason.isEnabled([:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!ExceedsNodeReason.isEnabled([key: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }
}

/// An engine that only reports a fixed KV capacity.
private final class FixedCapacityEngine: CBv2Engine, @unchecked Sendable {
    let bytes: Int
    init(bytes: Int) { self.bytes = bytes }
    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> { AsyncStream { $0.finish() } }
    func cancel(_ id: CBv2RequestID) {}
    func capacity() -> CBv2CapacitySnapshot {
        CBv2CapacitySnapshot(activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0, kvBytesCapacity: bytes,
                             activeTokens: 0)
    }
    func shutdown() async {}
}
