import Dispatch
import Foundation

/// Default-on redesign of provider OOM detection and containment.
///
/// With `[provider] oom_containment = false` (or
/// `DARKBLOOM_PROVIDER_OOM_CONTAINMENT=0`), none of this code runs and the
/// parent memory-protection path is unchanged byte for byte. With it on
/// (default), the provider samples kernel pressure and reclaimable OS memory
/// headroom on a bounded cadence, drives an explicit hysteresis state machine,
/// and applies an escalating containment ladder: reclaim reclaimable buffers,
/// refuse new coordinator admissions, then cancel active requests once under
/// sustained critical pressure before macOS jetsam kills the process. The same
/// switch also persists a bounded OOM journal so a crash loop backs off new
/// admissions on the next launch.
public enum OOMContainment {
    /// Canonical process override: `1`/`on` enables, `0`/`off` disables, any
    /// other value defers to `[provider] oom_containment`.
    public static let environmentKey = "DARKBLOOM_PROVIDER_OOM_CONTAINMENT"
    /// `0` keeps `serving` or `idle` in the heartbeat while admissions are refused.
    public static let heartbeatEnvironmentKey = "DARKBLOOM_OOM_CONTAINMENT_HEARTBEAT"
    public static let betaFeatureID = "oom-containment"
    public static let markerSchemaVersion = 2
    public static let journalSchemaVersion = 1

    /// Pure resolver. An explicit environment value wins over the config
    /// switch; unknown values fall through to config (default true).
    public static func isEnabled(
        config: ProviderConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        {
            switch raw {
            case "1", "true", "on", "yes": return true
            case "0", "false", "off", "no": return false
            default: break
            }
        }
        return config.provider.oomContainment
    }

    static func reportsRefusalInHeartbeat(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[heartbeatEnvironmentKey] != "0"
    }
}

/// Monotonic millisecond clock for the containment state machine. Tests pass
/// synthetic timestamps into `OOMMemorySample`; production uses this clock.
public enum OOMContainmentClock {
    public static func monotonicNowMs() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }

    public static func epochSeconds(fromMs ms: Int64) -> Double {
        Double(ms) / 1000.0
    }
}

/// Severity derived from two independent signals: the kernel pressure level and
/// the sampled OS memory headroom. Either one can escalate; the worse wins.
public enum OOMContainmentSeverity: String, Sendable, Equatable {
    case nominal
    case warning
    case critical
}

public struct OOMContainmentPolicy: Sendable, Equatable {
    public var warningAvailableBytes: UInt64
    public var criticalAvailableBytes: UInt64
    /// Optional emergency floor below which `.critical` is declared even while
    /// the kernel pressure level is still `.normal`. When `nil`, `.normal`
    /// uses `criticalAvailableBytes` directly (used by explicit test policies).
    /// `standard(physicalBytes:)` sets this to a genuine emergency floor well
    /// below the 90% `UnifiedMemoryCap` OS reserve so healthy Macs near cap
    /// with `kernelLevel == .normal` do not false-shed or cancel active work.
    public var normalKernelCriticalAvailableBytes: UInt64?
    /// Minimum spacing between reclaim actions while pressure stays elevated.
    public var reclaimIntervalMs: Int64
    /// Continuous non-critical time required to leave shedding/containing for
    /// recovering, and then to clear the marker and release admission refusal.
    public var recoveryHoldMs: Int64
    /// Continuous nominal time required to step guarded -> nominal.
    public var guardedHoldMs: Int64
    /// Sustained critical time in shedding before active requests are cancelled.
    public var containAfterMs: Int64
    /// Retry hint sent on admission refusals while shedding/containing/recovering.
    public var shedRetryAfterMs: Int64
    /// Cadence of the background headroom/kernel-level sampler.
    public var sampleIntervalMs: Int64
    /// Window in which prior detected OOMs count toward crash-loop backoff.
    public var crashloopWindowMs: Int64
    /// Detected OOMs in the window needed before startup backoff applies.
    public var crashloopThreshold: Int
    public var baseBackoffMs: Int64
    public var maxBackoffMs: Int64

