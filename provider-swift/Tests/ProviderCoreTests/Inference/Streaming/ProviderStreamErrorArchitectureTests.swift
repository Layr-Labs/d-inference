// Copyright © 2026 Eigen Labs.

import Dispatch
import Foundation
import Testing

@testable import ProviderCore

private typealias Arch = ProviderStreamErrorArchitecture

private struct FakeError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    var errorDescription: String? { description }
}

private func makeFailure(
    code: InferenceFailureCode,
    statusCode: UInt16 = 499,
    errorReason: InferenceErrorReason? = nil,
    terminalCause: InferenceTerminalCause? = nil
) -> InferenceFailure {
    InferenceFailure(
        code: code, statusCode: statusCode, errorReason: errorReason, terminalCause: terminalCause)
}

@Suite("Provider stream error architecture switch and wire parity")
struct ProviderStreamErrorArchitectureSwitchTests {
    @Test func switchIsDefaultOffAndOnlyAnOnWordEnablesIt() {
        #expect(Arch.environmentKey == "DARKBLOOM_STREAM_ERROR_ARCH_V2")
        #expect(!Arch.enabled(in: [:]))
        for value in ["", " ", "0", "off", "false", "no", " OFF ", "disabled", "2"] {
            #expect(!Arch.enabled(in: [Arch.environmentKey: value]), "value \(value)")
        }
        for value in ["1", "true", "yes", "on", " ON ", "\ttrue\n", "Yes"] {
            #expect(Arch.enabled(in: [Arch.environmentKey: value]), "value \(value)")
        }
        #expect(!Arch.enabled)
        let on = Arch.$override.withValue(true) { Arch.enabled }
        let off = Arch.$override.withValue(false) { Arch.enabled }
        let inherited = Arch.$override.withValue(nil) { Arch.enabled }
        #expect(on)
        #expect(!off)
        #expect(!inherited)
    }

