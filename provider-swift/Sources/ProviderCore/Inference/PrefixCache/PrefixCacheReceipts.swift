import Foundation

/// Provider-side result used to build both the lookup receipt and terminal
/// usage. A lookup is final only after the engine resolves adoption.
public struct PrefixCacheLookupResult: Sendable, Equatable {
    /// Routing only. The non-adopting tier cannot carry a match or any usage.
    struct NonAdoption: Sendable, Equatable {
        let tier: PrefixCacheTier
        let outcome: PrefixCacheLookupOutcome
        let prompt: PrefixCacheAnchor
        let stageMs: Double?

        init?(_ result: PrefixCacheLookupResult) {
            guard result.outcome != .hit, let tier = result.tier, let prompt = result.promptAnchor else { return nil }
            self.tier = tier
            self.outcome = result.outcome
            self.prompt = prompt
            self.stageMs = result.stageMs
        }

        var lookup: PrefixCacheLookupResult {
            .init(outcome: outcome, tier: tier, stageMs: stageMs, promptAnchor: prompt)
        }
    }
    var otherTier: NonAdoption?
    public let outcome: PrefixCacheLookupOutcome
    public let tier: PrefixCacheTier?
    public let cachedTokens: Int
    public let prefillTokensSaved: Int
    public let stageMs: Double?
    public let promptAnchor: PrefixCacheAnchor?
    public let matchedAnchor: PrefixCacheAnchor?
    public let requiredRecomputeTokens: Int

    public init(
        outcome: PrefixCacheLookupOutcome,
        tier: PrefixCacheTier? = nil,
        cachedTokens: Int = 0,
        prefillTokensSaved: Int = 0,
        stageMs: Double? = nil,
        promptAnchor: PrefixCacheAnchor? = nil,
        matchedAnchor: PrefixCacheAnchor? = nil,
        requiredRecomputeTokens: Int = 0
    ) {
        self.outcome = outcome
        self.tier = tier
        self.cachedTokens = max(0, cachedTokens)
        self.prefillTokensSaved = max(0, prefillTokensSaved)
        self.stageMs = stageMs.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.promptAnchor = promptAnchor
        self.matchedAnchor = matchedAnchor
        self.requiredRecomputeTokens = max(0, requiredRecomputeTokens)
    }
}

public struct PrefixCacheReadyResult: Sendable, Equatable {
    public static let maxStageMs = 600_000.0

    public let readyTokens: Int
    public let requiredRecomputeTokens: Int
    public let expectedPrefillTokensSaved: Int
    public let tier: PrefixCacheTier
    public let stageMs: Double?
    public let finalAnchor: PrefixCacheAnchor?
    public let readyAnchors: [PrefixCacheAnchor]

    public init(
        readyTokens: Int,
        requiredRecomputeTokens: Int,
        expectedPrefillTokensSaved: Int,
        tier: PrefixCacheTier = .ssd,
        stageMs: Double? = nil,
        finalAnchor: PrefixCacheAnchor? = nil,
        readyAnchors: [PrefixCacheAnchor] = []
    ) {
        self.readyTokens = max(0, readyTokens)
        self.requiredRecomputeTokens = max(0, requiredRecomputeTokens)
        self.expectedPrefillTokensSaved = max(0, expectedPrefillTokensSaved)
        self.tier = tier
        if let stageMs, stageMs.isFinite, stageMs >= 0 {
            self.stageMs = min(Self.maxStageMs, stageMs)
        } else {
            self.stageMs = nil
        }
        self.finalAnchor = finalAnchor
        self.readyAnchors = readyAnchors
    }
}

/// One receipt resolver shared by the outer provider handler and the engine
/// bridge. The outer path owns it until the detached inference task is spawned;
/// bridge usage or an early failure may resolve it, and every later attempt is
/// a no-op.
final class PrefixCacheLookupReceiptFinalizer: @unchecked Sendable {
    private enum State {
        case pending
        case delivering
        case resolved
    }

    private let condition = NSCondition()
    private var state = State.pending
    private var callback: (@Sendable (PrefixCacheLookupResult) -> Void)?
    private var terminalCallback: (@Sendable (OutboundMessage) -> Void)?
    private let deliveryWaitObserver: (@Sendable () -> Void)?

    init(
        callback: (@Sendable (PrefixCacheLookupResult) -> Void)?,
        deliveryWaitObserver: (@Sendable () -> Void)? = nil
    ) {
        self.callback = callback
        self.deliveryWaitObserver = deliveryWaitObserver
    }

    func configureV2(
        lookup: @escaping @Sendable (PrefixCacheLookupResult) -> Void,
        terminal: @escaping @Sendable (OutboundMessage) -> Void
    ) {
        condition.lock()
        if state == .pending {
            callback = lookup
            terminalCallback = terminal
        }
        condition.unlock()
    }