    public init(
        warningAvailableBytes: UInt64 = 4 * 1024 * 1024 * 1024,
        criticalAvailableBytes: UInt64 = 2 * 1024 * 1024 * 1024,
        normalKernelCriticalAvailableBytes: UInt64? = nil,
        reclaimIntervalMs: Int64 = 1_000,
        recoveryHoldMs: Int64 = 30_000,
        guardedHoldMs: Int64 = 60_000,
        containAfterMs: Int64 = 2_000,
        shedRetryAfterMs: Int64 = 1_500,
        sampleIntervalMs: Int64 = 1_000,
        crashloopWindowMs: Int64 = 600_000,
        crashloopThreshold: Int = 2,
        baseBackoffMs: Int64 = 30_000,
        maxBackoffMs: Int64 = 300_000
    ) {
        self.warningAvailableBytes = warningAvailableBytes
        self.criticalAvailableBytes = criticalAvailableBytes
        self.normalKernelCriticalAvailableBytes = normalKernelCriticalAvailableBytes
        self.reclaimIntervalMs = reclaimIntervalMs
        self.recoveryHoldMs = recoveryHoldMs
        self.guardedHoldMs = guardedHoldMs
        self.containAfterMs = containAfterMs
        self.shedRetryAfterMs = shedRetryAfterMs
        self.sampleIntervalMs = sampleIntervalMs
        self.crashloopWindowMs = crashloopWindowMs
        self.crashloopThreshold = crashloopThreshold
        self.baseBackoffMs = baseBackoffMs
        self.maxBackoffMs = maxBackoffMs
    }

    /// Thresholds stay well below the 90% `UnifiedMemoryCap` OS reserve across
    /// every Apple Silicon tier (16 GiB–512 GiB):
    /// - `warningAvailableBytes`: `1 GiB`–`4 GiB` (`physicalBytes / 32`, clamped)
    /// - `criticalAvailableBytes`: `512 MiB`–`2 GiB` (`physicalBytes / 64`, clamped),
    ///   effective when macOS reports `.warning` kernel pressure
    /// - `normalKernelCriticalAvailableBytes`: `512 MiB` emergency floor when
    ///   macOS still reports `.normal` kernel pressure, preventing healthy Macs
    ///   at 90% utilization from false-shedding or cancelling active requests.
    public static func standard(physicalBytes: UInt64) -> OOMContainmentPolicy {
        let mib: UInt64 = 1024 * 1024
        let gib: UInt64 = 1024 * mib
        let warning = min(4 * gib, max(1 * gib, physicalBytes / 32))
        let critical = min(2 * gib, max(512 * mib, min(physicalBytes / 64, warning)))
        let normalKernelCritical = min(512 * mib, critical)
        return OOMContainmentPolicy(
            warningAvailableBytes: warning,
            criticalAvailableBytes: critical,
            normalKernelCriticalAvailableBytes: normalKernelCritical)
    }

    public func severity(
        kernelLevel: MemoryPressureLevel,
        availableBytes: UInt64
    ) -> OOMContainmentSeverity {
        if kernelLevel == .critical {
            return .critical
        }
        if kernelLevel == .warning {
            return availableBytes <= criticalAvailableBytes ? .critical : .warning
        }
        let normalCritical = min(
            criticalAvailableBytes,
            normalKernelCriticalAvailableBytes ?? criticalAvailableBytes)
        if availableBytes <= normalCritical {
            return .critical
        }
        if availableBytes <= warningAvailableBytes {
            return .warning
        }
        return .nominal
    }

    /// Exponential startup backoff for repeated detected OOMs inside the
    /// crash-loop window. One OOM is normal recovery; the threshold-th OOM
    /// starts at `baseBackoffMs`, each further OOM doubles to `maxBackoffMs`.
    public func startupBackoffMs(recentOOMCount: Int) -> Int64 {
        guard crashloopThreshold > 0, recentOOMCount >= crashloopThreshold else { return 0 }
        var delay = max(0, baseBackoffMs)
        let doublings = max(0, recentOOMCount - crashloopThreshold)
        for _ in 0..<doublings {
            if delay >= maxBackoffMs / 2 {
                delay = maxBackoffMs
                break
            }
            delay *= 2
        }
        return min(max(0, delay), max(0, maxBackoffMs))
    }
}

/// One sampled observation. Pure data so tests drive exact transitions.
public struct OOMMemorySample: Sendable, Equatable {
    public var nowMs: Int64
    public var kernelLevel: MemoryPressureLevel
    public var availableBytes: UInt64
    public var physicalBytes: UInt64
    public var footprintBytes: UInt64
    public var mlxActiveBytes: UInt64
    public var mlxPeakBytes: UInt64
    public var mlxCacheBytes: UInt64