    @Test func launchAgentForwardsExactSwitchValue() {
        for value in ["0", "1", "off", " ON "] {
            let forwarded = LaunchAgent.passthroughEnvironment(
                from: [Arch.environmentKey: value], injected: [], qwen4ResidencyProjected: false)[Arch.environmentKey]
            #expect(forwarded == value, "value \(value)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Arch.environmentKey))
    }

    @Test func switchOnProducesTheSameWireFailureAsTheParentOffPath() {
        let usage = UsageInfo(promptTokens: 5, completionTokens: 0)
        let rows: [(String, Error, InferenceFailurePhase, InferenceErrorReason?)] = [
            ("queue full", MultiModelBatchSchedulerEngineError.queueFull("queue full"), .streamStart, nil),
            ("token budget", MultiModelBatchSchedulerEngineError.tokenBudgetExhausted("no room"), .streamStart, nil),
            ("context window estimate", MultiModelBatchSchedulerEngineError.tokenBudgetExhausted("request exceeds the model context window"), .streamStart, nil),
            ("deadline unreachable", PreContentDeadlineFailure.deadlineUnreachable, .streamStart, nil),
            ("admission timeout", MultiModelBatchSchedulerEngineError.platformTerminal(cause: .admissionTimeout, message: "admission_timeout: x", attemptUsage: usage), .streamStart, nil),
            ("safety deadline", MultiModelBatchSchedulerEngineError.platformTerminal(cause: .safetyDeadline, message: "safety_deadline: x", attemptUsage: usage), .generation, nil),
            ("backpressure timeout", MultiModelBatchSchedulerEngineError.platformTerminal(cause: .backpressureTimeout, message: "backpressure_timeout: x", attemptUsage: usage), .generation, nil),
            ("prefill stall", MultiModelBatchSchedulerEngineError.platformTerminal(cause: .prefillStall, message: "prefill_stall: x", attemptUsage: usage), .generation, nil),
            ("decode stall", MultiModelBatchSchedulerEngineError.platformTerminal(cause: .decodeStall, message: "decode_stall: x", attemptUsage: usage), .generation, nil),
            ("watchdog", MultiModelBatchSchedulerEngineError.platformTerminal(cause: .watchdog, message: "watchdog: x", attemptUsage: usage), .generation, nil),
            ("engine terminal", MultiModelBatchSchedulerEngineError.platformTerminal(cause: .engineError, message: "engine_error: x", attemptUsage: usage), .generation, nil),
            ("cancelled terminal", MultiModelBatchSchedulerEngineError.platformTerminal(cause: .cancelled, message: "cancelled: x", attemptUsage: usage), .generation, nil),
            ("engine failure", MultiModelBatchSchedulerEngineError.generationFailed("engine fault"), .generation, nil),
            ("stream teardown", MultiModelBatchSchedulerEngineError.generationFailed("request stream closed by engine teardown"), .generation, nil),
            ("client cancel", CancellationError(), .streamStart, nil),
            ("client cancel generation", CancellationError(), .generation, nil),
            ("tool choice", MultiModelBatchSchedulerEngineError.toolChoiceViolation("model emitted an undeclared tool call"), .generation, nil),
            ("media unsupported", MultiModelBatchSchedulerEngineError.mediaUnsupportedByModel("text"), .request, nil),
            ("multimodal rejected", MultiModelBatchSchedulerEngineError.multimodalRejected("multimodal_rejected: input_audio is not supported"), .request, nil),
            ("advertised context", MultiModelBatchSchedulerEngineError.advertisedContextExceeded, .request, nil),
            ("model not loaded", MultiModelBatchSchedulerEngineError.modelNotLoaded("m"), .modelLoad, nil),
            ("no loaded tokenizer", MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization, .modelLoad, nil),
            ("distributed context", MultiModelBatchSchedulerEngineError.distributedRequestRefused(.contextLengthExceeded, message: "x"), .generation, nil),
            ("template jinja", FakeError(description: "TemplateException: bad"), .streamStart, .jinjaTemplate),
            ("template channel tags", FakeError(description: "containing <|channel|> tags"), .streamStart, .jinjaChannelTags),
            ("template null bridge", FakeError(description: "Cannot convert value of type X to Jinja Value"), .streamStart, .jinjaNullBridge),
            ("unclassifiable request", FakeError(description: "boom"), .request, nil),
            ("unclassifiable stream start", FakeError(description: "boom"), .streamStart, nil),
            ("unclassifiable generation", FakeError(description: "boom"), .generation, nil),
            ("draining", MultiModelBatchSchedulerEngineError.queueFull("queue full"), .streamStart, .draining),
        ]
        for (name, error, phase, reason) in rows {
            let off = Arch.$override.withValue(false) {
                ProviderLoop.sanitizedInferenceFailure(from: error, phase: phase, errorReason: reason)
            }
            let on = Arch.$override.withValue(true) {
                ProviderLoop.sanitizedInferenceFailure(from: error, phase: phase, errorReason: reason)
            }
            #expect(on == off, "wire failure changed for \(name)")
        }
    }

    @Test func switchOffKeepsParentContextRefusalBehaviorAndSwitchOnMatchesIt() {
        let oneMac = MultiModelBatchSchedulerEngineError.promptExceedsContext(
            DistributedRequestRefusal.contextLengthExceededMessage(contextTokens: 8192))
        for enabled in [false, true] {
            let onPair = ContextRefusalAsPair.$override.withValue(true) {
                Arch.$override.withValue(enabled) {
                    ProviderLoop.sanitizedInferenceFailure(from: oneMac, phase: .generation)
                }
            }
            #expect(onPair.code == .capacity && onPair.errorReason == .requestExceedsContext)
            let offPair = ContextRefusalAsPair.$override.withValue(false) {
                Arch.$override.withValue(enabled) {
                    ProviderLoop.sanitizedInferenceFailure(from: oneMac, phase: .generation)
                }
            }
            #expect(offPair.code == .invalidRequest && offPair.errorReason == .clientError)
        }
    }
}

@Suite("Provider stream error taxonomy")
struct ProviderStreamErrorTaxonomyTests {
    @Test func queueFullIsRetryableOnlyBeforeOutputAndHealthNeutral() {
        let decision = Arch.decision(
            from: MultiModelBatchSchedulerEngineError.queueFull("queue full"), phase: .streamStart)
        #expect(decision.classification.kind == .queueFull)
        #expect(decision.classification.category == .capacity)
        #expect(decision.classification.retryScope == .beforeFirstOutputOnly)
        #expect(decision.classification.allowsCoordinatorFailover)
        #expect(!decision.classification.countsAsProviderFault)
        #expect(!decision.classification.isCancellation)
        #expect(!decision.classification.isTerminalForRequest)
        #expect(decision.failure.code == .capacity && decision.failure.errorReason == .queueFull)
    }

