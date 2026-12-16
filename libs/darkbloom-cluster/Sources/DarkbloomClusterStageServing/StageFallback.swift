import Foundation

/// How a faulted paired request may be completed on one Mac. The rollback
/// switch (`featureEnabled`) is the parent path: when it is false no paired
/// request moves to the solo fallback, and the existing pair failure handling
/// stands byte for byte.
public struct StageSoloFallbackCapacity: Equatable, Sendable {
    public var featureEnabled: Bool
    /// Largest context one Mac can hold for this model now, including its
    /// weights, state and workspace.
    public var maximumSoloContextTokens: Int
    /// The solo Mac can rebuild a committed prefix by replaying the prompt plus
    /// the committed token IDs (cold reference state, exact against the model).
    public var canReplayColdPrefix: Bool

    public init(featureEnabled: Bool, maximumSoloContextTokens: Int, canReplayColdPrefix: Bool) {
        self.featureEnabled = featureEnabled
        self.maximumSoloContextTokens = maximumSoloContextTokens
        self.canReplayColdPrefix = canReplayColdPrefix
    }

    public static let disabled = StageSoloFallbackCapacity(
        featureEnabled: false, maximumSoloContextTokens: 0, canReplayColdPrefix: false)
}

public enum StageFailure: Error, Equatable, Sendable {
    case handoffStall(sequence: UInt32, waitedSeconds: Double)
    case handoffCorrupt(sequence: UInt32)
    case handoffOffsetOrOrder(sequence: UInt32)
    case peerAbort(rank: Int)
    case peerLost
    case deadlineExceeded
}

public enum StageFallbackAction: Equatable, Sendable {
    /// The committed token sequence stays exactly as delivered; the solo Mac
    /// rebuilds the prompt plus those committed tokens and continues up to
    /// `remainingOutputs` more tokens. No token emitted before the fault is
    /// withdrawn and none after it comes from the failed pair.
    case continueSolo(promptTokenIDs: [Int], committedTokenIDs: [Int], remainingOutputs: Int,
                      replayColdPrefix: Bool)
    /// The solo Mac cannot hold the request (or the session cannot rebuild its
    /// prefix): the request fails closed after the already committed tokens.
    case failClosed(StageFailure)
    /// The rollback switch is off: the new fallback path did not run.
    case parentBehaviour
}

public struct StageFallbackDecision: Equatable, Sendable {
    public let action: StageFallbackAction
    public let reason: StageFailure?
}

public enum StageSessionState: Equatable, Sendable {
    case admitting
    case prefilling
    case decoding
    case finished
    case fallbackSolo(reason: StageFailure)
    case failed(StageFailure)
    case cancelled
}

public enum StageSessionError: Error, Equatable, Sendable {
    case invalidRequest(String)
    case wrongState(String)
    case invalidToken(String)
    case closed
}

/// One request's paired token-commit and solo-fallback state machine.
///
/// The commit contract is the existing provider contract: a token becomes
/// visible only after both ranks agree it is committed. An uncommitted token
/// is never emitted and may be replaced by a committed observation at the same
/// ordinal. On any hand-off, peer or deadline fault the uncommitted work is
/// discarded, the request moves to the solo fallback only at the last
/// committed frontier (or fails closed when that frontier does not fit one
/// Mac), and every resource release is idempotent.
public struct StageServingSession: Sendable {
    public let promptTokenIDs: [Int]
    public let outputCount: Int
    public let capacity: StageSoloFallbackCapacity
    public private(set) var committedTokenIDs: [Int] = []
    public private(set) var state: StageSessionState = .admitting
    private var lastDecision: StageFallbackDecision?

    public init(promptTokenIDs: [Int], outputCount: Int, capacity: StageSoloFallbackCapacity) throws {
        guard !promptTokenIDs.isEmpty, promptTokenIDs.allSatisfy({ $0 >= 0 }) else {
            throw StageSessionError.invalidRequest("Prompt token IDs must be non-negative")
        }
        guard outputCount > 0 else { throw StageSessionError.invalidRequest("Output count must be positive") }
        self.promptTokenIDs = promptTokenIDs
        self.outputCount = outputCount
        self.capacity = capacity
    }

    public var isClosed: Bool {
        switch state {
        case .finished, .failed, .cancelled: true
        default: false
        }
    }

    public var isPaired: Bool {
        switch state {
        case .admitting, .prefilling, .decoding: true
        default: false
        }
    }

    public mutating func admit() throws {
        guard state == .admitting else { throw StageSessionError.wrongState("Admission is not open") }
        state = .prefilling
    }

