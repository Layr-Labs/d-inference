import Foundation

/// One end of a two-Mac serving session.
public enum ClusterSessionRole: String, Codable, Sendable, Equatable {
    case leader, follower

    public var localRank: Int { self == .leader ? 0 : 1 }
}

/// The explicit lifecycle of a two-Mac session. Missing cleanup or release proof
/// never returns to idle: the session stays quarantined until both ranks prove
/// their owned work ended.
public enum ClusterSessionPhase: String, Codable, Sendable, Equatable {
    case idle, prepared, starting, serving, draining, stopping, quarantined, released
}

/// Timing and admission limits shared by both Macs. All times are nanoseconds on
/// this Mac's monotonic uptime clock.
public struct ClusterSessionPolicy: Sendable, Equatable {
    public var leaseTimeToLiveNanoseconds: UInt64
    public var clockAllowanceNanoseconds: UInt64
    public var disconnectGraceNanoseconds: UInt64
    public var bootstrapAllowanceNanoseconds: UInt64
    public var nativeCleanupNanoseconds: UInt64
    public var requireKeyedDataPlane: Bool
    public var maxInFlightRequests: Int

    public init(
        leaseTimeToLiveNanoseconds: UInt64 = 120_000_000_000,
        clockAllowanceNanoseconds: UInt64 = 5_000_000_000,
        disconnectGraceNanoseconds: UInt64 = 90_000_000_000,
        bootstrapAllowanceNanoseconds: UInt64 = 30_000_000_000,
        nativeCleanupNanoseconds: UInt64 = 3_000_000_000,
        requireKeyedDataPlane: Bool = true,
        maxInFlightRequests: Int = 4_096
    ) {
        self.leaseTimeToLiveNanoseconds = leaseTimeToLiveNanoseconds
        self.clockAllowanceNanoseconds = clockAllowanceNanoseconds
        self.disconnectGraceNanoseconds = disconnectGraceNanoseconds
        self.bootstrapAllowanceNanoseconds = bootstrapAllowanceNanoseconds
        self.nativeCleanupNanoseconds = nativeCleanupNanoseconds
        self.requireKeyedDataPlane = requireKeyedDataPlane
        self.maxInFlightRequests = maxInFlightRequests
    }

    public static let `default` = ClusterSessionPolicy()
}

/// Facts one rank has proved to the leader. A rank that was never launched needs
/// no release proof; any launched rank needs both cleanup and release proof.
public struct ClusterRankProof: Codable, Sendable, Equatable {
    public var prepared: Bool = false
    public var launched: Bool = false
    public var ready: Bool = false
    public var encryptedDataPlane: Bool = false
    public var peerVerified: Bool = false
    public var cleanupObserved: Bool = false
    public var releaseAcknowledged: Bool = false

    public init() {}

    public init(prepared: Bool = false, launched: Bool = false, ready: Bool = false,
                encryptedDataPlane: Bool = false, peerVerified: Bool = false,
                cleanupObserved: Bool = false, releaseAcknowledged: Bool = false) {
        self.prepared = prepared
        self.launched = launched
        self.ready = ready
        self.encryptedDataPlane = encryptedDataPlane
        self.peerVerified = peerVerified
        self.cleanupObserved = cleanupObserved
        self.releaseAcknowledged = releaseAcknowledged
    }

    public var releaseProved: Bool { !launched || (cleanupObserved && releaseAcknowledged) }
}

public struct ClusterSessionFsmState: Codable, Sendable, Equatable {
    public static let schemaVersion = 1

    public var schemaVersion: Int
    public var clusterID: String
    public var epoch: String?
    public var generation: UInt64
    public var role: ClusterSessionRole
    public var phase: ClusterSessionPhase
    public var proofs: [ClusterRankProof]
    public var prepareDeadline: UInt64?
    public var launchDeadline: UInt64?
    public var leaseDeadline: UInt64?
    public var detachedAt: UInt64?
    public var detachDeadline: UInt64?
    public var inFlightRequests: Int
    public var stopRequested: Bool
    public var abnormalStop: Bool
    public var stopStartedAt: UInt64?
    public var shutdownIssued: Bool
    public var terminalReason: String?
    public var lastUpdatedAt: UInt64

