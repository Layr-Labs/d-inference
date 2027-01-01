// Copyright © 2026 Eigen Labs.

import CryptoKit
import Foundation
import MLXLMCommon

/// Durable complete checkpoints. Idle state is an opaque index; imported
/// tensors exist only while a matching request owns a charged stage ticket.
public final class SSDHybridCheckpointStore: CBv2NativeCompletePrefixCache, CBv2NativeBlockPrefixCache, @unchecked Sendable {
    struct ValidatedDurableFile {
        let epoch: String?
        let identity: SSDAuthenticatedFileIdentity
        let isDelta: Bool
        let parentChain: [Data]?
    }

    struct Config: Sendable {
        let modelId: String
        let identity: CBv2CompleteCheckpointIdentity
        var backendLayout = CBv2CompleteCheckpointManifest.layout
        var nativePrefillChunkSize: Int? = nil
        var losslessCompression = false
        let root: URL
        let dedicatedRoot: URL
        let epochStore: SSDCacheEpochStore?
        let maxReadBytes: Int
        let maxStageMillis: Int
        let minEffectiveTokens: Int
        let ttlSeconds: Int64
        var ttlMode: SSDPrefixCachePolicy.TTLMode = .sliding
        let strictFsync: Bool
        let nowSeconds: @Sendable () -> Int64
        let diskBudgetBytes: @Sendable () -> Int
        let maintainWholeRoot: @Sendable () -> Void
        var incrementalCheckpoints = false
        /// Reads and authenticates chunks ahead of the stage's copy; see `streamChain`.
        var parallelStage = true
        /// Joins a compressed chunk's byte planes by the element (default off;
        /// `DARKBLOOM_PREFIX_CACHE_SSD_FAST_PLANES` opts in). Same bytes.
        var fastPlanes = false
        /// Byte-identical bounded checkpoint prefix digest and token-tensor range paths
        /// (default on; `DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC=0` disables).
        var fastCheckpointCodec = true
        // Monotonic, stage-local deadline clock. Default preserves first-attempt
        // timing; injected clocks keep retry boundary tests deterministic.
        var stageNow: @Sendable () -> ContinuousClock.Instant = { .now }
        /// Where `memory_only` receipts go instead of this store's files.
        var memoryOnlyTier: MemoryOnlyCheckpointTier? = nil
        /// Opt-in: reuse a fully validated durable file's metadata-only identity
        /// proof for a later un-staged duplicate; false keeps full reauthentication.
        var duplicateIdentityCache = false
        /// `DARKBLOOM_PREFIX_CHECKPOINT_GENERATED`: extend a ready receipt's
        /// proof chain to a terminal donation's extended token vector.
        var terminalGeneratedCheckpoint = false
        /// Reserve serialized on-disk bytes at advisory admission (default off;
        /// `DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION` opts in).
        var exactBudgetAdmission = false
        /// Announce the full fresh durable anchor set on `publishReady` (default
        /// off; `DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS` opts in).
        var fullReadyAnchors = false
        /// Use the pinned descriptor recovery scanner for `scanOnDisk` (default
        /// on; `DARKBLOOM_PREFIX_CACHE_SSD_PINNED_RECOVERY_SCAN=0` disables).
        var pinnedRecoveryScan = true
        var utilityRetentionEnabled = false
        /// A coordinator repeat admits only the checkpoints it covers, up to
        /// `SSDPrefixCachePolicy.coveredWritesMaxPosition`
        /// (`SSDPrefixCachePolicy.coveredWritesOnly`).
        var coveredWritesOnly = false
        /// Where new checkpoints wait in memory; nil writes them at once.
        var heldFiles: SSDHeldFiles? = nil
    }