    public init(
        nowMs: Int64,
        kernelLevel: MemoryPressureLevel = .normal,
        availableBytes: UInt64,
        physicalBytes: UInt64 = 0,
        footprintBytes: UInt64 = 0,
        mlxActiveBytes: UInt64 = 0,
        mlxPeakBytes: UInt64 = 0,
        mlxCacheBytes: UInt64 = 0
    ) {
        self.nowMs = nowMs
        self.kernelLevel = kernelLevel
        self.availableBytes = availableBytes
        self.physicalBytes = physicalBytes
        self.footprintBytes = footprintBytes
        self.mlxActiveBytes = mlxActiveBytes
        self.mlxPeakBytes = mlxPeakBytes
        self.mlxCacheBytes = mlxCacheBytes
    }
}

public enum OOMContainmentState: String, Codable, Sendable, Equatable {
    case nominal
    case guarded
    case shedding
    case containing
    case recovering
    case backoff
}

public struct OOMContainmentRefusal: Sendable, Equatable {
    public var state: OOMContainmentState
    public var retryAfterMs: Int64
    public var reason: ProviderDrainReason

    public init(state: OOMContainmentState, retryAfterMs: Int64, reason: ProviderDrainReason) {
        self.state = state
        self.retryAfterMs = retryAfterMs
        self.reason = reason
    }
}

public enum OOMContainmentEvent: String, Sendable, Equatable {
    case enteredGuarded = "entered_guarded"
    case enteredShedding = "entered_shedding"
    case enteredContaining = "entered_containing"
    case enteredRecovering = "entered_recovering"
    case recoveredGuarded = "recovered_guarded"
    case recoveredNominal = "recovered_nominal"
    case backoffEnded = "backoff_ended"

    public var severity: TelemetrySeverity {
        switch self {
        case .enteredShedding, .enteredContaining: return .error
        case .enteredGuarded, .enteredRecovering: return .warn
        case .recoveredGuarded, .recoveredNominal, .backoffEnded: return .info
        }
    }

    /// Fixed public line; variable fields ride low-cardinality telemetry fields.
    public var message: String {
        switch self {
        case .enteredGuarded: return "memory warning — reclaimed cache and entered guarded state"
        case .enteredShedding: return "critical memory pressure — shedding new admissions"
        case .enteredContaining: return "sustained critical memory pressure — cancelling active requests"
        case .enteredRecovering: return "memory pressure eased — holding admission refusal"
        case .recoveredGuarded: return "memory pressure recovered — resuming admissions"
        case .recoveredNominal: return "memory pressure nominal — containment idle"
        case .backoffEnded: return "OOM crash-loop backoff ended"
        }
    }
}

public struct OOMContainmentActions: Sendable, Equatable {
    public var state: OOMContainmentState = .nominal
    public var severity: OOMContainmentSeverity = .nominal
    public var reclaimCache = false
    public var writeMarker = false
    public var clearMarker = false
    public var refuseAdmissions = false
    public var cancelActiveRequests = false
    public var retryAfterMs: Int64?
    public var events: [OOMContainmentEvent] = []

    public init() {}
}

/// Pure containment state machine. Every transition is a function of the
/// sampled observation and timestamps; I/O, caches and request cancellation
/// are returned as actions for the controller/wiring to apply.
///
/// Ladder:
///   nominal -> guarded (warning): reclaim cache, keep serving.
///   guarded/nominal -> shedding (critical): reclaim, write marker, refuse
///       new coordinator admissions with retry hint.
///   shedding -> containing (critical >= containAfterMs): cancel active
///       requests once, refresh marker, keep refusing admissions.
///   shedding/containing -> recovering (non-critical): keep refusing until
///       recoveryHoldMs of continuous non-critical pressure.
///   recovering -> guarded once calm: clear marker, release admission refusal;
///       guarded -> nominal after guardedHoldMs of continuous nominal pressure.
/// Any critical observation during recovering immediately re-enters shedding.
public struct OOMContainmentStateMachine: Sendable, Equatable {
    public let policy: OOMContainmentPolicy
    public private(set) var state: OOMContainmentState
    public private(set) var stateSinceMs: Int64
    public private(set) var lastSeverity: OOMContainmentSeverity = .nominal
    public private(set) var calmSinceMs: Int64?
    public private(set) var backoffUntilMs: Int64?
    public private(set) var containedThisEpisode = false
    public private(set) var peakFootprintBytes: UInt64 = 0
    public private(set) var minAvailableBytes: UInt64 = .max
    public private(set) var eventSequence: UInt64 = 0
    private var lastReclaimMs: Int64?