    @Test func engineFailureIsAFaultAndNeverRetriedOnTheSameProvider() {
        let decision = Arch.decision(
            from: MultiModelBatchSchedulerEngineError.generationFailed("engine fault"), phase: .generation)
        #expect(decision.classification.kind == .engineError)
        #expect(decision.classification.category == .providerEngine)
        #expect(decision.classification.retryScope == .never)
        #expect(decision.classification.allowsCoordinatorFailover)
        #expect(decision.classification.countsAsProviderFault)
        #expect(!decision.classification.isTerminalForRequest)
    }

    @Test func streamTeardownIsItsOwnKind() {
        let decision = Arch.decision(
            from: MultiModelBatchSchedulerEngineError.generationFailed("request stream closed by engine teardown"),
            phase: .generation)
        #expect(decision.classification.kind == .streamClosedWithoutTerminal)
        #expect(decision.classification.category == .providerEngine)
        #expect(decision.classification.retryScope == .never)
    }

    @Test func cancellationIsHealthNeutralTerminalAndNeverRetried() {
        let decision = Arch.decision(from: CancellationError(), phase: .generation)
        #expect(decision.classification.kind == .clientCancelled)
        #expect(decision.classification.category == .cancellation)
        #expect(decision.classification.retryScope == .never)
        #expect(!decision.classification.allowsCoordinatorFailover)
        #expect(!decision.classification.countsAsProviderFault)
        #expect(decision.classification.isCancellation)
        #expect(decision.classification.isTerminalForRequest)
        #expect(decision.failure.code == .cancelled && decision.failure.statusCode == 499)
    }

    @Test func requestContentRefusalsAreTerminalClientRequests() {
        let cases: [(Error, Arch.FailureKind)] = [
            (MultiModelBatchSchedulerEngineError.advertisedContextExceeded, .invalidRequest),
            (MultiModelBatchSchedulerEngineError.mediaUnsupportedByModel("text"), .unsupportedMedia),
            (MultiModelBatchSchedulerEngineError.multimodalRejected("multimodal_rejected: input_audio is not supported"), .invalidMedia),
        ]
        for (error, kind) in cases {
            let classification = Arch.classify(
                ProviderLoop.sanitizedInferenceFailure(from: error, phase: .request),
                error: error, phase: .request)
            #expect(classification.kind == kind)
            #expect(classification.category == .clientRequest)
            #expect(classification.retryScope == .never)
            #expect(!classification.allowsCoordinatorFailover)
            #expect(!classification.countsAsProviderFault)
            #expect(classification.isTerminalForRequest)
        }
    }

    @Test func contextAndNodeBoundsAreCapacityButNotFailoverEligible() {
        let context = Arch.decision(
            from: MultiModelBatchSchedulerEngineError.tokenBudgetExhausted("request exceeds the model context window"),
            phase: .streamStart)
        #expect(context.classification.kind == .requestExceedsContext)
        #expect(context.classification.category == .capacity)
        #expect(!context.classification.allowsCoordinatorFailover)
        #expect(!context.classification.isTerminalForRequest || context.classification.kind == .requestExceedsContext)

        let nodeBudget = Arch.decision(
            from: MultiModelBatchSchedulerEngineError.tokenBudgetExhausted("active token budget exhausted"),
            phase: .streamStart)
        #expect(nodeBudget.classification.kind == .requestExceedsNodeBudget)
        #expect(nodeBudget.classification.category == .capacity)
        #expect(!nodeBudget.classification.allowsCoordinatorFailover)
    }