    public let identity: CBv2CompleteCheckpointIdentity
    let usesEphemeralKey: Bool
    let config: Config
    let kekKey: SymmetricKey
    let lookupKeys: SSDLookupKeys
    let kvBudget: GlobalKVCacheBudget?
    let diskBudget: SSDDiskBudget
    let rateLimiter: SSDWriteRateLimiter
    let writeDemand: SSDCheckpointDemand
    /// Coordinator repeat-demand hints for in-flight receipts; see
    /// `SSDHybridCheckpointStore+DemandAdmission.swift`.
    let donationDemandHints = SSDCheckpointDemandHints()
    let donationRecorder: any PrefixCacheDonationRecording
    let index = SSDBlockIndex()
    let lock = NSLock()
    /// Serializes per-file removals (budget eviction, TTL expiry, corrupt
    /// drops, external reconciliation) with each other. Never held while
    /// taking `lock` for anything but a state read; bodies do unlink + index
    /// work only, so it nests safely inside `SSDDiskBudget`'s lock.
    let removalLock = NSLock()
    #if DEBUG
    /// Test-only: runs after a fresh checkpoint file is published and before
    /// it is indexed, to reproduce a maintenance removal in that window.
    var afterPublishBeforeIndexForTesting: (@Sendable () -> Void)?
    /// Test-only: runs before each streamed chunk of a fresh write, to hold
    /// a writer mid-file while another donation arrives.
    var beforeWriteChunkForTesting: (@Sendable (Int) -> Void)?
    #endif
    let statsBox = SSDHybridCheckpointStatsBox()
    let stageCost: SSDCheckpointStageCost
    let activity = SSDCheckpointActivity()
    let fileCoordinator = SSDCheckpointFileCoordinator.shared
    let namespace = UUID().uuidString
    var closed = false
    var scanReady = false
    var scanFailed = false
    var pinnedRecoveryScanStats: SSDRecoveryPinnedScanStats?
    var stages: [CBv2RequestID: SSDCheckpointStage] = [:]
    var stageReservations: [CBv2RequestID: SSDCheckpointStageReservation] = [:]
    var reading: [CBv2RequestID: SSDCheckpointFileCoordinator.Access] = [:]
    var writing: Set<Data> = []
    /// Speculative first-sight jobs queued or in flight on their own lane
    /// (`SSDHybridCheckpointStore+Write`); never counted in `writing`.
    var speculativeWriting: Set<Data> = []
    /// Speculative jobs that a proven donation of the same checkpoint found
    /// queued, with that donation's repeat flag: they are written as proven.
    var promotedSpeculative: [Data: Bool] = [:]
    var readyReceipts: [CBv2RequestID: ReadyReceipt] = [:]
    var authenticatedReceipts: [CBv2RequestID: (
        epoch: String?, files: [Data: SSDAuthenticatedFileIdentity], retentionID: UUID, generation: UUID
    )] = [:]
    var validatedDurableFiles: [Data: ValidatedDurableFile] = [:]
    /// What each stage restored (leaf, root); deltas need the engine to consume it.
    var restoredCheckpoints: [CBv2RequestID: (files: [SSDHybridCheckpointEnvelope.Parent], consumed: Bool)] = [:]
    var pipeline: BoundedSingleConsumerPipeline<WriteJob>!
    /// The speculative lane, with the same no-drop gate: a proven or novel
    /// write never queues behind a speculative one. Its `.background` task
    /// priority is the only throttle; a thread `setiopolicy_np` is refused on
    /// the dispatch workqueue threads that run it.
    var speculativePipeline: BoundedSingleConsumerPipeline<WriteJob>!

    // Pauses the real durable writer at the rename/duplicate-validation boundary.
    // Invoked outside store.lock, while the exact-file commit lease is held.
    var beforeWriteIndexForTesting: (@Sendable (URL, Bool) -> Void)?

