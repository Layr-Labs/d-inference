import Foundation

/// Opt-in switch for the explicit two-Mac session state machine. Off keeps the
/// parent session path unchanged and performs no snapshot IO.
public enum ClusterSessionFsmSwitch {
    public static let environmentKey = "DARKBLOOM_CLUSTER_SESSION_FSM"
    private static let enabledWords: Set<String> = ["1", "true", "yes", "on"]

    public static func isEnabled(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[environmentKey] else { return false }
        return enabledWords.contains(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

public final class ClusterSessionFsmDriver: @unchecked Sendable {
    public typealias EffectHandler = @Sendable ([ClusterSessionEffect]) -> Void

    private let lock = NSLock()
    private var currentState: ClusterSessionFsmState
    private let store: any ClusterSessionSnapshotPersisting
    private let policy: ClusterSessionPolicy
    private let effectHandler: EffectHandler
    private var persistenceLatched = false

    public init(
        state: ClusterSessionFsmState,
        store: any ClusterSessionSnapshotPersisting,
        policy: ClusterSessionPolicy = .default,
        effectHandler: @escaping EffectHandler = { _ in }
    ) {
        self.currentState = state
        self.store = store
        self.policy = policy
        self.effectHandler = effectHandler
    }

    public var state: ClusterSessionFsmState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    public var isPersistenceLatched: Bool {
        lock.lock()
        defer { lock.unlock() }
        return persistenceLatched
    }

    public var canAdmit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentState.phase == .serving
            && currentState.inFlightRequests < policy.maxInFlightRequests
            && !persistenceLatched
    }

    public static func makeIfEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        clusterID: String,
        role: ClusterSessionRole,
        storeURL: URL,
        policy: ClusterSessionPolicy = .default,
        now: UInt64,
        effectHandler: @escaping EffectHandler = { _ in }
    ) throws -> ClusterSessionFsmDriver? {
        guard ClusterSessionFsmSwitch.isEnabled(environment) else { return nil }
        let store = ClusterSessionSnapshotStore(fileURL: storeURL, policy: policy)
        let loaded = try store.load()
        var state = try ClusterSessionFsmState(clusterID: clusterID, role: role)
        var recoveryEffects: [ClusterSessionEffect] = []
        if let loaded {
            let recovered = try recover(loaded, clusterID: clusterID, role: role, policy: policy, now: now)
            state = recovered.state
            recoveryEffects = recovered.effects
            if recoveryEffects.contains(where: isPersist) {
                try store.save(state)
            }
        }
        let driver = ClusterSessionFsmDriver(
            state: state,
            store: store,
            policy: policy,
            effectHandler: effectHandler
        )
        let effects = recoveryEffects.filter { !isPersist($0) }
        if !effects.isEmpty { effectHandler(effects) }
        return driver
    }

    public func beginNewSession(
        epoch: String, now: UInt64, prepareDeadline: UInt64
    ) -> ClusterSessionTransition {
        lock.lock()
        let generation = currentState.generation
        lock.unlock()
        guard generation < UInt64.max else {
            return ClusterSessionTransition(
                state: state, effects: [], rejection: .staleGeneration
            )
        }
        return submit(.prepare(
            epoch: epoch, generation: generation + 1, role: state.role,
            now: now, prepareDeadline: prepareDeadline
        ))
    }

    public func submit(_ event: ClusterSessionEvent) -> ClusterSessionTransition {
        lock.lock()
        if persistenceLatched {
            let unchanged = currentState
            lock.unlock()
            return ClusterSessionTransition(state: unchanged, effects: [], rejection: .persistenceFailed)
        }
        let transition = ClusterSessionFsm.reduce(state: currentState, event: event, policy: policy)
        guard transition.rejection == nil else {
            lock.unlock()
            return transition
        }
        if transition.state == currentState {
            let unchanged = currentState
            lock.unlock()
            return ClusterSessionTransition(state: unchanged, effects: [], rejection: .duplicate)
        }
        if transition.effects.contains(where: Self.isPersist) {
            do {
                try store.save(transition.state)
            } catch {
                persistenceLatched = true
                let unchanged = currentState
                lock.unlock()
                return ClusterSessionTransition(state: unchanged, effects: [], rejection: .persistenceFailed)
            }
        }
        currentState = transition.state
        let effects = transition.effects.filter { !Self.isPersist($0) }
        let handler = effectHandler
        lock.unlock()
        if !effects.isEmpty { handler(effects) }
        return transition
    }

    public static func recover(
        _ loaded: ClusterSessionFsmState,
        clusterID: String,
        role: ClusterSessionRole,
        policy: ClusterSessionPolicy = .default,
        now: UInt64
    ) throws -> (state: ClusterSessionFsmState, effects: [ClusterSessionEffect]) {
        let violations = ClusterSessionFsm.validate(loaded, policy: policy)
        guard violations.isEmpty else { throw ClusterSessionSnapshotError.invalidState(violations) }
        guard loaded.clusterID == clusterID, loaded.role == role else {
            throw ClusterSessionFsmError.identityMismatch
        }
        var next = loaded
        var effects: [ClusterSessionEffect] = []
        switch loaded.phase {
        case .idle:
            next.lastUpdatedAt = 0
            if next != loaded { effects = [.persist(next)] }
        case .released:
            next.lastUpdatedAt = now
            next.prepareDeadline = nil
            next.launchDeadline = nil
            next.leaseDeadline = nil
            next.stopStartedAt = nil
            next.detachedAt = nil
            next.detachDeadline = nil
            next.stopRequested = false
            if next != loaded { effects = [.persist(next)] }
        case .quarantined:
            next.lastUpdatedAt = now
            next.stopStartedAt = now
            next.prepareDeadline = nil
            next.launchDeadline = nil
            next.leaseDeadline = nil
            next.detachedAt = nil
            next.detachDeadline = nil
            if next != loaded { effects = [.persist(next)] }
        case .prepared:
            next.phase = .released
            next.terminalReason = "recovered abandoned preparation"
            next.lastUpdatedAt = now
            next.prepareDeadline = nil
            next.launchDeadline = nil
            next.leaseDeadline = nil
            next.stopStartedAt = nil
            next.detachedAt = nil
            next.detachDeadline = nil
            next.shutdownIssued = true
            effects = [.persist(next), .cancelStartWait, .stopAcceptingRequests, .closeLink, .clearTimers]
        case .starting, .serving, .draining, .stopping:
            next.phase = .quarantined
            next.abnormalStop = true
            next.stopRequested = false
            next.stopStartedAt = now
            next.shutdownIssued = true
            next.terminalReason = "recovered after restart with unresolved ownership"
            next.prepareDeadline = nil
            next.launchDeadline = nil
            next.leaseDeadline = nil
            next.detachedAt = nil
            next.detachDeadline = nil
            next.lastUpdatedAt = now
            next.proofs[0].launched = true
            next.proofs[1].launched = true
            effects = [
                .persist(next), .cancelStartWait, .stopAcceptingRequests, .shutdownPair(graceful: false),
            ]
            for rank in 0..<2 { effects.append(.requestNativeCleanup(rank: rank)) }
            effects.append(.clearDisconnectTimer)
        }
        let normalizedViolations = ClusterSessionFsm.validate(next, policy: policy)
        guard normalizedViolations.isEmpty else { throw ClusterSessionSnapshotError.invalidState(normalizedViolations) }
        return (next, effects)
    }

    private static func isPersist(_ effect: ClusterSessionEffect) -> Bool {
        if case .persist = effect { return true }
        return false
    }
}