    func resolve(_ result: PrefixCacheLookupResult) {
        condition.lock()
        var reportedWait = false
        while state == .delivering {
            if !reportedWait {
                deliveryWaitObserver?()
                reportedWait = true
            }
            condition.wait()
        }
        guard state == .pending else {
            condition.unlock()
            return
        }
        state = .delivering
        condition.unlock()

        // Delivery is synchronous: the callback queues the lookup receipt on
        // the same SendHandle used by the terminal. Keep the state in
        // `.delivering` until that queue operation returns, so a concurrent
        // terminal finalizer waits instead of observing "resolved" too early.
        callback?(result)

        condition.lock()
        state = .resolved
        condition.broadcast()
        condition.unlock()
    }

    func finalize(
        failure: PrefixCacheLookupFailureClass,
        tier: PrefixCacheTier? = nil
    ) {
        resolve(PrefixCacheLookupResult(
            outcome: failure == .capacity ? .skippedCapacity : .skippedPolicy,
            tier: tier))
    }

    /// Queue the final lookup receipt before the terminal inference message.
    /// `SendHandle.send` is synchronous/nonblocking, so this establishes
    /// outbound ordering without a task hop. A bridge-resolved receipt makes
    /// the fallback finalization a no-op.
    func sendTerminal(
        _ message: OutboundMessage,
        fallbackFailure: PrefixCacheLookupFailureClass,
        tier: PrefixCacheTier? = nil,
        send: SendHandle
    ) {
        finalize(failure: fallbackFailure, tier: tier)
        condition.lock()
        let terminal = terminalCallback
        condition.unlock()
        if let terminal {
            terminal(message)
        } else {
            send.send(message)
        }
    }
}

struct RemotePrefixCacheContext: Sendable, Equatable {
    let scope: String?
    let receiptNonce: String?
    /// Coordinator-observed fleet-wide repeat demand for this prompt (a token
    /// count, never an identifier). Nil when the coordinator predates the
    /// `cache_repeated_prefix_tokens` field; 0 means novel fleet-wide.
    let repeatedPrefixTokens: Int?
    /// Coordinator admission for one speculative first-sight checkpoint (a
    /// token count); 0 when absent. Meaningful only with a repeat hint.
    let firstSightTokens: Int

    init(cacheScope: String?, cacheReceiptNonce: String?, repeatedPrefixTokens: Int? = nil,
         firstSightTokens: Int? = nil) {
        self.scope = Self.nonEmpty(cacheScope)
        self.receiptNonce = Self.nonEmpty(cacheReceiptNonce)
        self.repeatedPrefixTokens = repeatedPrefixTokens.map { max(0, $0) }
        self.firstSightTokens = max(0, firstSightTokens ?? 0)
    }

    var cacheEnabled: Bool { scope != nil }

    /// The complete-checkpoint donation gate input. Present only for a remote
    /// request whose coordinator supplied the field; an older coordinator or
    /// a standalone/local request yields nil and the store keeps writing every
    /// captured checkpoint (`SSDCheckpointDemand.admitsWrite`).
    var donationDemand: SSDCheckpointDonationDemand? {
        gatedDonationDemand(expectsFollowUp: false)
    }

    /// `donationDemand` for a request whose next turn will very likely extend
    /// its prompt (`FollowUpCheckpointAdmission.expectsFollowUp`): its
    /// fleet-novel checkpoints still pass the gate. Nil exactly when
    /// `donationDemand` is.
    func gatedDonationDemand(expectsFollowUp: Bool) -> SSDCheckpointDonationDemand? {
        guard cacheEnabled, let repeatedPrefixTokens else { return nil }
        return SSDCheckpointDonationDemand(
            repeatedPrefixTokens: repeatedPrefixTokens, expectsFollowUp: expectsFollowUp, firstSightTokens: firstSightTokens)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value,
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return value
    }
}

enum PrefixCacheReceiptEmitter {
    typealias Callbacks = (
        lookup: (@Sendable (PrefixCacheLookupResult) -> Void)?,
        ready: (@Sendable (PrefixCacheReadyResult) -> Void)?
    )

    /// A loaded complete-checkpoint slot cannot translate exact endpoints into
    /// the old count-only contract. Settle its legacy attempt cold before any
    /// engine lookup, then retire both callbacks. V2 uses its separate echo gate.
    static func suppressLegacyCheckpointReceipts(
        protocolVersion: Int?, callbacks: inout Callbacks,
        finalizer: PrefixCacheLookupReceiptFinalizer
    ) {
        guard protocolVersion != 2 else { return }
        finalizer.finalize(failure: .policy, tier: .ssd)
        callbacks = (nil, nil)
    }