    public init(clusterID: String, role: ClusterSessionRole) throws {
        guard ClusterSessionFsm.isSafeLabel(clusterID) else { throw ClusterSessionFsmError.invalidClusterIdentity }
        self.init(validatedClusterID: clusterID, role: role)
    }

    fileprivate init(validatedClusterID: String, role: ClusterSessionRole) {
        self.schemaVersion = Self.schemaVersion
        self.clusterID = validatedClusterID
        self.epoch = nil
        self.generation = 0
        self.role = role
        self.phase = .idle
        self.proofs = [ClusterRankProof(), ClusterRankProof()]
        self.prepareDeadline = nil
        self.launchDeadline = nil
        self.leaseDeadline = nil
        self.detachedAt = nil
        self.detachDeadline = nil
        self.inFlightRequests = 0
        self.stopRequested = false
        self.abnormalStop = false
        self.stopStartedAt = nil
        self.shutdownIssued = false
        self.terminalReason = nil
        self.lastUpdatedAt = 0
    }

    public var localRank: Int { role.localRank }

    public var allRanksReleaseProofComplete: Bool {
        proofs.allSatisfy(\.releaseProved)
    }

    public var launchedRanks: [Int] {
        proofs.indices.filter { proofs[$0].launched }
    }

    public var isActive: Bool {
        switch phase {
        case .starting, .serving, .draining, .stopping: true
        default: false
        }
    }
}

public enum ClusterSessionEvent: Sendable, Equatable {
    case prepare(epoch: String, generation: UInt64, role: ClusterSessionRole, now: UInt64, prepareDeadline: UInt64)
    case rankPrepared(rank: Int, now: UInt64)
    case startRequested(now: UInt64)
    case rankLaunched(rank: Int, now: UInt64)
    case rankReady(rank: Int, encryptedDataPlane: Bool, peerVerified: Bool, now: UInt64)
    case requestAdmitted(now: UInt64)
    case requestFinished(now: UInt64)
    case drainRequested(now: UInt64)
    case stopRequested(now: UInt64)
    case readinessLost(rank: Int, now: UInt64, reason: String)
    case failureObserved(now: UInt64, reason: String)
    case linkDisconnected(now: UInt64)
    case linkReconnected(now: UInt64)
    case leaseRenewed(expiresAtUptime: UInt64, now: UInt64)
    case leaseExpired(now: UInt64)
    case bootstrapExpired(now: UInt64)
    case disconnectGraceExpired(now: UInt64)
    case cleanupObserved(rank: Int, now: UInt64)
    case releaseAcknowledged(rank: Int, now: UInt64)
    case stopWaitFinished(now: UInt64)
}

public enum ClusterSessionEffect: Sendable, Equatable {
    case persist(ClusterSessionFsmState)
    case launchOwners(epoch: String, generation: UInt64, deadline: UInt64)
    case cancelStartWait
    case stopAcceptingRequests
    case shutdownPair(graceful: Bool)
    case requestNativeCleanup(rank: Int)
    case closeLink
    case notifyAbnormalStop(reason: String)
    case armBootstrapTimer(deadline: UInt64)
    case armLeaseTimer(deadline: UInt64)
    case armDisconnectTimer(deadline: UInt64)
    case clearDisconnectTimer
    case clearTimers
}

public enum ClusterSessionRejection: String, Sendable, Equatable {
    case duplicate = "duplicate"
    case invalidClusterIdentity = "invalid-cluster-identity"
    case invalidEpoch = "invalid-epoch"
    case staleGeneration = "stale-generation"
    case wrongRole = "wrong-role"
    case invalidPhase = "invalid-phase"
    case invalidRank = "invalid-rank"
    case missingPreparedProof = "missing-prepared-proof"
    case keyedDataPlaneRequired = "keyed-data-plane-required"
    case deadlinePassed = "deadline-passed"
    case clockRegression = "clock-regression"
    case leaseInvalid = "lease-invalid"
    case leaseNotDue = "lease-not-due"
    case leaseNotActive = "lease-not-active"
    case notDetached = "not-detached"
    case invalidCounter = "invalid-counter"
    case unexpectedProof = "unexpected-proof"
    case bootstrapNotExpired = "bootstrap-not-expired"
    case persistenceFailed = "persistence-failed"
    case deadlineInvalid = "deadline-invalid"
}