    @Test func templateAndToolNoncomplianceNeverCountAsProviderFaults() {
        let template = Arch.decision(
            from: FakeError(description: "TemplateException: bad"),
            phase: .streamStart,
            errorReason: .jinjaTemplate)
        #expect(template.classification.kind == .templateRender)
        #expect(template.classification.category == .template)
        #expect(!template.classification.countsAsProviderFault)
        #expect(!template.classification.allowsCoordinatorFailover)
        #expect(template.classification.isTerminalForRequest)

        let tool = Arch.decision(
            from: MultiModelBatchSchedulerEngineError.toolChoiceViolation("model emitted an undeclared tool call"),
            phase: .generation)
        #expect(tool.classification.kind == .toolNoncompliance)
        #expect(tool.classification.category == .toolOutput)
        #expect(!tool.classification.countsAsProviderFault)
        #expect(tool.classification.allowsCoordinatorFailover)
        #expect(tool.classification.retryScope == .never)
    }

    @Test func modelLoadIsUptimeCountedModelAvailability() {
        let decision = Arch.decision(
            from: MultiModelBatchSchedulerEngineError.modelNotLoaded("m"), phase: .modelLoad)
        #expect(decision.classification.kind == .modelUnavailable)
        #expect(decision.classification.category == .modelAvailability)
        #expect(decision.classification.countsAsProviderFault)
        #expect(decision.classification.allowsCoordinatorFailover)
    }

    @Test func drainingIsCancellationCategoryAndTerminal() {
        let decision = Arch.decision(
            from: MultiModelBatchSchedulerEngineError.queueFull("queue full"),
            phase: .streamStart,
            errorReason: .draining)
        #expect(decision.classification.kind == .shutdownDrain)
        #expect(decision.classification.category == .cancellation)
        #expect(decision.classification.isCancellation)
        #expect(decision.classification.isTerminalForRequest)
        #expect(!decision.classification.countsAsProviderFault)
        #expect(decision.classification.retryScope == .never)
    }

    @Test func unknownErrorsClassifyByStage() {
        let request = Arch.decision(from: FakeError(description: "boom"), phase: .request)
        #expect(request.classification.kind == .internalFailure)
        #expect(request.classification.category == .internalFailure)
        let generation = Arch.decision(from: FakeError(description: "boom"), phase: .generation)
        #expect(generation.classification.kind == .engineError)
        #expect(generation.classification.category == .providerEngine)
    }

    @Test func cancelSourcesMapToTaxonomyKinds() {
        let cases: [(Arch.CancelSource, Arch.FailureKind)] = [
            (.client, .clientCancelled),
            (.coordinator(nil), .coordinatorCancelled),
            (.coordinator(CoordinatorCancelReason(code: "first_chunk_timeout", paid: false)), .coordinatorCancelled),
            (.earlyEnd(.coordinatorCancel(nil)), .coordinatorCancelled),
            (.earlyEnd(.connectionLost), .connectionLost),
            (.earlyEnd(.stoppedOnThisMac), .shutdownDrain),
            (.ownerPreempted, .ownerPreempted),
        ]
        for (source, kind) in cases {
            let decision = Arch.cancellationDecision(for: source, stage: .generation)
            #expect(decision.classification.kind == kind)
            #expect(decision.classification.category == .cancellation)
            #expect(decision.classification.isCancellation)
            #expect(decision.classification.statusCode == 499)
            #expect(decision.failure.code == .cancelled)
        }
    }
}

@Suite("Provider stream retry and cancel lifecycle fault injection")
struct ProviderStreamLifecycleTests {
    private let retryable = MultiModelBatchSchedulerEngineError.queueFull("queue full")
    private let retryableHard = MultiModelBatchSchedulerEngineError.tokenBudgetExhausted("no room")
    private let engineFailure = MultiModelBatchSchedulerEngineError.generationFailed("engine fault")

