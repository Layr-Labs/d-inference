// Copyright © 2026 Eigen Labs.

import Foundation
import Logging

/// Lifts the contended prefill rate of `ContendedPrefillAdmission`.
///
/// That fallback prices a busy Mac's request at the slot's fresh
/// `contended_prefill` rate while the slot has neither an isolated rate nor a
/// calibration anchor: from every (re)load until the first prefill that ran
/// alone. The rate is one all-sizes average of prompt tokens over a wall-clock
/// window spanning interleaved steps and other engines' work
/// (`EngineV2NativeBlockTiming.prefillSeconds`), and one sample restarts it
/// after a gap, so a short prompt's wait can price every prompt (measured: a
/// median 52 tok/s on a Mac whose accepted requests were priced at 2,229).
///
/// Three lifts. Each only RAISES an existing fresh contended rate and never
/// creates one; each is named in the request profile (`DeadlinePrefillRateSource`):
/// - `contended_size`: the slowest fresh, uncached contended cell of this
///   prompt's size band holding at least `minimumSameBandRun` samples since its
///   value last restarted (`EnginePerformanceMeasurements.freshContendedPrefillRate`).
/// - `floor`: `fraction` of this Mac's own last isolated reference for the
///   same build (`PrefillReferenceStore`), kept across reloads, restarts and updates.
/// - `fleet_floor`: `fraction` of the shipped per-chip reference
///   (`DeadlineRateFloorFleetData`), read only without an own reference.
///
/// THE ONE FLEET-REFERENCE EXCEPTION: admission otherwise never prices from a
/// hardware or fleet rate. `fleet_floor` is the only place it reads one, and only as this
/// floor under a measured contended rate: never a price on its own, never
/// published, never fed to any measured average.
///
/// `DARKBLOOM_TTFT_RATE_FLOOR`: on by default (`defaultEnabled`); `0`, `false`,
/// `no`, `off` restore 0.10.24's admission exactly, with no reference file read
/// or written; `1`, `true`, `yes`, `on` keep it on; any other value is logged
/// without its text and keeps the default. Read once per process; the
/// LaunchAgent forwards it.
enum DeadlineRateFloor {
    static let environmentKey = "DARKBLOOM_TTFT_RATE_FLOOR"
    /// The candidate's default. The published default is the owner's decision.
    static let defaultEnabled = true
    /// A reference's floor fraction. 0.125 equals the estimator's existing bound
    /// for an observed sample (`IsolatedPrefillAdmissionRate.anchorFloorFraction`:
    /// Low Power ≈2×, first request ≈2.3×). The build paper may change it, by
    /// diff, so that the fraction of a reference stays at or below the p10 of
    /// real co-hosted 1k–4k prefill rates (a named fleet read).
    static let fraction = 0.125
    /// `contended_size`: a same-band cell counts once it holds this many samples since its
    /// value last restarted, so one lucky moment cannot lift the rate.
    static let minimumSameBandRun: Int64 = 2
    static let enabled = resolve()
    static let logger = Logger(label: "darkbloom.deadline-admission")

    /// The switch and whether the variable held an unrecognised value.
    static func parse(environment: [String: String]) -> (enabled: Bool, invalid: Bool) {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty
        else { return (defaultEnabled, false) }
        if ["0", "false", "no", "off"].contains(raw) { return (false, false) }
        if ["1", "true", "yes", "on"].contains(raw) { return (true, false) }
        return (defaultEnabled, true)
    }

