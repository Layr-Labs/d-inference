// Provider-side pressure/drain signalling and predictive overload shedding.
//
// Default OFF (`[provider] pressure_signals`, beta id `pressure-signals`, or
// the process overrides `DARKBLOOM_PROVIDER_PRESSURE_PROTOCOL` /
// `DARKBLOOM_PROVIDER_PRESSURE_SIGNALS`). With the switch off none of the new
// heartbeats, fields, shedding or drain notices run and the parent wire and
// admission path is byte-identical.

import Foundation
import Darwin
#if canImport(os)
import os
#endif

/// Feature switch resolver for provider pressure/drain signalling.
public enum ProviderPressureSignals {
    /// Canonical process override (T5 plan): `1` on, `0` off.
    public static let environmentKey = "DARKBLOOM_PROVIDER_PRESSURE_PROTOCOL"
    /// Alias used by early docs/tests; same value grammar.
    public static let alternateEnvironmentKey = "DARKBLOOM_PROVIDER_PRESSURE_SIGNALS"
    public static let betaFeatureID = "pressure-signals"

    /// Pure resolver: an explicit environment value wins over the config
    /// switch; an unknown/unset value falls back to config (default false).
    public static func isEnabled(
        config: ProviderConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        for key in [environmentKey, alternateEnvironmentKey] {
            guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !raw.isEmpty else { continue }
            switch raw {
            case "1", "true", "on", "yes": return true
            case "0", "false", "off", "no": return false
            default: continue
            }
        }
        return config.provider.pressureSignals
    }
}

/// Pure pressure evaluation shared by the loop sampler and the admission gate.
/// Conservative thresholds keep shedding bounded: `serious` thermal and
/// `warning` memory are reported as `elevated` only; only `critical` thermal,
/// `critical` memory or an overloaded queue shed new work.
public enum ProviderPressurePolicy {
    public struct Inputs: Sendable, Equatable {
        public var thermal: ProviderThermalState
        public var memoryPressure: ProviderMemoryPressure
        public var draining: Bool
        public var drainReason: ProviderDrainReason?
        public var drainDeadlineMs: Int64?
        public var queueDepth: Int
        public var queueLimit: Int
        public var inflight: Int
        public var effectiveConcurrency: Int
        public var availableSlots: Int?
        public var nowMs: Int64

        public init(
            thermal: ProviderThermalState = .nominal,
            memoryPressure: ProviderMemoryPressure = .normal,
            draining: Bool = false,
            drainReason: ProviderDrainReason? = nil,
            drainDeadlineMs: Int64? = nil,
            queueDepth: Int = 0,
            queueLimit: Int = 0,
            inflight: Int = 0,
            effectiveConcurrency: Int = 0,
            availableSlots: Int? = nil,
            nowMs: Int64 = 0
        ) {
            self.thermal = thermal
            self.memoryPressure = memoryPressure
            self.draining = draining
            self.drainReason = drainReason
            self.drainDeadlineMs = drainDeadlineMs
            self.queueDepth = queueDepth
            self.queueLimit = queueLimit
            self.inflight = inflight
            self.effectiveConcurrency = effectiveConcurrency
            self.availableSlots = availableSlots
            self.nowMs = nowMs
        }
    }

    /// Queue depth fraction of the work-FIFO budget that counts as overload.
    public static let overloadQueueFraction = 0.75
    /// Advisory retry delay reported while shedding or draining.
    public static let shedAdmitAfterMs: Int64 = 1_500

    public static func isQueueOverloaded(_ inputs: Inputs) -> Bool {
        if inputs.queueLimit > 0,
           inputs.queueDepth > 0,
           Double(inputs.queueDepth) >= Double(inputs.queueLimit) * overloadQueueFraction {
            return true
        }
        if inputs.effectiveConcurrency > 0, inputs.inflight > inputs.effectiveConcurrency {
            return true
        }
        return false
    }

    public static func isQueueElevated(_ inputs: Inputs) -> Bool {
        if inputs.queueDepth > 0 { return true }
        if inputs.effectiveConcurrency > 0, inputs.inflight >= inputs.effectiveConcurrency { return true }
        return false
    }

