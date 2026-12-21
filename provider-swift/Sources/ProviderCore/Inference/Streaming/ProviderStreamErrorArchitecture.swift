// Copyright © 2026 Eigen Labs.

import Foundation

/// Default-on provider stream error taxonomy, retry and cancellation policy.
///
/// `DARKBLOOM_STREAM_ERROR_ARCH_V2`: `0`, `false`, `no` or `off` restores
/// the parent path byte for byte (`ProviderLoop.sanitizedInferenceFailure`
/// returns before reading any of this code). `1`, `true`, `yes` or `on`
/// (trimmed, any case) routes the coordinator-facing failure sanitizer through
/// the taxonomy below and makes the lifecycle/retry/cancel coordinator
/// available to callers. Read once per process; the LaunchAgent forwards it;
/// tests set `override`.
///
/// The wire contract is unchanged: the sanitizer derives the same closed
/// `InferenceFailure` fields (failure code, error reason, status, terminal
/// cause, usage, refusal) as the parent mapping. What is new is one explicit
/// classification (kind → category, retry scope, failover, health) and a pure,
/// lock-guarded lifecycle state machine for retry and cancellation decisions.
/// The lifecycle state machine never emits wire frames itself; callers map its
/// decisions onto the existing terminal frame paths.
public enum ProviderStreamErrorArchitecture {
    static let environmentKey = "DARKBLOOM_STREAM_ERROR_ARCH_V2"
    static let enabledInProcess = enabled(in: ProcessInfo.processInfo.environment)

