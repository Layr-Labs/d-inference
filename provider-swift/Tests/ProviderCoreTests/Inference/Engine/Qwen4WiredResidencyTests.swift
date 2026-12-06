// Copyright © 2026 Eigen Labs.
// Switch and bridge-lifetime tests; no model graph, no wired memory. The
// heartbeat tests use a host-only engine with a heartbeat far longer than the
// test, so no GPU work is submitted.
import Foundation
import MLX
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

/// `Qwen4WiredResidency`: an opt-in standing residency for Qwen4-35B-A3B
/// slots, held from publication until `shutdown()` with GLM's lifecycle
/// (`GLM5NextWiredResidency`). Tickets here are counting closures on an
/// isolated policy, so the shared production policy is untouched.
@Suite("Qwen4-35B-A3B standing wired residency", .serialized)
struct Qwen4WiredResidencyTests {
    private let key = Qwen4WiredResidency.environmentKey

    @Test("off unless an on word, for Qwen4-35B-A3B only, and forwarded to the job")
    func switchParsingAndForwarding() {
        #expect(key == "DARKBLOOM_QWEN4_WIRED_RESIDENCY")
        for type in ["qwen4_moe", "qwen4_moe_text", " Qwen4_MoE "] {
            #expect(!Qwen4WiredResidency.isEnabled(modelType: type, environment: [:]), "\(type)")
            for on in ["1", "on", " TRUE ", "Yes\n"] {
                #expect(Qwen4WiredResidency.isEnabled(modelType: type, environment: [key: on]),
                    "\(type) \(on.debugDescription)")
            }
            for off in ["", "0", "off", "false", "no", "2", "enabled"] {
                #expect(!Qwen4WiredResidency.isEnabled(modelType: type, environment: [key: off]),
                    "\(type) \(off.debugDescription)")
            }
        }
        // Flash-Next, other models and an unknown type are never covered.
        for type in ["qwen4_exp", "qwen4_exp_text", "qwen3_5_moe", "glm5_next", ""] {
            #expect(!Qwen4WiredResidency.isEnabled(modelType: type, environment: [key: "1"]), "\(type)")
        }
        #expect(!Qwen4WiredResidency.isEnabled(modelType: nil, environment: [key: "1"]))
        // The GLM and MiMo switches neither enable nor roll back this one.
        #expect(!Qwen4WiredResidency.isEnabled(modelType: "qwen4_moe",
            environment: [GLM5NextWiredResidency.environmentFlag: "1"]))
        #expect(Qwen4WiredResidency.isEnabled(modelType: "qwen4_moe",
            environment: [key: "1", GLM5NextWiredResidency.environmentFlag: "0",
                MiMoV26WiredResidency.environmentFlag: "0"]))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    @Test("the heartbeat defaults to 1 s, 0 is off, and other values are clamped to 100...1200 ms")
    func heartbeatIntervalParsing() {
        let key = Qwen4WiredResidency.heartbeatEnvironmentKey
        #expect(key == "DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS")
        #expect(Qwen4WiredResidency.heartbeatInterval(environment: [:]) == .milliseconds(1000))
        #expect(Qwen4WiredResidency.heartbeatInterval(environment: [key: "0"]) == nil)
        #expect(Qwen4WiredResidency.heartbeatInterval(environment: [key: " 0 "]) == nil)
        #expect(Qwen4WiredResidency.heartbeatInterval(environment: [key: "750"]) == .milliseconds(750))
        #expect(Qwen4WiredResidency.heartbeatInterval(environment: [key: "50"]) == .milliseconds(100))
        #expect(Qwen4WiredResidency.heartbeatInterval(environment: [key: "1500"]) == .milliseconds(1200))
        #expect(Qwen4WiredResidency.heartbeatInterval(environment: [key: "-5"]) == .milliseconds(100))
        for garbage in ["", "off", "1s", "1.5"] {
            #expect(Qwen4WiredResidency.heartbeatInterval(environment: [key: garbage]) == .milliseconds(1000),
                "\(garbage.debugDescription)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    @Test("nothing is prepared when off or without a KV budget")
    func preparesNothingWhenOff() {
        let budget = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0)
        #expect(Qwen4WiredResidency.prepare(modelType: "qwen4_moe", budget: budget, environment: [:]) == nil)
        #expect(Qwen4WiredResidency.prepare(
            modelType: "qwen4_exp", budget: budget, environment: [key: "1"]) == nil)
        #expect(Qwen4WiredResidency.prepare(
            modelType: "qwen4_moe", budget: nil, environment: [key: "1"]) == nil)
    }

    private final class Ticket: @unchecked Sendable {
        let lock = NSLock()
        var starts = 0, ends = 0
    }

    private func makeResidency(
        policy: MiMoV26WiredResidency.Policy, ticket: Ticket, startSucceeds: Bool = true,
        endSucceeds: Bool = true
    ) -> GLM5NextWiredResidency {
        GLM5NextWiredResidency(
            policy: policy, policyEntry: UUID(), ceiling: { 1 },
            startTicket: {
                ticket.lock.withLock { ticket.starts += 1 }
                return startSucceeds
            },
            endTicket: {
                ticket.lock.withLock { ticket.ends += 1 }
                return endSucceeds
            })
    }

    private func makeBridge() -> EngineV2Bridge {
        EngineV2Bridge(engine: PrefillScriptEngine(), modelId: "qwen4-a3b-wired",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
            prefillDeadlineMode: .enforce, calibrationPosturePermitsWork: { true })
    }

    @Test("held from adoption, released once at shutdown")
    func heldUntilShutdown() async {
        let policy = MiMoV26WiredResidency.Policy()
        let ticket = Ticket()
        let bridge = makeBridge()
        let phase = await bridge.adoptQwen4WiredResidency(makeResidency(policy: policy, ticket: ticket))
        #expect(phase == .held)
        #expect(ticket.starts == 1 && ticket.ends == 0 && policy.registeredCount == 1)

        // A second adoption is ignored; its unstarted handle drops its entry.
        do {
            let second = Ticket()
            let ignored = await bridge.adoptQwen4WiredResidency(
                makeResidency(policy: policy, ticket: second))
            #expect(ignored == .prepared && second.starts == 0)
        }
        #expect(policy.registeredCount == 1)

        await bridge.shutdown()
        #expect(ticket.ends == 1 && policy.registeredCount == 0)
        #expect(await bridge.qwen4WiredResidency == nil)
        await bridge.shutdown()
        #expect(ticket.starts == 1 && ticket.ends == 1)
    }

    @Test("a slot without the residency shuts down as before")
    func noResidencyNoTicket() async {
        let bridge = makeBridge()
        #expect(await bridge.qwen4WiredResidency == nil)
        await bridge.shutdown()
        #expect(await bridge.qwen4WiredResidency == nil)
    }

    @Test("start and end faults keep the ticket owned, never re-ended")
    func faultsRetainTheTicket() async {
        let policy = MiMoV26WiredResidency.Policy()
        let refusedTicket = Ticket()
        let refused = makeBridge()
        let phase = await refused.adoptQwen4WiredResidency(
            makeResidency(policy: policy, ticket: refusedTicket, startSucceeds: false))
        #expect(phase == .retainedFault)
        await refused.shutdown()
        #expect(refusedTicket.ends == 0 && policy.registeredCount == 1)
        #expect(await refused.qwen4WiredResidency?.currentPhase == .retainedFault)

        let endFaultTicket = Ticket()
        let endFault = makeBridge()
        _ = await endFault.adoptQwen4WiredResidency(
            makeResidency(policy: policy, ticket: endFaultTicket, endSucceeds: false))
        await endFault.shutdown()
        await endFault.shutdown()
        #expect(endFaultTicket.ends == 1)
        #expect(await endFault.qwen4WiredResidency?.currentPhase == .retainedFault)
        #expect(policy.registeredCount == 2)
    }

    /// The engine's idle heartbeat interval, read on its queue (after any
    /// queued `setIdleResidencyHeartbeat`).
    private func engineHeartbeatNanos(_ engine: EngineV2) -> UInt64 {
        let loop = engine.loopForTesting
        return loop.onEngineQueueSync { loop.idleHeartbeatNanos }
    }

    private func makeEngineBridge() -> (EngineV2Bridge, EngineV2) {
        let kinds = [CBv2LayerKind(attention: .full, headDim: 64, valueHeadDim: 32, kvHeads: 1, queryHeads: 1)]
        let engine = EngineV2(model: HeartbeatNeverForwardModel(), layerKinds: kinds,
            backend: CBv2ContiguousKVBackend(config: .init(bytesCapacity: 1 << 20, kvDType: .float32)),
            cacheProvider: CBv2LayerCacheBank(layerKinds: kinds))
        let bridge = EngineV2Bridge(engine: engine, modelId: "qwen4-a3b-wired",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
            prefillDeadlineMode: .enforce, calibrationPosturePermitsWork: { true })
        return (bridge, engine)
    }

    @Test("a held ticket starts the engine's idle heartbeat, and shutdown stops it first")
    func heartbeatFollowsTheHeldTicket() async {
        let policy = MiMoV26WiredResidency.Policy()
        let ticket = Ticket()
        let (bridge, engine) = makeEngineBridge()
        #expect(engineHeartbeatNanos(engine) == 0)
        let phase = await bridge.adoptQwen4WiredResidency(
            makeResidency(policy: policy, ticket: ticket), heartbeat: .milliseconds(1000))
        #expect(phase == .held)
        #expect(await bridge.qwen4ResidencyHeartbeat == .milliseconds(1000))
        #expect(engineHeartbeatNanos(engine) == 1_000_000_000)

        await bridge.shutdown()
        #expect(await bridge.qwen4ResidencyHeartbeat == nil)
        #expect(engineHeartbeatNanos(engine) == 0)
        #expect(ticket.ends == 1)
    }

    @Test("no heartbeat when it is off or the ticket is not held")
    func noHeartbeatWithoutHeldTicket() async {
        let policy = MiMoV26WiredResidency.Policy()
        let (off, offEngine) = makeEngineBridge()
        #expect(await off.adoptQwen4WiredResidency(
            makeResidency(policy: policy, ticket: Ticket()), heartbeat: nil) == .held)
        #expect(await off.qwen4ResidencyHeartbeat == nil)
        #expect(engineHeartbeatNanos(offEngine) == 0)
        await off.shutdown()

        let (refused, refusedEngine) = makeEngineBridge()
        #expect(await refused.adoptQwen4WiredResidency(
            makeResidency(policy: policy, ticket: Ticket(), startSucceeds: false),
            heartbeat: .milliseconds(1000)) == .retainedFault)
        #expect(await refused.qwen4ResidencyHeartbeat == nil)
        #expect(engineHeartbeatNanos(refusedEngine) == 0)
        await refused.shutdown()
    }
}

private final class HeartbeatNeverForwardModel: CBv2SteppableModel {
    func forward(tokens: MLXArray, caches: [CBv2AttendingLayerCache]) -> MLXArray {
        preconditionFailure("an idle engine never builds a model graph")
    }
}