    @Test func retryBudgetExhaustionTerminatesExactlyOnce() {
        let policy = Arch.RetryPolicy(maxRetries: 2, baseDelay: 0.25, maxDelay: 2.0, maxElapsed: 5.0)
        var state = Arch.LifecycleState(startedAt: 0, retryPolicy: policy, retrySeed: 42)
        guard case .retry(let first, let firstClass) = state.resolveFailure(
            retryable, phase: .streamStart, now: 0)
        else {
            Issue.record("expected first retry")
            return
        }
        #expect(first.retryIndex == 1)
        #expect(first.retriesRemaining == 1)
        #expect(first.delay >= 0.125 && first.delay <= 0.25)
        #expect(firstClass.kind == .queueFull)
        #expect(state.retriesUsed == 1)

        guard case .retry(let second, _) = state.resolveFailure(
            retryableHard, phase: .streamStart, now: 1)
        else {
            Issue.record("expected second retry")
            return
        }
        #expect(second.retryIndex == 2)
        #expect(second.retriesRemaining == 0)
        #expect(second.delay >= 0.25 && second.delay <= 0.5)
        #expect(state.retriesUsed == 2)

        guard case .terminate(let termination) = state.resolveFailure(
            retryable, phase: .streamStart, now: 2)
        else {
            Issue.record("expected termination after retry exhaustion")
            return
        }
        #expect(termination.failure.code == .capacity && termination.failure.errorReason == .queueFull)
        #expect(termination.classification.kind == .queueFull)
        #expect(!termination.afterOutput)
        #expect(!termination.decidedByCancellation)
        #expect(state.terminalEmitted)
        #expect(state.terminalKind == .failed(.queueFull))

        let lateFailure = state.resolveFailure(retryable, phase: .streamStart, now: 3)
        #expect(lateFailure == .duplicateTerminalSuppressed)
        #expect(state.retriesUsed == 2)
    }

    @Test func retryDelayIsDeterministicAndBounded() {
        let policy = Arch.RetryPolicy(maxRetries: 4, baseDelay: 1, maxDelay: 3, maxElapsed: 30)
        let delays: [TimeInterval] = (0..<4).map { policy.delay(forRetryIndex: $0, seed: 7) }
        let repeats: [TimeInterval] = (0..<4).map { policy.delay(forRetryIndex: $0, seed: 7) }
        #expect(delays == repeats)
        #expect(delays[0] >= 0.5 && delays[0] <= 1.0)
        #expect(delays[1] >= 1.0 && delays[1] <= 2.0)
        #expect(delays[2] >= 2.0 && delays[2] <= 3.0)
        #expect(delays[3] >= 1.5 && delays[3] <= 3.0)
        let spread = Set((0..<32).map { policy.delay(forRetryIndex: 0, seed: UInt64($0)) })
        #expect(spread.count > 1)
    }

    @Test func deadlineAndElapsedBudgetRefuseRetries() {
        let deadlinePolicy = Arch.RetryPolicy(maxRetries: 3, baseDelay: 1, maxDelay: 10, maxElapsed: 30)
        var deadlineState = Arch.LifecycleState(startedAt: 0, retryPolicy: deadlinePolicy, retrySeed: 1)
        guard case .terminate(let deadlineTermination) = deadlineState.resolveFailure(
            retryable, phase: .streamStart, now: 0, deadline: 0.2)
        else {
            Issue.record("retry must not be scheduled past the request deadline")
            return
        }
        #expect(deadlineTermination.classification.kind == .queueFull)
        #expect(deadlineState.terminalEmitted)

        let elapsedPolicy = Arch.RetryPolicy(maxRetries: 5, baseDelay: 1, maxDelay: 10, maxElapsed: 1.0)
        var elapsedState = Arch.LifecycleState(startedAt: 0, retryPolicy: elapsedPolicy, retrySeed: 1)
        guard case .retry = elapsedState.resolveFailure(retryable, phase: .streamStart, now: 0)
        else {
            Issue.record("expected first retry within the elapsed budget")
            return
        }
        guard case .terminate = elapsedState.resolveFailure(retryable, phase: .streamStart, now: 1.0)
        else {
            Issue.record("retry past maxElapsed must terminate")
            return
        }
    }

