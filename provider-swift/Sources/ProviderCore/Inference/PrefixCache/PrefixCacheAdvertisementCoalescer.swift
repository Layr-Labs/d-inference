// Copyright © 2026 Eigen Labs.
//
// Per-connection coalescing for the prefix-cache capability advertisement a
// provider repeats on every heartbeat. `DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE`
// is default OFF: when off every heartbeat sends the full advertisement
// exactly as before (byte-identical wire frames). When on, a heartbeat omits
// the five `prefix_cache_*` fields when the wire advertisement equals the one
// last sent on this connection, re-announcing immediately on any change, at
// least every 60 seconds, and always on the first heartbeat after
// registration. Registration itself is never coalesced.

import Foundation

final class PrefixCacheAdvertisementCoalescer: @unchecked Sendable {
    /// The exact heartbeat wire fields. `models`/`memoryModels` are nil unless
    /// `protocolVersion == 2`, matching what the heartbeat builder sends.
    struct Snapshot: Equatable, Sendable {
        var protocolVersion: Int
        var models: [PrefixCacheV2Capability]?
        var memoryModels: [PrefixCacheV2Capability]?
        var statuses: [PrefixCacheModelStatus]
        var donationOutcomes: [PrefixCacheDonationOutcomeCount]

        init(
            protocolVersion: Int,
            models: [PrefixCacheV2Capability],
            memoryModels: [PrefixCacheV2Capability],
            statuses: [PrefixCacheModelStatus],
            donationOutcomes: [PrefixCacheDonationOutcomeCount]
        ) {
            self.protocolVersion = protocolVersion
            self.models = protocolVersion == 2 ? models : nil
            self.memoryModels = protocolVersion == 2 ? memoryModels : nil
            self.statuses = statuses
            self.donationOutcomes = donationOutcomes
        }

        init(_ advertisement: (
            protocolVersion: Int,
            models: [PrefixCacheV2Capability],
            memoryModels: [PrefixCacheV2Capability],
            statuses: [PrefixCacheModelStatus],
            donationOutcomes: [PrefixCacheDonationOutcomeCount]
        )) {
            self.init(
                protocolVersion: advertisement.protocolVersion,
                models: advertisement.models,
                memoryModels: advertisement.memoryModels,
                statuses: advertisement.statuses,
                donationOutcomes: advertisement.donationOutcomes)
        }
    }

    enum Decision: Equatable, Sendable {
        case send
        case omit
    }

    static let environmentFlag = "DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE"
    static let reannounceSeconds: Int = 60
    static let defaultReannounceInterval: Duration = .seconds(60)

    /// Tests only (nil: the process's setting).
    @TaskLocal static var enabledOverride: Bool?
    @TaskLocal static var reannounceIntervalOverride: Duration?

    static var enabledInProcess: Bool {
        enabledOverride ?? isEnabled(environment: ProcessInfo.processInfo.environment)
    }

    static var reannounceIntervalInProcess: Duration {
        reannounceIntervalOverride ?? defaultReannounceInterval
    }

    /// On only for `1`, `true`, `yes`, `on` (trimmed, case-insensitive).
    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[environmentFlag]?.trimmingCharacters(in: .whitespaces).lowercased()
        else { return false }
        return ["1", "true", "yes", "on"].contains(raw)
    }

    static var fromProcessEnvironment: PrefixCacheAdvertisementCoalescer {
        PrefixCacheAdvertisementCoalescer(
            enabled: enabledInProcess,
            reannounceInterval: reannounceIntervalInProcess)
    }

    let enabled: Bool
    let reannounceInterval: Duration

    private var lastSent: Snapshot?
    private var lastFullSentAt: ContinuousClock.Instant?
    private var forceNextHeartbeatFull = false

    init(
        enabled: Bool,
        reannounceInterval: Duration = PrefixCacheAdvertisementCoalescer.defaultReannounceInterval
    ) {
        self.enabled = enabled
        self.reannounceInterval = reannounceInterval
    }

    var isEnabled: Bool { enabled }

    /// Fresh connection: nothing was advertised on it yet, so the next
    /// heartbeat sends the full advertisement.
    func resetForNewConnection() {
        guard enabled else { return }
        lastSent = nil
        lastFullSentAt = nil
        forceNextHeartbeatFull = false
    }

    /// A registration always carries the full advertisement. Record it as the
    /// connection's baseline, and still force the first heartbeat after it to
    /// repeat the advertisement in full.
    func noteRegistrationSent(_ snapshot: Snapshot, at now: ContinuousClock.Instant) {
        guard enabled else { return }
        lastSent = snapshot
        lastFullSentAt = now
        forceNextHeartbeatFull = true
    }

    func decision(for snapshot: Snapshot, at now: ContinuousClock.Instant) -> Decision {
        guard enabled else { return .send }
        guard !forceNextHeartbeatFull, let lastSent, let lastFullSentAt else { return .send }
        if snapshot != lastSent { return .send }
        return lastFullSentAt.duration(to: now) >= reannounceInterval ? .send : .omit
    }

    /// Call only after a heartbeat carrying the full advertisement was encoded
    /// and handed to the transport.
    func recordHeartbeatSent(_ snapshot: Snapshot, at now: ContinuousClock.Instant) {
        guard enabled else { return }
        lastSent = snapshot
        lastFullSentAt = now
        forceNextHeartbeatFull = false
    }
}