    static func callbacks(
        requestID: String,
        nonce: String?,
        send: SendHandle
    ) -> Callbacks {
        guard let nonce else { return (nil, nil) }
        let lookup: @Sendable (PrefixCacheLookupResult) -> Void = { result in
            let message = OutboundMessage.prefixCacheLookup(
                requestId: requestID,
                cacheReceiptNonce: nonce,
                outcome: result.outcome,
                tier: result.tier,
                cachedTokens: result.cachedTokens > 0 ? UInt64(result.cachedTokens) : nil,
                prefillTokensSaved: result.prefillTokensSaved > 0
                    ? UInt64(result.prefillTokensSaved) : nil,
                stageMs: result.stageMs)
            send.send(message)
        }
        let ready: @Sendable (PrefixCacheReadyResult) -> Void = { result in
            let message = OutboundMessage.prefixCacheReady(
                requestId: requestID,
                cacheReceiptNonce: nonce,
                readyTokens: UInt64(result.readyTokens),
                requiredRecomputeTokens: UInt64(result.requiredRecomputeTokens),
                expectedPrefillTokensSaved: UInt64(result.expectedPrefillTokensSaved),
                tier: result.tier,
                stageMs: result.stageMs)
            send.send(message)
        }
        return (lookup, ready)
    }
}

enum SSDPrefixCacheStageDisposition: Sendable, Equatable {
    case staged(matchedTokens: Int, expectedPrefillTokensSaved: Int, shortenedByCorruption: Bool)
    case missAbsent
    case missCorrupt
    case skippedCapacity
    case skippedCost
    case skippedPolicy
}

enum PrefixCacheLookupFailureClass: Sendable {
    case capacity
    case policy
}

struct SSDPrefixCacheStageResult: Sendable, Equatable {
    let disposition: SSDPrefixCacheStageDisposition
    let stageMs: Double
    let chainHashes: [Data]
    let blockSize: Int
    let deviceBytes: Int
    /// `.memory` for the RAM-only tier of `memory_only` requests, which
    /// reports no chain anchors.
    let tier: PrefixCacheTier

    init(
        disposition: SSDPrefixCacheStageDisposition,
        stageMs: Double,
        chainHashes: [Data] = [],
        blockSize: Int = 0,
        deviceBytes: Int = 0,
        tier: PrefixCacheTier = .ssd
    ) {
        self.disposition = disposition
        self.stageMs = stageMs
        self.chainHashes = chainHashes
        self.blockSize = blockSize
        self.deviceBytes = max(0, deviceBytes)
        self.tier = tier
    }

    var staged: Bool {
        if case .staged = disposition { return true }
        return false
    }

    var stagedTokens: Int {
        if case .staged(let matched, _, _) = disposition { return max(0, matched) }
        return 0
    }

    func resolved(actualCachedTokens: Int, actualPrefillTokensSaved: Int? = nil)
        -> PrefixCacheLookupResult
    {
        let cached = max(0, actualCachedTokens)
        if cached > 0 {
            let saved = max(0, actualPrefillTokensSaved ?? cached)
            return PrefixCacheLookupResult(
                outcome: .hit,
                tier: tier,
                cachedTokens: cached,
                prefillTokensSaved: saved,
                stageMs: stageMs,
                promptAnchor: anchor(tokenCount: chainHashes.count * blockSize),
                matchedAnchor: anchor(tokenCount: cached),
                requiredRecomputeTokens: max(0, cached - saved))
        }
        let outcome: PrefixCacheLookupOutcome
        switch disposition {
        case .staged:
            // Staging succeeded but the engine could not adopt. The engine's
            // richer terminal outcome overrides this fallback when available.
            outcome = .skippedCapacity
        case .missAbsent:
            outcome = .missAbsent
        case .missCorrupt:
            outcome = .missCorrupt
        case .skippedCapacity:
            outcome = .skippedCapacity
        case .skippedCost:
            outcome = .skippedCost
        case .skippedPolicy:
            outcome = .skippedPolicy
        }
        return PrefixCacheLookupResult(
            outcome: outcome,
            tier: tier,
            stageMs: stageMs,
            promptAnchor: anchor(tokenCount: chainHashes.count * blockSize))
    }

    func resolved(failure: PrefixCacheLookupFailureClass) -> PrefixCacheLookupResult {
        if case .staged = disposition {
            return PrefixCacheLookupResult(
                outcome: failure == .capacity ? .skippedCapacity : .skippedPolicy,
                tier: tier,
                stageMs: stageMs,
                promptAnchor: anchor(tokenCount: chainHashes.count * blockSize))
        }
        return resolved(actualCachedTokens: 0)
    }

    private func anchor(tokenCount: Int) -> PrefixCacheAnchor? {
        guard blockSize > 0,
            tokenCount > 0,
            tokenCount % blockSize == 0
        else { return nil }
        let index = tokenCount / blockSize - 1
        guard chainHashes.indices.contains(index) else { return nil }
        return PrefixCacheAnchor(
            chainHash: chainHashes[index].map { String(format: "%02x", $0) }.joined(),
            tokenCount: UInt64(tokenCount))
    }
}