public enum ClusterSessionFsmError: Error, CustomStringConvertible, Equatable, Sendable {
    case invalidClusterIdentity
    case identityMismatch
    case invalidState([ClusterSessionViolation])
    case rejection(ClusterSessionRejection)
    case persistenceFailed

    public var description: String {
        switch self {
        case .invalidClusterIdentity: "invalid cluster identity"
        case .identityMismatch: "session snapshot belongs to another cluster or role"
        case .invalidState(let violations): "invalid session state: \(violations.map(\.rawValue).joined(separator: ","))"
        case .rejection(let rejection): "session transition rejected: \(rejection.rawValue)"
        case .persistenceFailed: "session snapshot could not be persisted"
        }
    }
}

public enum ClusterSessionViolation: String, Sendable, Equatable {
    case schema = "schema"
    case clusterIdentity = "cluster-identity"
    case epoch = "epoch"
    case proofs = "proofs"
    case phase = "phase"
    case activeWithoutLease = "active-without-lease"
    case servingWithoutProof = "serving-without-proof"
    case inFlight = "in-flight"
    case detached = "detached"
    case stop = "stop"
    case releasedUnproved = "released-unproved"
    case deadline = "deadline"
}

public struct ClusterSessionTransition: Sendable, Equatable {
    public let state: ClusterSessionFsmState
    public let effects: [ClusterSessionEffect]
    public let rejection: ClusterSessionRejection?

    public var accepted: Bool { rejection == nil }

    public init(state: ClusterSessionFsmState, effects: [ClusterSessionEffect], rejection: ClusterSessionRejection? = nil) {
        self.state = state
        self.effects = effects
        self.rejection = rejection
    }
}

public enum ClusterSessionFsm {
    public static let maxLabelBytes = 128
    public static let maxReasonBytes = 160