    final class ReadyReceipt {
        let callback: @Sendable (PrefixCacheReadyResult) -> Void
        var hashes: [Data]
        var tags: [Data]
        let epoch: String?
        var anchors: [PrefixCacheAnchor] = []
        /// The bounded anchor set last sent for this request; repeated
        /// publications of an unchanged set are suppressed within the request.
        var announcedAnchors: [PrefixCacheAnchor] = []
        init(hashes: [Data], tags: [Data], epoch: String?,
             callback: @escaping @Sendable (PrefixCacheReadyResult) -> Void) {
            self.hashes = hashes
            self.tags = tags
            self.epoch = epoch
            self.callback = callback
        }
    }

    init(config: Config, kekKey: SymmetricKey, kvBudget: GlobalKVCacheBudget?,
         diskBudget: SSDDiskBudget = .shared, maxWriteBytesPerDay: Int, usesEphemeralKey: Bool = true,
         writeBudget: SSDWriteBudget? = nil, speculativeWriteBudget: SSDWriteBudget? = nil,
         requiresSpeculativeLedger: Bool = false,
         sharedWriteBudgetAccount: SSDWriteRootBudget? = nil,
         sharedWriteBudgetApplies: @escaping @Sendable () -> Bool = { true },
         donationRecorder: any PrefixCacheDonationRecording = PrefixCacheDonationTelemetry.shared,
         writeNowSeconds: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.config = config
        self.identity = config.identity
        self.usesEphemeralKey = usesEphemeralKey
        self.kekKey = kekKey
        self.lookupKeys = SSDLookupKeys(kek: kekKey, fastCheckpointCodec: config.fastCheckpointCodec)
        self.kvBudget = kvBudget
        self.diskBudget = diskBudget
        self.donationRecorder = donationRecorder
        self.rateLimiter = SSDWriteRateLimiter(capBytesPerDay: maxWriteBytesPerDay,
            repeatReserveFraction: SSDCheckpointDemand.repeatReserveFraction,
            speculativeHeadroomFraction: requiresSpeculativeLedger && speculativeWriteBudget == nil
                ? 0 : SSDPrefixCachePolicy.speculativeHeadroomFraction(ttlSeconds: config.ttlSeconds),
            writeBudget: writeBudget, speculativeBudget: speculativeWriteBudget,
            sharedAccount: sharedWriteBudgetAccount, sharedApplies: sharedWriteBudgetApplies, nowSeconds: writeNowSeconds)
        self.writeDemand = SSDCheckpointDemand(ttlSeconds: config.ttlSeconds)
        self.stageCost = SSDCheckpointStageCost(
            priorOverheadMilliseconds: SSDCheckpointStageCost.priorOverheadMilliseconds(
                backendLayout: config.backendLayout))
        // A buffered job keeps its `writing` entry, so a buffer as deep as the
        // `prepareWriteJob` gate never drops a job that gate admitted, even one
        // admitted after the writer settles a job but before it dequeues the
        // next. The gate alone bounds the queue.
        self.pipeline = BoundedSingleConsumerPipeline(
            capacity: SSDPrefixCachePolicy.writeQueueMaxJobs,
            onDropped: { [weak self] job in self?.settle(job, positions: []) ?? job.finish([]) },
            consume: { [weak self] job in
                guard let self else { job.finish([]); return }
                await self.write(job)
            })
        self.speculativePipeline = BoundedSingleConsumerPipeline(
            capacity: SSDPrefixCachePolicy.speculativeWriteQueueMaxJobs,
            priority: .background,
            onDropped: { [weak self] job in self?.settle(job, positions: []) ?? job.finish([]) },
            consume: { [weak self] job in
                guard let self else { job.finish([]); return }
                await self.write(job)
            })
        diskBudget.register(self)
    }

    /// The slot's RAM-only tier: a `memory_only` receipt goes there before any
    /// path of this store, which refuses it when there is none.
    var memoryOnlyTier: MemoryOnlyCheckpointTier? { config.memoryOnlyTier }

