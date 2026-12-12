import Foundation
import MLXLMCommon

/// Corrections to the observed-rate inputs of first-token deadline admission:
/// newest-observation freshness, self-healing isolated prefill evidence and
/// per-batch decode charging. On by default; `DARKBLOOM_TTFT_ADMISSION_FIXES=0`
/// restores the previous estimators.
enum DeadlineAdmissionFixes {
    static let environmentKey = "DARKBLOOM_TTFT_ADMISSION_FIXES"
    static let enabled = resolve()

    static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        isOn(environmentKey, environment: environment)
    }

    /// Unset, or any value but `0`, `false`, `no` or `off` (trimmed,
    /// case-insensitive), is on.
    static func isOn(_ key: String, environment: [String: String]) -> Bool {
        guard let raw = environment[key]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return true }
        return !["0", "false", "no", "off"].contains(raw)
    }

    /// The decode rate and step shape handed to the engine. Per-batch charging
    /// prices one smoothed measured step; the per-row charge (nil shape) keeps
    /// the per-request EWMA. A reviewed calibration's error envelope, and the
    /// qualification evidence proving that envelope was used, assume the
    /// per-row conversion is its only fallback, so calibrated policies keep it.
    /// The step is smoothed and reset with the per-request EWMA, which alone
    /// says whether decode evidence exists.
    ///
    /// Without that evidence an uncalibrated policy with the fixes on takes
    /// `liveRate`, the cadence of requests decoding on this slot now
    /// (`EngineV2Bridge.liveDecodeCadence`), charged per row; nil, or the fixes
    /// off, still leaves the decode rate unavailable.
    static func decodeCharge(
        perRequestRate: Double?, measuredStep: MeasuredDecodeStep, enabled: Bool, calibrated: Bool,
        liveRate: Double? = nil
    ) -> (rate: Double?, shape: CBv2DecodeRateShape?) {
        if enabled, !calibrated, perRequestRate == nil, let liveRate { return (liveRate, nil) }
        guard enabled, !calibrated else { return (perRequestRate, nil) }
        return (perRequestRate == nil ? nil : measuredStep.tokensPerSecond, measuredStep.shape)
    }
}

/// The decode step behind per-batch charging. Each completed request
/// contributes its mean step duration (`tokensPerStep / rate`) and the shape it
/// was measured at, smoothed with one weight, so admission prices an average of
/// measured steps: the step time and the time per row stay inside the measured
/// range. Smoothing the per-request rate and the rows separately pairs one
/// batch width's rate with another's rows: 10 tok/s at eight rows, then
/// 100 tok/s solo, would price an eight-row step at 0.037 s, not 0.1 s.
struct MeasuredDecodeStep {
    private(set) var shape = CBv2DecodeRateShape(batchRows: 1)
    /// Mean measured step duration; zero before any observation.
    private(set) var seconds: Double = 0

    /// `restart` discards earlier steps, as the decode EWMA does after a reset.
    /// An invalid shape counts as one plain row.
    mutating func observe(tokensPerSecond tps: Double, shape: CBv2DecodeRateShape,
        weight: Double, restart: Bool) {
        guard tps.isFinite, tps > 0 else { return }
        let shape = shape.isValid ? shape : CBv2DecodeRateShape(batchRows: 1)
        let stepSeconds = shape.tokensPerStep / tps
        guard !restart, seconds > 0 else {
            self.shape = shape
            seconds = stepSeconds
            return
        }
        func blend(_ new: Double, _ old: Double) -> Double { weight * new + (1 - weight) * old }
        seconds = blend(stepSeconds, seconds)
        self.shape = CBv2DecodeRateShape(
            batchRows: blend(shape.batchRows, self.shape.batchRows),
            tokensPerStep: blend(shape.tokensPerStep, self.shape.tokensPerStep),
            stepWidth: blend(shape.stepWidth, self.shape.stepWidth))
    }

    /// The per-request rate at which one measured step of `shape` takes
    /// `seconds`; nil before any observation.
    var tokensPerSecond: Double? {
        let rate = shape.tokensPerStep / seconds
        return seconds > 0 && rate.isFinite && rate > 0 ? rate : nil
    }
}

