import Foundation
import MLXLMCommon

extension SSDHybridCheckpointStore: SSDEvictableStore, DurablePrefixCacheEvidenceSource {
    var evictionRoot: URL { config.root }
    var ownsEvictionRoot: Bool {
        lock.withLock { !closed }
            && (config.epochStore == nil || config.epochStore?.current != nil)
    }
    var diskBytesOnDisk: Int { index.totalBytes }
    func oldestEntryAccess() -> Int64? { index.oldest()?.lastAccess }

    func evictOldestEntry() -> Int {
        // A closed store refuses every removal and is never reopened.
        guard !isClosed else { return 0 }
        let freed = SSDOwnedEntryRetirement.evictOldest(index: index, isClosed: { isClosed }) { tag in
            let url = SSDBlockStore.fileURL(root: config.root, tag16Hex: tag.hexString)
            return retireIndexedEntries([url])
        }
        if freed > 0 { statsBox.update { $0.evictions += 1 } }
        return freed
    }

    func retireOwnedEntries(_ urls: [URL], unusedSince: Int64? = nil) -> Set<String> {
        retireIndexedEntries(urls, unusedSince: unusedSince).removed
    }

    private func retireIndexedEntries(_ urls: [URL], unusedSince: Int64? = nil) -> SSDOwnedEntryRetirement.Result {
        let result = SSDOwnedEntryRetirement.removeInSlices(urls) { slice in
            removalLock.withLock {
                guard hasSafeRoot, ownsEvictionRoot else { return nil }
                return SSDOwnedEntryRetirement.remove(
                    urls: slice, root: config.root, index: index, epochStore: config.epochStore,
                    unusedSince: unusedSince)
            }
        }
        if result.externalChange { reconcileExternalRemovals() }
        return result
    }

    func reconcileExternalRemovals() {
        performIndexReconciliation {
            SSDOwnedEntryRetirement.reconcileMissingEntries(root: config.root, index: index)
        }
    }

    /// Forget one entry whose file a reader found already gone. Index-only,
    /// and rechecked under the removal lock so a checkpoint rewritten at the
    /// same tag since the failed read keeps its entry.
    func forgetMissing(_ tag: Data) {
        performIndexReconciliation {
            let url = SSDBlockStore.fileURL(root: self.config.root, tag16Hex: tag.hexString)
            guard SSDBlockStore.indexedBlockFileStatus(at: url, under: self.config.root) != .regular
            else { return }
            _ = self.index.remove(tag16: tag)
        }
    }

    func performExternalDestructiveChange(_ body: () -> Void) -> Bool {
        // Whole-root callers do not know this store's index. Reconcile before
        // the removal barrier lifts so a reader queued on a removed file sees
        // its index entry gone at the post-acquire recheck.
        let completed: Void? = performIndexedRemoval {
            body()
            self.dropIndexEntriesWithoutFiles()
        }
        return completed != nil
    }

    /// Per-file removal: unlink plus index/accounting update, serialized
    /// with other removals. The cache epoch is untouched and the capability
    /// stays advertised. Every other checkpoint remains reusable and the
    /// coordinator forgets the removed one through an ordinary lookup miss
    /// (`miss_invalidation`); a stale holder costs one cold serve, never a
    /// fence.
    ///
    /// Refused once closed, or once a different-binding successor has taken
    /// the root (its rebuild publishes a new epoch, so `current` is nil
    /// here). A same-binding successor republishes the same epoch, so an
    /// instance it supersedes is stopped only by `close()`. The check is
    /// also not atomic with a successor's rebuild, which runs under the epoch
    /// store's record lock rather than this one: a body that already passed
    /// can unlink during that wipe, which the wipe tolerates
    /// (`SSDCacheEpochStore.removeStaleBlock`).
    private func performIndexedRemoval<T>(_ body: () -> T) -> T? {
        removalLock.withLock {
            guard ownsEvictionRoot else { return nil }
            return body()
        }
    }

