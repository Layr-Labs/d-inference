// Copyright © 2026 Eigen Labs.

import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import ProviderCore

/// OPEN #13: a request that fits the listed window but not this Mac's
/// admission. F-a (`TruthfulAuxBudget`): the heartbeat's token budget prices
/// what the engine's admission charges beside K/V (Qwen4's QSA indexer
/// envelope and its inline MTP state, charged together), so the
/// coordinator's budget gate stops routing such requests here. F-b
/// (`ExceedsNodeReason`): when one still arrives, the could-never-fit refusal
/// reads `request_exceeds_node`.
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
    /// Its inline MTP drafter's request state (`Qwen4ExpInlineMTPAssistant`):
    /// 18,780 B per token in 256-token steps plus 5 chained draft tokens, with
    /// no declared allocation geometry.
    static let mtpBytesPerToken = 18_780
    static let mtpGranularity = 256
    static let mtpPadding = 5
    /// What the engine charges for it beside target buffers
    /// (`CBv2TargetAuxiliaryAdmission.apply`): a one-byte partitioned envelope.
    static let mtpEnvelope = CBv2AuxiliaryAllocationSpec(
        bytesPerToken: 1, allocationCount: mtpBytesPerToken, tokenGranularity: mtpGranularity,
        tokenPadding: mtpPadding, partitioned: true)
    /// Its 10 QSA layers' K/V: 2 KV heads × 256, bf16.
    static let qwen4Kinds = (0 ..< 10).map { _ in
        CBv2LayerKind(attention: .full, headDim: 256, kvHeads: 2, queryHeads: 16)
    }
    static let kvBytesPerToken = 10 * 2 * 2 * 256 * 2
    /// Three live GDN generations (30 layers of 32 × 128 × 128 fp32 state, about 64 MiB).
    static let fixedRequestBytes = 3 * (64 << 20)
    /// The bridge's own figures (`EngineV2SlotFactory`): K/V + MTP state per
    /// token; fixed bytes + the MTP state's rounding per request
    /// (`maximumRequestOverheadBytes`).
    static let bridgeBytesPerToken = kvBytesPerToken + mtpBytesPerToken
    static let bridgeRequestOverhead = fixedRequestBytes + mtpBytesPerToken * (mtpGranularity - 1 + mtpPadding)

    static func qwen4Charge(_ policy: AllocationFootprintPolicy) -> TargetAuxiliaryCharge? {
        TargetAuxiliaryCharge(
            targetSpecs: qwen4Specs, drafterBytesPerToken: mtpBytesPerToken,
            drafterTokenGranularity: mtpGranularity, drafterTokenPadding: mtpPadding,
            drafterSpecs: nil, boundedDrafter: false, policy: policy)
    }

    /// The engine's admission config for Qwen4 with MTP on, as
    /// `CBv2TargetAuxiliaryAdmission.apply` leaves it: one linear rate (target
    /// + drafter), no shared stride, and one projection over both.
    static func qwen4AdmissionConfig(_ policy: AllocationFootprintPolicy, auxiliary: Bool = true) throws
        -> AdmissionV2.Config
    {
        let targetRate = 10 * (512 + 24 + 128) * 8
        var config = AdmissionV2.Config(
            watermarkFraction: 0, elementBytes: 2, layerElementBytes: nil,
            fixedBytesPerRequest: fixedRequestBytes,
            auxiliaryBytesPerToken: auxiliary ? targetRate + mtpBytesPerToken : 0)
        if auxiliary {
            config.auxiliaryAllocationProjection = try #require(
                CBv2AuxiliaryAllocationProjection(policy: policy, buffers: qwen4Specs + [mtpEnvelope]))
        }
        return config
    }

    // MARK: - F-a: the heartbeat's token budget

    /// The charge is exactly the rate the engine's ledger charges Qwen4 beside
    /// K/V and the bridge's MTP price: never below it, never above it by more
    /// than the slack. Under Metal's 16 KiB pages a partitioned byte may take
    /// 4, so the MTP state costs 4x its 18,780 B/token.
    @Test func qwen4sChargeIsTheEnginesAuxiliaryRate() throws {
        let policy = try #require(Memory.allocationFootprintPolicy())
        let extra = try #require(policy.maximumExtraBytes)
        let unit = try #require(TargetAuxiliaryCharge.maximumBytesPerUnit(1, policy: policy))
        if extra == 16_383 + 2 * 16_384 - 1 { #expect(unit == 4) }
        let charge = try #require(Self.qwen4Charge(policy))
        #expect(charge.bytesPerToken == 53_120 + (unit - 1) * Self.mtpBytesPerToken)
        #expect(charge.slackBytes == 10 * 8 * ((8192 + 8191) * (512 + 24 + 128) + 3 * extra)
                + (Self.mtpPadding + Self.mtpGranularity - 1) * unit * Self.mtpBytesPerToken)
        #expect(charge.bytes(forTokens: 0) == 0)
        #expect(charge.bytes(forTokens: 1_000) == 1_000 * charge.bytesPerToken + charge.slackBytes)

        let charged = AdmissionV2(layerKinds: Self.qwen4Kinds, bytesCapacity: 1 << 50,
                                  config: try Self.qwen4AdmissionConfig(policy))
        let bare = AdmissionV2(layerKinds: Self.qwen4Kinds, bytesCapacity: 1 << 50,
                               config: try Self.qwen4AdmissionConfig(policy, auxiliary: false))
        let rate = charge.bytesPerToken + Self.mtpBytesPerToken
        for tokens in [1, 255, 256, 8_191, 8_192, 100_000, 131_072, 1_000_000] {
            let auxiliary = charged.allocatedBytes(forTokens: tokens) - bare.allocatedBytes(forTokens: tokens)
            #expect(auxiliary >= rate * tokens && auxiliary <= rate * tokens + charge.slackBytes,
                    "\(tokens) tokens: engine \(auxiliary), rate \(rate), slack \(charge.slackBytes)")
        }
    }

    @Test func aChargeIsKnownOnlyWhereTheEnginesIs() throws {
        let policy = try #require(Memory.allocationFootprintPolicy())
        func charge(target: [CBv2AuxiliaryAllocationSpec] = Self.qwen4Specs, drafter: Int = Self.mtpBytesPerToken,
                    specs: [CBv2AuxiliaryAllocationSpec]? = nil, bounded: Bool = false,
                    policy: AllocationFootprintPolicy?) -> TargetAuxiliaryCharge? {
            TargetAuxiliaryCharge(targetSpecs: target, drafterBytesPerToken: drafter,
                                  drafterTokenGranularity: Self.mtpGranularity, drafterTokenPadding: Self.mtpPadding,
                                  drafterSpecs: specs, boundedDrafter: bounded, policy: policy)
        }
        // No target buffers: the engine adds nothing, whatever else.
        #expect(charge(target: [], policy: nil) == .zero)
        #expect(charge(target: [], bounded: true, policy: policy) == .zero)
        // Unknown allocator, a bounded drafter, an invalid spec: the bridge's own price.
        #expect(charge(policy: nil) == nil)
        #expect(charge(bounded: true, policy: policy) == nil)
        #expect(charge(target: [CBv2AuxiliaryAllocationSpec(bytesPerToken: 0)], policy: policy) == nil)
        // MTP off: the target's buffers alone.
        #expect(charge(drafter: 0, policy: policy)?.bytesPerToken == 53_120)
        // A drafter that declares its geometry is charged by it, not the envelope.
        let declared = [CBv2AuxiliaryAllocationSpec(bytesPerToken: Self.mtpBytesPerToken,
                                                    tokenGranularity: Self.mtpGranularity)]
        #expect(charge(specs: declared, policy: policy)?.bytesPerToken == 53_120)
    }

    /// Against the SDK's own ledger as the engine configures it for Qwen4 with
    /// MTP on and this Mac's allocator policy, at the 64/96/128/192 GB
    /// budgets: the reported budget is admitted and never above the
    /// admit/refuse boundary of one request. With one free row it falls short
    /// of it by less than one 8,192-token block; each other free row holds
    /// back its fixed state, as before. Off, the bridge's own price reported
    /// over 3 times what admission takes.
    @Test(arguments: [19.1, 47.9, 76.7, 134.3], [1, 8])
    func theHeartbeatBudgetIsAdmissionsBoundary(budgetGiB: Double, rows: Int) throws {
        let policy = try #require(Memory.allocationFootprintPolicy())
        let charge = try #require(Self.qwen4Charge(policy))
        let admission = AdmissionV2(layerKinds: Self.qwen4Kinds, bytesCapacity: Int(budgetGiB * Double(1 << 30)),
                                    config: try Self.qwen4AdmissionConfig(policy))
        let admissible = admission.admissibleBytesCapacity
        func admits(_ tokens: Int) -> Bool { admission.allocatedBytes(forTokens: tokens) <= admissible }
        var low = 0, high = 16 << 20
        while low < high {
            let middle = (low + high + 1) / 2
            if admits(middle) { low = middle } else { high = middle - 1 }
        }
        let boundary = low
        let price = Self.bridgeBytesPerToken + charge.bytesPerToken
        let reported = Int(EngineV2Bridge.heartbeatTokenBudgetMax(
            capacityBytes: admissible, prospectiveRequests: rows, requestOverheadBytes: Self.bridgeRequestOverhead,
            nextRequestSlackBytes: charge.slackBytes, bytesPerToken: price, servingConcurrency: rows))
        #expect(reported > 0 && admits(reported), "\(budgetGiB) GiB × \(rows): reported \(reported)")
        #expect(reported <= boundary, "\(budgetGiB) GiB × \(rows): reported \(reported), boundary \(boundary)")
        // Admission charges at least the fixed bytes and the price per token.
        let shortfall = (charge.slackBytes + rows * Self.bridgeRequestOverhead - Self.fixedRequestBytes + price - 1)
            / price + 1
        #expect(boundary - reported <= shortfall,
                "\(budgetGiB) GiB × \(rows): reported \(reported), boundary \(boundary)")
        if rows == 1 {
            #expect(boundary - reported < 8_192, "\(budgetGiB) GiB: reported \(reported), boundary \(boundary)")
        }
        let before = Int(EngineV2Bridge.heartbeatTokenBudgetMax(
            capacityBytes: admissible, prospectiveRequests: rows, requestOverheadBytes: Self.bridgeRequestOverhead,
            bytesPerToken: Self.bridgeBytesPerToken, servingConcurrency: rows))
        #expect(before > 3 * boundary && !admits(before),
                "\(budgetGiB) GiB × \(rows): before \(before), boundary \(boundary)")
    }

    /// A bridge whose model declares no target auxiliary buffers reports
    /// exactly what it did, the switch on or off; Qwen4's are priced on, the
    /// slack held back once for the next request.
    @Test func theHeartbeatPricesTargetBuffersOnlyWhereTheModelHasThem() async throws {
        let capacity = 20 << 30
        let qwen4 = TargetAuxiliaryCharge(bytesPerToken: 109_460, slackBytes: 901_592_160)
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
                        == (Int64(capacity) - rows * Int64(Self.fixedRequestBytes) - Int64(charge.slackBytes)) / price)
                #expect(on.activeTokenBudgetMax < off.activeTokenBudgetMax / 4)
            }
            await bridge.shutdown()
        }
    }

    // MARK: - Inkling 2: a drafter without target buffers

    /// Inkling 2 Mini's DSpark state per token: three layers' K/V (8 heads x
    /// 128, bf16) and one queued feature row (9,216, bf16), 8 tokens of
    /// padding, no declared geometry.
    static let sparkBytesPerToken = 3 * 4_096 + 18_432
    static let sparkPadding = 8
    static let inklingKVBytesPerToken = 32_768

    static func inklingCharge(_ policy: AllocationFootprintPolicy, prices: Bool = true,
                              specs: [CBv2AuxiliaryAllocationSpec]? = nil, padding: Int = sparkPadding,
                              rate: Int = sparkBytesPerToken) -> TargetAuxiliaryCharge? {
        TargetAuxiliaryCharge(
            targetSpecs: [], drafterBytesPerToken: rate, drafterTokenGranularity: mtpGranularity,
            drafterTokenPadding: padding, drafterSpecs: specs, boundedDrafter: false,
            pricesLoneDrafter: prices, policy: policy)
    }

    /// The reported price is the engine's: 32,768 of K/V and the drafter's
    /// 30,720 four times over. Off, the charge is zero, as before.
    @Test func inklingsReportCarriesTheEnginesDrafterRate() throws {
        let policy = try #require(Memory.allocationFootprintPolicy())
        #expect(Self.inklingCharge(policy, prices: false) == .zero)
        let charge = try #require(Self.inklingCharge(policy))
        let unit = try #require(TargetAuxiliaryCharge.maximumBytesPerUnit(1, policy: policy))
        #expect(charge.bytesPerToken == (unit - 1) * Self.sparkBytesPerToken)
        if unit == 4 {
            #expect(Self.inklingKVBytesPerToken + Self.sparkBytesPerToken + charge.bytesPerToken == 155_648)
        }
        // The engine's ledger with the same envelope, and without.
        let envelope = CBv2AuxiliaryAllocationSpec(
            bytesPerToken: 1, allocationCount: Self.sparkBytesPerToken, tokenGranularity: Self.mtpGranularity,
            tokenPadding: Self.sparkPadding, partitioned: true)
        func ledger(_ auxiliary: Bool) throws -> AdmissionV2 {
            var config = AdmissionV2.Config(
                watermarkFraction: 0, elementBytes: 2, layerElementBytes: nil, fixedBytesPerRequest: 0,
                auxiliaryBytesPerToken: auxiliary ? Self.sparkBytesPerToken : 0)
            if auxiliary {
                config.auxiliaryAllocationProjection = try #require(
                    CBv2AuxiliaryAllocationProjection(policy: policy, buffers: [envelope]))
            }
            return AdmissionV2(layerKinds: Self.qwen4Kinds, bytesCapacity: 1 << 50, config: config)
        }
        let charged = try ledger(true)
        let bare = try ledger(false)
        let overhead = Self.sparkBytesPerToken * (Self.mtpGranularity - 1 + Self.sparkPadding)
        for tokens in [1, 248, 249, 4_096, 5_930, 71_036, 131_072] {
            let bytes = charged.allocatedBytes(forTokens: tokens) - bare.allocatedBytes(forTokens: tokens)
            let reported = (charge.bytesPerToken + Self.sparkBytesPerToken) * tokens + charge.slackBytes + overhead
            #expect(bytes <= reported && bytes > reported - (charge.bytesPerToken + Self.sparkBytesPerToken) * 512,
                    "\(tokens) tokens: engine \(bytes), reported \(reported)")
        }
        // No drafter: nothing to add.
        #expect(Self.inklingCharge(policy, rate: 0) == .zero)
    }

    /// A drafter that declares its geometry is priced by it: the bridge's own
    /// rate and overhead already hold it, so only the allocation's rounding is
    /// left, not its padding a second time.
    @Test func aDeclaredLoneDrafterIsNotHeldBackTwice() throws {
        let policy = try #require(Memory.allocationFootprintPolicy())
        let extra = try #require(policy.maximumExtraBytes)
        let spec = CBv2AuxiliaryAllocationSpec(
            bytesPerToken: 16_640, tokenGranularity: Self.mtpGranularity, tokenPadding: 18_161)
        let charge = try #require(Self.inklingCharge(policy, specs: [spec], padding: 18_161, rate: 16_640))
        #expect(charge == TargetAuxiliaryCharge(bytesPerToken: 0, slackBytes: extra))
    }

    @Test func inklingsSwitchIsOffUnlessSetAndInklingOnly() {
        let key = TruthfulAuxBudget.inklingEnvironmentKey
        #expect(key == "DARKBLOOM_INKLING_TRUTHFUL_BUDGET")
        func covers(_ type: String?, _ value: String?) -> Bool {
            TruthfulAuxBudget.coversLoneDrafter(modelType: type, environment: value.map { [key: $0] } ?? [:])
        }
        for on in ["1", "true", " ON ", "yes"] { #expect(covers("inkling2_loop", on), "\(on)") }
        for off in [nil, "", "0", "false", "2"] { #expect(!covers("inkling2_loop", off), "\(off ?? "unset")") }
        for type in [nil, "qwen4_moe", "qwen4_moe_text", "gemma4", "gpt_oss"] { #expect(!covers(type, "1")) }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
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
                ProviderLoop.sanitizedInferenceFailure(from: error, phase: .generation, qwen4MoE: true)
            }
            #expect(failure.code == .capacity)
            #expect(failure.errorReason == (enabled ? .requestExceedsNode : before), "\(error)")
            #expect(failure.errorReason.flatMap(CapacityRejectionReason.init(errorReason:))
                    == (enabled || before != .tokenBudgetExhausted ? .kvHeadroom : .tokenBudget))
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 503)
        }
    }

    /// F-b is Qwen4-35B-A3B's only (`ExceedsNodeReason.applies`): on any other
    /// model the same could-never-fit refusal keeps the reason it had before.
    @Test func theCouldNeverFitReasonIsQwen4Only() {
        #expect(ExceedsNodeReason.applies(toModelType: "qwen4_moe"))
        #expect(ExceedsNodeReason.applies(toModelType: " Qwen4_MoE_Text "))
        for other in [nil, "qwen4_exp", "glm5_next", "nemotron_h", "gemma4", "qwen3_5_moe", "gpt_oss"] {
            #expect(!ExceedsNodeReason.applies(toModelType: other), "\(other ?? "nil")")
        }
        let neverFits = MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(
            "token_budget_exhausted: request requires 28454158336 tokens but only 20508148940 available")
        let exceedsIdle = MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(OwnerMemoryWait.exceedsIdleRefusal)
        for (error, before) in [(neverFits, InferenceErrorReason.requestExceedsNodeBudget),
                                (exceedsIdle, InferenceErrorReason.tokenBudgetExhausted)] {
            let (qwen4, other) = ExceedsNodeReason.$override.withValue(true) {
                (ProviderLoop.sanitizedInferenceFailure(from: error, phase: .generation, qwen4MoE: true),
                 ProviderLoop.sanitizedInferenceFailure(from: error, phase: .generation, qwen4MoE: false))
            }
            #expect(qwen4.errorReason == .requestExceedsNode, "\(error)")
            #expect(other.errorReason == before, "\(error)")
            #expect(qwen4.code == .capacity && other.code == .capacity, "\(error)")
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
                    from: MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(message), phase: .generation,
                    qwen4MoE: true)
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
