import Foundation

/// Coarse load tier a provider reports when it is approaching its serving
/// limits. Closed vocabulary; additive on `register`/`heartbeat` `pressure`.
public enum ProviderPressureState: String, Codable, Sendable, Equatable, CaseIterable {
    case nominal
    case elevated
    case shedding
    case draining
}

/// Wire counterpart of `ProcessInfo.ThermalState` (matches `ThermalState` in
/// Enums.swift, kept separate so the pressure signal stays a self-contained
/// protocol type).
public enum ProviderThermalState: String, Codable, Sendable, Equatable, CaseIterable {
    case nominal
    case fair
    case serious
    case critical
}

/// Coarse unified-memory pressure as the provider observes it, distinct from
/// the numeric `system_metrics.memory_pressure` ratio.
public enum ProviderMemoryPressure: String, Codable, Sendable, Equatable, CaseIterable {
    case normal
    case warning
    case critical
}

/// Closed wire vocabulary for why a provider is draining or refusing new work.
/// Mirrors the local drain owners plus pressure triggers; unknown future raw
/// values decode as nil.
public enum ProviderDrainReason: String, Codable, Sendable, Equatable, CaseIterable {
    case update
    case lifecycle
    case owner
    case addon
    case thermal
    case memory
    case overload
    case unknown

    /// Maps the loop's local drain owner onto the wire vocabulary.
    public init(owner: String) {
        switch owner {
        case "update", "reconnect", "modelSwitch": self = .update
        case "lifecycle": self = .lifecycle
        case "addonHold": self = .addon
        case "owner": self = .owner
        default: self = .unknown
        }
    }
}

/// Optional pressure/drain snapshot published on `register` and `heartbeat`.
/// Every field except `state` is optional and omitted when nil, so legacy
/// frames stay byte identical and old coordinators ignore the object entirely.
public struct ProviderPressureSignal: Sendable, Codable, Equatable {
    /// Protocol version advertised by `register.pressure_protocol` and
    /// `heartbeat.pressure_protocol`.
    public static let protocolVersion = 1
    public static let maxAdmitAfterMs: Int64 = 600_000

    public var state: ProviderPressureState
    public var drainReason: ProviderDrainReason?
    /// How long the coordinator should wait before sending new work.
    public var admitAfterMs: Int64?
    /// Share of new work this provider is shedding, clamped to `[0, 1]`.
    public var shedFraction: Double?
    public var queueDepth: Int?
    public var queueLimit: Int?
    public var inflight: Int?
    public var effectiveConcurrency: Int?
    public var thermal: ProviderThermalState?
    public var memoryPressure: ProviderMemoryPressure?
    public var acceptingNewWork: Bool?
    /// Unix milliseconds by which the provider expects to finish draining.
    public var drainDeadlineMs: Int64?
    public var availableSlots: Int?
    /// Unix milliseconds at which the sample was observed.
    public var observedAtMs: Int64?
    /// Monotonic sequence for this connection, so the coordinator can order
    /// snapshots and reject stale regressions.
    public var seq: UInt64?

    public init(
        state: ProviderPressureState = .nominal,
        drainReason: ProviderDrainReason? = nil,
        admitAfterMs: Int64? = nil,
        shedFraction: Double? = nil,
        queueDepth: Int? = nil,
        queueLimit: Int? = nil,
        inflight: Int? = nil,
        effectiveConcurrency: Int? = nil,
        thermal: ProviderThermalState? = nil,
        memoryPressure: ProviderMemoryPressure? = nil,
        acceptingNewWork: Bool? = nil,
        drainDeadlineMs: Int64? = nil,
        availableSlots: Int? = nil,
        observedAtMs: Int64? = nil,
        seq: UInt64? = nil
    ) {
        self.state = state
        self.drainReason = drainReason
        self.admitAfterMs = admitAfterMs.map(Self.clampAdmitAfter)
        self.shedFraction = shedFraction.map(Self.clampFraction)
        self.queueDepth = queueDepth.map { max(0, $0) }
        self.queueLimit = queueLimit.map { max(0, $0) }
        self.inflight = inflight.map { max(0, $0) }
        self.effectiveConcurrency = effectiveConcurrency.map { max(0, $0) }
        self.thermal = thermal
        self.memoryPressure = memoryPressure
        self.acceptingNewWork = acceptingNewWork
        self.drainDeadlineMs = drainDeadlineMs
        self.availableSlots = availableSlots.map { max(0, $0) }
        self.observedAtMs = observedAtMs
        self.seq = seq
    }

    private static func clampAdmitAfter(_ value: Int64) -> Int64 {
        min(max(0, value), maxAdmitAfterMs)
    }

