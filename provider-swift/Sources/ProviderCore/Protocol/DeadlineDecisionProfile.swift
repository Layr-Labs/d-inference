// Optional, closed diagnostic fields for one provider engine submission.
// Mirror: coordinator/protocol/profile_deadline.go.

import Foundation

public enum DeadlineVerdict: String, ProfilerFoldingEnum {
    case accepted
    case deadlineUnreachable = "deadline_unreachable"
    case expiredBeforeSubmit = "expired_before_submit"
    /// The call was cancelled without returning an engine verdict. This does
    /// not assert whether the engine briefly accepted the request.
    case cancelled
    case other
}

public enum DeadlineContinuation: String, ProfilerFoldingEnum {
    case expired
    case cancelled
    case other
}

public enum DeadlineProjection: String, ProfilerFoldingEnum {
    case bounded
    case unbounded
    case notAttempted = "not_attempted"
    case other
}

/// Why no service-time prediction was used. This includes ordinary submit and
/// a guarded idle native-media observation with bounded work but unknown time.
/// Engine projection failures are reported separately in `unboundedReason`.
public enum DeadlineProjectionReason: String, ProfilerFoldingEnum {
    case noDeadline = "no_deadline"
    case modeOff = "mode_off"
    case unsupportedScheduler = "unsupported_scheduler"
    case multimodal
    case unmeasuredPrefill = "unmeasured_prefill"
    case other
}

/// Which rule set the prefill rate passed to the engine's projection
/// (`EngineV2Bridge.targetFirstTokenDeadlineAdmission`). Diagnostic only.
/// Mirror: coordinator/protocol/profile_deadline.go.
public enum DeadlinePrefillRateSource: String, ProfilerFoldingEnum {
    /// The isolated prefill average, as observed.
    case isolatedAverage = "isolated_average"
    /// Lifted to the calibration anchor's floor fraction
    /// (`IsolatedPrefillAdmissionRate.anchorFloorFraction`).
    case anchorFloor = "anchor_floor"
    /// Expired evidence on an idle Mac at nominal posture, priced at the anchor.
    case anchorStale = "anchor_stale"
    /// Tightened by a fresh prompt-size bucket.
    case bucket
    /// The fresh contended rate (`ContendedPrefillAdmission`).
    case contended
    /// The contended rate lifted to a fraction of this Mac's own reference
    /// (`DeadlineRateFloor`, W2p).
    case floor
    /// The contended rate lifted to this prompt size's contended rate
    /// (`DeadlineRateFloor`, E1).
    case contendedSize = "contended_size"
    /// The contended rate lifted to a fraction of the shipped per-chip
    /// reference (`DeadlineRateFloor`, W2s).
    case fleetFloor = "fleet_floor"
    /// A native engine's own evidence (`NativePrefillEvidence`).
    case native
    /// A reviewed calibration prices the service time.
    case calibrated
    /// No rate: the projection was bypassed.
    case unavailable
    case other
}

public struct DeadlineDecisionProfile: Codable, Sendable, Equatable {
    public var verdict: DeadlineVerdict?
    /// Set only when cancellation/expiry stops continuation after a verdict.
    public var continuation: DeadlineContinuation?
    public var projection: DeadlineProjection?
    public var projectionReason: DeadlineProjectionReason?
    /// The engine's first failed projection guard; absent for older engines.
    public var unboundedReason: DeadlineUnboundedReason?
    /// Microseconds from the provider profile anchor when the bridge receives
    /// the verdict (or observes pre-submit expiry), NOT the engine's decision
    /// instant. The engine API does not expose its refusal instant.
    public var observedUs: Int64?
    /// Remaining deadline at the same provider observation, clamped at zero.
    public var remainingUs: Int64?
    /// Remaining deadline immediately before calling engine.submit.
    public var submitRemainingUs: Int64?
    public var projectedServiceUs: Int64?
    public var projectedPrefillTokens: Int64?
    public var projectedDecodeTokens: Int64?
    /// Exact observed phase rates passed to the engine. Absent means
    /// unavailable, never a measured zero.
    public var prefillTps: Double?
    public var decodeTps: Double?
    /// Which rule set `prefillTps`; absent for older providers.
    public var prefillRateSource: DeadlinePrefillRateSource?

    enum CodingKeys: String, CodingKey {
        case verdict, continuation, projection
        case projectionReason = "projection_reason"
        case unboundedReason = "unbounded_reason"
        case observedUs = "observed_us"
        case remainingUs = "remaining_us"
        case submitRemainingUs = "submit_remaining_us"
        case projectedServiceUs = "projected_service_us"
        case projectedPrefillTokens = "projected_prefill_tokens"
        case projectedDecodeTokens = "projected_decode_tokens"
        case prefillTps = "prefill_tps"
        case decodeTps = "decode_tps"
        case prefillRateSource = "prefill_rate_source"
    }

    public init() {}

    public func saturatedToWireRanges() -> Self {
        func us(_ v: Int64?) -> Int64? {
            v.map { min(max(0, $0), InferenceProfile.maxWireMicros) }
        }
        func n(_ v: Int64?) -> Int64? {
            v.map { min(max(0, $0), InferenceProfile.maxWireCount) }
        }
        func rate(_ v: Double?) -> Double? {
            guard let v, v.isFinite, v > 0 else { return nil }
            return min(v, Double(InferenceProfile.maxWireCount))
        }
        var d = self
        d.observedUs = us(d.observedUs)
        d.remainingUs = us(d.remainingUs)
        d.submitRemainingUs = us(d.submitRemainingUs)
        d.projectedServiceUs = us(d.projectedServiceUs)
        d.projectedPrefillTokens = n(d.projectedPrefillTokens)
        d.projectedDecodeTokens = n(d.projectedDecodeTokens)
        d.prefillTps = rate(d.prefillTps)
        d.decodeTps = rate(d.decodeTps)
        return d
    }
}