    public init(
        policy: OOMContainmentPolicy = OOMContainmentPolicy(),
        initialBackoffMs: Int64 = 0,
        nowMs: Int64 = 0
    ) {
        self.policy = policy
        let backoff = max(0, initialBackoffMs)
        if backoff > 0 {
            self.state = .backoff
            self.backoffUntilMs = nowMs &+ backoff
        } else {
            self.state = .nominal
            self.backoffUntilMs = nil
        }
        self.stateSinceMs = nowMs
    }

    public var isRefusingAdmissions: Bool {
        switch state {
        case .shedding, .containing, .recovering, .backoff: return true
        case .nominal, .guarded: return false
        }
    }

    public var isMarkerActive: Bool {
        switch state {
        case .shedding, .containing, .recovering: return true
        case .nominal, .guarded, .backoff: return false
        }
    }

    public func admissionRefusal(nowMs: Int64) -> OOMContainmentRefusal? {
        switch state {
        case .nominal, .guarded:
            return nil
        case .backoff:
            let remaining = (backoffUntilMs ?? nowMs) - nowMs
            guard remaining > 0 else { return nil }
            return OOMContainmentRefusal(state: .backoff, retryAfterMs: remaining, reason: .memory)
        case .shedding, .containing, .recovering:
            return OOMContainmentRefusal(
                state: state,
                retryAfterMs: max(1, policy.shedRetryAfterMs),
                reason: .memory)
        }
    }

    private mutating func noteReclaim(
        nowMs: Int64,
        force: Bool,
        _ actions: inout OOMContainmentActions
    ) {
        let due = force || lastReclaimMs == nil
            || nowMs - (lastReclaimMs ?? nowMs) >= policy.reclaimIntervalMs
        guard due else { return }
        actions.reclaimCache = true
        lastReclaimMs = nowMs
    }

    public mutating func step(_ sample: OOMMemorySample) -> OOMContainmentActions {
        let now = sample.nowMs
        let severity = policy.severity(
            kernelLevel: sample.kernelLevel, availableBytes: sample.availableBytes)
        lastSeverity = severity
        peakFootprintBytes = max(peakFootprintBytes, sample.footprintBytes)
        minAvailableBytes = min(minAvailableBytes, sample.availableBytes)

        var actions = OOMContainmentActions()
        actions.severity = severity

        // Startup crash-loop backoff: hold new admissions until the deadline,
        // unless critical pressure arrives (which escalates immediately).
        if state == .backoff {
            if severity == .critical {
                state = .shedding
                stateSinceMs = now
                calmSinceMs = nil
                containedThisEpisode = false
                backoffUntilMs = nil
                eventSequence &+= 1
                actions.events.append(.enteredShedding)
                actions.writeMarker = true
                actions.refuseAdmissions = true
                actions.retryAfterMs = policy.shedRetryAfterMs
                noteReclaim(nowMs: now, force: true, &actions)
                actions.state = state
                return actions
            }
            let nowMs = now
            if let until = backoffUntilMs, nowMs < until {
                actions.refuseAdmissions = true
                actions.retryAfterMs = until - nowMs
                if severity == .warning {
                    noteReclaim(nowMs: nowMs, force: false, &actions)
                }
                actions.state = state
                return actions
            }
            backoffUntilMs = nil
            eventSequence &+= 1
            actions.events.append(.backoffEnded)
            stateSinceMs = now
            calmSinceMs = nil
            if severity == .warning {
                state = .guarded
                noteReclaim(nowMs: now, force: true, &actions)
            } else {
                state = .nominal
            }
            actions.state = state
            return actions
        }

        switch state {
        case .backoff:
            state = .nominal
            stateSinceMs = now

        case .nominal, .guarded:
            if severity == .critical {
                state = .shedding
                stateSinceMs = now
                calmSinceMs = nil
                containedThisEpisode = false
                eventSequence &+= 1
                actions.events.append(.enteredShedding)
                actions.writeMarker = true
                actions.refuseAdmissions = true
                actions.retryAfterMs = policy.shedRetryAfterMs
                noteReclaim(nowMs: now, force: true, &actions)
            } else if severity == .warning {
                if state == .nominal {
                    state = .guarded
                    stateSinceMs = now
                    eventSequence &+= 1
                    actions.events.append(.enteredGuarded)
                    noteReclaim(nowMs: now, force: true, &actions)
                } else {
                    noteReclaim(nowMs: now, force: false, &actions)
                }
                calmSinceMs = nil
            } else if state == .guarded {
                if calmSinceMs == nil { calmSinceMs = now }
                if now - (calmSinceMs ?? now) >= policy.guardedHoldMs {
                    state = .nominal
                    stateSinceMs = now
                    calmSinceMs = nil
                    eventSequence &+= 1
                    actions.events.append(.recoveredNominal)
                }
            }

        case .shedding, .containing, .recovering:
            if severity == .critical {
                calmSinceMs = nil
                if state == .recovering {
                    state = .shedding
                    stateSinceMs = now
                    containedThisEpisode = false
                    eventSequence &+= 1
                    actions.events.append(.enteredShedding)
                    actions.writeMarker = true
                    noteReclaim(nowMs: now, force: true, &actions)
                } else if state == .shedding {
                    noteReclaim(nowMs: now, force: false, &actions)
                    if !containedThisEpisode, now - stateSinceMs >= policy.containAfterMs {
                        state = .containing
                        stateSinceMs = now
                        containedThisEpisode = true
                        eventSequence &+= 1
                        actions.events.append(.enteredContaining)
                        actions.writeMarker = true
                        actions.cancelActiveRequests = true
                        noteReclaim(nowMs: now, force: true, &actions)
                    }
                } else {
                    noteReclaim(nowMs: now, force: false, &actions)
                }
                actions.refuseAdmissions = true
                actions.retryAfterMs = policy.shedRetryAfterMs
            } else {
                if state == .shedding || state == .containing {
                    state = .recovering
                    stateSinceMs = now
                    calmSinceMs = now
                    eventSequence &+= 1
                    actions.events.append(.enteredRecovering)
                }
                if calmSinceMs == nil { calmSinceMs = now }
                if severity == .warning {
                    noteReclaim(nowMs: now, force: false, &actions)
                }
                let calmFor = now - (calmSinceMs ?? now)
                if calmFor >= policy.recoveryHoldMs {
                    state = .guarded
                    stateSinceMs = now
                    calmSinceMs = severity == .nominal ? now : nil
                    eventSequence &+= 1
                    actions.clearMarker = true
                    actions.events.append(.recoveredGuarded)
                } else {
                    actions.refuseAdmissions = true
                    actions.retryAfterMs = policy.shedRetryAfterMs
                }
            }
        }

        actions.state = state
        return actions
    }
}