/// Admission's view of the aggregate isolated cold-prefill rate for an
/// ordinary engine (native engines own their bounded recovery probe instead).
///
/// Isolation is judged inside this provider only, so another process's GPU
/// work can record a contended prefill as isolated, and after an evidence gap
/// one such sample replaces the estimate. Nothing refused can refresh it.
/// Startup calibration measures the rate idle at nominal posture; that anchor
/// bounds how far one sample can push the aggregate and replaces evidence that
/// expired while the Mac sat idle. The caller still tightens the result with a
/// fresh prompt-size bucket: the anchor's short cell never certifies long work,
/// and bucket evidence expires on its own. The published rate is unchanged.
enum IsolatedPrefillAdmissionRate {
    /// Low Power Mode roughly halves prefill and the measured first-request
    /// penalty is about 2.3x. A sample eight times below the idle anchor is
    /// far outside both, so the aggregate is never priced below this fraction of it.
    static let anchorFloorFraction = 0.125
    /// Evidence this old on an idle Mac is treated like none, anchored or
    /// not: projection is skipped and absolute expiry still applies, exactly
    /// as after a restart. A calibration cell can run under another process's
    /// GPU load too, so only recent work can keep an idle Mac refusing.
    /// Matches the coordinator's idle decode expiry.
    static let staleEvidenceExpiry: Duration = .seconds(30 * 60)

    /// `macIdle`: no other request on any resident model and no load, encoder
    /// preparation or cache transfer holds the Mac.
    static func resolve(
        observed: Double?, anchor: Double?, evidenceAge: Duration?,
        macIdle: Bool, nominalPosture: Bool
    ) -> Double? {
        resolveWithSource(observed: observed, anchor: anchor, evidenceAge: evidenceAge,
            macIdle: macIdle, nominalPosture: nominalPosture).rate
    }

    /// `resolve`'s rate and the rule that set it (`DeadlinePrefillRateSource`).
    static func resolveWithSource(
        observed: Double?, anchor: Double?, evidenceAge: Duration?,
        macIdle: Bool, nominalPosture: Bool
    ) -> (rate: Double?, source: DeadlinePrefillRateSource?) {
        let observed = observed.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let anchor = anchor.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if macIdle, let evidenceAge, evidenceAge > staleEvidenceExpiry { return (nil, nil) }
        if let anchor, macIdle, nominalPosture, let evidenceAge,
            evidenceAge > EnginePerformanceMeasurements.freshness {
            // Expired evidence on an idle Mac is not evidence of current
            // slowness; the next admitted request measures afresh.
            guard let observed, observed > anchor else { return (anchor, .anchorStale) }
            return (observed, .isolatedAverage)
        }
        guard let observed else { return (nil, nil) }
        guard let anchor else { return (observed, .isolatedAverage) }
        let floor = anchor * anchorFloorFraction
        return observed >= floor ? (observed, .isolatedAverage) : (floor, .anchorFloor)
    }
}

/// Admission's view of the isolated cold-prefill rate of a GLM-5.3-Flash or
/// native MiMo V2.6 bridge (`EngineV2Bridge.nativePrefillEvidenceApplies`).
/// Those engines have neither the anchor bound above nor the refusal streak:
/// before their first calibration cell, their own recovery admits only
/// prompts of up to 1,024 tokens once their evidence expires.
///
/// A short cold prompt measures mostly the request's fixed cost: on idle GLM M5
/// Ultras a 13-20-token prompt measured 9-140 tok/s, against 1,378-2,031 tok/s
/// for prompts above 4K tokens. One such sample set the estimate, every longer
/// prompt was refused, and a refusal measures nothing. So a cold sample from a
/// prompt of at most `sampleTokensAbove` tokens may raise the estimate (a short
/// prompt's rate bounds a longer prompt's from below) but never lower it;
/// calibration cells and longer prompts move it either way and alone date the
/// evidence and, once the Mac has a calibration cell, restart the estimate
/// after a gap (`countsAsRateSample`). A slower short sample stays in its
/// prompt-size bucket only, out of the published isolated and observed prefill
/// rates that routing reads. The smallest bucket never tightens a prompt
/// (`bucketTightens`); larger buckets still do.
///
/// On an idle Mac at nominal posture, counted evidence older than the
/// 120-second freshness window is priced at no less than the calibration
/// anchor, which was measured under those conditions; fresh counted evidence
/// keeps the ordinary engines' floor of one eighth of the anchor, as does a
/// busy Mac or another posture. Unlike `IsolatedPrefillAdmissionRate`, old
/// evidence never skips the projection: a native step cannot be preempted, so
/// a large prompt stays projected. With an anchor, the projection replaces the
/// short-prompt recovery. On by default;
/// `DARKBLOOM_TTFT_NATIVE_PREFILL_EVIDENCE=0` restores the previous estimator,
/// as does `DARKBLOOM_TTFT_ADMISSION_FIXES=0`.
enum NativePrefillEvidence {
    static let environmentKey = "DARKBLOOM_TTFT_NATIVE_PREFILL_EVIDENCE"
    static let enabled = resolve()
    /// The 4,096-token prompt-size bucket's ceiling
    /// (`EnginePerformanceMeasurements.bucket`).
    static let sampleTokensAbove = 4_096