    /// Index-only reconciliation touches no files, so it runs even after
    /// this store lost its epoch: a disowned but still registered store must
    /// stop reporting bytes that a successor's wipe already removed, or the
    /// box-wide budget over-evicts healthy stores until it closes.
    private func performIndexReconciliation(_ body: () -> Void) {
        removalLock.withLock(body)
    }

    private func dropIndexEntriesWithoutFiles() {
        for tag in index.allTags() {
            let url = SSDBlockStore.fileURL(root: config.root, tag16Hex: tag.hexString)
            if SSDBlockStore.indexedBlockFileStatus(at: url, under: config.root) != .regular {
                _ = index.remove(tag16: tag)
            }
        }
    }

    func removeCorrupt(_ tag: Data) {
        removeFile(tag)
        statsBox.update { $0.corruptDropped += 1 }
    }

    private func removeFile(_ tag: Data) {
        _ = performIndexedRemoval {
            let url = SSDBlockStore.fileURL(root: self.config.root, tag16Hex: tag.hexString)
            _ = SSDBlockStore.removeItemIfSafe(at: url, under: self.config.root)
            _ = self.index.remove(tag16: tag)
        }
    }

    func scanOnDisk() {
        let shouldScan = lock.withLock { () -> Bool in
            guard !closed else { return false }
            scanReady = false
            scanFailed = false
            return true
        }
        guard shouldScan else { return }
        guard hasSafeRoot else {
            markScanFailed()
            return
        }
        SSDBlockStore.sweepStaleTempFiles(under: config.root)
        let manager = FileManager.default
        guard let fanouts = try? manager.contentsOfDirectory(
            at: config.root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else {
            markScanFailed()
            return
        }
        let now = config.nowSeconds()
        // Pair each delta's commitment with its parent once every header is seen.
        var commitments: [String: Data] = [:], parents: [Data: String] = [:]
        for fanout in fanouts where SSDBlockStore.isLowerHex(fanout.lastPathComponent, count: 2) {
            guard SSDBlockStore.isRealDirectory(fanout), SSDBlockStore.pathResolvesToItself(fanout),
                let files = try? manager.contentsOfDirectory(
                    at: fanout, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles])
            else {
                markScanFailed()
                return
            }
            for file in files where file.pathExtension == SSDBlockStore.fileExtension {
                if isClosed { return }
                // Scan inserts must obey the same file/index commit boundary.
                guard let access = fileCoordinator.tryAcquire(to: file) else { continue }
                defer { access.release() }
                guard SSDBlockStore.isSafeBlockURL(file, modelRoot: config.root),
                    let tag = SSDPrefixCache.hexDecode(file.deletingPathExtension().lastPathComponent)
                else {
                    markScanFailed()
                    return
                }
                guard let header = try? SSDBlockStore.readHeaderOnly(
                    from: file, maximumMetadataBytes: 1 << 20, maximumWrappedDEKBytes: 60),
                    case let metadata = header.metadata, let fullTag = SSDPrefixCache.hexDecode(metadata.lookupTag),
                    metadata.weightHash == identity.modelAggregateHash,
                    metadata.layoutEpoch == SSDHybridCheckpointEnvelope.layoutEpoch(
                        identity: identity, backendLayout: config.backendLayout),
                    metadata.blockSize == PrefixCachePolicy.blockSize,
                    metadata.lookupTag.hasPrefix(tag.hexString),
                    let attributes = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                    let size = attributes.fileSize, let date = attributes.contentModificationDate
                else { removeCorrupt(tag); continue }
                // A file left past its TTL while the provider was stopped is
                // removed, but it is not corrupt.
                guard now - Int64(date.timeIntervalSince1970) < config.ttlSeconds else {
                    removeFile(tag)
                    continue
                }
                index.insert(tag16: tag, fileBytes: size, lastAccess: Int64(date.timeIntervalSince1970),
                             parent: metadata.parentCommitment.map { _ in Data() })
                commitments[lookupKeys.checkpointParentCommitmentHex(parentTag: fullTag, parentFileIV: header.fileIV)] = tag
                parents[tag] = metadata.parentCommitment
            }
        }
        // An unpaired delta stays unusable and ages out like any untouched file.
        for (tag, commitment) in parents { commitments[commitment].map { index.setParent(tag16: tag, parent: $0) } }
        lock.withLock {
            if !closed {
                scanReady = true
                scanFailed = false
            }
        }
    }