    public static func evaluate(_ inputs: Inputs) -> ProviderPressureSignal {
        if inputs.draining {
            return ProviderPressureSignal(
                state: .draining,
                drainReason: inputs.drainReason ?? .unknown,
                admitAfterMs: shedAdmitAfterMs,
                shedFraction: 1,
                queueDepth: inputs.queueDepth,
                queueLimit: inputs.queueLimit,
                inflight: inputs.inflight,
                effectiveConcurrency: inputs.effectiveConcurrency,
                thermal: inputs.thermal,
                memoryPressure: inputs.memoryPressure,
                acceptingNewWork: false,
                drainDeadlineMs: inputs.drainDeadlineMs,
                availableSlots: inputs.availableSlots,
                observedAtMs: inputs.nowMs)
        }
        let thermalCritical = inputs.thermal == .critical
        let memoryCritical = inputs.memoryPressure == .critical
        let overloaded = isQueueOverloaded(inputs)
        if thermalCritical || memoryCritical || overloaded {
            let reason: ProviderDrainReason = thermalCritical ? .thermal : (memoryCritical ? .memory : .overload)
            return ProviderPressureSignal(
                state: .shedding,
                drainReason: reason,
                admitAfterMs: shedAdmitAfterMs,
                shedFraction: 1,
                queueDepth: inputs.queueDepth,
                queueLimit: inputs.queueLimit,
                inflight: inputs.inflight,
                effectiveConcurrency: inputs.effectiveConcurrency,
                thermal: inputs.thermal,
                memoryPressure: inputs.memoryPressure,
                acceptingNewWork: false,
                availableSlots: inputs.availableSlots,
                observedAtMs: inputs.nowMs)
        }
        let elevated = inputs.thermal == .serious || inputs.memoryPressure == .warning
            || isQueueElevated(inputs)
        return ProviderPressureSignal(
            state: elevated ? .elevated : .nominal,
            admitAfterMs: elevated ? 0 : nil,
            shedFraction: 0,
            queueDepth: inputs.queueDepth,
            queueLimit: inputs.queueLimit,
            inflight: inputs.inflight,
            effectiveConcurrency: inputs.effectiveConcurrency,
            thermal: inputs.thermal,
            memoryPressure: inputs.memoryPressure,
            acceptingNewWork: true,
            availableSlots: inputs.availableSlots,
            observedAtMs: inputs.nowMs)
    }
}

extension MemoryPressureMonitor {
    /// Reads the kernel's current memory-pressure level. `DispatchSource` only
    /// delivers warning/critical transitions, so a return to normal is never
    /// reported unless the provider probes it (fixes the critical latch).
    public static func currentKernelLevel() -> MemoryPressureLevel? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &size, nil, 0) == 0 else {
            return nil
        }
        if value >= 4 || (value & 4) != 0 { return .critical }
        if value >= 2 || (value & 2) != 0 { return .warning }
        return .normal
    }
}

extension ProviderLoop {
    internal var pressureSignalsEnabled: Bool {
        ProviderPressureSignals.isEnabled(config: loopConfig.config)
    }

    /// Initialise the advertised capability and first snapshot before the
    /// coordinator connection registers. No-op with the switch off.
    internal func configurePressureSignals() {
        guard pressureSignalsEnabled else { return }
        state.pressureProtocol = ProviderPressureSignal.protocolVersion
        _ = refreshPressureSignal(announce: false)
    }

