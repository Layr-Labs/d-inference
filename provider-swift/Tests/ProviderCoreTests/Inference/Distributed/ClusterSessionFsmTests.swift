import Foundation
import Testing
@testable import ProviderCore

private let fsmClusterID = "cluster-test-01"
private let fsmEpoch = "11111111-1111-4111-8111-111111111111"
private let fsmNextEpoch = "22222222-2222-4222-8222-222222222222"
private let fsmSecond: UInt64 = 1_000_000_000
private let fsmThird: UInt64 = 2_000_000_000
private let fsmFourth: UInt64 = 3_000_000_000
private let fsmBootstrap: UInt64 = 30_000_000_000

private func fsmState(_ role: ClusterSessionRole = .leader) throws -> ClusterSessionFsmState {
    try ClusterSessionFsmState(clusterID: fsmClusterID, role: role)
}

private func fsmApply(
    _ state: ClusterSessionFsmState,
    _ event: ClusterSessionEvent,
    policy: ClusterSessionPolicy = .default
) throws -> ClusterSessionFsmState {
    let transition = ClusterSessionFsm.reduce(state: state, event: event, policy: policy)
    try #require(transition.rejection == nil, "unexpected rejection \(String(describing: transition.rejection))")
    try #require(ClusterSessionFsm.validate(transition.state, policy: policy).isEmpty)
    return transition.state
}

private func fsmPreparedLeader(policy: ClusterSessionPolicy = .default) throws -> ClusterSessionFsmState {
    var state = try fsmState(.leader)
    state = try fsmApply(state, .prepare(
        epoch: fsmEpoch, generation: 1, role: .leader, now: fsmSecond,
        prepareDeadline: fsmSecond + policy.bootstrapAllowanceNanoseconds
    ), policy: policy)
    state = try fsmApply(state, .rankPrepared(rank: 1, now: fsmSecond + 10_000_000), policy: policy)
    return state
}

private func fsmServingLeader() throws -> ClusterSessionFsmState {
    var state = try fsmPreparedLeader()
    state = try fsmApply(state, .startRequested(now: fsmSecond + 20_000_000))
    state = try fsmApply(state, .rankLaunched(rank: 0, now: fsmSecond + 30_000_000))
    state = try fsmApply(state, .rankLaunched(rank: 1, now: fsmSecond + 30_000_000))
    state = try fsmApply(state, .rankReady(
        rank: 0, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 40_000_000
    ))
    state = try fsmApply(state, .rankReady(
        rank: 1, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 50_000_000
    ))
    return state
}

private func fsmRandomEvent(
    state: ClusterSessionFsmState, now: UInt64, rng: inout SplitMix64
) -> ClusterSessionEvent {
    let choice = rng.next() % 20
    let rank = Int(rng.next() % 3)
    switch choice {
    case 0:
        return .prepare(
            epoch: rng.next() % 2 == 0 ? fsmEpoch : fsmNextEpoch,
            generation: state.generation + (rng.next() % 2 == 0 ? 1 : 2),
            role: .leader, now: now, prepareDeadline: now + fsmBootstrap
        )
    case 1: return .rankPrepared(rank: rank, now: now)
    case 2: return .startRequested(now: now)
    case 3: return .rankLaunched(rank: rank, now: now)
    case 4:
        return .rankReady(
            rank: rank, encryptedDataPlane: rng.next() % 4 != 0, peerVerified: rng.next() % 4 != 0, now: now
        )
    case 5: return .requestAdmitted(now: now)
    case 6: return .requestFinished(now: now)
    case 7: return .drainRequested(now: now)
    case 8: return .stopRequested(now: now)
    case 9: return .readinessLost(rank: rank, now: now, reason: "rank lost")
    case 10: return .failureObserved(now: now, reason: "failure")
    case 11: return .linkDisconnected(now: now)
    case 12: return .linkReconnected(now: now)
    case 13:
        let deadline = state.leaseDeadline ?? now
        let offset = rng.next() % 160_000_000_000
        let expires = deadline > 20_000_000_000 ? deadline - 20_000_000_000 + offset : deadline + offset
        return .leaseRenewed(expiresAtUptime: expires, now: now)
    case 14: return .leaseExpired(now: now)
    case 15: return .bootstrapExpired(now: now)
    case 16: return .disconnectGraceExpired(now: now)
    case 17: return .cleanupObserved(rank: rank, now: now)
    case 18: return .releaseAcknowledged(rank: rank, now: now)
    default: return .stopWaitFinished(now: now)
    }
}