    private func markScanFailed() {
        index.removeAll()
        lock.withLock {
            guard !closed else { return }
            scanReady = false
            scanFailed = true
        }
    }

    func prefixCacheV2Capability() -> PrefixCacheV2Capability? {
        lock.withLock { capabilityLocked() }
    }

    private func capabilityLocked() -> PrefixCacheV2Capability? {
        guard !closed, !scanFailed, scanReady, let epoch = config.epochStore?.current else { return nil }
        return PrefixCacheV2Capability(
            modelId: config.modelId, modelAggregateHash: identity.modelAggregateHash,
            promptContractId: identity.promptContractID, blockHashVersion: CBv2BlockHasher.version,
            blockSize: UInt32(PrefixCachePolicy.blockSize), cacheEpoch: epoch, enabled: true, ready: true,
            readyBoundaryMode: PrefixCacheV2Capability.checkpointBoundaryMode)
    }

    func prefixCacheAdvertisement(base: PrefixCacheModelStatus)
        -> (capability: PrefixCacheV2Capability?, status: PrefixCacheModelStatus) {
        lock.withLock {
            let failed = scanFailed
            let ready = !closed && !failed && scanReady
                && (config.epochStore == nil || config.epochStore?.current != nil)
            return (capabilityLocked(), PrefixCacheModelStatus(
                modelId: base.modelId, backend: base.backend, replayStrategy: base.replayStrategy,
                state: closed ? .error : (failed ? .error : (ready ? .ready : .pending)),
                reason: closed ? .cacheInitFailed : (failed ? .scanFailed : (ready ? .ready : .scanPending)),
                detail: closed ? .cacheClosed : nil))
        }
    }

    func takeNextPrefixCacheV2Sequence(expectedEpoch: String) -> UInt64? {
        lock.withLock {
            guard !closed else { return nil }
            return config.epochStore?.takeNextSequence(expectedEpoch: expectedEpoch)
        }
    }

    func registerReadyReceipt(
        requestID: CBv2RequestID, promptTokens: [Int], cacheScope: String,
        precomputedChainHashes: [Data]? = nil,
        callback: @escaping @Sendable (PrefixCacheReadyResult) -> Void
    ) {
        guard !MemoryOnlyReceipt.refusesTierAccess(requestID) else { return }
        let chain = precomputedChainHashes ?? hashes(tokens: promptTokens, scope: cacheScope)
        let tags = chain.map { lookupKeys.checkpointTag(chainHash: $0, cacheSalt: cacheScope) }
        let proof = ReadyReceipt(hashes: chain, tags: tags, epoch: config.epochStore?.current, callback: callback)
        lock.withLock { if !closed { readyReceipts[requestID] = proof } }
    }

    func discardReadyReceipt(requestID: CBv2RequestID) {
        lock.withLock {
            readyReceipts.removeValue(forKey: requestID)
            authenticatedReceipts.removeValue(forKey: requestID)
            restoredCheckpoints.removeValue(forKey: requestID)
        }
    }

    func markReadyReceiptTerminal(requestID: CBv2RequestID) {
        // Called once the engine has retired the request, after
        // complete-checkpoint publication even when the terminal came first.
        discardReadyReceipt(requestID: requestID)
    }