    internal func mapThermalStateForPressure(_ raw: ProcessInfo.ThermalState) -> ProviderThermalState {
        switch raw {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }

    internal func mapMemoryPressureForSignal(_ level: MemoryPressureLevel) -> ProviderMemoryPressure {
        switch level {
        case .normal: return .normal
        case .warning: return .warning
        case .critical: return .critical
        }
    }

    /// Samples the kernel memory-pressure level so a return to normal clears
    /// the last warning/critical value the dispatch source cannot report.
    internal func pressureMemoryLevel() -> ProviderMemoryPressure {
        return refreshMemoryPressureLevel()
    }

    /// Probes the kernel level and updates the shared box. Called before the
    /// capacity telemetry snapshot regardless of the pressure-signals switch:
    /// with the default switch off nothing else polled recovery, so one
    /// critical event latched `memory_pressure_level=critical` forever.
    @discardableResult
    internal func refreshMemoryPressureLevel() -> ProviderMemoryPressure {
        let kernel = kernelMemoryPressureProbeForTesting?() ?? MemoryPressureMonitor.currentKernelLevel()
        if let kernel, kernel != lastMemoryPressureLevel.value {
            lastMemoryPressureLevel.value = kernel
        }
        return mapMemoryPressureForSignal(lastMemoryPressureLevel.value)
    }

    internal func drainReasonForPressure() -> ProviderDrainReason? {
        if let owner = servingDrain.owner {
            switch owner {
            case .update, .reconnect, .modelSwitch: return .update
            case .lifecycle: return .lifecycle
            case .addonHold: return .addon
            }
        }
        if ownerPausesPublic { return .owner }
        if isShuttingDown { return .lifecycle }
        return nil
    }

    internal func currentPressureInputs(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> ProviderPressurePolicy.Inputs {
        if let override = pressureInputsForTesting { return override() }
        let thermal = mapThermalStateForPressure(ProcessInfo.processInfo.thermalState)
        let memory = pressureMemoryLevel()
        let draining = servingDrain.refusing || ownerPausesPublic || isShuttingDown
        let slots = state.publishedCapacity?.slots ?? []
        let totalConcurrency = slots.reduce(0) { $0 + Int($1.maxConcurrency) }
        let running = slots.reduce(0) { $0 + Int($1.numRunning) }
        let availableSlots = totalConcurrency > 0 ? max(0, totalConcurrency - running) : nil
        return ProviderPressurePolicy.Inputs(
            thermal: thermal,
            memoryPressure: memory,
            draining: draining,
            drainReason: drainReasonForPressure(),
            drainDeadlineMs: draining ? pressureDrainDeadlineMs : nil,
            queueDepth: unreturnedCoordinatorAdmissions.values.reduce(0, +),
            queueLimit: Int(coordinatorQueueBudget.requests),
            inflight: lifecycleRemaining,
            effectiveConcurrency: totalConcurrency,
            availableSlots: availableSlots,
            nowMs: nowMs)
    }

    /// Recomputes and publishes the pressure snapshot on the shared provider
    /// state (read by every heartbeat/registration), optionally firing an
    /// event heartbeat when the state, thermal or memory transition is material.
    @discardableResult
    internal func refreshPressureSignal(
        announce: Bool = true, inputs override: ProviderPressurePolicy.Inputs? = nil
    ) -> ProviderPressureSignal? {
        guard pressureSignalsEnabled else { return nil }
        let inputs = override ?? currentPressureInputs()
        var signal = ProviderPressurePolicy.evaluate(inputs)
        pressureSignalSeq &+= 1
        signal.seq = pressureSignalSeq
        let previous = lastPublishedPressure
        state.pressureProtocol = ProviderPressureSignal.protocolVersion
        state.pressure = signal
        lastPublishedPressure = signal
        if announce, Self.pressureTransitionIsMaterial(previous: previous, current: signal) {
            announcePressureTransition()
        }
        return signal
    }

    internal static func pressureTransitionIsMaterial(
        previous: ProviderPressureSignal?, current: ProviderPressureSignal
    ) -> Bool {
        guard let previous else { return true }
        return previous.state != current.state
            || previous.thermal != current.thermal
            || previous.memoryPressure != current.memoryPressure
            || previous.drainReason != current.drainReason
            || previous.drainDeadlineMs != current.drainDeadlineMs
            || previous.acceptingNewWork != current.acceptingNewWork
    }

    private func announcePressureTransition() {
        switch capacityHeartbeatThrottle.noteMaterialChange(now: .now) {
        case .sendNow:
            trailingHeartbeatTask?.cancel()
            trailingHeartbeatTask = nil
            guard let client = coordinatorClient else { return }
            Task { await client.sendEventHeartbeat() }
        case .scheduled(let after):
            let me = self
            let generation = capacityHeartbeatThrottle.trailingGeneration
            let delayNs = UInt64(max(0, after.components.seconds)) * 1_000_000_000
                + UInt64(max(0, after.components.attoseconds / 1_000_000_000))
            trailingHeartbeatTask = Task {
                try? await Task.sleep(nanoseconds: delayNs)
                if Task.isCancelled { return }
                await me.fireTrailingEventHeartbeat(generation: generation)
            }
        case .coalesced:
            break
        }
    }

    /// Called when a drain begins (and on resume) so the heartbeat/register
    /// pressure object says `accepting_new_work: false` with the drain reason
    /// and deadline before the coordinator can dispatch more work.
    internal func publishPressureDrainState(deadlineMs: Int64?) {
        guard pressureSignalsEnabled else { return }
        pressureDrainDeadlineMs = deadlineMs
        var inputs = currentPressureInputs()
        let draining = servingDrain.refusing || ownerPausesPublic || isShuttingDown
        inputs.draining = draining
        inputs.drainReason = drainReasonForPressure()
        inputs.drainDeadlineMs = draining ? deadlineMs : nil
        _ = refreshPressureSignal(announce: true, inputs: inputs)
    }

    internal func clearPressureDrainState() {
        guard pressureSignalsEnabled else { return }
        pressureDrainDeadlineMs = nil
        _ = refreshPressureSignal(announce: false)
    }

    /// Outbound `provider_drain` extras for the current drain. Nil while the
    /// feature is off so the barrier stays the legacy request-id-only frame.
    internal func pressureDrainNoticeArguments() -> (reason: ProviderDrainReason?, deadlineMs: Int64?)? {
        guard pressureSignalsEnabled else { return nil }
        return (drainReasonForPressure(), pressureDrainDeadlineMs)
    }

    internal func setPressureInputsForTesting(_ make: (() -> ProviderPressurePolicy.Inputs)?) {
        pressureInputsForTesting = make
    }

    internal func setKernelMemoryPressureProbeForTesting(_ probe: (() -> MemoryPressureLevel?)?) {
        kernelMemoryPressureProbeForTesting = probe
    }

    internal func pressureSignalForTesting() -> ProviderPressureSignal? { state.pressure }

    internal func pressureMetricsSampleForLocal() -> PressureMetricsSample? {
        guard pressureSignalsEnabled else { return nil }
        return PressureMetricsSample(pressure: state.pressure, shedRefusals: pressureShedRefusals)
    }

    /// Live predictive shedding decision for a new coordinator request.
    /// Returns nil when the switch is off or the provider is not shedding.
    internal func pressureSheddingDecision() -> ProviderPressureSignal? {
        guard pressureSignalsEnabled else { return nil }
        let signal = ProviderPressurePolicy.evaluate(currentPressureInputs())
        guard signal.state == .shedding else { return nil }
        return signal
    }

    /// Pre-accept shedding gate: refuses new coordinator work with the typed
    /// drain refusal (503 `draining`, retryable, never burns capacity retries)
    /// plus optional `retry_after_ms` / `shed_reason`. Active requests are never
    /// touched. No-op with the switch off.
    internal func rejectIfPressureShedding(
        requestId: String,
        send: SendHandle,
        lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer
    ) -> Bool {
        guard let signal = pressureSheddingDecision() else { return false }
        _ = refreshPressureSignal(announce: true)
        pressureShedRefusals &+= 1
        state.pressureShedRefusals = pressureShedRefusals
        let retryAfter = signal.admitAfterMs ?? ProviderPressurePolicy.shedAdmitAfterMs
        let reason = signal.drainReason ?? .overload
        let base = Self.drainRefusal(modelId: nil, published: state.publishedCapacity)
        let failure = InferenceFailure(
            code: base.code,
            statusCode: base.statusCode,
            errorReason: base.errorReason,
            terminalCause: base.terminalCause,
            attemptUsage: base.attemptUsage,
            rejectionReason: base.rejectionReason,
            availableTokenBudget: base.availableTokenBudget,
            feasibleAfterMs: base.feasibleAfterMs ?? retryAfter,
            capacitySeq: base.capacitySeq,
            toolCheck: base.toolCheck,
            refusal: base.refusal,
            retryAfterMs: retryAfter,
            shedReason: reason)
        lookupReceiptFinalizer.sendTerminal(
            .inferenceError(
                requestId: requestId,
                failure: failure,
                profile: inflightProfiles[requestId]),
            fallbackFailure: .capacity,
            send: send)
        logger.info("[\(requestId)] Pre-accept pressure shed state=shedding reason=\(reason.rawValue) retry_after_ms=\(retryAfter)")
        return true
    }
}