@Suite("Two-Mac cluster session FSM")
struct ClusterSessionFsmTests {
    @Test("Leader session reaches serving only after both ranks prove keyed readiness")
    func servingRequiresBothKeyedRanks() throws {
        var state = try fsmPreparedLeader()
        #expect(state.phase == .prepared)
        let start = ClusterSessionFsm.reduce(state: state, event: .startRequested(now: fsmSecond + 20_000_000))
        try #require(start.rejection == nil)
        #expect(start.state.phase == .starting)
        #expect(start.effects.contains { if case .launchOwners = $0 { true } else { false } })
        #expect(start.effects.contains { if case .armLeaseTimer = $0 { true } else { false } })
        state = start.state
        state = try fsmApply(state, .rankLaunched(rank: 0, now: fsmSecond + 30_000_000))
        state = try fsmApply(state, .rankReady(
            rank: 0, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 40_000_000
        ))
        #expect(state.phase == .starting)
        state = try fsmApply(state, .rankLaunched(rank: 1, now: fsmSecond + 45_000_000))
        state = try fsmApply(state, .rankReady(
            rank: 1, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 50_000_000
        ))
        #expect(state.phase == .serving)
        #expect(state.inFlightRequests == 0)
    }

    @Test("Unkeyed readiness fails closed to quarantine and requests native cleanup")
    func unkeyedReadinessQuarantines() throws {
        var state = try fsmPreparedLeader()
        state = try fsmApply(state, .startRequested(now: fsmSecond + 20_000_000))
        state = try fsmApply(state, .rankLaunched(rank: 0, now: fsmSecond + 30_000_000))
        state = try fsmApply(state, .rankLaunched(rank: 1, now: fsmSecond + 30_000_000))
        let transition = ClusterSessionFsm.reduce(state: state, event: .rankReady(
            rank: 0, encryptedDataPlane: false, peerVerified: true, now: fsmSecond + 40_000_000
        ))
        try #require(transition.rejection == nil)
        #expect(transition.state.phase == .quarantined)
        #expect(transition.state.abnormalStop)
        #expect(transition.state.terminalReason == "unkeyed readiness refused")
        #expect(transition.effects.contains(.requestNativeCleanup(rank: 0)))
        #expect(transition.effects.contains(.requestNativeCleanup(rank: 1)))
        #expect(transition.effects.contains(.shutdownPair(graceful: false)))
        #expect(transition.effects.contains(.closeLink) == false)
    }

    @Test("Drain waits for in-flight requests, shuts down once, then releases only with both ranks' proof")
    func drainAndReleaseProof() throws {
        var state = try fsmServingLeader()
        state = try fsmApply(state, .requestAdmitted(now: fsmSecond + 60_000_000))
        state = try fsmApply(state, .requestAdmitted(now: fsmSecond + 70_000_000))
        #expect(state.inFlightRequests == 2)
        let drain = ClusterSessionFsm.reduce(state: state, event: .drainRequested(now: fsmSecond + 80_000_000))
        try #require(drain.rejection == nil)
        #expect(drain.state.phase == .draining)
        #expect(drain.effects.contains(.stopAcceptingRequests))
        #expect(drain.effects.contains(.shutdownPair(graceful: true)) == false)
        state = drain.state
        #expect(ClusterSessionFsm.reduce(state: state, event: .requestAdmitted(now: fsmSecond + 90_000_000)).rejection == .invalidPhase)
        state = try fsmApply(state, .requestFinished(now: fsmSecond + 100_000_000))
        let lastFinished = ClusterSessionFsm.reduce(state: state, event: .requestFinished(now: fsmSecond + 110_000_000))
        try #require(lastFinished.rejection == nil)
        #expect(lastFinished.state.inFlightRequests == 0)
        try #require(lastFinished.effects.contains(.shutdownPair(graceful: true)))
        state = lastFinished.state
        state = try fsmApply(state, .cleanupObserved(rank: 0, now: fsmSecond + 120_000_000))
        state = try fsmApply(state, .releaseAcknowledged(rank: 0, now: fsmSecond + 130_000_000))
        #expect(state.phase == .draining)
        state = try fsmApply(state, .cleanupObserved(rank: 1, now: fsmSecond + 140_000_000))
        #expect(state.phase == .draining)
        let released = ClusterSessionFsm.reduce(state: state, event: .releaseAcknowledged(rank: 1, now: fsmSecond + 150_000_000))
        try #require(released.rejection == nil)
        #expect(released.state.phase == .released)
        #expect(released.effects.contains(.closeLink))
    }