    /// Parent behavior (default): announce only the boundaries this request
    /// committed or previously announced, accumulated in `proof.anchors`.
    private func parentReady(
        _ proof: ReadyReceipt, positions: [Int], now: Int64, fileCap: Int
    ) -> (ReadyReceipt, PrefixCacheReadyResult)? {
        var anchors = proof.anchors
        var maximumFileBytes = 0
        for position in positions where position > 0 && position % PrefixCachePolicy.blockSize == 0 {
            let offset = position / PrefixCachePolicy.blockSize - 1
            guard proof.hashes.indices.contains(offset) else { continue }
            let tag = Data(proof.tags[offset].prefix(16))
            let url = SSDBlockStore.fileURL(root: config.root, tag16Hex: tag.hexString)
            // Only a chain every later stage would accept is advertised.
            guard SSDBlockStore.indexedBlockFileStatus(at: url, under: config.root) == .regular,
                let size = index.chain(tag16: tag, now: now, ttlSeconds: config.ttlSeconds)?.bytes,
                size <= fileCap,
                SSDPrefixCachePolicy.estimatedStageMillis(bytes: size) <= config.maxStageMillis
            else { continue }
            maximumFileBytes = max(maximumFileBytes, size)
            let anchor = PrefixCacheAnchor(chainHash: proof.hashes[offset].hexString, tokenCount: UInt64(position))
            if !anchors.contains(anchor) { anchors.append(anchor) }
        }
        guard anchors != proof.anchors, let latest = anchors.max(by: { $0.tokenCount < $1.tokenCount })
        else { return nil }
        proof.anchors = anchors.sorted { $0.tokenCount < $1.tokenCount }
        return (proof, PrefixCacheReadyResult(
            readyTokens: Int(latest.tokenCount), requiredRecomputeTokens: 0,
            expectedPrefillTokensSaved: Int(latest.tokenCount), tier: .ssd,
            stageMs: stageCost.estimatedMilliseconds(bytes: maximumFileBytes),
            finalAnchor: latest, readyAnchors: proof.anchors))
    }

