import Foundation
import MLXLMCommon
import ProviderCoreFoundation

// MARK: - Bridge surfaces

extension EngineV2Bridge {

    static func dualTierEligible(modelID: String, gpu: String, environment: [String: String]) -> Bool {
        let key = "DARKBLOOM_QWEN4_CHECKPOINT_DUAL_TIER"
        return Qwen4ModelIdentity.build(for: modelID) == .qwen4MoE35BA3B
            && ["Apple M5", "Apple M5 Pro", "Apple M5 Max", "Apple M5 Ultra"].contains(gpu)
            && Qwen4KillSwitches.byKey[key]?.restores(environment[key] ?? "") == false
    }

    /// `durable` false (a `memory_only` request) leaves out the SSD tier's
    /// sequencer: each of its messages takes a sequence number that the
    /// epoch record on disk persists.
    nonisolated func prefixCacheEvidenceCallbacks(
        requestID: String, nonce: String, send: SendHandle,
        readyBoundaryMode: String? = nil, durable: Bool = true
    ) -> PrefixCacheV2EvidenceCallbacks? {
        Self.evidenceCallbacks(memory: residentPrefixCacheEvidenceSequencer,
            durable: durable ? prefixCacheEvidenceSequencer : nil, requestID: requestID,
            nonce: nonce, send: send, readyBoundaryMode: readyBoundaryMode)
    }

    static func evidenceCallbacks(
        memory resident: PrefixCacheEvidenceSequencer?, durable: PrefixCacheEvidenceSequencer?,
        requestID: String, nonce: String, send: SendHandle, readyBoundaryMode: String? = nil
    ) -> PrefixCacheV2EvidenceCallbacks? {
        let ssd = durable?.callbacks(
            requestID: requestID, nonce: nonce, send: send,
            readyBoundaryMode: readyBoundaryMode)
        // Chain only the terminal. Each drain processes its own lookup before
        // passing the terminal on, including during shutdown or deallocation.
        let memory = resident?.callbacks(
            requestID: requestID, nonce: nonce, send: send,
            terminalSend: ssd.map { SendHandle($0.terminal) })
        guard let first = memory ?? ssd else { return nil }
        return PrefixCacheV2EvidenceCallbacks(
            lookup: { result in
                if result.tier == .ssd { ssd?.lookup(result) }
                if result.tier == .memory { memory?.lookup(result) }
                if let other = result.otherTier {
                    if other.tier == .ssd { ssd?.lookup(other.lookup) }
                    if other.tier == .memory { memory?.lookup(other.lookup) }
                }
            },
            ready: { result in
                ssd?.ready(result)
                memory?.ready(result)
            },
            terminal: first.terminal)
    }

    nonisolated func prefixCacheModelStatus() -> PrefixCacheModelStatus {
        guard let durablePrefixCacheEvidenceSource else { return prefixCacheBaseStatus }
        return durablePrefixCacheEvidenceSource.prefixCacheAdvertisement(base: prefixCacheBaseStatus).status
    }

    /// Provider-side per-block key plan for the text/system blocks before a
    /// media prompt's first media span. Default OFF behind
    /// `DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS`; returns nil before any
    /// geometry or array work unless the shared-tier policy and switch allow
    /// it. `cacheSalt` is the original authenticated tenant scope, never the
    /// media-bound `checkpointCacheSalt`; a nil/empty salt fails closed;
    /// pre-media blocks hash byte-identically to `darkbloom-block-chain-v1`
    /// under that tenant scope, while blocks at or after the first media span
    /// stay on the parent media-bound scope. This is unwired derivation, not
    /// interoperable with T4-MLX's landed v2 media chain or T4-PLAT's keys;
    /// do not enable with the SDK media flag until the shared contract and
    /// golden vectors land and store lookup paths adopt it.
    nonisolated func mediaPrefixCacheKeyPlan(
        for prepared: EngineV2VisionPrefill.PreparedSubmission,
        cacheSalt: String?,
        promptContractID: String,
        policy: PrefixCacheSubmissionPolicy,
        blockSize: Int = PrefixCachePolicy.blockSize,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> MediaPrefixBlockKeyPlan? {
        guard policy.allowsMediaPrefixCacheKeys,
            EngineV2MediaPrefixCacheKeys.isEnabled(environment: environment)
        else { return nil }
        return try prepared.mediaPrefixCacheKeyPlan(
            cacheSalt: cacheSalt, promptContractID: promptContractID,
            blockSize: blockSize, environment: environment)
    }

    /// Whether the constructed engine hosts a recurrent checkpoint bank.
    var hostsRecurrentBank: Bool { (ownedEngine as? EngineV2)?.hybridPrefixCache != nil }

    /// Slot KV grant for contiguous/segmented storage; physical capacity for
    /// an explicit fixed-reference paged pool. Actual segmented ownership is
    /// tracked by native Admission and the shared process ledger.
    /// Fleet sizing (`makeEngineV2BridgeForSlot`) and the heartbeat clamp
    /// (`EngineV2Runtime.capacitySummary`) subtract THIS — not the bare
    /// engine capacity — for co-resident slots.
    public func slotKVBytesClaim() -> Int {
        let snapshot = capacitySnapshot()
        // A segmented pool follows the grant minus any bank carve, so a slot
        // with a bank claims like contiguous storage; only a fixed-reference
        // pool's physical capacity replaces the grant.
        if kvBackendKind == .paged, snapshot.kvBytesBackendCapacity > 0,
            snapshot.pagedStorage == nil || (ownedEngine as? EngineV2)?.hybridPrefixCache == nil {
            return snapshot.kvBytesBackendCapacity
        }
        let claim = resliceAdmissionBytesClaim()
        guard let cache = (ownedEngine as? EngineV2)?.hybridPrefixCache else { return claim }
        // A forced shrink can leave pinned cache bytes above the logical grant.
        let (retainedClaim, overflow) = snapshot.kvBytesCapacity.addingReportingOverflow(
            cache.stats.retainedBytes)
        return overflow ? Int.max : max(claim, retainedClaim)
    }

    /// Current total logical target, including the engine-owned cache carve.
    /// Re-slice rollback uses this exact value; unlike `slotKVBytesClaim()`, it does
    /// not replace a shrunk fixed-reference ledger with its larger physical pool.
    func resliceAdmissionBytesClaim() -> Int {
        let capacity = capacitySnapshot().kvBytesCapacity
        guard let cache = (ownedEngine as? EngineV2)?.hybridPrefixCache else { return capacity }
        if let lastRequestedKVBytesCapacity { return lastRequestedKVBytesCapacity }
        let (total, overflow) = capacity.addingReportingOverflow(cache.config.maximumBytes)
        return overflow ? Int.max : total
    }
}