public struct OOMContainmentHooks: Sendable {
    public var reclaimCache: @Sendable () -> Void
    public var writeMarker: @Sendable (OOMContainmentMarker) -> Void
    public var clearMarker: @Sendable () -> Void
    public var cancelActiveRequests: @Sendable () -> Void
    public var emit: @Sendable (OOMContainmentEvent, OOMContainmentState, OOMMemorySample) -> Void
    public var recordJournal: @Sendable (OOMContainmentJournal.Entry) -> Void

    public init(
        reclaimCache: @escaping @Sendable () -> Void = {},
        writeMarker: @escaping @Sendable (OOMContainmentMarker) -> Void = { _ in },
        clearMarker: @escaping @Sendable () -> Void = {},
        cancelActiveRequests: @escaping @Sendable () -> Void = {},
        emit: @escaping @Sendable (OOMContainmentEvent, OOMContainmentState, OOMMemorySample) -> Void = { _, _, _ in },
        recordJournal: @escaping @Sendable (OOMContainmentJournal.Entry) -> Void = { _ in }
    ) {
        self.reclaimCache = reclaimCache
        self.writeMarker = writeMarker
        self.clearMarker = clearMarker
        self.cancelActiveRequests = cancelActiveRequests
        self.emit = emit
        self.recordJournal = recordJournal
    }
}

/// Thread-safe owner of the state machine, periodic sampler, marker lifecycle
/// and action application. MLX-free so tests exercise the full controller.
public final class OOMContainmentController: @unchecked Sendable {
    public struct Snapshot: Sendable, Equatable {
        public var state: OOMContainmentState
        public var stateSinceMs: Int64
        public var lastSeverity: OOMContainmentSeverity
        public var containedThisEpisode: Bool
        public var backoffUntilMs: Int64?
        public var peakFootprintBytes: UInt64
        public var minAvailableBytes: UInt64
        public var eventSequence: UInt64
        public var markerActive: Bool
        public var sampleIntervalMs: Int64
    }

    private let stateLock = NSLock()
    private let applyLock = NSLock()
    private var machine: OOMContainmentStateMachine
    private let hooks: OOMContainmentHooks
    private let queue = DispatchQueue(label: "dev.darkbloom.oom-containment")
    private var timer: DispatchSourceTimer?
    private var markerActive = false
    private var markerSequence: UInt64 = 0