    public func takeStaged(
        requestID: CBv2RequestID, tokens: [Int], cacheSalt: String?, maximumSequenceLength: Int
    ) -> CBv2StagedCompleteCheckpoint? {
        if MemoryOnlyReceipt.contains(requestID), let memoryOnlyTier {
            return memoryOnlyTier.takeStaged(
                requestID: requestID, tokens: tokens, cacheSalt: cacheSalt,
                maximumSequenceLength: maximumSequenceLength)
        }
        guard let staged = takeStage(requestID: requestID, tokens: tokens, cacheSalt: cacheSalt,
                                     maximumSequenceLength: maximumSequenceLength, native: false),
            case .autoregressive(let value) = staged else { return nil }
        return value
    }

    public func takeNativeStaged(
        requestID: CBv2RequestID, tokens: [Int], cacheSalt: String?, maximumSequenceLength: Int
    ) -> CBv2NativeBlockCheckpoint? {
        guard let staged = takeStage(requestID: requestID, tokens: tokens, cacheSalt: cacheSalt,
                                     maximumSequenceLength: maximumSequenceLength, native: true),
            case .nativeBlock(let value) = staged else { return nil }
        return value
    }

    private func takeStage(
        requestID: CBv2RequestID, tokens: [Int], cacheSalt: String?, maximumSequenceLength: Int, native: Bool
    ) -> SSDCheckpointStage? {
        guard !MemoryOnlyReceipt.refusesEngineCall(requestID) else { return nil }
        let staged = lock.withLock {
            stageReservations.removeValue(forKey: requestID)
            return stages.removeValue(forKey: requestID)
        }
        guard let staged else { return nil }
        guard !isClosed, staged.isNative == native, staged.manifest.identity == identity,
            staged.manifest.cacheSalt == cacheSalt,
            staged.maximumSequenceLength == maximumSequenceLength,
            native ? staged.manifest.position <= tokens.count : staged.manifest.position < tokens.count,
            tokens.starts(with: staged.manifest.prefixTokens)
        else { staged.close(); return nil }
        lock.withLock { restoredCheckpoints[requestID]?.consumed = true }
        statsBox.update { $0.stageConsumptions += 1; $0.consumedPrefixTokens += staged.manifest.position }
        return staged
    }

    /// Engine queue, once per request: a packed range disarmed a recurrent
    /// donor's capture. The position is a token offset only.
    public func recordRecurrentCaptureDisarmed(packedAt position: Int) {
        statsBox.update { $0.recurrentCaptureDisarmedPacked += 1 }
    }

    public func acceptsCheckpoint(position: Int, packedBytes: Int) -> Bool {
        guard !isClosed, position >= config.minEffectiveTokens,
            (config.backendLayout == CBv2CompleteCheckpointManifest.diffusionBlockLayout
                || position.isMultiple(of: PrefixCachePolicy.blockSize)), packedBytes > 0
        else { return false }
        // Reserve the manifest's full bound when deciding which capture to
        // retain. The actual writer applies exact encoded sizes afterward.
        let (payload, overflow) = packedBytes.addingReportingOverflow(CBv2CompleteCheckpointManifest.maximumEncodedBytes)
        guard !overflow, payload <= config.maxReadBytes else { return false }
        let (fileBytes, fileOverflow) = payload.addingReportingOverflow(1 << 20)
        return !fileOverflow && SSDPrefixCachePolicy.estimatedStageMillis(bytes: fileBytes) <= config.maxStageMillis
    }

    func completeStaging(requestID: CBv2RequestID) {
        if MemoryOnlyReceipt.contains(requestID), let memoryOnlyTier {
            return memoryOnlyTier.completeStaging(requestID: requestID)
        }
        let (staged, access) = lock.withLock {
            let access = reading.removeValue(forKey: requestID)
            authenticatedReceipts.removeValue(forKey: requestID)
            restoredCheckpoints.removeValue(forKey: requestID)
            stageReservations.removeValue(forKey: requestID)
            return (stages.removeValue(forKey: requestID), access)
        }
        // Staging completes once the engine has retired the request, after
        // complete-checkpoint publication even when the terminal came first,
        // so the write gate has already consulted this hint.
        donationDemandHints.discard(requestID)
        access?.cancel()
        staged?.close()
    }