    public mutating func finishPrefill() throws {
        guard state == .prefilling else { throw StageSessionError.wrongState("Not prefilling") }
        state = .decoding
    }

    /// Observes a paired token. Only `committed == true` emits it; an
    /// uncommitted observation is discarded and leaves the frontier unchanged.
    /// Returns true when the token was emitted.
    @discardableResult
    public mutating func observePairedToken(ordinal: Int, token: Int, committed: Bool) throws -> Bool {
        guard isPaired, state != .admitting else {
            throw StageSessionError.closed
        }
        guard token >= 0 else { throw StageSessionError.invalidToken("Token ID is negative") }
        guard ordinal == committedTokenIDs.count else {
            throw StageSessionError.invalidToken("Token ordinal \(ordinal) is not the next frontier \(committedTokenIDs.count)")
        }
        guard committedTokenIDs.count < outputCount else {
            throw StageSessionError.invalidToken("Output count is already reached")
        }
        guard committed else { return false }
        committedTokenIDs.append(token)
        state = .decoding
        if committedTokenIDs.count == outputCount { state = .finished }
        return true
    }

    /// Records the first ranked token after prefill while still prefilling; the
    /// provider contract allows the last stage to produce it as prefill ends.
    @discardableResult
    public mutating func commitFirstToken(_ token: Int) throws -> Bool {
        if state == .prefilling { state = .decoding }
        if committedTokenIDs.count == 0 {
            return try observePairedToken(ordinal: 0, token: token, committed: true)
        }
        return try observePairedToken(ordinal: committedTokenIDs.count, token: token, committed: true)
    }

    public mutating func finish() throws {
        guard isPaired, committedTokenIDs.count > 0, committedTokenIDs.count <= outputCount else {
            throw StageSessionError.wrongState("A finish needs at least one committed token")
        }
        state = .finished
    }

    /// A hand-off, peer or deadline fault. The first fault decides the
    /// fallback from the committed frontier; repeating it returns the same
    /// decision. A fault during a solo fallback fails closed.
    public mutating func fault(_ failure: StageFailure) -> StageFallbackDecision {
        switch state {
        case .failed:
            return lastDecision ?? StageFallbackDecision(action: .failClosed(failure), reason: failure)
        case .cancelled:
            return StageFallbackDecision(action: .failClosed(failure), reason: failure)
        case .fallbackSolo:
            state = .failed(failure)
            let decision = StageFallbackDecision(action: .failClosed(failure), reason: failure)
            lastDecision = decision
            return decision
        case .finished:
            let decision = StageFallbackDecision(action: .failClosed(failure), reason: failure)
            lastDecision = decision
            return decision
        case .admitting, .prefilling, .decoding:
            break
        }
        guard capacity.featureEnabled else {
            state = .failed(failure)
            let decision = StageFallbackDecision(action: .parentBehaviour, reason: failure)
            lastDecision = decision
            return decision
        }
        let needed = promptTokenIDs.count + outputCount
        let fits = capacity.canReplayColdPrefix && needed <= capacity.maximumSoloContextTokens
        if fits {
            state = .fallbackSolo(reason: failure)
            let decision = StageFallbackDecision(
                action: .continueSolo(promptTokenIDs: promptTokenIDs, committedTokenIDs: committedTokenIDs,
                                      remainingOutputs: outputCount - committedTokenIDs.count, replayColdPrefix: true),
                reason: failure)
            lastDecision = decision
            return decision
        }
        state = .failed(failure)
        let decision = StageFallbackDecision(action: .failClosed(failure), reason: failure)
        lastDecision = decision
        return decision
    }

    /// Appends one token generated by the solo fallback path. The total
    /// committed sequence never exceeds `outputCount`; cancelling or closing
    /// the session refuses further tokens.
    @discardableResult
    public mutating func acceptSoloToken(_ token: Int) throws -> Int {
        guard case .fallbackSolo = state else { throw StageSessionError.wrongState("Session is not in solo fallback") }
        guard token >= 0 else { throw StageSessionError.invalidToken("Token ID is negative") }
        guard committedTokenIDs.count < outputCount else { throw StageSessionError.invalidToken("Output count is already reached") }
        committedTokenIDs.append(token)
        if committedTokenIDs.count == outputCount { state = .finished }
        return committedTokenIDs.count
    }

    /// Request cancellation or stage teardown. Idempotent; releases the state
    /// machine and refuses any further token.
    public mutating func cancel() {
        switch state {
        case .finished, .failed: break
        default: state = .cancelled
        }
    }
}