    static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let parsed = parse(environment: environment)
        if parsed.invalid {
            // Never the value's text: it is operator input.
            logger.warning("invalid \(environmentKey); keeping the default")
        }
        return parsed.enabled
    }

    /// The lifted rate and its source, or nil when nothing lifts `contended`.
    /// A reference lifts to `fraction` of itself, never above it; the shipped one counts
    /// only without an own reference.
    static func lift(contended: Double, sameBand: Double?, ownReference: Double?,
        fleetReference: Double?) -> (rate: Double, source: DeadlinePrefillRateSource)? {
        guard contended.isFinite, contended > 0 else { return nil }
        var lifted: (rate: Double, source: DeadlinePrefillRateSource)?
        func consider(_ rate: Double?, _ source: DeadlinePrefillRateSource) {
            guard let rate, rate.isFinite, rate > (lifted?.rate ?? contended) else { return }
            lifted = (rate, source)
        }
        consider(sameBand, .contendedSize)
        if let own = usable(ownReference) {
            consider(own * fraction, .floor)
        } else if let fleet = usable(fleetReference) {
            consider(fleet * fraction, .fleetFloor)
        }
        return lifted
    }

    static func usable(_ rate: Double?) -> Double? {
        guard let rate, rate.isFinite, rate > 0 else { return nil }
        return rate
    }

    // MARK: - Identity

    /// One model build on this Mac. The provider version is left out on
    /// purpose: a reference measured before an update still bounds the same
    /// artifact on the same hardware after it, and the floor is a fraction of it.
    struct Identity: Hashable, Sendable, Codable {
        let modelID: String
        let artifact: String
        let kvBackend: String
        let chipName: String
        let gpuCores: UInt32
        let memoryGb: UInt64

        enum CodingKeys: String, CodingKey {
            case modelID = "model_id"
            case artifact = "artifact_sha256"
            case kvBackend = "kv_backend"
            case chipName = "chip_name"
            case gpuCores = "gpu_cores"
            case memoryGb = "memory_gb"
        }

        init(modelID: String, artifact: String, kvBackend: String, chipName: String,
            gpuCores: UInt32, memoryGb: UInt64) {
            self.modelID = modelID
            self.artifact = artifact
            self.kvBackend = kvBackend
            self.chipName = chipName
            self.gpuCores = gpuCores
            self.memoryGb = memoryGb
        }

        /// Nil without an artifact hash or detected hardware: no reference applies.
        init?(modelID: String, artifact: String?, kvBackend: String, hardware: HardwareInfo?) {
            guard !modelID.isEmpty, let artifact, !artifact.isEmpty,
                let hardware, !hardware.chipName.isEmpty else { return nil }
            self.init(modelID: modelID, artifact: artifact, kvBackend: kvBackend,
                chipName: hardware.chipName, gpuCores: hardware.gpuCores, memoryGb: hardware.memoryGb)
        }
    }

    // MARK: - The shipped fleet reference

    /// One shipped row of `DeadlineRateFloorFleetData.entries`: constants only.
    /// `chipFamily` / `chipTier` are `ChipFamily` / `ChipTier` raw values.
    struct FleetEntry: Sendable {
        let modelID: String
        let artifactSHA256: String
        let chipFamily: String
        let chipTier: String
        let gpuCores: UInt32
        /// The p10 across Macs of each Mac's median ISOLATED prefill rate.
        let p10IsolatedPrefillTps: Double
        let macCount: Int
    }

    /// A shipped row needs at least this many measured Macs.
    static let minimumFleetMacs = 5
    /// No isolated prefill rate this high is plausible on any Mac (the fleet's
    /// best published median is ≈6,772 tok/s); a row above it is a typo.
    static let fleetRateSanityCap = 50_000.0

    /// The check every shipped row passes. The guard is at TEST time: a bad
    /// shipped row fails CI (`DeadlineRateFloorTests`). The backstop is at first
    /// use (`shippedFleet`). An unknown key at admission means no `fleet_floor`.
    static func isValidFleetEntry(_ entry: FleetEntry) -> Bool {
        !entry.modelID.isEmpty && !entry.artifactSHA256.isEmpty
            && ChipFamily(rawValue: entry.chipFamily).map { $0 != .unknown } == true
            && ChipTier(rawValue: entry.chipTier).map { $0 != .unknown } == true
            && entry.gpuCores > 0
            && entry.p10IsolatedPrefillTps.isFinite && entry.p10IsolatedPrefillTps > 0
            && entry.p10IsolatedPrefillTps < fleetRateSanityCap
            && entry.macCount >= minimumFleetMacs
    }

    /// The shipped rows, checked once at first use: a row failing
    /// `isValidFleetEntry` is skipped, and the count skipped is logged once,
    /// without any row's values.
    static let shippedFleet = validatedFleet(DeadlineRateFloorFleetData.entries)

    static func validatedFleet(_ entries: [FleetEntry]) -> [FleetEntry] {
        let valid = entries.filter(isValidFleetEntry)
        if valid.count < entries.count {
            logger.warning("skipped \(entries.count - valid.count) invalid rate-floor fleet rows")
        }
        return valid
    }

    // MARK: - Where a bridge reads and records references

    /// `store` nil: no own reference for this bridge (one not built to serve, e.g. in
    /// tests or benchmarks), so nothing is read from or written to the
    /// provider's folder; `contended_size` and `fleet_floor` still apply.
    struct Context: Sendable {
        let store: PrefillReferenceStore?
        let hardware: HardwareInfo?
        let fleet: [FleetEntry]

        /// A serving slot built by the slot factory.
        static let shared = Context(store: .shared,
            hardware: DeadlinePerformanceProfiles.detectedHardware, fleet: DeadlineRateFloor.shippedFleet)
        /// Any other bridge.
        static let withoutMemory = Context(store: nil,
            hardware: DeadlinePerformanceProfiles.detectedHardware, fleet: DeadlineRateFloor.shippedFleet)

        func identity(modelID: String, artifact: String?, kvBackend: String) -> Identity? {
            Identity(modelID: modelID, artifact: artifact, kvBackend: kvBackend, hardware: hardware)
        }

        /// The shipped reference for this build on this chip class; nil (no floor) for an unknown key.
        func fleetReference(modelID: String, artifact: String?) -> Double? {
            guard let artifact, let hardware else { return nil }
            return fleet.first {
                $0.modelID == modelID && $0.artifactSHA256 == artifact
                    && $0.chipFamily == hardware.chipFamily.rawValue && $0.chipTier == hardware.chipTier.rawValue
                    && $0.gpuCores == hardware.gpuCores
            }?.p10IsolatedPrefillTps
        }
    }
}