    static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        DeadlineAdmissionFixes.isOn(environmentKey, environment: environment)
    }

    static func countsAsRateSample(promptTokens: Int) -> Bool {
        promptTokens > sampleTokensAbove
    }

    /// The smallest prompt-size bucket (up to 1,024 tokens) mixes a few-token
    /// prompt's fixed cost with real prefill, so it never tightens a native
    /// prompt; larger buckets hold prompts of comparable size and still do.
    static func bucketTightens(promptTokens: Int) -> Bool {
        EnginePerformanceMeasurements.bucket(promptTokens) > 1_024
    }

    static func resolve(
        observed: Double?, anchor: Double?, evidenceAge: Duration?,
        macIdle: Bool, nominalPosture: Bool
    ) -> Double? {
        let observed = observed.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let anchor = anchor.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if let anchor, macIdle, nominalPosture,
            evidenceAge.map({ $0 > EnginePerformanceMeasurements.freshness }) ?? true {
            return max(observed ?? anchor, anchor)
        }
        guard let observed else { return nil }
        guard let anchor else { return observed }
        return max(observed, anchor * IsolatedPrefillAdmissionRate.anchorFloorFraction)
    }
}

/// Short-prompt protection for ordinary (non-native-block) CBv2 engines such as
/// Gemma 4 26B and Inkling 2 Mini (`EngineV2Bridge.shortColdPrefillFilterApplies`).
///
/// Even though `IsolatedPrefillAdmissionRate` floors local admission at one
/// eighth of the calibration anchor, sub-calibration cold prompts (`< 512`
/// tokens, e.g. 1-token pings and 13-300 token turns) still overwrote
/// `isolatedPrefillTpsEwma` and `observedPrefillTpsEwma` with fixed-cost
/// latency (e.g. 61 tok/s on idle Inkling M4 Max, 459-580 tok/s on idle Gemma
/// M3 Ultra / M4 Max). Those published rates caused the coordinator's
/// speed-tier and first-content ranking to starve idle Macs and overload M5
/// Ultras. A slower cold prompt shorter than `minimumLoweringPromptTokens`
/// stays in its prompt-size workload bucket and may raise the published
/// aggregate estimate, never lower it. Prompts at or above the 512-token
/// calibration cell size still move the estimate either way. On by default;
/// `DARKBLOOM_TTFT_SHORT_PREFILL_FILTER=0` restores the previous estimator, as
/// does `DARKBLOOM_TTFT_ADMISSION_FIXES=0`.
enum ShortColdPrefillFilter {
    static let environmentKey = "DARKBLOOM_TTFT_SHORT_PREFILL_FILTER"
    static let enabled = resolve()
    /// Matches the 512-token startup calibration cell size: prompts shorter
    /// than this measure fixed launch cost rather than steady prefill rate.
    static let minimumLoweringPromptTokens = 512

    static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        DeadlineAdmissionFixes.isOn(environmentKey, environment: environment)
    }

    static func isShortPrompt(_ promptTokens: Int) -> Bool {
        promptTokens < minimumLoweringPromptTokens
    }
}

/// The refusal streak's own off switch. On by default;
/// `DARKBLOOM_TTFT_REFUSAL_PROBE=0` stops its counting and its probe and leaves
/// the estimator corrections (`DeadlineAdmissionFixes`) on.
enum DeadlineRefusalProbe {
    static let environmentKey = "DARKBLOOM_TTFT_REFUSAL_PROBE"
    static let enabled = resolve()