    /// Retires a staged read. The request itself continues: the bridge
    /// abandons staging and then retries the same receipt cold, and its
    /// completion still consults the demand hint, so the hint stays until
    /// `completeStaging` (retirement) or an explicit `discardDonationDemand`.
    func abandonStaging(requestID: CBv2RequestID) async {
        if MemoryOnlyReceipt.contains(requestID), let memoryOnlyTier {
            return await memoryOnlyTier.abandonStaging(requestID: requestID)
        }
        let (stage, reservation, access) = lock.withLock {
            let access = reading.removeValue(forKey: requestID)
            authenticatedReceipts.removeValue(forKey: requestID)
            restoredCheckpoints.removeValue(forKey: requestID)
            return (stages.removeValue(forKey: requestID), stageReservations.removeValue(forKey: requestID), access)
        }
        access?.cancel()
        stage?.close()
        await reservation?.waitForRefund()
    }

    var isClosed: Bool { lock.withLock { closed } }
    var hasSafeRoot: Bool { SSDBlockStore.isSafeModelRoot(config.root, dedicatedRoot: config.dedicatedRoot) }

    public func close() {
        memoryOnlyTier?.close()
        let retiring = lock.withLock { () -> (stages: [SSDCheckpointStage], reads: [SSDCheckpointFileCoordinator.Access])? in
            guard !closed else { return nil }
            closed = true
            let accesses = Array(reading.values)
            reading.removeAll()
            readyReceipts.removeAll()
            authenticatedReceipts.removeAll()
            validatedDurableFiles.removeAll()
            restoredCheckpoints.removeAll()
            let retiring = Array(stages.values)
            stages.removeAll()
            stageReservations.removeAll()
            return (retiring, accesses)
        }
        guard let retiring else { return }
        donationDemandHints.removeAll()
        for access in retiring.reads { access.cancel() }
        pipeline.shutdown()
        speculativePipeline.shutdown()
        for stage in retiring.stages { stage.close() }
        config.heldFiles?.releaseAll(owner: self)
        diskBudget.deregister(self)
    }

    public func closeAndWait() async {
        await settleHeldFiles()
        close()
        await memoryOnlyTier?.closeAndWait()
        await pipeline.waitUntilDrained()
        await speculativePipeline.waitUntilDrained()
        await activity.waitUntilDrained()
    }

    func waitForWritesForTesting() async {
        await pipeline.waitUntilDrained()
        await speculativePipeline.waitUntilDrained()
    }

    public func stats() -> SSDHybridCheckpointStats {
        var result = statsBox.snapshot()
        let usage = index.usageSnapshot()
        result.entries = usage.entries
        result.bytesOnDisk = usage.bytes
        return result
    }

    func hashes(tokens: [Int], scope: String, maximumBlocks: Int? = nil) -> [Data] {
        let hasher = CBv2BlockHasher(blockSize: PrefixCachePolicy.blockSize,
                                    promptContractID: identity.promptContractID, scopeID: scope)
        let maximum = config.backendLayout == CBv2CompleteCheckpointManifest.diffusionBlockLayout
            ? tokens.count / PrefixCachePolicy.blockSize : hasher.maxLookupBlocks(tokenCount: tokens.count)
        // A donation may need only an earlier checkpoint. The original backend
        // maximum still governs lookup and aligned-final endpoint semantics.
        let boundedMaximum = maximumBlocks.map { min(maximum, max(0, $0)) } ?? maximum
        return hasher.chainHashes(tokens: tokens, maxBlocks: boundedMaximum)
    }
}
