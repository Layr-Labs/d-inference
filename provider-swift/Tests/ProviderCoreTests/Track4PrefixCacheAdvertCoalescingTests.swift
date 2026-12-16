import Foundation
import Testing

@testable import ProviderCore

/// Track 4 prefix-cache advertisement coalescing. Default OFF keeps the parent
/// full-snapshot heartbeat byte for byte; ON omits an unchanged snapshot after
/// the first heartbeat, re-announces on change and periodically.
@Suite("Track 4 prefix cache advertisement coalescing")
struct Track4PrefixCacheAdvertCoalescingTests {
    private func capability(_ epoch: String = "11111111-1111-1111-1111-111111111111") -> PrefixCacheV2Capability {
        PrefixCacheV2Capability(
            modelId: "track4-model",
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractId: String(repeating: "b", count: 64),
            blockHashVersion: "dbk3",
            blockSize: 256,
            cacheEpoch: epoch,
            enabled: true,
            ready: true)
    }

    private func status(_ state: PrefixCacheStatusState = .ready) -> PrefixCacheModelStatus {
        PrefixCacheModelStatus(
            modelId: "track4-model", backend: .paged, replayStrategy: .tailReplay,
            state: state, reason: state == .ready ? .ready : .scanPending)
    }

    private func snapshot(
        epoch: String = "11111111-1111-1111-1111-111111111111",
        protocolVersion: Int = 2,
        state: PrefixCacheStatusState = .ready,
        donations: [PrefixCacheDonationOutcomeCount] = []
    ) -> PrefixCacheAdvertisementCoalescer.Snapshot {
        PrefixCacheAdvertisementCoalescer.Snapshot(
            protocolVersion: protocolVersion,
            models: [capability(epoch)],
            memoryModels: [],
            statuses: [status(state)],
            donationOutcomes: donations)
    }