    @Test func nonRetryableFailuresTerminateWithoutConsumingRetries() {
        var state = Arch.LifecycleState(retryPolicy: .standard, retrySeed: 5)
        guard case .terminate(let termination) = state.resolveFailure(engineFailure, phase: .generation, now: 0)
        else {
            Issue.record("engine failure must terminate")
            return
        }
        #expect(termination.classification.kind == .engineError)
        #expect(state.retriesUsed == 0)
        #expect(state.terminalEmitted)
    }

    @Test func outputClaimBlocksRetryAndPreemptionAndCommitsAfterOutput() {
        var state = Arch.LifecycleState(retryPolicy: .standard, retrySeed: 5)
        #expect(!state.isCancelled)
        let firstClaim = state.claimOutput()
        let secondClaim = state.claimOutput()
        let giveWayAfterOutput = state.giveWayToOwner()
        #expect(firstClaim)
        #expect(secondClaim)
        #expect(!giveWayAfterOutput)
        guard case .rejectedAfterOutput = state.cancel(.ownerPreempted) else {
            Issue.record("owner preemption after output must be rejected")
            return
        }
        guard case .terminate(let termination) = state.resolveFailure(retryable, phase: .streamStart, now: 0)
        else {
            Issue.record("a retryable failure after output must terminate")
            return
        }
        #expect(termination.afterOutput)
        #expect(termination.classification.kind == .queueFull)
        #expect(state.retriesUsed == 0)
        #expect(state.terminalEmitted)
    }

    @Test func cancellationWinsOverTheThrownErrorAndIsIdempotent() {
        var state = Arch.LifecycleState(retryPolicy: .standard, retrySeed: 5)
        guard case .accepted(let record) = state.cancel(.client) else {
            Issue.record("cancel before output must be accepted")
            return
        }
        #expect(record.kind == .clientCancelled)
        #expect(!record.afterOutput)
        let claimAfterCancel = state.claimOutput()
        #expect(!claimAfterCancel)
        guard case .alreadyCancelled(let second) = state.cancel(.coordinator(nil)) else {
            Issue.record("second cancel must report the first cause")
            return
        }
        #expect(second.source == .client)
        guard case .terminate(let termination) = state.resolveFailure(retryable, phase: .streamStart, now: 0)
        else {
            Issue.record("cancellation must decide the terminal")
            return
        }
        #expect(termination.decidedByCancellation)
        #expect(termination.failure.code == .cancelled && termination.failure.statusCode == 499)
        #expect(termination.classification.kind == .clientCancelled)
        #expect(!termination.afterOutput)
        #expect(state.terminalKind == .cancelled(.clientCancelled))
        let lateFailure = state.resolveFailure(retryable, phase: .streamStart, now: 1)
        #expect(lateFailure == .duplicateTerminalSuppressed)
        guard case .ignoredAfterTerminal = state.cancel(.client) else {
            Issue.record("cancel after terminal must be ignored")
            return
        }
    }

