import Foundation
import Testing

@testable import ProviderCore

private final class OOMTestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var reclaims = 0
    private var cancels = 0
    private var clears = 0
    private var markers: [OOMContainmentMarker] = []
    private var events: [OOMContainmentEvent] = []
    private var journal: [OOMContainmentJournal.Entry] = []

    func noteReclaim() { lock.withLock { reclaims += 1 } }
    func noteCancel() { lock.withLock { cancels += 1 } }
    func noteClear() { lock.withLock { clears += 1 } }
    func noteMarker(_ marker: OOMContainmentMarker) { lock.withLock { markers.append(marker) } }
    func noteEvent(_ event: OOMContainmentEvent) { lock.withLock { events.append(event) } }
    func noteJournal(_ entry: OOMContainmentJournal.Entry) { lock.withLock { journal.append(entry) } }

    var reclaimCount: Int { lock.withLock { reclaims } }
    var cancelCount: Int { lock.withLock { cancels } }
    var clearCount: Int { lock.withLock { clears } }
    var allMarkers: [OOMContainmentMarker] { lock.withLock { markers } }
    var allEvents: [OOMContainmentEvent] { lock.withLock { events } }
    var allJournal: [OOMContainmentJournal.Entry] { lock.withLock { journal } }

    func hooks() -> OOMContainmentHooks {
        OOMContainmentHooks(
            reclaimCache: { [self] in noteReclaim() },
            writeMarker: { [self] marker in noteMarker(marker) },
            clearMarker: { [self] in noteClear() },
            cancelActiveRequests: { [self] in noteCancel() },
            emit: { [self] event, _, _ in noteEvent(event) },
            recordJournal: { [self] entry in noteJournal(entry) })
    }
}

@Suite("Provider OOM containment state machine")
struct OOMContainmentTests {

    private func testPolicy() -> OOMContainmentPolicy {
        OOMContainmentPolicy(
            warningAvailableBytes: 1_000,
            criticalAvailableBytes: 500,
            reclaimIntervalMs: 100,
            recoveryHoldMs: 1_000,
            guardedHoldMs: 2_000,
            containAfterMs: 500,
            shedRetryAfterMs: 300,
            sampleIntervalMs: 100,
            crashloopWindowMs: 600_000,
            crashloopThreshold: 2,
            baseBackoffMs: 5_000,
            maxBackoffMs: 20_000)
    }

    private func sample(
        _ nowMs: Int64,
        availableBytes: UInt64 = 10_000,
        kernelLevel: MemoryPressureLevel = .normal
    ) -> OOMMemorySample {
        OOMMemorySample(
            nowMs: nowMs,
            kernelLevel: kernelLevel,
            availableBytes: availableBytes,
            physicalBytes: 64 * 1024 * 1024 * 1024,
            footprintBytes: 10_000_000,
            mlxActiveBytes: 5_000_000,
            mlxPeakBytes: 8_000_000,
            mlxCacheBytes: 2_000_000)
    }

    @Test func featureResolverDefaultsOnAndHonoursConfigAndEnvironment() {
        let on = ProviderConfig(provider: ProviderSettings(name: "p"))
        let off = ProviderConfig(provider: ProviderSettings(name: "p", oomContainment: false))
        #expect(on.provider.oomContainment)
        #expect(!off.provider.oomContainment)
        #expect(OOMContainment.isEnabled(config: on, environment: [:]))
        #expect(!OOMContainment.isEnabled(config: off, environment: [:]))
        #expect(OOMContainment.isEnabled(config: off, environment: [OOMContainment.environmentKey: "1"]))
        #expect(OOMContainment.isEnabled(config: off, environment: [OOMContainment.environmentKey: " YES "]))
        #expect(!OOMContainment.isEnabled(config: on, environment: [OOMContainment.environmentKey: "0"]))
        #expect(!OOMContainment.isEnabled(config: on, environment: [OOMContainment.environmentKey: "off"]))
        #expect(OOMContainment.isEnabled(config: on, environment: [OOMContainment.environmentKey: "maybe"]))
        #expect(!OOMContainment.isEnabled(config: off, environment: [OOMContainment.environmentKey: "maybe"]))
        #expect(!OOMContainment.isEnabled(config: off, environment: [OOMContainment.environmentKey: "  "]))
    }