    public init(
        policy: OOMContainmentPolicy = OOMContainmentPolicy(),
        startupBackoffMs: Int64 = 0,
        nowMs: Int64 = 0,
        hooks: OOMContainmentHooks = OOMContainmentHooks()
    ) {
        self.machine = OOMContainmentStateMachine(
            policy: policy, initialBackoffMs: startupBackoffMs, nowMs: nowMs)
        self.hooks = hooks
    }

    public func snapshot() -> Snapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return Snapshot(
            state: machine.state,
            stateSinceMs: machine.stateSinceMs,
            lastSeverity: machine.lastSeverity,
            containedThisEpisode: machine.containedThisEpisode,
            backoffUntilMs: machine.backoffUntilMs,
            peakFootprintBytes: machine.peakFootprintBytes,
            minAvailableBytes: machine.minAvailableBytes,
            eventSequence: machine.eventSequence,
            markerActive: markerActive,
            sampleIntervalMs: machine.policy.sampleIntervalMs)
    }

    public func admissionRefusal(nowMs: Int64) -> OOMContainmentRefusal? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return machine.admissionRefusal(nowMs: nowMs)
    }

    @discardableResult
    public func tick(_ sample: OOMMemorySample) -> OOMContainmentActions {
        applyLock.lock()
        defer { applyLock.unlock() }

        stateLock.lock()
        let actions = machine.step(sample)
        var marker: OOMContainmentMarker?
        if actions.writeMarker {
            markerSequence &+= 1
            marker = OOMContainmentMarker(
                pid: ProcessInfo.processInfo.processIdentifier,
                epochSeconds: Date().timeIntervalSince1970,
                peakMemoryBytes: max(sample.mlxPeakBytes, max(sample.footprintBytes, sample.mlxActiveBytes)),
                availableBytesAtEvent: sample.availableBytes,
                modelId: nil,
                schemaVersion: OOMContainment.markerSchemaVersion,
                state: actions.state.rawValue,
                minAvailableBytes: machine.minAvailableBytes == .max ? nil : machine.minAvailableBytes,
                peakFootprintBytes: machine.peakFootprintBytes,
                sequence: markerSequence,
                event: actions.events.last?.rawValue)
            markerActive = true
        }
        var didClearMarker = false
        if actions.clearMarker, markerActive {
            markerActive = false
            didClearMarker = true
        }
        let stateForJournal = actions.state
        stateLock.unlock()

        if actions.reclaimCache { hooks.reclaimCache() }
        if let marker { hooks.writeMarker(marker) }
        if didClearMarker { hooks.clearMarker() }
        if actions.cancelActiveRequests { hooks.cancelActiveRequests() }

        for event in actions.events {
            hooks.emit(event, actions.state, sample)
            if event == .enteredShedding || event == .enteredContaining {
                hooks.recordJournal(OOMContainmentJournal.Entry(
                    kind: .containment,
                    epochSeconds: Date().timeIntervalSince1970,
                    source: "containment",
                    reportName: nil,
                    pressure: stateForJournal.rawValue,
                    peakMemoryBytes: max(sample.mlxPeakBytes, max(sample.footprintBytes, sample.mlxActiveBytes)),
                    detectSource: nil))
            }
        }
        return actions
    }

    /// Starts the periodic sampler and drives `tick`. The kernel dispatch source
    /// also calls `tick` immediately on warning/critical events; this timer
    /// catches headroom growth between events and kernel-level recovery, which
    /// the dispatch source never reports as a normal event.
    public func startSampling(sampleProvider: @escaping @Sendable () -> OOMMemorySample) {
        let interval: Int64
        stateLock.lock()
        interval = machine.policy.sampleIntervalMs
        timer?.cancel()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(
            deadline: .now() + .milliseconds(Int(max(50, interval))),
            repeating: .milliseconds(Int(max(50, interval))),
            leeway: .milliseconds(50))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.tick(sampleProvider())
        }
        timer = source
        stateLock.unlock()
        source.resume()
    }

    /// Cancels the sampler. A graceful stop clears an active marker so a
    /// controlled exit is never attributed as an OOM on the next launch.
    public func stop(graceful: Bool = true) {
        stateLock.lock()
        timer?.cancel()
        timer = nil
        var shouldClearMarker = false
        if graceful, markerActive {
            markerActive = false
            shouldClearMarker = true
        }
        stateLock.unlock()
        if shouldClearMarker { hooks.clearMarker() }
    }
}