    @Test func cancellationAfterOutputIsRecordedAsMidStream() {
        var state = Arch.LifecycleState()
        let claimed = state.claimOutput()
        #expect(claimed)
        guard case .accepted(let record) = state.cancel(.earlyEnd(.connectionLost)) else {
            Issue.record("cancel after output must be accepted")
            return
        }
        #expect(record.afterOutput)
        #expect(record.kind == .connectionLost)
        guard case .terminate(let termination) = state.resolveFailure(engineFailure, phase: .generation, now: 0)
        else {
            Issue.record("cancel must decide the terminal")
            return
        }
        #expect(termination.decidedByCancellation)
        #expect(termination.afterOutput)
        #expect(termination.classification.kind == .connectionLost)
        #expect(state.terminalKind == .cancelled(.connectionLost))
    }

    @Test func ownerPreemptionBeforeOutputRefusesOutputAndIsCancellation() {
        var state = Arch.LifecycleState()
        let gaveWay = state.giveWayToOwner()
        #expect(gaveWay)
        #expect(state.gaveWay)
        let claimAfterGiveWay = state.claimOutput()
        let secondGiveWay = state.giveWayToOwner()
        #expect(!claimAfterGiveWay)
        #expect(!secondGiveWay)
        guard case .alreadyCancelled(let record) = state.cancel(.client) else {
            Issue.record("owner preemption is already a cancellation")
            return
        }
        #expect(record.kind == .ownerPreempted)
        guard case .terminate(let termination) = state.resolveFailure(retryable, phase: .streamStart, now: 0)
        else {
            Issue.record("owner preemption must decide the terminal")
            return
        }
        #expect(termination.decidedByCancellation)
        #expect(termination.classification.kind == .ownerPreempted)
        #expect(!termination.afterOutput)
    }

    @Test func completionIsExactlyOnceAndLateCancelIgnored() {
        var state = Arch.LifecycleState()
        let completedFirst = state.complete()
        let completedSecond = state.complete()
        #expect(completedFirst)
        #expect(!completedSecond)
        #expect(state.terminalKind == .completed)
        guard case .ignoredAfterTerminal = state.cancel(.client) else {
            Issue.record("cancel after completion must be ignored")
            return
        }
        let lateFailure = state.resolveFailure(retryable, phase: .streamStart, now: 0)
        #expect(lateFailure == .duplicateTerminalSuppressed)
        let claimAfterComplete = state.claimOutput()
        #expect(!claimAfterComplete)
    }