    public static func isSafeLabel(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= maxLabelBytes else { return false }
        return value.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value <= 0x7E }
    }

    public static func isCanonicalEpoch(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    public static func sanitizeReason(_ value: String) -> String {
        let scalars = value.unicodeScalars.prefix(maxReasonBytes).map { scalar -> String in
            (scalar.value >= 0x20 && scalar.value <= 0x7E) ? String(scalar) : "?"
        }
        return scalars.joined()
    }

    public static func snapshotFileName(clusterID: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in clusterID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash, radix: 16)
        return "session-fsm-\(String(repeating: "0", count: max(0, 16 - hex.count)))\(hex).json"
    }

    public static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }

    public static func reduce(
        state: ClusterSessionFsmState,
        event: ClusterSessionEvent,
        policy: ClusterSessionPolicy = .default
    ) -> ClusterSessionTransition {
        let transition: ClusterSessionTransition
        switch event {
        case let .prepare(epoch, generation, role, now, prepareDeadline):
            transition = prepare(state, epoch: epoch, generation: generation, role: role, now: now,
                                 prepareDeadline: prepareDeadline, policy: policy)
        case let .rankPrepared(rank, now):
            transition = rankPrepared(state, rank: rank, now: now, policy: policy)
        case let .startRequested(now):
            transition = start(state, now: now, policy: policy)
        case let .rankLaunched(rank, now):
            transition = rankLaunched(state, rank: rank, now: now, policy: policy)
        case let .rankReady(rank, encrypted, peerVerified, now):
            transition = rankReady(state, rank: rank, encryptedDataPlane: encrypted,
                                   peerVerified: peerVerified, now: now, policy: policy)
        case let .requestAdmitted(now):
            transition = requestAdmitted(state, now: now, policy: policy)
        case let .requestFinished(now):
            transition = requestFinished(state, now: now, policy: policy)
        case let .drainRequested(now):
            transition = drain(state, now: now, policy: policy)
        case let .stopRequested(now):
            transition = stop(state, now: now, policy: policy)
        case let .readinessLost(rank, now, reason):
            transition = readinessLost(state, rank: rank, now: now, reason: reason, policy: policy)
        case let .failureObserved(now, reason):
            transition = failureObserved(state, now: now, reason: reason, policy: policy)
        case let .linkDisconnected(now):
            transition = linkDisconnected(state, now: now, policy: policy)
        case let .linkReconnected(now):
            transition = linkReconnected(state, now: now, policy: policy)
        case let .leaseRenewed(expires, now):
            transition = leaseRenewed(state, expires: expires, now: now, policy: policy)
        case let .leaseExpired(now):
            transition = leaseExpired(state, now: now, policy: policy)
        case let .bootstrapExpired(now):
            transition = bootstrapExpired(state, now: now, policy: policy)
        case let .disconnectGraceExpired(now):
            transition = disconnectGraceExpired(state, now: now, policy: policy)
        case let .cleanupObserved(rank, now):
            transition = proofEvent(state, rank: rank, now: now, policy: policy) { proof in
                if proof.cleanupObserved { return false }
                proof.cleanupObserved = true
                return true
            }
        case let .releaseAcknowledged(rank, now):
            transition = proofEvent(state, rank: rank, now: now, policy: policy) { proof in
                if proof.releaseAcknowledged { return false }
                proof.releaseAcknowledged = true
                return true
            }
        case let .stopWaitFinished(now):
            transition = stopWaitFinished(state, now: now, policy: policy)
        }
        guard transition.rejection == nil else { return transition }
        let violations = validate(transition.state, policy: policy)
        guard violations.isEmpty else {
            return ClusterSessionTransition(state: state, effects: [], rejection: .invalidPhase)
        }
        return transition
    }

    private static func reject(_ state: ClusterSessionFsmState, _ rejection: ClusterSessionRejection) -> ClusterSessionTransition {
        ClusterSessionTransition(state: state, effects: [], rejection: rejection)
    }

    private static func applied(
        _ state: ClusterSessionFsmState,
        _ effects: [ClusterSessionEffect] = []
    ) -> ClusterSessionTransition {
        var effects = effects
        effects.insert(.persist(state), at: 0)
        return ClusterSessionTransition(state: state, effects: effects)
    }

    private static func clockAllowed(_ state: ClusterSessionFsmState, _ now: UInt64) -> Bool {
        now >= state.lastUpdatedAt
    }

    private static func prepare(
        _ state: ClusterSessionFsmState, epoch: String, generation: UInt64,
        role: ClusterSessionRole, now: UInt64, prepareDeadline: UInt64,
        policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard state.phase == .idle || state.phase == .released else { return reject(state, .invalidPhase) }
        guard role == state.role else { return reject(state, .wrongRole) }
        guard isCanonicalEpoch(epoch), epoch != state.epoch else { return reject(state, .invalidEpoch) }
        guard generation > state.generation else { return reject(state, .staleGeneration) }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard prepareDeadline > now,
              prepareDeadline - now <= policy.bootstrapAllowanceNanoseconds else {
            return reject(state, .deadlineInvalid)
        }
        var next = ClusterSessionFsmState(validatedClusterID: state.clusterID, role: state.role)
        next.epoch = epoch
        next.generation = generation
        next.phase = .prepared
        next.proofs = [ClusterRankProof(), ClusterRankProof()]
        next.proofs[next.localRank].prepared = true
        next.prepareDeadline = prepareDeadline
        next.launchDeadline = nil
        next.leaseDeadline = nil
        next.detachedAt = nil
        next.detachDeadline = nil
        next.inFlightRequests = 0
        next.stopRequested = false
        next.abnormalStop = false
        next.stopStartedAt = nil
        next.shutdownIssued = false
        next.terminalReason = nil
        next.lastUpdatedAt = now
        return applied(next, [.clearTimers, .armBootstrapTimer(deadline: prepareDeadline)])
    }

    private static func rankPrepared(
        _ state: ClusterSessionFsmState, rank: Int, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard state.phase == .prepared else { return reject(state, .invalidPhase) }
        guard (0..<2).contains(rank) else { return reject(state, .invalidRank) }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard let deadline = state.prepareDeadline, now <= deadline else { return reject(state, .deadlinePassed) }
        if rank == state.localRank || state.proofs[rank].prepared { return reject(state, .duplicate) }
        var next = state
        next.proofs[rank].prepared = true
        next.lastUpdatedAt = now
        return applied(next)
    }

    private static func start(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard state.role == .leader else { return reject(state, .wrongRole) }
        guard state.phase == .prepared else { return reject(state, .invalidPhase) }
        guard state.proofs.allSatisfy(\.prepared) else { return reject(state, .missingPreparedProof) }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard let deadline = state.prepareDeadline, now <= deadline, let epoch = state.epoch else {
            return reject(state, .deadlinePassed)
        }
        var next = state
        next.phase = .starting
        next.launchDeadline = saturatingAdd(now, policy.bootstrapAllowanceNanoseconds)
        next.leaseDeadline = saturatingAdd(now, saturatingAdd(policy.leaseTimeToLiveNanoseconds, policy.clockAllowanceNanoseconds))
        next.lastUpdatedAt = now
        return applied(next, [
            .launchOwners(epoch: epoch, generation: state.generation, deadline: next.launchDeadline!),
            .armLeaseTimer(deadline: next.leaseDeadline!),
        ])
    }

    private static func rankLaunched(
        _ state: ClusterSessionFsmState, rank: Int, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard state.phase == .starting else { return reject(state, .invalidPhase) }
        guard state.role == .leader else { return reject(state, .wrongRole) }
        guard (0..<2).contains(rank) else { return reject(state, .invalidRank) }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard let deadline = state.launchDeadline, now <= deadline else { return reject(state, .deadlinePassed) }
        if state.proofs[rank].launched { return reject(state, .duplicate) }
        var next = state
        next.proofs[rank].launched = true
        next.lastUpdatedAt = now
        return applied(next)
    }

    private static func rankReady(
        _ state: ClusterSessionFsmState, rank: Int, encryptedDataPlane: Bool, peerVerified: Bool,
        now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard state.phase == .starting || state.phase == .serving else { return reject(state, .invalidPhase) }
        guard (0..<2).contains(rank) else { return reject(state, .invalidRank) }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard state.proofs[rank].launched, !state.proofs[rank].cleanupObserved else {
            return reject(state, .unexpectedProof)
        }
        let proof = state.proofs[rank]
        if proof.ready {
            return (proof.encryptedDataPlane == encryptedDataPlane && proof.peerVerified == peerVerified)
                ? reject(state, .duplicate) : reject(state, .unexpectedProof)
        }
        var next = state
        next.proofs[rank].ready = true
        next.proofs[rank].encryptedDataPlane = encryptedDataPlane
        next.proofs[rank].peerVerified = peerVerified
        next.lastUpdatedAt = now
        let keyed = !policy.requireKeyedDataPlane || (encryptedDataPlane && peerVerified)
        guard keyed else {
            return abnormal(next, now: now, policy: policy, reason: "unkeyed readiness refused", notify: false)
        }
        let allReady = next.proofs.allSatisfy { $0.ready }
        let allKeyed = !policy.requireKeyedDataPlane || next.proofs.allSatisfy { $0.encryptedDataPlane && $0.peerVerified }
        if next.phase == .starting, allReady, allKeyed {
            next.phase = .serving
        } else if next.phase == .serving {
            return reject(state, .invalidPhase)
        }
        return applied(next)
    }

    private static func requestAdmitted(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard state.phase == .serving else { return reject(state, .invalidPhase) }
        guard state.role == .leader else { return reject(state, .wrongRole) }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard state.inFlightRequests < policy.maxInFlightRequests else { return reject(state, .invalidCounter) }
        var next = state
        next.inFlightRequests += 1
        next.lastUpdatedAt = now
        return applied(next)
    }

    private static func requestFinished(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard state.phase == .serving || state.phase == .draining || state.phase == .stopping || state.phase == .quarantined else {
            return reject(state, .invalidPhase)
        }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard state.inFlightRequests > 0 else { return reject(state, .invalidCounter) }
        var next = state
        next.inFlightRequests -= 1
        next.lastUpdatedAt = now
        if next.phase == .draining, next.inFlightRequests == 0, !next.shutdownIssued {
            next.shutdownIssued = true
            next.stopStartedAt = next.stopStartedAt ?? now
            return applied(next, [.shutdownPair(graceful: true)])
        }
        if (next.phase == .stopping || next.phase == .quarantined), next.inFlightRequests == 0,
           next.allRanksReleaseProofComplete {
            next.phase = .released
            next.terminalReason = next.terminalReason ?? "stop finished"
            next.detachedAt = nil
            next.detachDeadline = nil
            return applied(next, [.closeLink, .clearTimers])
        }
        return applied(next)
    }

    private static func drain(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard state.role == .leader else { return reject(state, .wrongRole) }
        guard state.phase == .serving else {
            return reject(state, state.phase == .draining ? .duplicate : .invalidPhase)
        }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        var next = state
        next.phase = .draining
        next.stopRequested = true
        next.stopStartedAt = now
        next.detachedAt = nil
        next.detachDeadline = nil
        next.lastUpdatedAt = now
        var effects: [ClusterSessionEffect] = [.stopAcceptingRequests, .clearDisconnectTimer]
        if next.inFlightRequests == 0, !next.shutdownIssued {
            next.shutdownIssued = true
            effects.append(.shutdownPair(graceful: true))
        }
        return applied(next, effects)
    }

    private static func stop(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        switch state.phase {
        case .idle, .quarantined, .released:
            return reject(state, .duplicate)
        case .stopping:
            return reject(state, .duplicate)
        case .prepared, .starting, .serving, .draining:
            break
        }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        var next = state
        next.phase = .stopping
        next.stopRequested = true
        next.stopStartedAt = next.stopStartedAt ?? now
        next.shutdownIssued = true
        next.detachedAt = nil
        next.detachDeadline = nil
        next.lastUpdatedAt = now
        return applied(next, [
            .cancelStartWait, .stopAcceptingRequests, .shutdownPair(graceful: false), .clearDisconnectTimer,
        ])
    }

    private static func readinessLost(
        _ state: ClusterSessionFsmState, rank: Int, now: UInt64, reason: String,
        policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard (0..<2).contains(rank) else { return reject(state, .invalidRank) }
        guard state.phase == .starting || state.phase == .serving || state.phase == .draining else {
            return reject(state, state.phase == .quarantined || state.phase == .released ? .duplicate : .invalidPhase)
        }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard state.proofs[rank].ready else { return reject(state, .unexpectedProof) }
        return abnormal(state, now: now, policy: policy, reason: reason, notify: state.phase == .serving)
    }

    private static func failureObserved(
        _ state: ClusterSessionFsmState, now: UInt64, reason: String,
        policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        switch state.phase {
        case .quarantined, .released, .idle:
            return reject(state, .duplicate)
        case .prepared, .starting, .serving, .draining, .stopping:
            break
        }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        return abnormal(state, now: now, policy: policy, reason: reason, notify: state.phase == .serving)
    }

    private static func abnormal(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy,
        reason: String, notify: Bool
    ) -> ClusterSessionTransition {
        let safeReason = sanitizeReason(reason)
        var next = state
        next.abnormalStop = true
        next.stopRequested = false
        next.stopStartedAt = next.stopStartedAt ?? now
        next.shutdownIssued = true
        next.detachedAt = nil
        next.detachDeadline = nil
        next.lastUpdatedAt = now
        var effects: [ClusterSessionEffect] = [.cancelStartWait, .stopAcceptingRequests, .shutdownPair(graceful: false)]
        if notify {
            effects.append(.notifyAbnormalStop(reason: safeReason))
        }
        for rank in next.launchedRanks {
            effects.append(.requestNativeCleanup(rank: rank))
        }
        effects.append(.clearDisconnectTimer)
        if next.allRanksReleaseProofComplete, next.inFlightRequests == 0 {
            next.phase = .released
            next.terminalReason = safeReason
            effects.append(.closeLink)
            effects.append(.clearTimers)
        } else {
            next.phase = .quarantined
            next.terminalReason = safeReason
        }
        return applied(next, effects)
    }

    private static func linkDisconnected(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard state.phase == .serving || state.phase == .draining || state.phase == .starting || state.phase == .stopping else {
            return reject(state, .invalidPhase)
        }
        if state.detachedAt != nil { return reject(state, .duplicate) }
        if state.phase == .serving || state.phase == .draining {
            var next = state
            next.detachedAt = now
            next.detachDeadline = saturatingAdd(now, policy.disconnectGraceNanoseconds)
            next.lastUpdatedAt = now
            return applied(next, [.armDisconnectTimer(deadline: next.detachDeadline!)])
        }
        return abnormal(state, now: now, policy: policy, reason: "coordinator connection closed", notify: false)
    }

    private static func linkReconnected(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard state.detachedAt != nil else { return reject(state, .notDetached) }
        guard state.phase == .serving || state.phase == .draining else { return reject(state, .invalidPhase) }
        var next = state
        next.detachedAt = nil
        next.detachDeadline = nil
        next.lastUpdatedAt = now
        return applied(next, [.clearDisconnectTimer])
    }

    private static func leaseRenewed(
        _ state: ClusterSessionFsmState, expires: UInt64, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard state.phase == .starting || state.phase == .serving || state.phase == .draining || state.phase == .stopping else {
            return reject(state, .invalidPhase)
        }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard let current = state.leaseDeadline else { return reject(state, .leaseNotActive) }
        guard expires > now, expires - now <= saturatingAdd(policy.leaseTimeToLiveNanoseconds, policy.clockAllowanceNanoseconds) else {
            return reject(state, .leaseInvalid)
        }
        if expires == current { return reject(state, .duplicate) }
        guard expires > current else { return reject(state, .leaseInvalid) }
        var next = state
        next.leaseDeadline = expires
        next.lastUpdatedAt = now
        return applied(next, [.armLeaseTimer(deadline: expires)])
    }

    private static func leaseExpired(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard state.phase == .starting || state.phase == .serving || state.phase == .draining || state.phase == .stopping else {
            return reject(state, .invalidPhase)
        }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard let deadline = state.leaseDeadline else { return reject(state, .leaseNotActive) }
        guard now >= deadline else { return reject(state, .leaseNotDue) }
        return abnormal(state, now: now, policy: policy, reason: "grant lease expired", notify: true)
    }

    private static func bootstrapExpired(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        switch state.phase {
        case .prepared:
            guard let deadline = state.prepareDeadline, now >= deadline else { return reject(state, .bootstrapNotExpired) }
            guard state.proofs.allSatisfy(\.releaseProved) else {
                return abnormal(state, now: now, policy: policy, reason: "bootstrap allowance expired", notify: false)
            }
            var next = state
            next.phase = .released
            next.terminalReason = "bootstrap allowance expired"
            next.lastUpdatedAt = now
            return applied(next, [.cancelStartWait, .closeLink, .clearTimers])
        case .starting:
            guard let deadline = state.launchDeadline, now >= deadline else { return reject(state, .bootstrapNotExpired) }
            return abnormal(state, now: now, policy: policy, reason: "bootstrap allowance expired", notify: false)
        default:
            return reject(state, .invalidPhase)
        }
    }

    private static func disconnectGraceExpired(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard state.phase == .serving || state.phase == .draining, let deadline = state.detachDeadline else {
            return reject(state, .notDetached)
        }
        guard now >= deadline else { return reject(state, .leaseNotDue) }
        return abnormal(state, now: now, policy: policy, reason: "connection stayed closed past grace", notify: false)
    }

    private static func proofEvent(
        _ state: ClusterSessionFsmState, rank: Int, now: UInt64, policy: ClusterSessionPolicy,
        _ mutate: (inout ClusterRankProof) -> Bool
    ) -> ClusterSessionTransition {
        guard (0..<2).contains(rank) else { return reject(state, .invalidRank) }
        guard state.phase == .stopping || state.phase == .draining || state.phase == .quarantined else {
            return reject(state, state.phase == .released ? .duplicate : .invalidPhase)
        }
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        guard state.proofs[rank].launched else { return reject(state, .unexpectedProof) }
        var proof = state.proofs[rank]
        guard mutate(&proof) else { return reject(state, .duplicate) }
        var next = state
        next.proofs[rank] = proof
        next.lastUpdatedAt = now
        if next.allRanksReleaseProofComplete, next.inFlightRequests == 0 {
            next.phase = .released
            next.terminalReason = next.terminalReason ?? "stop finished"
            next.detachedAt = nil
            next.detachDeadline = nil
            return applied(next, [.closeLink, .clearTimers])
        }
        return applied(next)
    }

    private static func stopWaitFinished(
        _ state: ClusterSessionFsmState, now: UInt64, policy: ClusterSessionPolicy
    ) -> ClusterSessionTransition {
        guard clockAllowed(state, now) else { return reject(state, .clockRegression) }
        if state.phase == .released || state.phase == .idle {
            return reject(state, .duplicate)
        }
        var next = state
        next.lastUpdatedAt = now
        next.detachedAt = nil
        next.detachDeadline = nil
        if next.allRanksReleaseProofComplete, next.inFlightRequests == 0 {
            if state.phase == .quarantined, state.terminalReason != "release proof missing" { return reject(state, .duplicate) }
            next.phase = .released
            next.terminalReason = next.terminalReason ?? "stop finished"
            return applied(next, [.stopAcceptingRequests, .closeLink, .clearTimers])
        }
        if state.phase == .quarantined { return reject(state, .duplicate) }
        next.phase = .quarantined
        next.abnormalStop = true
        next.terminalReason = "release proof missing"
        return applied(next, [.stopAcceptingRequests, .closeLink, .clearTimers])
    }

    public static func validate(
        _ state: ClusterSessionFsmState, policy: ClusterSessionPolicy = .default
    ) -> [ClusterSessionViolation] {
        var violations: [ClusterSessionViolation] = []
        if state.schemaVersion != ClusterSessionFsmState.schemaVersion { violations.append(.schema) }
        if !isSafeLabel(state.clusterID) { violations.append(.clusterIdentity) }
        if state.proofs.count != 2 { violations.append(.proofs) }
        if state.phase != .idle {
            guard let epoch = state.epoch, isCanonicalEpoch(epoch), state.generation > 0 else {
                violations.append(.epoch)
                return violations
            }
        } else if state.epoch != nil || state.generation != 0 {
            violations.append(.epoch)
        }
        if state.inFlightRequests < 0 || state.inFlightRequests > policy.maxInFlightRequests {
            violations.append(.inFlight)
        }
        if let reason = state.terminalReason,
           reason.utf8.count > maxReasonBytes || !reason.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) {
            violations.append(.phase)
        }
        if state.detachedAt != nil {
            if state.detachDeadline != saturatingAdd(state.detachedAt!, policy.disconnectGraceNanoseconds) {
                violations.append(.detached)
            }
            if state.phase != .serving && state.phase != .draining { violations.append(.detached) }
        } else if state.detachDeadline != nil {
            violations.append(.detached)
        }
        if state.phase == .serving || state.phase == .draining {
            let shippedProof = state.proofs.allSatisfy { $0.launched && $0.ready }
            let keyedProof = !policy.requireKeyedDataPlane ||
                state.proofs.allSatisfy { $0.encryptedDataPlane && $0.peerVerified }
            if !shippedProof || !keyedProof { violations.append(.servingWithoutProof) }
        }
        switch state.phase {
        case .idle:
            if state.prepareDeadline != nil || state.launchDeadline != nil || state.leaseDeadline != nil ||
                state.stopStartedAt != nil || state.shutdownIssued || state.inFlightRequests != 0 ||
                state.proofs.contains(where: { $0.prepared || $0.launched || $0.ready || $0.cleanupObserved || $0.releaseAcknowledged }) {
                violations.append(.phase)
            }
        case .prepared:
            if state.prepareDeadline == nil || state.leaseDeadline != nil || state.proofs.contains(where: \.launched) {
                violations.append(.phase)
            }
        case .starting, .serving, .draining, .stopping:
            if state.phase == .stopping, state.launchedRanks.isEmpty, state.launchDeadline == nil {
                if state.prepareDeadline == nil { violations.append(.deadline) }
            } else {
                if state.leaseDeadline == nil { violations.append(.activeWithoutLease) }
                if state.prepareDeadline == nil || state.launchDeadline == nil { violations.append(.deadline) }
            }
            if state.phase == .serving, state.abnormalStop || state.stopRequested || state.stopStartedAt != nil {
                violations.append(.phase)
            }
            if state.phase == .draining, !state.stopRequested || state.stopStartedAt == nil {
                violations.append(.stop)
            }
            if state.phase == .stopping, (!state.stopRequested || state.stopStartedAt == nil || !state.shutdownIssued) {
                violations.append(.stop)
            }
        case .quarantined:
            if state.stopStartedAt == nil || state.terminalReason == nil || state.detachedAt != nil {
                violations.append(.phase)
            }
        case .released:
            if !state.allRanksReleaseProofComplete || state.detachedAt != nil || state.inFlightRequests != 0 {
                violations.append(.releasedUnproved)
            }
        }
        if let prepareDeadline = state.prepareDeadline, let last = state.phase == .prepared ? state.lastUpdatedAt : nil,
           prepareDeadline < last {
            violations.append(.deadline)
        }
        if let stopStartedAt = state.stopStartedAt, stopStartedAt > state.lastUpdatedAt {
            violations.append(.stop)
        }
        return violations
    }
}