    /// Called by the engine's handler after durable commit AND donor release.
    func publishReady(requestID: CBv2RequestID, positions: [Int]) {
        guard !MemoryOnlyReceipt.refusesTierAccess(requestID) else { return }
        let now = config.nowSeconds()
        let (fileCap, fileCapOverflow) = config.maxReadBytes.addingReportingOverflow(1 << 20)
        guard !fileCapOverflow else { return }
        if !config.fullReadyAnchors {
            let delivery = lock.withLock { () -> (ReadyReceipt, PrefixCacheReadyResult)? in
                guard !closed, let proof = readyReceipts[requestID],
                    epochMatches(proof.epoch) else { return nil }
                guard !positions.isEmpty else { return nil }
                return parentReady(proof, positions: positions, now: now, fileCap: fileCap)
            }
            if let delivery { delivery.0.callback(delivery.1) }
            return
        }
        guard !positions.isEmpty else { return }
        let snapshot = lock.withLock { () -> (ReadyReceipt, [Data], [Data])? in
            clearReadyAdvertsOnEpochMismatchLocked()
            guard !closed, let proof = readyReceipts[requestID],
                epochMatches(proof.epoch) else { return nil }
            return (proof, proof.hashes, proof.tags)
        }
        guard let (proof, hashes, tags) = snapshot else { return }
        // Opt-in: announce the full currently fresh durable anchor set for this
        // prompt chain, not only the boundary this request just wrote. The scan
        // runs outside the store lock; only index and file probes happen here.
        var anchors: [PrefixCacheAnchor] = []
        var maximumFileBytes = 0
        for offset in hashes.indices {
            let position = (offset + 1) * PrefixCachePolicy.blockSize
            guard position > 0 else { continue }
            let tag = Data(tags[offset].prefix(16))
            guard index.contains(tag16: tag) else { continue }
            let url = SSDBlockStore.fileURL(root: config.root, tag16Hex: tag.hexString)
            // Only a chain every later stage would accept is advertised.
            guard SSDBlockStore.indexedBlockFileStatus(at: url, under: config.root) == .regular,
                let size = index.chain(tag16: tag, now: now, ttlSeconds: config.ttlSeconds)?.bytes,
                size <= fileCap,
                SSDPrefixCachePolicy.estimatedStageMillis(bytes: size) <= config.maxStageMillis
            else { continue }
            maximumFileBytes = max(maximumFileBytes, size)
            anchors.append(PrefixCacheAnchor(
                chainHash: hashes[offset].hexString, tokenCount: UInt64(position)))
        }
        let bounded = SSDPrefixCacheReadyAnchorPolicy.bounded(anchors)
        guard let latest = bounded.last else { return }
        let chainKey = hashes.first ?? Data()
        let stageMs = stageCost.estimatedMilliseconds(bytes: maximumFileBytes)
        let delivery = lock.withLock { () -> (ReadyReceipt, PrefixCacheReadyResult)? in
            clearReadyAdvertsOnEpochMismatchLocked()
            guard !closed, let current = readyReceipts[requestID], current === proof,
                epochMatches(proof.epoch) else { return nil }
            guard bounded != proof.announcedAnchors else { return nil }
            // Cross-request dedupe: an identical anchor set on the same chain
            // and epoch is re-announced at most once per reannounce interval.
            if let cached = readyAdverts[chainKey], cached.suppresses(
                chainKey: chainKey, epoch: proof.epoch, anchors: bounded, now: now)
            {
                return nil
            }
            proof.announcedAnchors = bounded
            proof.anchors = bounded
            if readyAdverts[chainKey] == nil,
                readyAdverts.count >= SSDPrefixCacheReadyAnchorPolicy.maxTrackedChains,
                let oldest = readyAdverts.min(by: { $0.value.advertisedAt < $1.value.advertisedAt })?.key
            {
                readyAdverts.removeValue(forKey: oldest)
            }
            readyAdverts[chainKey] = SSDPrefixCacheReadyAdvert(
                chainKey: chainKey, epoch: proof.epoch, anchors: bounded, advertisedAt: now)
            return (proof, PrefixCacheReadyResult(
                readyTokens: Int(latest.tokenCount), requiredRecomputeTokens: 0,
                expectedPrefillTokensSaved: Int(latest.tokenCount), tier: .ssd,
                stageMs: stageMs, finalAnchor: latest, readyAnchors: bounded))
        }
        if let delivery { delivery.0.callback(delivery.1) }
    }

    private func clearReadyAdvertsOnEpochMismatchLocked() {
        let current = config.epochStore?.current
        guard readyAdverts.contains(where: { $0.value.epoch != current }) else { return }
        readyAdverts = readyAdverts.filter { $0.value.epoch == current }
    }
}

/// Bounded ReadyV2 anchor selection and cross-request advert dedupe.
enum SSDPrefixCacheReadyAnchorPolicy {
    static let maxAnchors = 16
    static let maxTrackedChains = 64
    static let reannounceIntervalSeconds: Int64 = 60

    static func bounded(_ anchors: [PrefixCacheAnchor]) -> [PrefixCacheAnchor] {
        let sorted = anchors.sorted { $0.tokenCount < $1.tokenCount }
        guard sorted.count > maxAnchors else { return sorted }
        return Array(sorted.prefix(1)) + Array(sorted.suffix(maxAnchors - 1))
    }
}

struct SSDPrefixCacheReadyAdvert: Equatable {
    let chainKey: Data
    let epoch: String?
    let anchors: [PrefixCacheAnchor]
    let advertisedAt: Int64

    func suppresses(
        chainKey: Data, epoch: String?, anchors: [PrefixCacheAnchor], now: Int64
    ) -> Bool {
        guard self.chainKey == chainKey, self.epoch == epoch, self.anchors == anchors else { return false }
        let (elapsed, overflow) = now.subtractingReportingOverflow(advertisedAt)
        return !overflow && elapsed >= 0 && elapsed < SSDPrefixCacheReadyAnchorPolicy.reannounceIntervalSeconds
    }
}