    /// Seeded fault-injection runner: exercises random interleavings of output
    /// claim, cancellation, retryable/non-retryable failures and completion
    /// against the pure lifecycle state and checks every safety invariant.
    @Test func seededFaultInjectionPreservesInvariants() {
        enum Event: Int, CaseIterable {
            case claimOutput, giveWay, cancelClient, cancelCoordinator, cancelEarlyEnd,
                ownerPreempt, retryableFailure, retryableFailure2, engineFailure, complete
        }
        let phases: [InferenceFailurePhase] = [.request, .modelLoad, .streamStart, .generation]
        for seed in UInt64(0)..<UInt64(200) {
            var rng = seed &* 0x9E37_79B9_7F4A_7C15 &+ 0x1234_5678_9ABC_DEF1
            let policy = Arch.RetryPolicy(
                maxRetries: Int(seed % 4), baseDelay: 0.1, maxDelay: 1.0, maxElapsed: 3.0)
            var state = Arch.LifecycleState(startedAt: 0, retryPolicy: policy, retrySeed: seed)
            var terminalCount = 0
            var firstCancel: Arch.CancelSource?
            var now: TimeInterval = 0
            for _ in 0..<40 {
                rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let event = Event.allCases[Int((rng >> 33) % UInt64(Event.allCases.count))]
                now += 0.05
                switch event {
                case .claimOutput:
                    let alreadyCancelled = state.isCancelled
                    let claimed = state.claimOutput()
                    if alreadyCancelled, !state.outputClaimed {
                        #expect(!claimed)
                    }
                case .giveWay:
                    let gave = state.giveWayToOwner()
                    if gave { #expect(state.gaveWay && state.isCancelled) }
                case .cancelClient:
                    _ = state.cancel(.client)
                case .cancelCoordinator:
                    _ = state.cancel(.coordinator(nil))
                case .cancelEarlyEnd:
                    _ = state.cancel(.earlyEnd(.stoppedOnThisMac))
                case .ownerPreempt:
                    let before = state.outputClaimed
                    let gave = state.giveWayToOwner()
                    if gave { #expect(!before && state.gaveWay) }
                case .retryableFailure, .retryableFailure2:
                    let claimedBefore = state.outputClaimed
                    let wasTerminal = state.terminalEmitted
                    let phase = phases[Int(rng % UInt64(phases.count))]
                    let outcome = state.resolveFailure(retryable, phase: phase, now: now)
                    switch outcome {
                    case .retry:
                        #expect(!claimedBefore && !wasTerminal)
                    case .terminate(let termination):
                        #expect(termination.afterOutput == claimedBefore)
                        terminalCount += 1
                    case .duplicateTerminalSuppressed:
                        #expect(wasTerminal)
                    }
                case .engineFailure:
                    let claimedBefore = state.outputClaimed
                    let wasTerminal = state.terminalEmitted
                    let outcome = state.resolveFailure(engineFailure, phase: .generation, now: now)
                    switch outcome {
                    case .retry:
                        Issue.record("engine failure must never retry")
                    case .terminate(let termination):
                        #expect(termination.afterOutput == claimedBefore)
                        terminalCount += 1
                    case .duplicateTerminalSuppressed:
                        #expect(wasTerminal)
                    }
                case .complete:
                    let wasTerminal = state.terminalEmitted
                    let wasCancelled = state.isCancelled
                    let completed = state.complete()
                    #expect(completed == (!wasTerminal && !wasCancelled))
                }
                if let current = state.cancelSource, firstCancel == nil {
                    firstCancel = current
                }
                #expect(state.retriesUsed <= policy.maxRetries)
                #expect(terminalCount <= 1)
                if let firstCancel, let terminalKind = state.terminalKind {
                    switch terminalKind {
                    case .completed:
                        Issue.record("completed after cancel is invalid")
                    case .cancelled(let kind):
                        #expect(kind == firstCancel.kind)
                    case .failed:
                        break
                    }
                }
            }
        }
    }

    /// Concurrent cancel/failure/output races through the lock-guarded
    /// coordinator: exactly one resolve call may produce a terminal and no
    /// state may change after a terminal is recorded.
    @Test func concurrentFaultInjectionHasExactlyOneTerminal() {
        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var outcomes: [Arch.FailureResolution] = []
            func append(_ outcome: Arch.FailureResolution) {
                lock.withLock { outcomes.append(outcome) }
            }
        }
        for iteration in 0..<200 {
            let coordinator = Arch.LifecycleCoordinator(
                retryPolicy: Arch.RetryPolicy(maxRetries: 2, baseDelay: 0.1, maxDelay: 1), retrySeed: UInt64(iteration))
            let collector = Collector()
            DispatchQueue.concurrentPerform(iterations: 4) { slot in
                switch slot {
                case 0:
                    _ = coordinator.claimOutput()
                case 1:
                    _ = coordinator.cancel(slot % 2 == 0 ? .client : .ownerPreempted)
                default:
                    let outcome = coordinator.resolveFailure(
                        MultiModelBatchSchedulerEngineError.queueFull("queue full"),
                        phase: .streamStart, now: Double(slot))
                    collector.append(outcome)
                }
            }
            let outcomes = collector.outcomes
            #expect(outcomes.count == 2)
            let terminals = outcomes.filter {
                if case .terminate = $0 { return true }
                return false
            }
            #expect(terminals.count == 1 || outcomes.allSatisfy { if case .retry = $0 { return true } else { return false } })
            let snapshot = coordinator.snapshot
            if !snapshot.terminalEmitted {
                #expect(outcomes.allSatisfy { if case .retry = $0 { return true } else { return false } })
            } else {
                #expect(snapshot.terminalKind != .completed)
            }
            #expect(snapshot.retriesUsed <= 2)
        }
    }
}