    @Test("the switch is default off and recognizes only affirmative values")
    func environmentSwitch() {
        let key = PrefixCacheAdvertisementCoalescer.environmentFlag
        #expect(key == "DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE")
        #expect(!PrefixCacheAdvertisementCoalescer.isEnabled(environment: [:]))
        for value in ["", " ", "0", "false", "no", "off", "maybe"] {
            #expect(!PrefixCacheAdvertisementCoalescer.isEnabled(environment: [key: value]), "\(value)")
        }
        for value in ["1", "true", "TRUE", " yes ", "On"] {
            #expect(PrefixCacheAdvertisementCoalescer.isEnabled(environment: [key: value]), "\(value)")
        }
        #expect(PrefixCacheAdvertisementCoalescer.fromProcessEnvironment.isEnabled
            == PrefixCacheAdvertisementCoalescer.isEnabled(environment: ProcessInfo.processInfo.environment))
    }

    @Test("flag off keeps the parent behavior: every heartbeat sends the full advertisement")
    func flagOffAlwaysSends() {
        var coalescer = PrefixCacheAdvertisementCoalescer(enabled: false)
        let value = snapshot()
        let now = ContinuousClock.now
        #expect(coalescer.decision(for: value, at: now) == .send)
        coalescer.recordHeartbeatSent(value, at: now)
        #expect(coalescer.decision(for: value, at: now.advanced(by: .milliseconds(1))) == .send)
        #expect(coalescer.decision(for: value, at: now.advanced(by: .seconds(60))) == .send)

        // Registration/new-connection bookkeeping is a no-op with the switch off.
        var registering = coalescer
        registering.noteRegistrationSent(value, at: now)
        #expect(registering.decision(for: value, at: now.advanced(by: .seconds(1))) == .send)
        registering.resetForNewConnection()
        #expect(registering.decision(for: value, at: now.advanced(by: .seconds(1))) == .send)
    }

    @Test("flag on: first heartbeat is full, unchanged snapshots are omitted, changes send immediately")
    func firstFullOmitUnchangedAndChange() {
        var coalescer = PrefixCacheAdvertisementCoalescer(enabled: true, reannounceInterval: .seconds(60))
        let original = snapshot()
        let start = ContinuousClock.now

        // First heartbeat on a fresh connection has no baseline: full send.
        #expect(coalescer.decision(for: original, at: start) == .send)
        coalescer.recordHeartbeatSent(original, at: start)
        // Unchanged snapshot before the refresh interval is omitted.
        #expect(coalescer.decision(for: original, at: start.advanced(by: .seconds(5))) == .omit)
        #expect(coalescer.decision(for: original, at: start.advanced(by: .seconds(59))) == .omit)

        // Any field change (here epoch/status/donation outcome) sends immediately.
        for changed in [
            snapshot(epoch: "22222222-2222-2222-2222-222222222222"),
            snapshot(state: .pending),
            snapshot(donations: [PrefixCacheDonationOutcomeCount(outcome: .donated, count: 1)]),
            snapshot(protocolVersion: 1),
        ] {
            let changedAt = start.advanced(by: .seconds(6))
            #expect(coalescer.decision(for: changed, at: changedAt) == .send)
            coalescer.recordHeartbeatSent(changed, at: changedAt)
            #expect(coalescer.decision(for: changed, at: changedAt.advanced(by: .seconds(1))) == .omit)
        }
    }

    @Test("flag on: periodic refresh re-announces at the interval and registration stays full")
    func periodicRefreshAndRegistration() {
        var coalescer = PrefixCacheAdvertisementCoalescer(enabled: true, reannounceInterval: .seconds(60))
        let value = snapshot()
        let start = ContinuousClock.now
        #expect(coalescer.decision(for: value, at: start) == .send)
        coalescer.recordHeartbeatSent(value, at: start)

        #expect(coalescer.decision(for: value, at: start.advanced(by: .seconds(59))) == .omit)
        #expect(coalescer.decision(for: value, at: start.advanced(by: .seconds(60))) == .send)
        coalescer.recordHeartbeatSent(value, at: start.advanced(by: .seconds(60)))
        #expect(coalescer.decision(for: value, at: start.advanced(by: .seconds(61))) == .omit)
        #expect(coalescer.decision(for: value, at: start.advanced(by: .seconds(120))) == .send)

        // Registration baselines the snapshot for equality but still forces the
        // first heartbeat after registration to carry the advertisement in full.
        var afterRegistration = PrefixCacheAdvertisementCoalescer(enabled: true, reannounceInterval: .seconds(60))
        afterRegistration.noteRegistrationSent(value, at: start)
        #expect(afterRegistration.decision(for: value, at: start.advanced(by: .seconds(1))) == .send)
        afterRegistration.recordHeartbeatSent(value, at: start.advanced(by: .seconds(1)))
        #expect(afterRegistration.decision(for: value, at: start.advanced(by: .seconds(2))) == .omit)
        afterRegistration.resetForNewConnection()
        #expect(afterRegistration.decision(for: value, at: start.advanced(by: .seconds(3))) == .send)
    }

    @Test("the snapshot omits v2 model lists outside protocol version 2")
    func snapshotShape() {
        let v2 = snapshot(protocolVersion: 2)
        #expect(v2.models?.count == 1 && v2.memoryModels?.isEmpty == true)
        let v1 = PrefixCacheAdvertisementCoalescer.Snapshot(
            protocolVersion: 1,
            models: [capability()],
            memoryModels: [capability()],
            statuses: [],
            donationOutcomes: [])
        #expect(v1.models == nil && v1.memoryModels == nil)
    }

    private final class EpochSource: DurablePrefixCacheEvidenceSource, @unchecked Sendable {
        private let lock = NSLock()
        private var epoch: String
        private var sequence: UInt64 = 0

        init(epoch: String) { self.epoch = epoch }

        func rotate(to newEpoch: String) {
            lock.withLock {
                epoch = newEpoch
                sequence = 0
            }
        }

        func prefixCacheV2Capability() -> PrefixCacheV2Capability? {
            lock.withLock {
                PrefixCacheV2Capability(
                    modelId: "track4-model",
                    modelAggregateHash: String(repeating: "a", count: 64),
                    promptContractId: String(repeating: "b", count: 64),
                    blockHashVersion: "dbk3",
                    blockSize: 256,
                    cacheEpoch: epoch,
                    enabled: true,
                    ready: true)
            }
        }

        func takeNextPrefixCacheV2Sequence(expectedEpoch: String) -> UInt64? {
            lock.withLock {
                guard epoch == expectedEpoch else { return nil }
                sequence += 1
                return sequence
            }
        }

        func prefixCacheAdvertisement(base: PrefixCacheModelStatus)
            -> (capability: PrefixCacheV2Capability?, status: PrefixCacheModelStatus)
        {
            (capability: prefixCacheV2Capability(), status: base)
        }
    }

    @Test("ProviderState coalesces through the TaskLocal override while the default stays off")
    func providerStateIntegration() throws {
        let source = EpochSource(epoch: "11111111-1111-1111-1111-111111111111")
        let base = status()
        func install(_ state: ProviderState) {
            state.setPrefixCacheSnapshot(
                sources: ["track4-model": source], statuses: [base], runtimeIdentityAvailable: true)
        }
        let start = ContinuousClock.now

        // Default environment: the coalescer is off, so the heartbeat path uses
        // the parent full advertisement (`nil` tells the caller to do so).
        let offState = ProviderState()
        install(offState)
        #expect(offState.prefixCacheHeartbeatAdvertisement(at: start) == nil)

        try PrefixCacheAdvertisementCoalescer.$enabledOverride.withValue(true) {
            try PrefixCacheAdvertisementCoalescer.$reannounceIntervalOverride.withValue(.seconds(60)) {
                let state = ProviderState()
                install(state)
                let first = try #require(state.prefixCacheHeartbeatAdvertisement(at: start))
                #expect(first.decision == .send)
                state.recordPrefixCacheHeartbeatSent(first.snapshot, at: start)

                let unchanged = try #require(state.prefixCacheHeartbeatAdvertisement(
                    at: start.advanced(by: .seconds(1))))
                // Donation outcomes are process-wide; another suite recording one
                // legitimately changes the snapshot and must send.
                #expect(unchanged.snapshot == first.snapshot
                    ? unchanged.decision == .omit
                    : unchanged.decision == .send)
                if unchanged.snapshot == first.snapshot {
                    state.recordPrefixCacheHeartbeatSent(unchanged.snapshot, at: start.advanced(by: .seconds(1)))
                }

                // A registration forces the next heartbeat full, then omission resumes
                // while the snapshot is unchanged.
                state.recordPrefixCacheRegistrationSent(
                    state.prefixCacheV2Advertisement(), at: start.advanced(by: .seconds(2)))
                let afterRegistration = try #require(state.prefixCacheHeartbeatAdvertisement(
                    at: start.advanced(by: .seconds(3))))
                #expect(afterRegistration.decision == .send)
                state.recordPrefixCacheHeartbeatSent(
                    afterRegistration.snapshot, at: start.advanced(by: .seconds(3)))
                let afterSent = try #require(state.prefixCacheHeartbeatAdvertisement(
                    at: start.advanced(by: .seconds(4))))
                #expect(afterSent.snapshot == afterRegistration.snapshot
                    ? afterSent.decision == .omit
                    : afterSent.decision == .send)

                // A new connection resets the baseline, so the first heartbeat is full.
                state.resetCapacitySession()
                #expect(try #require(state.prefixCacheHeartbeatAdvertisement(
                    at: start.advanced(by: .seconds(5)))).decision == .send)

                // A snapshot change re-announces immediately.
                source.rotate(to: "22222222-2222-2222-2222-222222222222")
                let changed = try #require(state.prefixCacheHeartbeatAdvertisement(
                    at: start.advanced(by: .seconds(6))))
                #expect(changed.decision == .send)
                #expect(changed.snapshot.models?.first?.cacheEpoch
                    == "22222222-2222-2222-2222-222222222222")
            }
        }
    }

    @Test("a failed transport (no recordHeartbeatSent) keeps sending the full advertisement")
    func failedTransportKeepsFullAdvertisement() {
        var coalescer = PrefixCacheAdvertisementCoalescer(enabled: true, reannounceInterval: .seconds(60))
        let value = snapshot()
        let start = ContinuousClock.now
        #expect(coalescer.decision(for: value, at: start) == .send)
        // The frame was built and attempted, but transport failed before
        // onWritten: the baseline was not recorded, so the next heartbeat is
        // still full rather than omitted until the 60 s refresh.
        #expect(coalescer.decision(for: value, at: start.advanced(by: .seconds(1))) == .send)
        #expect(coalescer.decision(for: value, at: start.advanced(by: .seconds(2))) == .send)

        coalescer.recordHeartbeatSent(value, at: start.advanced(by: .seconds(2)))
        #expect(coalescer.decision(for: value, at: start.advanced(by: .seconds(3))) == .omit)
    }

    @Test("a heartbeat carrying no advertisement omits all five prefix-cache wire keys")
    func omittedFrameWireShape() throws {
        let heartbeat = ProviderMessage.heartbeat(ProviderMessage.Heartbeat(
            status: .idle,
            stats: ProviderStats(),
            systemMetrics: SystemMetrics(memoryPressure: 0, cpuUsage: 0, thermalState: .nominal)))
        let data = try ProviderProtocolCodec.encodeProviderMessage(heartbeat)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in [
            "prefix_cache_protocol", "prefix_cache_v2_models", "prefix_cache_memory_models",
            "prefix_cache_statuses", "prefix_cache_donation_outcomes",
        ] {
            #expect(object[key] == nil, "\(key)")
        }
    }
}