    @Test("Missing release proof stops in quarantine and a late proof can still release")
    func missingProofQuarantinesUntilLateProof() throws {
        var state = try fsmServingLeader()
        state = try fsmApply(state, .requestAdmitted(now: fsmSecond + 60_000_000))
        state = try fsmApply(state, .stopRequested(now: fsmSecond + 70_000_000))
        state = try fsmApply(state, .requestFinished(now: fsmSecond + 80_000_000))
        let finished = ClusterSessionFsm.reduce(state: state, event: .stopWaitFinished(now: fsmSecond + 90_000_000))
        try #require(finished.rejection == nil)
        #expect(finished.state.phase == .quarantined)
        #expect(finished.effects.contains(.closeLink))
        state = finished.state
        let refused = ClusterSessionFsm.reduce(state: state, event: .prepare(
            epoch: fsmNextEpoch, generation: 2, role: .leader, now: fsmSecond + 100_000_000,
            prepareDeadline: fsmSecond + 130_000_000_000
        ))
        #expect(refused.rejection == .invalidPhase)
        state = try fsmApply(state, .cleanupObserved(rank: 0, now: fsmSecond + 110_000_000))
        state = try fsmApply(state, .releaseAcknowledged(rank: 0, now: fsmSecond + 120_000_000))
        state = try fsmApply(state, .cleanupObserved(rank: 1, now: fsmSecond + 130_000_000))
        #expect(state.phase == .quarantined)
        let late = ClusterSessionFsm.reduce(state: state, event: .releaseAcknowledged(rank: 1, now: fsmSecond + 140_000_000))
        try #require(late.rejection == nil)
        #expect(late.state.phase == .released)
    }