    private static func clampFraction(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(0, value), 1)
    }

    enum CodingKeys: String, CodingKey {
        case state
        case drainReason = "drain_reason"
        case admitAfterMs = "admit_after_ms"
        case shedFraction = "shed_fraction"
        case queueDepth = "queue_depth"
        case queueLimit = "queue_limit"
        case inflight
        case effectiveConcurrency = "effective_concurrency"
        case thermal
        case memoryPressure = "memory_pressure"
        case acceptingNewWork = "accepting_new_work"
        case drainDeadlineMs = "drain_deadline_ms"
        case availableSlots = "available_slots"
        case observedAtMs = "observed_at_ms"
        case seq
    }

    /// Closed enums fold unknown raw values to their benign defaults and
    /// unknown optional reasons to nil, like the other closed provider
    /// vocabularies, so a newer provider never breaks an older decoder.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let state = (try c.decodeIfPresent(String.self, forKey: .state))
            .flatMap(ProviderPressureState.init(rawValue:)) ?? .nominal
        let drainReason = (try c.decodeIfPresent(String.self, forKey: .drainReason))
            .flatMap(ProviderDrainReason.init(rawValue:))
        let admitAfterMs = try c.decodeIfPresent(Int64.self, forKey: .admitAfterMs)
        let shedFraction = try c.decodeIfPresent(Double.self, forKey: .shedFraction)
        let queueDepth = try c.decodeIfPresent(Int.self, forKey: .queueDepth)
        let queueLimit = try c.decodeIfPresent(Int.self, forKey: .queueLimit)
        let inflight = try c.decodeIfPresent(Int.self, forKey: .inflight)
        let effectiveConcurrency = try c.decodeIfPresent(Int.self, forKey: .effectiveConcurrency)
        let thermal = (try c.decodeIfPresent(String.self, forKey: .thermal))
            .flatMap(ProviderThermalState.init(rawValue:))
        let memoryPressure = (try c.decodeIfPresent(String.self, forKey: .memoryPressure))
            .flatMap(ProviderMemoryPressure.init(rawValue:))
        self.init(
            state: state,
            drainReason: drainReason,
            admitAfterMs: admitAfterMs,
            shedFraction: shedFraction,
            queueDepth: queueDepth,
            queueLimit: queueLimit,
            inflight: inflight,
            effectiveConcurrency: effectiveConcurrency,
            thermal: thermal,
            memoryPressure: memoryPressure,
            acceptingNewWork: try c.decodeIfPresent(Bool.self, forKey: .acceptingNewWork),
            drainDeadlineMs: try c.decodeIfPresent(Int64.self, forKey: .drainDeadlineMs),
            availableSlots: try c.decodeIfPresent(Int.self, forKey: .availableSlots),
            observedAtMs: try c.decodeIfPresent(Int64.self, forKey: .observedAtMs),
            seq: try c.decodeIfPresent(UInt64.self, forKey: .seq))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(drainReason, forKey: .drainReason)
        try c.encodeIfPresent(admitAfterMs, forKey: .admitAfterMs)
        try c.encodeIfPresent(shedFraction, forKey: .shedFraction)
        try c.encodeIfPresent(queueDepth, forKey: .queueDepth)
        try c.encodeIfPresent(queueLimit, forKey: .queueLimit)
        try c.encodeIfPresent(inflight, forKey: .inflight)
        try c.encodeIfPresent(effectiveConcurrency, forKey: .effectiveConcurrency)
        try c.encodeIfPresent(thermal, forKey: .thermal)
        try c.encodeIfPresent(memoryPressure, forKey: .memoryPressure)
        try c.encodeIfPresent(acceptingNewWork, forKey: .acceptingNewWork)
        try c.encodeIfPresent(drainDeadlineMs, forKey: .drainDeadlineMs)
        try c.encodeIfPresent(availableSlots, forKey: .availableSlots)
        try c.encodeIfPresent(observedAtMs, forKey: .observedAtMs)
        try c.encodeIfPresent(seq, forKey: .seq)
    }
}

/// Optional extra fields for the existing `provider_drain` frame. The legacy
/// `drainBarrier(requestId)` case encodes the exact old shape; this notice is
/// used only when a reason or deadline rides alongside `request_id`.
public struct ProviderDrainNotice: Sendable, Equatable {
    public var requestId: String
    public var drainReason: ProviderDrainReason?
    public var drainDeadlineMs: Int64?

    public init(
        requestId: String,
        drainReason: ProviderDrainReason? = nil,
        drainDeadlineMs: Int64? = nil
    ) {
        self.requestId = requestId
        self.drainReason = drainReason
        self.drainDeadlineMs = drainDeadlineMs
    }
}

extension ProviderMessage {
    /// `pressure` is an optional nested object; it is omitted when nil so
    /// legacy frames stay byte-identical.
    static func encodePressure(
        _ pressure: ProviderPressureSignal?, into container: inout KeyedEncodingContainer<CodingKeys>
    ) throws {
        guard let pressure else { return }
        try container.encode(pressure, forKey: .pressure)
    }

    /// A missing, null, malformed, or future-shaped `pressure` object decodes
    /// as absent rather than failing the whole frame, like the other closed
    /// provider vocabularies.
    static func decodePressure(from container: KeyedDecodingContainer<CodingKeys>) -> ProviderPressureSignal? {
        do {
            return try container.decodeIfPresent(ProviderPressureSignal.self, forKey: .pressure)
        } catch {
            return nil
        }
    }
}