    @Test func configDecodeDefaultsOnAndReadsKey() throws {
        let missing = try JSONDecoder().decode(ProviderSettings.self, from: Data(#"{"name":"p"}"#.utf8))
        #expect(missing.oomContainment)
        let disabled = try JSONDecoder().decode(ProviderSettings.self, from: Data(#"{"name":"p","oom_containment":false}"#.utf8))
        #expect(!disabled.oomContainment)
    }

    @Test func betaFeatureRegistryExposesOOMContainmentDefaultOn() {
        guard let feature = BetaFeatures.feature(id: "oom-containment") else {
            Issue.record("oom-containment beta feature missing")
            return
        }
        #expect(feature.id == "oom-containment")
        var config = ProviderConfig(provider: ProviderSettings(name: "p"))
        #expect(feature.isEnabled(in: config))
        feature.apply(false, to: &config)
        #expect(!config.provider.oomContainment)
        #expect(!feature.isEnabled(in: config))
        feature.apply(true, to: &config)
        #expect(config.provider.oomContainment)
    }

    @Test func launchAgentForwardsContainmentEnvironmentValue() {
        let forwarded = LaunchAgent.passthroughEnvironment(from: [OOMContainment.environmentKey: "1"], injected: [])
        #expect(forwarded[OOMContainment.environmentKey] == "1")
        let off = LaunchAgent.passthroughEnvironment(from: [OOMContainment.environmentKey: "0"], injected: [])
        #expect(off[OOMContainment.environmentKey] == "0")
        let empty = LaunchAgent.passthroughEnvironment(from: [OOMContainment.environmentKey: ""], injected: [])
        #expect(empty[OOMContainment.environmentKey] == nil)
    }

    @Test func policySeverityUsesWorseOfKernelAndHeadroom() {
        let policy = testPolicy()
        #expect(policy.severity(kernelLevel: .normal, availableBytes: 10_000) == .nominal)
        #expect(policy.severity(kernelLevel: .normal, availableBytes: 1_000) == .warning)
        #expect(policy.severity(kernelLevel: .warning, availableBytes: 10_000) == .warning)
        #expect(policy.severity(kernelLevel: .normal, availableBytes: 500) == .critical)
        #expect(policy.severity(kernelLevel: .critical, availableBytes: 10_000) == .critical)
        #expect(policy.severity(kernelLevel: .warning, availableBytes: 500) == .critical)
        let mib: UInt64 = 1024 * 1024
        let gib: UInt64 = 1024 * mib
        let small = OOMContainmentPolicy.standard(physicalBytes: 16 * gib)
        #expect(small.warningAvailableBytes == 1 * gib)
        #expect(small.criticalAvailableBytes == 512 * mib)
        #expect(small.normalKernelCriticalAvailableBytes == 512 * mib)
        let mid = OOMContainmentPolicy.standard(physicalBytes: 64 * gib)
        #expect(mid.warningAvailableBytes == 2 * gib)
        #expect(mid.criticalAvailableBytes == 1 * gib)
        #expect(mid.normalKernelCriticalAvailableBytes == 512 * mib)
        let large = OOMContainmentPolicy.standard(physicalBytes: 512 * gib)
        #expect(large.warningAvailableBytes == 4 * gib)
        #expect(large.criticalAvailableBytes == 2 * gib)
        #expect(large.normalKernelCriticalAvailableBytes == 512 * mib)
        #expect(large.warningAvailableBytes > small.warningAvailableBytes)
        #expect(large.criticalAvailableBytes > small.criticalAvailableBytes)
        #expect(large.warningAvailableBytes >= large.criticalAvailableBytes)
        let zero = OOMContainmentPolicy.standard(physicalBytes: 0)
        #expect(zero.warningAvailableBytes >= zero.criticalAvailableBytes)
    }

    @Test func standardPolicyDoesNotFalseShedHealthyMacsNearCapOrOnSamplingFailure() {
        let mib: UInt64 = 1024 * 1024
        let gib: UInt64 = 1024 * mib

        // Healthy Macs near the 90% UnifiedMemoryCap with kernelLevel == .normal
        // stay nominal — no 1 s reclaim thrashing, no shedding, no cancellation.
        for (physical, healthyHeadroom): (UInt64, UInt64) in [
            (16 * gib, 1500 * mib),
            (64 * gib, 4 * gib),
            (128 * gib, 8 * gib),
            (512 * gib, 15 * gib),
        ] {
            let policy = OOMContainmentPolicy.standard(physicalBytes: physical)
            #expect(policy.severity(kernelLevel: .normal, availableBytes: healthyHeadroom) == .nominal)
            // Sampling failure (availableBytes == .max) never false-sheds.
            #expect(policy.severity(kernelLevel: .normal, availableBytes: .max) == .nominal)
            #expect(policy.severity(kernelLevel: .warning, availableBytes: .max) == .warning)
            #expect(policy.severity(kernelLevel: .critical, availableBytes: .max) == .critical)
        }

        // On a 512 GiB Mac, dipping to 1.5 GiB while kernel is still .normal
        // enters .warning (guarded reclaim only), never .critical shedding/cancel.
        let big = OOMContainmentPolicy.standard(physicalBytes: 512 * gib)
        #expect(big.severity(kernelLevel: .normal, availableBytes: 1500 * mib) == .warning)
        // Once kernel confirms .warning at <= 2 GiB, escalate to .critical.
        #expect(big.severity(kernelLevel: .warning, availableBytes: 1500 * mib) == .critical)
        // Genuine emergency floor (<= 512 MiB) still escalates even if kernel stays .normal.
        #expect(big.severity(kernelLevel: .normal, availableBytes: 512 * mib) == .critical)
    }

    @Test func policyStartupBackoffIsExponentialAndCapped() {
        let policy = OOMContainmentPolicy(crashloopWindowMs: 600_000, crashloopThreshold: 2, baseBackoffMs: 5_000, maxBackoffMs: 20_000)
        #expect(policy.startupBackoffMs(recentOOMCount: 0) == 0)
        #expect(policy.startupBackoffMs(recentOOMCount: 1) == 0)
        #expect(policy.startupBackoffMs(recentOOMCount: 2) == 5_000)
        #expect(policy.startupBackoffMs(recentOOMCount: 3) == 10_000)
        #expect(policy.startupBackoffMs(recentOOMCount: 4) == 20_000)
        #expect(policy.startupBackoffMs(recentOOMCount: 9) == 20_000)
    }

    @Test func stateMachineEscalatesContainsRecoversAndHoldsHysteresis() {
        var machine = OOMContainmentStateMachine(policy: testPolicy(), nowMs: 0)
        let nominal = machine.step(sample(0))
        #expect(nominal.state == .nominal)
        #expect(!nominal.reclaimCache && !nominal.writeMarker && !nominal.refuseAdmissions)
        #expect(nominal.events.isEmpty)

        let guarded = machine.step(sample(100, availableBytes: 800))
        #expect(guarded.state == .guarded)
        #expect(guarded.reclaimCache)
        #expect(!guarded.refuseAdmissions)
        #expect(guarded.events == [.enteredGuarded])

        let throttled = machine.step(sample(150, availableBytes: 800))
        #expect(throttled.state == .guarded)
        #expect(!throttled.reclaimCache)

        let reclaimed = machine.step(sample(200, availableBytes: 800))
        #expect(reclaimed.reclaimCache)

        let shedding = machine.step(sample(300, availableBytes: 300))
        #expect(shedding.state == .shedding)
        #expect(shedding.writeMarker)
        #expect(shedding.refuseAdmissions)
        #expect(shedding.retryAfterMs == 300)
        #expect(shedding.events.contains(.enteredShedding))
        #expect(!shedding.cancelActiveRequests)
        #expect(machine.isRefusingAdmissions)

        let beforeContain = machine.step(sample(799, availableBytes: 300))
        #expect(beforeContain.state == .shedding)
        #expect(!beforeContain.cancelActiveRequests)
        #expect(beforeContain.refuseAdmissions)

        let contained = machine.step(sample(800, availableBytes: 300))
        #expect(contained.state == .containing)
        #expect(contained.cancelActiveRequests)
        #expect(contained.writeMarker)
        #expect(contained.events == [.enteredContaining])

        let stillContained = machine.step(sample(900, availableBytes: 300))
        #expect(stillContained.state == .containing)
        #expect(!stillContained.cancelActiveRequests)
        #expect(!stillContained.writeMarker)
        #expect(stillContained.refuseAdmissions)

        let recovering = machine.step(sample(1_000, availableBytes: 10_000))
        #expect(recovering.state == .recovering)
        #expect(recovering.events == [.enteredRecovering])
        #expect(recovering.refuseAdmissions)
        #expect(!recovering.clearMarker)

        let holding = machine.step(sample(1_500, availableBytes: 10_000))
        #expect(holding.state == .recovering)
        #expect(holding.refuseAdmissions)
        #expect(holding.events.isEmpty)

        let calm = machine.step(sample(2_000, availableBytes: 10_000))
        #expect(calm.state == .guarded)
        #expect(calm.clearMarker)
        #expect(!calm.refuseAdmissions)
        #expect(calm.events == [.recoveredGuarded])
        #expect(!machine.isRefusingAdmissions)

        let guardedHold = machine.step(sample(2_500, availableBytes: 10_000))
        #expect(guardedHold.state == .guarded)
        #expect(guardedHold.events.isEmpty)
        let stillBefore = machine.step(sample(3_999, availableBytes: 10_000))
        #expect(stillBefore.state == .guarded)
        let backNominal = machine.step(sample(4_000, availableBytes: 10_000))
        #expect(backNominal.state == .nominal)
        #expect(backNominal.events == [.recoveredNominal])
    }

    @Test func criticalDuringRecoveryReentersSheddingAndResetsContainTimer() {
        var machine = OOMContainmentStateMachine(policy: testPolicy(), nowMs: 0)
        let shedding = machine.step(sample(0, availableBytes: 300))
        #expect(shedding.state == .shedding)
        #expect(shedding.writeMarker)
        let recovering = machine.step(sample(100, availableBytes: 10_000))
        #expect(recovering.state == .recovering)
        let again = machine.step(sample(500, availableBytes: 300))
        #expect(again.state == .shedding)
        #expect(again.writeMarker)
        #expect(again.events == [.enteredShedding])
        let before = machine.step(sample(999, availableBytes: 300))
        #expect(before.state == .shedding)
        #expect(!before.cancelActiveRequests)
        let contained = machine.step(sample(1_000, availableBytes: 300))
        #expect(contained.state == .containing)
        #expect(contained.cancelActiveRequests)
    }

    @Test func warningStillBlocksNominalUntilNominalHoldElapses() {
        var machine = OOMContainmentStateMachine(policy: testPolicy(), nowMs: 0)
        let warning = machine.step(sample(0, availableBytes: 800))
        #expect(warning.state == .guarded)
        let nominal = machine.step(sample(100, availableBytes: 10_000))
        #expect(nominal.state == .guarded)
        #expect(machine.calmSinceMs == 100)
        let warningAgain = machine.step(sample(500, availableBytes: 800))
        #expect(warningAgain.state == .guarded)
        #expect(machine.calmSinceMs == nil)
        let nominalAgain = machine.step(sample(600, availableBytes: 10_000))
        #expect(nominalAgain.state == .guarded)
        #expect(machine.calmSinceMs == 600)
        let held = machine.step(sample(2_599, availableBytes: 10_000))
        #expect(held.state == .guarded)
        let done = machine.step(sample(2_600, availableBytes: 10_000))
        #expect(done.state == .nominal)
        #expect(done.events == [.recoveredNominal])
    }

    @Test func startupBackoffRefusesAdmissionsUntilDeadlineOrCritical() {
        var machine = OOMContainmentStateMachine(policy: testPolicy(), initialBackoffMs: 5_000, nowMs: 1_000)
        #expect(machine.state == .backoff)
        let early = machine.step(sample(1_500))
        #expect(early.state == .backoff)
        #expect(early.refuseAdmissions)
        #expect(early.retryAfterMs == 4_500)
        #expect(early.events.isEmpty)
        let refusal = machine.admissionRefusal(nowMs: 1_500)
        #expect(refusal?.state == .backoff)
        #expect(refusal?.retryAfterMs == 4_500)
        #expect(refusal?.reason == .memory)
        let ended = machine.step(sample(6_000))
        #expect(ended.state == .nominal)
        #expect(!ended.refuseAdmissions)
        #expect(ended.events == [.backoffEnded])
        #expect(machine.admissionRefusal(nowMs: 6_000) == nil)
        #expect(machine.backoffUntilMs == nil)

        var criticalMachine = OOMContainmentStateMachine(policy: testPolicy(), initialBackoffMs: 5_000, nowMs: 0)
        let escalated = criticalMachine.step(sample(100, availableBytes: 300))
        #expect(escalated.state == .shedding)
        #expect(escalated.writeMarker)
        #expect(escalated.events.contains(.enteredShedding))
        #expect(!escalated.events.contains(.backoffEnded))
        #expect(criticalMachine.backoffUntilMs == nil)
    }

    @Test func admissionRefusalMatchesRefusingStatesAndExpiresWithBackoff() {
        var nominal = OOMContainmentStateMachine(policy: testPolicy(), nowMs: 0)
        #expect(nominal.admissionRefusal(nowMs: 0) == nil)
        _ = nominal.step(sample(100, availableBytes: 800))
        #expect(nominal.admissionRefusal(nowMs: 100) == nil)
        _ = nominal.step(sample(200, availableBytes: 300))
        let refusal = nominal.admissionRefusal(nowMs: 200)
        #expect(refusal?.state == .shedding)
        #expect(refusal?.retryAfterMs == 300)
        #expect(refusal?.reason == .memory)
        var backoff = OOMContainmentStateMachine(policy: testPolicy(), initialBackoffMs: 5_000, nowMs: 0)
        #expect(backoff.admissionRefusal(nowMs: 0)?.retryAfterMs == 5_000)
        #expect(backoff.admissionRefusal(nowMs: 5_000) == nil)
    }

    @Test func controllerAppliesLadderOnceAndManagesMarkerLifecycle() {
        let recorder = OOMTestRecorder()
        let controller = OOMContainmentController(policy: testPolicy(), nowMs: 0, hooks: recorder.hooks())
        let nominal = controller.tick(sample(0))
        #expect(nominal.state == .nominal)
        #expect(controller.snapshot().state == .nominal)
        #expect(!controller.snapshot().markerActive)

        let guarded = controller.tick(sample(100, availableBytes: 800))
        #expect(guarded.state == .guarded)
        #expect(recorder.reclaimCount == 1)
        #expect(recorder.allEvents == [.enteredGuarded])

        controller.tick(sample(200, availableBytes: 300))
        #expect(controller.snapshot().state == .shedding)
        #expect(controller.snapshot().markerActive)
        #expect(recorder.allMarkers.count == 1)
        let firstMarker = recorder.allMarkers[0]
        #expect(firstMarker.schemaVersion == OOMContainment.markerSchemaVersion)
        #expect(firstMarker.state == OOMContainmentState.shedding.rawValue)
        #expect(firstMarker.sequence == 1)
        #expect(firstMarker.pid == ProcessInfo.processInfo.processIdentifier)
        #expect(recorder.allJournal.count == 1)

        controller.tick(sample(700, availableBytes: 300))
        #expect(controller.snapshot().state == .containing)
        #expect(recorder.cancelCount == 1)
        #expect(recorder.allMarkers.count == 2)
        #expect(recorder.allMarkers[1].state == OOMContainmentState.containing.rawValue)
        #expect(recorder.allMarkers[1].sequence == 2)
        #expect(recorder.allJournal.count == 2)

        controller.tick(sample(800, availableBytes: 300))
        #expect(recorder.cancelCount == 1)
        #expect(recorder.allMarkers.count == 2)

        controller.tick(sample(900, availableBytes: 10_000))
        #expect(controller.snapshot().state == .recovering)
        #expect(controller.snapshot().markerActive)
        #expect(controller.admissionRefusal(nowMs: 900)?.state == .recovering)

        controller.tick(sample(1_900, availableBytes: 10_000))
        #expect(controller.snapshot().state == .guarded)
        #expect(!controller.snapshot().markerActive)
        #expect(recorder.clearCount == 1)
        #expect(controller.admissionRefusal(nowMs: 1_900) == nil)

        controller.tick(sample(3_900, availableBytes: 10_000))
        #expect(controller.snapshot().state == .nominal)
        #expect(recorder.allEvents.last == .recoveredNominal)
        controller.stop(graceful: true)
        #expect(recorder.clearCount == 1)
    }

    @Test func gracefulStopClearsMarkerButKillLikeStopLeavesIt() {
        let gracefulRecorder = OOMTestRecorder()
        let graceful = OOMContainmentController(policy: testPolicy(), nowMs: 0, hooks: gracefulRecorder.hooks())
        graceful.tick(sample(0, availableBytes: 300))
        #expect(gracefulRecorder.allMarkers.count == 1)
        #expect(graceful.snapshot().markerActive)
        graceful.stop(graceful: true)
        #expect(gracefulRecorder.clearCount == 1)
        #expect(!graceful.snapshot().markerActive)
        graceful.stop(graceful: true)
        #expect(gracefulRecorder.clearCount == 1)

        let killRecorder = OOMTestRecorder()
        let kill = OOMContainmentController(policy: testPolicy(), nowMs: 0, hooks: killRecorder.hooks())
        kill.tick(sample(0, availableBytes: 300))
        kill.stop(graceful: false)
        #expect(killRecorder.clearCount == 0)
        #expect(kill.snapshot().markerActive)
    }
}