    @Test("Lease expiry is due-checked and quarantine is fail-closed")
    func leaseRules() throws {
        var state = try fsmServingLeader()
        #expect(ClusterSessionFsm.reduce(state: state, event: .leaseRenewed(
            expiresAtUptime: state.leaseDeadline! + 200_000_000_000, now: fsmSecond + 60_000_000
        )).rejection == .leaseInvalid)
        #expect(ClusterSessionFsm.reduce(state: state, event: .leaseExpired(now: state.leaseDeadline! - 1)).rejection == .leaseNotDue)
        let renew = ClusterSessionFsm.reduce(state: state, event: .leaseRenewed(
            expiresAtUptime: state.leaseDeadline! + 20_000_000, now: fsmSecond + 60_000_000
        ))
        try #require(renew.rejection == nil)
        state = renew.state
        let expired = ClusterSessionFsm.reduce(state: state, event: .leaseExpired(now: state.leaseDeadline!))
        try #require(expired.rejection == nil)
        #expect(expired.state.phase == .quarantined)
        #expect(expired.effects.contains(.notifyAbnormalStop(reason: "grant lease expired")))
        #expect(expired.effects.contains(.requestNativeCleanup(rank: 0)))
        #expect(expired.effects.contains(.requestNativeCleanup(rank: 1)))
    }

    @Test("Serving survives a link disconnect within grace; reconnect cancels, grace timeout quarantines")
    func disconnectGrace() throws {
        var state = try fsmServingLeader()
        let disconnected = ClusterSessionFsm.reduce(state: state, event: .linkDisconnected(now: fsmSecond + 60_000_000))
        try #require(disconnected.rejection == nil)
        #expect(disconnected.state.phase == .serving)
        #expect(disconnected.state.detachDeadline == fsmSecond + 60_000_000 + 90_000_000_000)
        state = disconnected.state
        #expect(ClusterSessionFsm.reduce(state: state, event: .disconnectGraceExpired(now: state.detachDeadline! - 1)).rejection == .leaseNotDue)
        let reconnected = ClusterSessionFsm.reduce(state: state, event: .linkReconnected(now: fsmSecond + 70_000_000))
        try #require(reconnected.rejection == nil)
        #expect(reconnected.state.detachedAt == nil)
        #expect(reconnected.effects.contains(.clearDisconnectTimer))
        state = try fsmApply(reconnected.state, .linkDisconnected(now: fsmSecond + 80_000_000))
        let expired = ClusterSessionFsm.reduce(state: state, event: .disconnectGraceExpired(now: state.detachDeadline!))
        try #require(expired.rejection == nil)
        #expect(expired.state.phase == .quarantined)
        #expect(expired.state.terminalReason == "connection stayed closed past grace")
    }

    @Test("Prepared session stops cleanly without proof; serving stop is idempotent")
    func stopRules() throws {
        var prepared = try fsmPreparedLeader()
        let stopPrepared = ClusterSessionFsm.reduce(state: prepared, event: .stopRequested(now: fsmSecond + 30_000_000))
        try #require(stopPrepared.rejection == nil)
        prepared = stopPrepared.state
        let finished = ClusterSessionFsm.reduce(state: prepared, event: .stopWaitFinished(now: fsmSecond + 40_000_000))
        try #require(finished.rejection == nil)
        #expect(finished.state.phase == .released)
        #expect(ClusterSessionFsm.reduce(state: finished.state, event: .stopRequested(now: fsmSecond + 50_000_000)).rejection == .duplicate)
        var serving = try fsmServingLeader()
        let stop = ClusterSessionFsm.reduce(state: serving, event: .stopRequested(now: fsmSecond + 60_000_000))
        try #require(stop.rejection == nil)
        #expect(stop.effects.contains(.shutdownPair(graceful: false)))
        serving = stop.state
        #expect(ClusterSessionFsm.reduce(state: serving, event: .stopRequested(now: fsmSecond + 70_000_000)).rejection == .duplicate)
    }

    @Test("Epochs and generations are monotonic, role-bound, and refused while quarantined")
    func generationRules() throws {
        var state = try fsmState(.leader)
        #expect(ClusterSessionFsm.reduce(state: state, event: .prepare(
            epoch: "not-a-uuid", generation: 1, role: .leader, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap
        )).rejection == .invalidEpoch)
        #expect(ClusterSessionFsm.reduce(state: state, event: .prepare(
            epoch: fsmEpoch, generation: 1, role: .follower, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap
        )).rejection == .wrongRole)
        #expect(ClusterSessionFsm.reduce(state: state, event: .prepare(
            epoch: fsmEpoch, generation: 1, role: .leader, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap + 1
        )).rejection == .deadlineInvalid)
        state = try fsmApply(state, .prepare(
            epoch: fsmEpoch, generation: 1, role: .leader, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap
        ))
        #expect(ClusterSessionFsm.reduce(state: state, event: .prepare(
            epoch: fsmNextEpoch, generation: 2, role: .leader, now: fsmSecond + 10, prepareDeadline: fsmSecond + fsmBootstrap
        )).rejection == .invalidPhase)
        #expect(ClusterSessionFsm.reduce(state: try fsmState(.follower), event: .startRequested(now: fsmSecond + 10)).rejection == .wrongRole)
        state = try fsmApply(state, .rankPrepared(rank: 1, now: fsmSecond + 10_000_000))
        state = try fsmApply(state, .startRequested(now: fsmSecond + 20_000_000))
        state = try fsmApply(state, .stopRequested(now: fsmSecond + 30_000_000))
        state = try fsmApply(state, .stopWaitFinished(now: fsmSecond + 40_000_000))
        #expect(state.phase == .released)
        let next = ClusterSessionFsm.reduce(state: state, event: .prepare(
            epoch: fsmNextEpoch, generation: 2, role: .leader, now: fsmSecond + 50_000_000,
            prepareDeadline: fsmSecond + fsmBootstrap
        ))
        try #require(next.rejection == nil)
        #expect(next.state.generation == 2)
        #expect(ClusterSessionFsm.reduce(state: state, event: .prepare(
            epoch: fsmNextEpoch, generation: 1, role: .leader, now: fsmSecond + 60_000_000,
            prepareDeadline: fsmSecond + fsmBootstrap
        )).rejection == .staleGeneration)
        #expect(ClusterSessionFsm.reduce(state: state, event: .prepare(
            epoch: fsmEpoch, generation: 3, role: .leader, now: fsmSecond + 70_000_000,
            prepareDeadline: fsmSecond + fsmBootstrap
        )).rejection == .invalidEpoch)
        #expect(ClusterSessionFsm.snapshotFileName(clusterID: fsmClusterID) != ClusterSessionFsm.snapshotFileName(clusterID: "other-cluster"))
        #expect(!ClusterSessionFsm.snapshotFileName(clusterID: "a/b").contains("/"))
    }

    @Test("Invalid ranks, clocks, counters and deadlines are rejected without changing state")
    func invalidEventsAreRejected() throws {
        let state = try fsmServingLeader()
        let cases: [(ClusterSessionEvent, ClusterSessionRejection)] = [
            (.rankLaunched(rank: 2, now: fsmSecond + 60_000_000), .invalidPhase),
            (.linkReconnected(now: fsmSecond + 60_000_000), .notDetached),
            (.leaseRenewed(expiresAtUptime: fsmSecond + 130_000_000_000, now: fsmSecond + 60_000_000), .leaseInvalid),
            (.cleanupObserved(rank: 0, now: fsmSecond + 60_000_000), .invalidPhase),
            (.requestFinished(now: fsmSecond + 60_000_000), .invalidCounter),
            (.requestAdmitted(now: fsmSecond - 1), .clockRegression),
        ]
        for (event, expected) in cases {
            let transition = ClusterSessionFsm.reduce(state: state, event: event)
            #expect(transition.rejection == expected)
            #expect(transition.state == state)
            #expect(transition.effects.isEmpty)
        }
        let starting = try fsmApply(try fsmPreparedLeader(), .startRequested(now: fsmSecond + 20_000_000))
        #expect(ClusterSessionFsm.reduce(state: starting, event: .rankLaunched(rank: 2, now: fsmSecond + 30_000_000)).rejection == .invalidRank)
        #expect(ClusterSessionFsm.reduce(state: starting, event: .rankLaunched(rank: 0, now: starting.launchDeadline! + 1)).rejection == .deadlinePassed)
    }

    @Test("Snapshot codec round-trips and rejects corrupt, unsupported, oversized and invalid states")
    func snapshotCodec() throws {
        let state = try fsmServingLeader()
        let data = try ClusterSessionSnapshotCodec.encode(state)
        #expect(try ClusterSessionSnapshotCodec.decode(data) == state)
        #expect(String(decoding: data, as: UTF8.self).contains("\"schemaVersion\":1"))
        #expect(throws: ClusterSessionSnapshotError.malformed) {
            try ClusterSessionSnapshotCodec.decode(Data("not-json".utf8))
        }
        var future = state
        future.schemaVersion = 99
        #expect(throws: ClusterSessionSnapshotError.unsupportedSchema(99)) {
            try ClusterSessionSnapshotCodec.decode(JSONEncoder().encode(future))
        }
        #expect(throws: ClusterSessionSnapshotError.tooLarge(ClusterSessionSnapshotCodec.maxBytes + 1)) {
            try ClusterSessionSnapshotCodec.decode(Data(repeating: 0x20, count: ClusterSessionSnapshotCodec.maxBytes + 1))
        }
        var impossible = state
        impossible.proofs[1].peerVerified = false
        #expect(throws: ClusterSessionSnapshotError.invalidState([.servingWithoutProof])) {
            try ClusterSessionSnapshotCodec.encode(impossible)
        }
    }

    @Test("Snapshot file store writes atomically at owner-only permissions, refuses symlinks and corrupt files")
    func snapshotStore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-fsm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("cluster-setup/session-fsm.json")
        let store = ClusterSessionSnapshotStore(fileURL: file)
        #expect(try store.load() == nil)
        let state = try fsmServingLeader()
        try store.save(state)
        #expect(try store.load() == state)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)
        #expect((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) == ["session-fsm.json"])
        try Data("{broken".utf8).write(to: file)
        #expect(throws: ClusterSessionSnapshotError.malformed) { try store.load() }
        try Data(repeating: 0x20, count: ClusterSessionSnapshotCodec.maxBytes + 1).write(to: file)
        #expect(throws: ClusterSessionSnapshotError.tooLarge(ClusterSessionSnapshotCodec.maxBytes + 1)) { try store.load() }
        try FileManager.default.removeItem(at: file)
        let target = directory.appendingPathComponent("target.json")
        try ClusterSessionSnapshotCodec.encode(state).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(throws: ClusterSessionSnapshotError.self) { try store.load() }
    }

    @Test("Driver is absent when off, persists before effects, latches on write failure, and recovers fail-closed")
    func driverAndRecovery() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-fsm-driver-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("session-fsm.json")
        let off = try ClusterSessionFsmDriver.makeIfEnabled(
            environment: [:], clusterID: fsmClusterID, role: .leader, storeURL: file,
            now: fsmSecond, effectHandler: { _ in }
        )
        #expect(off == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let badWord = try ClusterSessionFsmDriver.makeIfEnabled(
            environment: [ClusterSessionFsmSwitch.environmentKey: "enabled"], clusterID: fsmClusterID,
            role: .leader, storeURL: file, now: fsmSecond, effectHandler: { _ in }
        )
        #expect(badWord == nil)
        let effects = EffectBox()
        let on = try #require(try ClusterSessionFsmDriver.makeIfEnabled(
            environment: [ClusterSessionFsmSwitch.environmentKey: "1"], clusterID: fsmClusterID,
            role: .leader, storeURL: file, now: fsmSecond, effectHandler: { effects.append($0) }
        ))
        let prepare = on.beginNewSession(epoch: fsmEpoch, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap)
        try #require(prepare.rejection == nil)
        #expect(on.state.phase == .prepared)
        #expect(try ClusterSessionSnapshotStore(fileURL: file).load() == on.state)
        #expect(effects.read().contains { if case .armBootstrapTimer = $0 { true } else { false } })
        #expect(!effects.read().contains { if case .persist = $0 { true } else { false } })
        _ = on.submit(.rankPrepared(rank: 1, now: fsmSecond + 10))
        _ = on.submit(.startRequested(now: fsmSecond + 20))
        _ = on.submit(.rankLaunched(rank: 0, now: fsmSecond + 30))
        _ = on.submit(.rankLaunched(rank: 1, now: fsmSecond + 30))
        _ = on.submit(.rankReady(rank: 0, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 40))
        _ = on.submit(.rankReady(rank: 1, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 50))
        #expect(on.state.phase == .serving)
        #expect(try ClusterSessionSnapshotStore(fileURL: file).load() == on.state)
        let quarantined = try #require(try ClusterSessionFsmDriver.makeIfEnabled(
            environment: [ClusterSessionFsmSwitch.environmentKey: "true"], clusterID: fsmClusterID,
            role: .leader, storeURL: file, now: fsmThird, effectHandler: { _ in }
        ))
        #expect(quarantined.state.phase == .quarantined)
        #expect(quarantined.state.terminalReason == "recovered after restart with unresolved ownership")
        #expect(quarantined.state.stopStartedAt == fsmThird)
        #expect(quarantined.beginNewSession(
            epoch: fsmNextEpoch, now: fsmFourth, prepareDeadline: fsmFourth + fsmBootstrap
        ).rejection == .invalidPhase)
        var wrongCluster = try ClusterSessionFsmState(clusterID: "other-cluster", role: .leader)
        wrongCluster = try fsmApply(wrongCluster, .prepare(
            epoch: fsmEpoch, generation: 1, role: .leader, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap
        ))
        #expect(throws: ClusterSessionFsmError.identityMismatch) {
            _ = try ClusterSessionFsmDriver.recover(wrongCluster, clusterID: fsmClusterID, role: .leader, now: fsmThird)
        }
        let recoveredPrepared = try ClusterSessionFsmDriver.recover(
            try fsmPreparedLeader(), clusterID: fsmClusterID, role: .leader, now: fsmThird
        )
        #expect(recoveredPrepared.state.phase == .released)
        #expect(recoveredPrepared.effects.contains(.closeLink))
        let failing = FailingStore()
        let latchedEffects = EffectBox()
        let latched = ClusterSessionFsmDriver(
            state: try fsmState(.leader), store: failing, effectHandler: { latchedEffects.append($0) }
        )
        #expect(latched.beginNewSession(
            epoch: fsmEpoch, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap
        ).rejection == .persistenceFailed)
        #expect(latched.state.phase == .idle)
        #expect(latched.isPersistenceLatched)
        #expect(latchedEffects.read().isEmpty)
        #expect(latched.beginNewSession(
            epoch: fsmNextEpoch, now: fsmThird, prepareDeadline: fsmThird + fsmBootstrap
        ).rejection == .persistenceFailed)
        #expect(latchedEffects.read().isEmpty)
    }

    @Test("Random legal event sequences preserve every state invariant and never reuse an unreleased epoch")
    func modelBasedInvariants() throws {
        var rng = SplitMix64(seed: 0x576432_61)
        var state = try fsmState(.leader)
        var now: UInt64 = fsmSecond
        for step in 0..<20_000 {
            now += UInt64(rng.next() % 2_000_000_000) + 1
            let event = fsmRandomEvent(state: state, now: now, rng: &rng)
            let transition = ClusterSessionFsm.reduce(state: state, event: event)
            let violations = ClusterSessionFsm.validate(transition.state)
            try #require(violations.isEmpty, "step \(step) \(event) -> \(violations)")
            if transition.rejection == nil {
                #expect(transition.state.lastUpdatedAt >= state.lastUpdatedAt)
                if state.phase == .released, transition.state.phase == .prepared {
                    #expect(transition.state.generation > state.generation)
                    #expect(transition.state.epoch != state.epoch)
                }
                state = transition.state
            } else {
                #expect(transition.state == state)
                #expect(transition.effects.isEmpty)
            }
        }
    }

    @Test("Reboot clock is rebased on recovery and never wedges a released or quarantined snapshot")
    func rebootClockRebasing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-fsm-reboot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(ClusterSessionFsm.snapshotFileName(clusterID: fsmClusterID))
        var released = try fsmServingLeader()
        released = try fsmApply(released, .stopRequested(now: 10_000_000_000))
        released = try fsmApply(released, .cleanupObserved(rank: 0, now: 11_000_000_000))
        released = try fsmApply(released, .releaseAcknowledged(rank: 0, now: 11_100_000_000))
        released = try fsmApply(released, .cleanupObserved(rank: 1, now: 11_200_000_000))
        released = try fsmApply(released, .releaseAcknowledged(rank: 1, now: 11_300_000_000))
        #expect(released.phase == .released)
        #expect(released.lastUpdatedAt > 5_000_000)
        try ClusterSessionSnapshotStore(fileURL: file).save(released)
        let rebootNow: UInt64 = 5_000_000
        let recovered = try #require(try ClusterSessionFsmDriver.makeIfEnabled(
            environment: [ClusterSessionFsmSwitch.environmentKey: "1"], clusterID: fsmClusterID,
            role: .leader, storeURL: file, now: rebootNow, effectHandler: { _ in }
        ))
        #expect(recovered.state.phase == .released)
        #expect(recovered.state.lastUpdatedAt == rebootNow)
        #expect(try ClusterSessionSnapshotStore(fileURL: file).load() == recovered.state)
        let next = recovered.beginNewSession(
            epoch: fsmNextEpoch, now: rebootNow + 1_000, prepareDeadline: rebootNow + fsmBootstrap
        )
        #expect(next.rejection == nil)
        #expect(next.state.phase == .prepared)
        #expect(next.state.generation == released.generation + 1)

        var serving = try fsmServingLeader()
        serving = try fsmApply(serving, .leaseRenewed(expiresAtUptime: serving.leaseDeadline! + 20_000_000, now: fsmSecond + 60_000_000))
        let quarantineFile = directory.appendingPathComponent("quarantine.json")
        try ClusterSessionSnapshotStore(fileURL: quarantineFile).save(serving)
        let recoveredQuarantine = try #require(try ClusterSessionFsmDriver.makeIfEnabled(
            environment: [ClusterSessionFsmSwitch.environmentKey: "1"], clusterID: fsmClusterID,
            role: .leader, storeURL: quarantineFile, now: rebootNow, effectHandler: { _ in }
        ))
        #expect(recoveredQuarantine.state.phase == .quarantined)
        #expect(recoveredQuarantine.state.proofs[0].launched && recoveredQuarantine.state.proofs[1].launched)
        #expect(recoveredQuarantine.submit(.cleanupObserved(rank: 0, now: rebootNow + 1)).rejection == nil)
        #expect(recoveredQuarantine.submit(.releaseAcknowledged(rank: 0, now: rebootNow + 2)).rejection == nil)
        #expect(recoveredQuarantine.submit(.cleanupObserved(rank: 1, now: rebootNow + 3)).rejection == nil)
        let late = recoveredQuarantine.submit(.releaseAcknowledged(rank: 1, now: rebootNow + 4))
        #expect(late.rejection == nil)
        #expect(late.state.phase == .released)
    }

    @Test("Crash after startRequested before per-rank proof quarantines and fences both ranks")
    func launchCrashFencesBothRanks() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-fsm-crash-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("session-fsm.json")
        var starting = try fsmPreparedLeader()
        starting = try fsmApply(starting, .startRequested(now: fsmSecond + 20_000_000))
        #expect(starting.proofs.allSatisfy { !$0.launched })
        try ClusterSessionSnapshotStore(fileURL: file).save(starting)
        let effects = EffectBox()
        let recovered = try #require(try ClusterSessionFsmDriver.makeIfEnabled(
            environment: [ClusterSessionFsmSwitch.environmentKey: "1"], clusterID: fsmClusterID,
            role: .leader, storeURL: file, now: fsmThird,
            effectHandler: { effects.append($0) }
        ))
        #expect(recovered.state.phase == .quarantined)
        #expect(recovered.state.proofs[0].launched && recovered.state.proofs[1].launched)
        #expect(effects.read().contains(.requestNativeCleanup(rank: 0)))
        #expect(effects.read().contains(.requestNativeCleanup(rank: 1)))
        #expect(recovered.beginNewSession(
            epoch: fsmNextEpoch, now: fsmFourth, prepareDeadline: fsmFourth + fsmBootstrap
        ).rejection == .invalidPhase)
    }

    @Test("Switch-enabled adapter drives prepare, start, serving, request drain, shutdown and failure paths")
    func integrationAdapterLifecycle() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-fsm-adapter-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func makeAdapter(_ name: String, now: UInt64) throws -> (ClusterSessionFsmIntegration, URL) {
            let file = directory.appendingPathComponent(name)
            let driver = try #require(try ClusterSessionFsmDriver.makeIfEnabled(
                environment: [ClusterSessionFsmSwitch.environmentKey: "1"], clusterID: fsmClusterID,
                role: .leader, storeURL: file, now: now, effectHandler: { _ in }
            ))
            return (ClusterSessionFsmIntegration(driver: driver), file)
        }
        let (serving, servingFile) = try makeAdapter("serving.json", now: fsmSecond)
        try serving.prepare(epoch: fsmEpoch, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap)
        #expect(serving.state.phase == .prepared)
        try serving.peerPreparedAndStart(peerRank: 1, now: fsmSecond + 10_000_000)
        #expect(serving.state.phase == .starting)
        try serving.rankLaunched(rank: 0, now: fsmSecond + 20_000_000)
        try serving.rankLaunched(rank: 1, now: fsmSecond + 20_000_000)
        try serving.rankReady(rank: 0, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 30_000_000)
        try serving.rankReady(rank: 1, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 40_000_000)
        #expect(serving.state.phase == .serving)
        #expect(serving.canAdmit)
        #expect(serving.requestAdmitted(now: fsmSecond + 50_000_000))
        #expect(serving.requestAdmitted(now: fsmSecond + 60_000_000))
        #expect(serving.state.inFlightRequests == 2)
        serving.requestDrain(now: fsmSecond + 70_000_000)
        #expect(serving.state.phase == .draining)
        #expect(!serving.state.shutdownIssued)
        serving.requestFinished(now: fsmSecond + 80_000_000)
        #expect(serving.state.inFlightRequests == 1)
        serving.requestFinished(now: fsmSecond + 90_000_000)
        #expect(serving.state.inFlightRequests == 0)
        #expect(serving.state.shutdownIssued)
        serving.releaseProof(rank: 0, cleanupObserved: true, now: fsmSecond + 100_000_000)
        serving.releaseProof(rank: 1, cleanupObserved: true, now: fsmSecond + 110_000_000)
        #expect(serving.state.phase == .released)
        #expect(try ClusterSessionSnapshotStore(fileURL: servingFile).load() == serving.state)

        let (stopping, stoppingFile) = try makeAdapter("stopping.json", now: fsmSecond)
        try stopping.prepare(epoch: fsmEpoch, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap)
        try stopping.peerPreparedAndStart(peerRank: 1, now: fsmSecond + 10_000_000)
        try stopping.rankLaunched(rank: 0, now: fsmSecond + 20_000_000)
        try stopping.rankLaunched(rank: 1, now: fsmSecond + 20_000_000)
        try stopping.rankReady(rank: 0, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 30_000_000)
        try stopping.rankReady(rank: 1, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 40_000_000)
        stopping.beginStop(abnormal: false, now: fsmSecond + 50_000_000)
        #expect(stopping.state.phase == .stopping)
        stopping.releaseProof(rank: 0, cleanupObserved: true, now: fsmSecond + 60_000_000)
        stopping.releaseProof(rank: 1, cleanupObserved: true, now: fsmSecond + 70_000_000)
        #expect(stopping.state.phase == .released)
        #expect(try ClusterSessionSnapshotStore(fileURL: stoppingFile).load() == stopping.state)

        let (preDrain, preDrainFile) = try makeAdapter("pre-drain.json", now: fsmSecond)
        try preDrain.prepare(epoch: fsmEpoch, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap)
        preDrain.requestDrain(now: fsmSecond + 10_000_000)
        #expect(preDrain.state.phase == .prepared)
        preDrain.beginStop(abnormal: false, now: fsmSecond + 20_000_000)
        #expect(preDrain.state.phase == .stopping)
        preDrain.stopWaitFinished(now: fsmSecond + 30_000_000)
        #expect(preDrain.state.phase == .released)
        #expect(try ClusterSessionSnapshotStore(fileURL: preDrainFile).load() == preDrain.state)

        let (abnormal, _) = try makeAdapter("abnormal.json", now: fsmSecond)
        try abnormal.prepare(epoch: fsmEpoch, now: fsmSecond, prepareDeadline: fsmSecond + fsmBootstrap)
        try abnormal.peerPreparedAndStart(peerRank: 1, now: fsmSecond + 10_000_000)
        try abnormal.rankLaunched(rank: 0, now: fsmSecond + 20_000_000)
        try abnormal.rankLaunched(rank: 1, now: fsmSecond + 20_000_000)
        try abnormal.rankReady(rank: 0, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 30_000_000)
        try abnormal.rankReady(rank: 1, encryptedDataPlane: true, peerVerified: true, now: fsmSecond + 40_000_000)
        abnormal.beginStop(abnormal: true, now: fsmSecond + 50_000_000)
        #expect(abnormal.state.phase == .quarantined)
        abnormal.releaseProof(rank: 0, cleanupObserved: true, now: fsmSecond + 60_000_000)
        abnormal.releaseProof(rank: 1, cleanupObserved: true, now: fsmSecond + 70_000_000)
        #expect(abnormal.state.phase == .released)
    }

    @Test("Switch parser accepts only explicit enable words and defaults off")
    func switchParsing() {
        #expect(!ClusterSessionFsmSwitch.isEnabled([:]))
        for on in ["1", "true", "TRUE", " yes ", "On"] {
            #expect(ClusterSessionFsmSwitch.isEnabled([ClusterSessionFsmSwitch.environmentKey: on]))
        }
        for off in ["", "0", "off", "false", "no", "enabled", "2"] {
            #expect(!ClusterSessionFsmSwitch.isEnabled([ClusterSessionFsmSwitch.environmentKey: off]))
        }
        #expect(ClusterSessionFsmSwitch.environmentKey == "DARKBLOOM_CLUSTER_SESSION_FSM")
    }
}

private final class EffectBox: @unchecked Sendable {
    private let lock = NSLock()
    private var effects: [ClusterSessionEffect] = []

    func append(_ values: [ClusterSessionEffect]) {
        lock.lock()
        effects.append(contentsOf: values)
        lock.unlock()
    }

    func read() -> [ClusterSessionEffect] {
        lock.lock()
        defer { lock.unlock() }
        return effects
    }
}

private final class FailingStore: ClusterSessionSnapshotPersisting, @unchecked Sendable {
    struct Failure: Error {}
    func save(_ state: ClusterSessionFsmState) throws { throw Failure() }
    func load() throws -> ClusterSessionFsmState? { nil }
}

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        return value ^ (value >> 31)
    }
}