    /// Default on: explicit off words (`0`, `false`, `no`, `off`) restore the parent path.
    public static func enabled(in environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !raw.isEmpty else { return true }
        return !["0", "false", "no", "off"].contains(raw)
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal public static var override: Bool?

    public static var enabled: Bool { override ?? enabledInProcess }

    // MARK: - Taxonomy

    /// Closed vocabulary for every failure that can end or interrupt a stream.
    public enum FailureKind: String, Codable, Sendable, Equatable, CaseIterable {
        case clientCancelled = "client_cancelled"
        case coordinatorCancelled = "coordinator_cancelled"
        case ownerPreempted = "owner_preempted"
        case connectionLost = "connection_lost"
        case shutdownDrain = "shutdown_drain"
        case deadlineUnreachable = "deadline_unreachable"
        case admissionTimeout = "admission_timeout"
        case capacityBusy = "capacity_busy"
        case queueFull = "queue_full"
        case requestExceedsContext = "request_exceeds_context"
        case requestExceedsNode = "request_exceeds_node"
        case requestExceedsNodeBudget = "request_exceeds_node_budget"
        case requestExceedsBatchTokenBudget = "request_exceeds_batch_token_budget"
        case tokenBudgetExhausted = "token_budget_exhausted"
        case mediaMemoryUnavailable = "media_memory_unavailable"
        case mediaPreparationRefused = "media_preparation_refused"
        case modelUnavailable = "model_unavailable"
        case invalidRequest = "invalid_request"
        case invalidMedia = "invalid_media"
        case mediaTooLarge = "media_too_large"
        case unsupportedMedia = "unsupported_media"
        case templateRender = "template_render"
        case toolNoncompliance = "tool_noncompliance"
        case prefillStall = "prefill_stall"
        case decodeStall = "decode_stall"
        case backpressureTimeout = "backpressure_timeout"
        case safetyDeadline = "safety_deadline"
        case watchdog = "watchdog"
        case engineError = "engine_error"
        case streamClosedWithoutTerminal = "stream_closed_without_terminal"
        case encryptionFailure = "encryption_failure"
        case internalFailure = "internal_failure"
        case blindRefused = "blind_refused"
        case unknown = "unknown"
    }

    /// Low-cardinality family for metrics and routing policy. Never names a
    /// provider, model, request, or free-form error text.
    public enum Category: String, Codable, Sendable, Equatable, CaseIterable {
        case cancellation
        case clientRequest = "client_request"
        case capacity
        case modelAvailability = "model_availability"
        case template
        case toolOutput = "tool_output"
        case providerEngine = "provider_engine"
        case security
        case internalFailure = "internal_failure"
        case unknown
    }

    /// When the request can be tried again on the same provider without
    /// changing what the client sees. A stream that already claimed output is
    /// never retried: tokens cannot be retracted.
    public enum RetryScope: String, Codable, Sendable, Equatable, CaseIterable {
        case never
        case beforeFirstOutputOnly = "before_first_output_only"
    }

    /// Lifecycle phase in which a failure was observed.
    public enum Stage: String, Codable, Sendable, Equatable, CaseIterable {
        case request
        case modelLoad = "model_load"
        case streamStart = "stream_start"
        case generation

        init(_ phase: InferenceFailurePhase) {
            switch phase {
            case .request: self = .request
            case .modelLoad: self = .modelLoad
            case .streamStart: self = .streamStart
            case .generation: self = .generation
            }
        }
    }

    /// What stopped a request.
    public enum CancelSource: Sendable, Equatable {
        case client
        case coordinator(CoordinatorCancelReason?)
        case earlyEnd(InferenceEarlyEndCause)
        case ownerPreempted

        var kind: FailureKind {
            switch self {
            case .client: return .clientCancelled
            case .coordinator:
                return .coordinatorCancelled
            case .earlyEnd(let cause):
                switch cause {
                case .coordinatorCancel: return .coordinatorCancelled
                case .connectionLost: return .connectionLost
                case .stoppedOnThisMac: return .shutdownDrain
                }
            case .ownerPreempted: return .ownerPreempted
            }
        }
    }

    // MARK: - Classification and decisions

    public struct Classification: Sendable, Equatable {
        public let kind: FailureKind
        public let category: Category
        public let stage: Stage
        public let failureCode: InferenceFailureCode
        public let errorReason: InferenceErrorReason?
        public let statusCode: UInt16
        public let retryScope: RetryScope
        public let allowsCoordinatorFailover: Bool
        public let countsAsProviderFault: Bool
        public let isCancellation: Bool
        public let isTerminalForRequest: Bool

        public init(
            kind: FailureKind,
            category: Category,
            stage: Stage,
            failureCode: InferenceFailureCode,
            errorReason: InferenceErrorReason?,
            statusCode: UInt16,
            retryScope: RetryScope,
            allowsCoordinatorFailover: Bool,
            countsAsProviderFault: Bool,
            isCancellation: Bool,
            isTerminalForRequest: Bool
        ) {
            self.kind = kind
            self.category = category
            self.stage = stage
            self.failureCode = failureCode
            self.errorReason = errorReason
            self.statusCode = statusCode
            self.retryScope = retryScope
            self.allowsCoordinatorFailover = allowsCoordinatorFailover
            self.countsAsProviderFault = countsAsProviderFault
            self.isCancellation = isCancellation
            self.isTerminalForRequest = isTerminalForRequest
        }
    }

    /// The sanitized wire failure plus its architecture classification.
    public struct Decision: Sendable, Equatable {
        public let failure: InferenceFailure
        public let classification: Classification

        public init(failure: InferenceFailure, classification: Classification) {
            self.failure = failure
            self.classification = classification
        }
    }

    /// Deterministic retry budget. Equal-jitter delay is drawn from a caller's
    /// seed (request id hash, not wall-clock randomness) so failure replay is
    /// reproducible.
    public struct RetryPolicy: Sendable, Equatable {
        public let maxRetries: Int
        public let baseDelay: TimeInterval
        public let maxDelay: TimeInterval
        public let maxElapsed: TimeInterval?

        public init(
            maxRetries: Int = 2,
            baseDelay: TimeInterval = 0.25,
            maxDelay: TimeInterval = 2.0,
            maxElapsed: TimeInterval? = 5.0
        ) {
            self.maxRetries = Swift.max(0, maxRetries)
            self.baseDelay = Swift.max(0, baseDelay)
            self.maxDelay = Swift.max(self.baseDelay, maxDelay)
            self.maxElapsed = maxElapsed
        }

        public static let standard = RetryPolicy()

        /// Equal jitter over `[0.5 × exponential, exponential]`.
        public func delay(forRetryIndex index: Int, seed: UInt64) -> TimeInterval {
            let clamped = Swift.max(0, index)
            let exponent = min(30, clamped)
            let exponential = Swift.min(maxDelay, baseDelay * pow(2.0, Double(exponent)))
            let mixed = seed &+ UInt64(clamped) &* 0x9E37_79B9_7F4A_7C15 &+ 0x517C_C1B7_2722_0A95
            let unit = Double(mixed % 1_000_000) / 1_000_000.0
            return exponential * (0.5 + 0.5 * unit)
        }
    }

    public struct RetryPlan: Sendable, Equatable {
        public let retryIndex: Int
        public let delay: TimeInterval
        public let notBefore: TimeInterval
        public let retriesRemaining: Int

        public init(retryIndex: Int, delay: TimeInterval, notBefore: TimeInterval, retriesRemaining: Int) {
            self.retryIndex = retryIndex
            self.delay = delay
            self.notBefore = notBefore
            self.retriesRemaining = retriesRemaining
        }
    }

    public struct CancelledRecord: Sendable, Equatable {
        public let source: CancelSource
        public let kind: FailureKind
        public let afterOutput: Bool
        public let gaveWay: Bool

        public init(source: CancelSource, kind: FailureKind, afterOutput: Bool, gaveWay: Bool) {
            self.source = source
            self.kind = kind
            self.afterOutput = afterOutput
            self.gaveWay = gaveWay
        }
    }

    public enum CancelOutcome: Sendable, Equatable {
        case accepted(CancelledRecord)
        case alreadyCancelled(CancelledRecord)
        case rejectedAfterOutput
        case ignoredAfterTerminal
    }

    public struct Termination: Sendable, Equatable {
        public let failure: InferenceFailure
        public let classification: Classification
        public let afterOutput: Bool
        /// True when cancellation decided the terminal instead of the failure
        /// that was thrown while unwinding.
        public let decidedByCancellation: Bool

        public init(
            failure: InferenceFailure,
            classification: Classification,
            afterOutput: Bool,
            decidedByCancellation: Bool
        ) {
            self.failure = failure
            self.classification = classification
            self.afterOutput = afterOutput
            self.decidedByCancellation = decidedByCancellation
        }
    }

    public enum FailureResolution: Sendable, Equatable {
        case retry(RetryPlan, Classification)
        case terminate(Termination)
        case duplicateTerminalSuppressed
    }

    public enum TerminalKind: Sendable, Equatable {
        case completed
        case cancelled(FailureKind)
        case failed(FailureKind)
    }

    // MARK: - Wire sanitization

    /// The coordinator-facing failure sanitizer used when the switch is on.
    /// Mirrors the parent mapping field for field; tests pin parity with the
    /// switch off over the served error matrix and every closed reason.
    static func sanitizedFailure(
        from error: Error,
        phase: InferenceFailurePhase,
        errorReason: InferenceErrorReason? = nil,
        qwen4MoE: Bool = false
    ) -> InferenceFailure {
        decision(from: error, phase: phase, errorReason: errorReason, qwen4MoE: qwen4MoE).failure
    }

    static func decision(
        from error: Error,
        phase: InferenceFailurePhase,
        errorReason: InferenceErrorReason? = nil,
        qwen4MoE: Bool = false
    ) -> Decision {
        let statusCode = ProviderLoop.mapInferenceErrorToStatus(error)
        let terminal = ProviderLoop.inferenceTerminalMetadata(from: error)
        let reason = errorReason ?? ProviderLoop.boundedInferenceErrorReason(
            from: error, terminalCause: terminal.cause, qwen4MoE: qwen4MoE)
        let code = ProviderLoop.inferenceFailureCode(
            from: error, statusCode: statusCode, phase: phase, errorReason: reason)
        let failure = InferenceFailure(
            code: code,
            statusCode: statusCode,
            errorReason: reason,
            terminalCause: terminal.cause,
            attemptUsage: terminal.usage,
            toolCheck: reason == .toolNoncompliance ? classifyToolNoncomplianceCheck(error) ?? .other : nil,
            refusal: code == .invalidRequest ? InferenceRefusalReason(promptRefusal: error) : nil)
        return Decision(
            failure: failure,
            classification: classify(failure, error: error, phase: phase))
    }

    static func classify(
        _ failure: InferenceFailure,
        error: Error?,
        phase: InferenceFailurePhase
    ) -> Classification {
        let kind = failureKind(failure, error: error)
        return classification(kind: kind, stage: Stage(phase), failure)
    }

    static func cancellationDecision(
        for source: CancelSource,
        stage: Stage
    ) -> Decision {
        let kind = source.kind
        let failure = InferenceFailure(
            code: .cancelled,
            statusCode: 499,
            errorReason: .cancelled,
            terminalCause: .cancelled)
        return Decision(
            failure: failure,
            classification: classification(kind: kind, stage: stage, failure))
    }

    private static func failureKind(_ failure: InferenceFailure, error: Error?) -> FailureKind {
        if let error, ProviderLoop.isStreamClosedWithoutTerminal(error) {
            return .streamClosedWithoutTerminal
        }
        if let error, error is CancellationError {
            return .clientCancelled
        }
        switch failure.errorReason {
        case .jinjaChannelTags?, .jinjaNullBridge?, .jinjaTemplate?:
            return .templateRender
        case .modelLoad?:
            return .modelUnavailable
        case .capacityTimeout?:
            return .admissionTimeout
        case .queueFull?:
            return .queueFull
        case .tokenBudgetExhausted?:
            return .tokenBudgetExhausted
        case .mediaMemoryUnavailable?:
            return .mediaMemoryUnavailable
        case .mediaPreparationRefused?:
            return .mediaPreparationRefused
        case .requestExceedsContext?:
            return .requestExceedsContext
        case .requestExceedsNode?:
            return .requestExceedsNode
        case .requestExceedsNodeBudget?:
            return .requestExceedsNodeBudget
        case .requestExceedsBatchTokenBudget?:
            return .requestExceedsBatchTokenBudget
        case .capacityBusy?:
            return .capacityBusy
        case .deadlineUnreachable?:
            return .deadlineUnreachable
        case .cancelled?:
            return .clientCancelled
        case .toolNoncompliance?:
            return .toolNoncompliance
        case .draining?:
            return .shutdownDrain
        case .clientError?:
            switch failure.code {
            case .invalidMedia: return .invalidMedia
            case .mediaTooLarge: return .mediaTooLarge
            case .unsupportedMedia: return .unsupportedMedia
            default: return .invalidRequest
            }
        case nil:
            break
        }
        if let cause = failure.terminalCause {
            switch cause {
            case .admissionTimeout: return .admissionTimeout
            case .cancelled: return .clientCancelled
            case .safetyDeadline: return .safetyDeadline
            case .backpressureTimeout: return .backpressureTimeout
            case .prefillStall: return .prefillStall
            case .decodeStall: return .decodeStall
            case .watchdog: return .watchdog
            case .engineError: return .engineError
            }
        }
        switch failure.code {
        case .cancelled:
            return .clientCancelled
        case .templateRender:
            return .templateRender
        case .modelUnavailable:
            return .modelUnavailable
        case .encryptionFailure:
            return .encryptionFailure
        case .invalidMedia:
            return .invalidMedia
        case .mediaTooLarge:
            return .mediaTooLarge
        case .unsupportedMedia:
            return .unsupportedMedia
        case .invalidRequest:
            return .invalidRequest
        case .blindRefused:
            return .blindRefused
        case .capacity:
            return .capacityBusy
        case .generationFailure:
            return .engineError
        case .internalFailure:
            return .internalFailure
        }
    }

    private static func classification(
        kind: FailureKind,
        stage: Stage,
        _ failure: InferenceFailure
    ) -> Classification {
        Classification(
            kind: kind,
            category: category(for: kind),
            stage: stage,
            failureCode: failure.code,
            errorReason: failure.errorReason,
            statusCode: failure.statusCode,
            retryScope: retryScope(for: kind),
            allowsCoordinatorFailover: allowsCoordinatorFailover(for: kind),
            countsAsProviderFault: countsAsProviderFault(for: kind),
            isCancellation: isCancellation(kind),
            isTerminalForRequest: isTerminalForRequest(kind))
    }

    private static func category(for kind: FailureKind) -> Category {
        switch kind {
        case .clientCancelled, .coordinatorCancelled, .ownerPreempted, .connectionLost, .shutdownDrain:
            return .cancellation
        case .invalidRequest, .invalidMedia, .mediaTooLarge, .unsupportedMedia, .blindRefused:
            return .clientRequest
        case .deadlineUnreachable, .admissionTimeout, .capacityBusy, .queueFull,
            .requestExceedsContext, .requestExceedsNode, .requestExceedsNodeBudget,
            .requestExceedsBatchTokenBudget, .tokenBudgetExhausted, .mediaMemoryUnavailable, .mediaPreparationRefused:
            return .capacity
        case .modelUnavailable:
            return .modelAvailability
        case .templateRender:
            return .template
        case .toolNoncompliance:
            return .toolOutput
        case .prefillStall, .decodeStall, .backpressureTimeout, .safetyDeadline, .watchdog,
            .engineError, .streamClosedWithoutTerminal:
            return .providerEngine
        case .encryptionFailure:
            return .security
        case .internalFailure:
            return .internalFailure
        case .unknown:
            return .unknown
        }
    }

    private static func retryScope(for kind: FailureKind) -> RetryScope {
        switch kind {
        case .admissionTimeout, .capacityBusy, .queueFull, .tokenBudgetExhausted, .mediaMemoryUnavailable, .mediaPreparationRefused:
            return .beforeFirstOutputOnly
        default:
            return .never
        }
    }

    private static func allowsCoordinatorFailover(for kind: FailureKind) -> Bool {
        switch kind {
        case .clientCancelled, .coordinatorCancelled, .ownerPreempted, .connectionLost, .shutdownDrain:
            return false
        case .invalidRequest, .invalidMedia, .mediaTooLarge, .unsupportedMedia, .templateRender, .blindRefused:
            return false
        case .requestExceedsContext, .requestExceedsNode, .requestExceedsNodeBudget,
            .requestExceedsBatchTokenBudget, .deadlineUnreachable:
            return false
        case .admissionTimeout, .capacityBusy, .queueFull, .tokenBudgetExhausted, .mediaMemoryUnavailable,
            .mediaPreparationRefused,
            .modelUnavailable, .toolNoncompliance, .prefillStall, .decodeStall, .backpressureTimeout,
            .safetyDeadline, .watchdog, .engineError, .streamClosedWithoutTerminal,
            .encryptionFailure, .internalFailure, .unknown:
            return true
        }
    }

    private static func countsAsProviderFault(for kind: FailureKind) -> Bool {
        switch kind {
        case .clientCancelled, .coordinatorCancelled, .ownerPreempted, .connectionLost, .shutdownDrain:
            return false
        case .invalidRequest, .invalidMedia, .mediaTooLarge, .unsupportedMedia, .templateRender,
            .toolNoncompliance, .blindRefused:
            return false
        case .deadlineUnreachable, .admissionTimeout, .capacityBusy, .queueFull,
            .requestExceedsContext, .requestExceedsNode, .requestExceedsNodeBudget,
            .requestExceedsBatchTokenBudget, .tokenBudgetExhausted, .mediaMemoryUnavailable, .mediaPreparationRefused:
            return false
        case .modelUnavailable, .prefillStall, .decodeStall, .backpressureTimeout, .safetyDeadline,
            .watchdog, .engineError, .streamClosedWithoutTerminal, .encryptionFailure,
            .internalFailure, .unknown:
            return true
        }
    }

    private static func isCancellation(_ kind: FailureKind) -> Bool {
        switch kind {
        case .clientCancelled, .coordinatorCancelled, .ownerPreempted, .connectionLost, .shutdownDrain:
            return true
        default:
            return false
        }
    }

    private static func isTerminalForRequest(_ kind: FailureKind) -> Bool {
        switch kind {
        case .clientCancelled, .coordinatorCancelled, .ownerPreempted, .connectionLost, .shutdownDrain:
            return true
        case .invalidRequest, .invalidMedia, .mediaTooLarge, .unsupportedMedia, .templateRender, .blindRefused:
            return true
        case .requestExceedsContext, .requestExceedsNode, .requestExceedsNodeBudget,
            .requestExceedsBatchTokenBudget, .deadlineUnreachable:
            return true
        default:
            return false
        }
    }

    // MARK: - Pure lifecycle state machine

    /// Deterministic stream lifecycle state: output claim, cancellation
    /// precedence, retry budget and exactly-once terminal. Callers own the
    /// stream/frames; this type only decides.
    public struct LifecycleState: Sendable, Equatable {
        public let startedAt: TimeInterval
        public let retryPolicy: RetryPolicy
        public let retrySeed: UInt64
        public private(set) var outputClaimed = false
        public private(set) var gaveWay = false
        public private(set) var cancelSource: CancelSource?
        public private(set) var terminalKind: TerminalKind?
        public private(set) var retriesUsed = 0
        private var retryWindowStartedAt: TimeInterval?

        public init(
            startedAt: TimeInterval = 0,
            retryPolicy: RetryPolicy = .standard,
            retrySeed: UInt64 = 0
        ) {
            self.startedAt = startedAt
            self.retryPolicy = retryPolicy
            self.retrySeed = retrySeed
            self.retryWindowStartedAt = startedAt
        }

        public var terminalEmitted: Bool { terminalKind != nil }
        public var isCancelled: Bool { cancelSource != nil }
        public var retriesRemaining: Int { Swift.max(0, retryPolicy.maxRetries - retriesUsed) }

        /// Claim the first output frame. Once claimed it stays claimed; after
        /// cancellation, giving way, or a terminal it is refused.
        public mutating func claimOutput() -> Bool {
            if terminalKind != nil { return false }
            if outputClaimed { return true }
            guard cancelSource == nil, !gaveWay else { return false }
            outputClaimed = true
            return true
        }

        /// Me-first: give way to the owner only before output and before any
        /// earlier cancellation or terminal.
        public mutating func giveWayToOwner() -> Bool {
            guard terminalKind == nil, cancelSource == nil, !outputClaimed, !gaveWay else { return false }
            gaveWay = true
            cancelSource = .ownerPreempted
            return true
        }

        /// Record why the request stopped. The first accepted cause wins;
        /// owner preemption is rejected after output; everything is ignored
        /// after a terminal decision.
        public mutating func cancel(_ source: CancelSource) -> CancelOutcome {
            if terminalKind != nil {
                return .ignoredAfterTerminal
            }
            if let existing = cancelSource {
                return .alreadyCancelled(
                    CancelledRecord(
                        source: existing, kind: existing.kind,
                        afterOutput: outputClaimed, gaveWay: gaveWay))
            }
            if source == .ownerPreempted, outputClaimed {
                return .rejectedAfterOutput
            }
            if source == .ownerPreempted {
                gaveWay = true
            }
            cancelSource = source
            return .accepted(
                CancelledRecord(
                    source: source, kind: source.kind,
                    afterOutput: outputClaimed, gaveWay: gaveWay))
        }

        public mutating func complete() -> Bool {
            guard terminalKind == nil, cancelSource == nil else { return false }
            terminalKind = .completed
            return true
        }

        mutating func resolveFailure(
            _ error: Error,
            phase: InferenceFailurePhase,
            errorReason: InferenceErrorReason? = nil,
            qwen4MoE: Bool = false,
            now: TimeInterval,
            deadline: TimeInterval? = nil
        ) -> FailureResolution {
            let decision = ProviderStreamErrorArchitecture.decision(
                from: error, phase: phase, errorReason: errorReason, qwen4MoE: qwen4MoE)
            return resolve(decision, now: now, deadline: deadline)
        }

        mutating func resolveFailure(
            failure: InferenceFailure,
            error: Error? = nil,
            phase: InferenceFailurePhase,
            now: TimeInterval,
            deadline: TimeInterval? = nil
        ) -> FailureResolution {
            let decision = Decision(
                failure: failure,
                classification: ProviderStreamErrorArchitecture.classify(failure, error: error, phase: phase))
            return resolve(decision, now: now, deadline: deadline)
        }

        private mutating func resolve(
            _ decision: Decision,
            now: TimeInterval,
            deadline: TimeInterval?
        ) -> FailureResolution {
            if terminalKind != nil {
                return .duplicateTerminalSuppressed
            }
            if let cancelSource = cancelSource {
                let cancel = ProviderStreamErrorArchitecture.cancellationDecision(
                    for: cancelSource, stage: decision.classification.stage)
                terminalKind = .cancelled(cancel.classification.kind)
                return .terminate(
                    Termination(
                        failure: cancel.failure,
                        classification: cancel.classification,
                        afterOutput: outputClaimed,
                        decidedByCancellation: true))
            }
            let classification = decision.classification
            guard classification.retryScope == .beforeFirstOutputOnly,
                !outputClaimed,
                retriesUsed < retryPolicy.maxRetries
            else {
                terminalKind = .failed(classification.kind)
                return .terminate(
                    Termination(
                        failure: decision.failure,
                        classification: classification,
                        afterOutput: outputClaimed,
                        decidedByCancellation: false))
            }
            let delay = retryPolicy.delay(forRetryIndex: retriesUsed, seed: retrySeed)
            let notBefore = now + delay
            let withinDeadline = deadline.map { notBefore <= $0 } ?? true
            let withinElapsed = retryPolicy.maxElapsed.map {
                (now - (retryWindowStartedAt ?? startedAt)) + delay <= $0
            } ?? true
            if withinDeadline, withinElapsed {
                retriesUsed += 1
                return .retry(
                    RetryPlan(
                        retryIndex: retriesUsed,
                        delay: delay,
                        notBefore: notBefore,
                        retriesRemaining: retriesRemaining),
                    classification)
            }
            terminalKind = .failed(classification.kind)
            return .terminate(
                Termination(
                    failure: decision.failure,
                    classification: classification,
                    afterOutput: outputClaimed,
                    decidedByCancellation: false))
        }
    }

    // MARK: - Lock-guarded lifecycle coordinator

    /// Thread-safe wrapper around `LifecycleState` for concurrent cancel,
    /// stream-catch and watcher tasks. It makes no network or engine calls.
    public final class LifecycleCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var state: LifecycleState

        public init(state: LifecycleState = LifecycleState()) {
            self.state = state
        }

        public init(
            startedAt: TimeInterval = 0,
            retryPolicy: RetryPolicy = .standard,
            retrySeed: UInt64 = 0
        ) {
            self.state = LifecycleState(
                startedAt: startedAt, retryPolicy: retryPolicy, retrySeed: retrySeed)
        }

        public var snapshot: LifecycleState {
            lock.withLock { state }
        }

        public func claimOutput() -> Bool {
            lock.withLock { state.claimOutput() }
        }

        public func giveWayToOwner() -> Bool {
            lock.withLock { state.giveWayToOwner() }
        }

        public func cancel(_ source: CancelSource) -> CancelOutcome {
            lock.withLock { state.cancel(source) }
        }

        public func complete() -> Bool {
            lock.withLock { state.complete() }
        }

        func resolveFailure(
            _ error: Error,
            phase: InferenceFailurePhase,
            errorReason: InferenceErrorReason? = nil,
            qwen4MoE: Bool = false,
            now: TimeInterval,
            deadline: TimeInterval? = nil
        ) -> FailureResolution {
            lock.withLock {
                state.resolveFailure(
                    error,
                    phase: phase,
                    errorReason: errorReason,
                    qwen4MoE: qwen4MoE,
                    now: now,
                    deadline: deadline)
            }
        }

        func resolveFailure(
            failure: InferenceFailure,
            error: Error? = nil,
            phase: InferenceFailurePhase,
            now: TimeInterval,
            deadline: TimeInterval? = nil
        ) -> FailureResolution {
            lock.withLock {
                state.resolveFailure(
                    failure: failure,
                    error: error,
                    phase: phase,
                    now: now,
                    deadline: deadline)
            }
        }
    }
}