    static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        DeadlineAdmissionFixes.isOn(environmentKey, environment: environment)
    }
}

/// F27 (a): before an ordinary engine has any isolated prefill rate, a
/// request that arrives while the Mac is busy is projected with the slot's
/// fresh contended prefill rate (`contended_prefill`, at most
/// `EnginePerformanceMeasurements.freshness` old) instead of being admitted
/// unprojected.
///
/// The window opens when a request loads a slot lazily, or a burst keeps the
/// Mac busy from load on: the calibration bootstrap needs an idle gap, and a
/// request seeds the isolated rate only when it prefills alone. Unprojected, a
/// request then queues for as long as its absolute first-content deadline
/// allows. Projected, one that cannot make its deadline is refused at once
/// (`deadline_unreachable`) and the coordinator routes it elsewhere. A
/// contended rate is at most the isolated one, so the projection errs toward
/// refusing. An idle Mac still admits unprojected: the request prefills alone
/// and measures the isolated rate. Engines with their own evidence recovery
/// (GLM-5.3-Flash, native MiMo) and reviewed calibrations are unchanged.
///
/// On by default; `DARKBLOOM_CONTENDED_PREFILL_ADMISSION=0` restores the
/// unprojected admission. Read once per bridge; the LaunchAgent forwards it.
enum ContendedPrefillAdmission {
    static let environmentKey = "DARKBLOOM_CONTENDED_PREFILL_ADMISSION"
    static let enabled = resolve()

    static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        DeadlineAdmissionFixes.isOn(environmentKey, environment: environment)
    }

    /// The prefill rate to project with when there is no isolated one: the
    /// fresh `contended` rate while the Mac is busy, else nil (unprojected).
    static func rate(contended: Double?, macIdle: Bool) -> Double? {
        guard !macIdle, let contended, contended.isFinite, contended > 0 else { return nil }
        return contended
    }
}

/// Consecutive `deadline_unreachable` refusals that stale isolated prefill
/// evidence explains on an idle Mac, with nothing admitted in between. A
/// refusal measures nothing, so expired evidence that refuses is never
/// replaced: with no calibration anchor, or off nominal posture,
/// `IsolatedPrefillAdmissionRate` keeps it for thirty minutes.
///
/// A full streak asks for one idle-calibration probe
/// (`ModelCalibrationPolicy.evidenceRefresh`), never for a customer request
/// submitted unprojected. The probe runs only on an idle Mac at nominal
/// posture, any request preempts it, and its measurement replaces the stale
/// estimate and the anchor. `probeInterval` holds a Mac and model to one
/// probe per interval, whatever the probe goes on to measure.
struct DeadlineRefusalStreak {
    /// One refusal can be one long prompt and two a client's retry of it.
    static let threshold = 3
    static let probeInterval = EnginePerformanceMeasurements.freshness
    /// A request refused with less first-content budget left is a late retry:
    /// out of time on any Mac, so its refusal says nothing about the estimate.
    /// A first attempt has at least 9 s.
    static let minimumRemainingBudget: Duration = .seconds(5)

    private(set) var refusals = 0
    /// The newest counted refusal's rate and prompt, for the log line.
    private(set) var lastRefusal: (tokensPerSecond: Double, promptTokens: Int)?
    /// When the next probe may start; nil before the first.
    private(set) var probeAvailableAt: ContinuousClock.Instant?

    mutating func recordRefusal(tokensPerSecond: Double, promptTokens: Int) {
        refusals = min(refusals + 1, Self.threshold)
        lastRefusal = (tokensPerSecond, promptTokens)
    }

    func permitsEvidenceProbe(at now: ContinuousClock.Instant = .now) -> Bool {
        refusals >= Self.threshold && (probeAvailableAt.map { now >= $0 } ?? true)
    }

    /// Any engine admission ends the streak.
    mutating func recordAdmission() {
        refusals = 0
    }

    /// A started probe ends the streak and starts the interval.
    mutating func recordProbe(at now: ContinuousClock.Instant = .now) {
        refusals = 0
        probeAvailableAt = now.advanced(by: Self.probeInterval)
    }
}
