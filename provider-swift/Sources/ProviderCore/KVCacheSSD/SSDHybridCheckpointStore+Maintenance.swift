import Foundation
import MLXLMCommon

extension SSDHybridCheckpointStore: SSDEvictableStore, DurablePrefixCacheEvidenceSource {
    var evictionRoot: URL { config.root }
    var utilityRetentionEnabled: Bool { config.utilityRetentionEnabled }
    var ownsEvictionRoot: Bool {
        lock.withLock { !closed }
            && (config.epochStore == nil || config.epochStore?.current != nil)
    }
    var diskBytesOnDisk: Int { index.totalBytes }
    func finishEvictionPass() { index.finishEvictionPass() }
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

    func evictionPriority(now: Int64) -> SSDEvictionPriority? {
        guard config.utilityRetentionEnabled else {
            return oldestEntryAccess().map {
                .init(savedMillisPerByte: 0, lastAccess: $0, tieBreak: config.root.path)
            }
        }
        guard let priority = index.lowestRetentionPriority(now: now) else { return nil }
        return .init(probationary: priority.probationary, savedMillisPerByte: priority.savedMillisPerByte,
            lastAccess: priority.lastAccess, tieBreak: config.root.path + ":" + priority.tieBreak)
    }

    func evictLowestPriorityEntry(now: Int64) -> Int {
        guard config.utilityRetentionEnabled else { return evictOldestEntry() }
        return evictEntries(index.retentionEntries(now: now).map(\.tag16))
    }

    func retentionPriorities(urls: [URL], now: Int64) -> [String: SSDEvictionPriority] {
        guard config.utilityRetentionEnabled else { return [:] }
        return Dictionary(uniqueKeysWithValues: urls.compactMap { url in
            guard let tag = SSDPrefixCache.hexDecode(url.deletingPathExtension().lastPathComponent) else { return nil }
            guard let priority = index.retentionPriority(tag16: tag, now: now) else { return nil }
            return (url.standardizedFileURL.path, priority)
        })
    }

    private func evictEntries(_ tags: [Data]) -> Int {
        for tag in tags {
            let url = SSDBlockStore.fileURL(root: config.root, tag16Hex: tag.hexString)
            guard !isClosed else { return 0 }
            let retired = retireIndexedEntries([url])
            if retired.externalChange { return 0 }
            let freed = retired.indexedBytesFreed
            if freed > 0 {
                statsBox.update { $0.evictions += 1 }
                return freed
            }
        }
        return 0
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
        if !result.removed.isEmpty { forgetAllValidatedDurableFiles() }
        if result.externalChange { reconcileExternalRemovals() }
        return result
    }

    func reconcileExternalRemovals() {
        performIndexReconciliation {
            SSDOwnedEntryRetirement.reconcileMissingEntries(root: config.root, index: index)
        }
        forgetAllValidatedDurableFiles()
    }

    /// Forget one entry whose file a reader found already gone. Index-only,
    /// and rechecked under the removal lock so a checkpoint rewritten at the
    /// same tag since the failed read keeps its entry.
    func forgetMissing(_ tag: Data) {
        var missing = false
        performIndexReconciliation {
            let url = SSDBlockStore.fileURL(root: self.config.root, tag16Hex: tag.hexString)
            guard SSDBlockStore.indexedBlockFileStatus(at: url, under: self.config.root) != .regular
            else { return }
            _ = self.index.remove(tag16: tag)
            missing = true
        }
        if missing { forgetValidatedDurableFile(tag16: tag) }
    }

    func performExternalDestructiveChange(_ body: () -> Void) -> Bool {
        // Whole-root callers do not know this store's index. Reconcile before
        // the removal barrier lifts so a reader queued on a removed file sees
        // its index entry gone at the post-acquire recheck.
        var missingTags: [Data] = []
        let completed: Void? = performIndexedRemoval {
            body()
            missingTags = self.dropIndexEntriesWithoutFiles()
        }
        if completed != nil { missingTags.forEach { forgetValidatedDurableFile(tag16: $0) } }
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

    private func dropIndexEntriesWithoutFiles() -> [Data] {
        var missing: [Data] = []
        for tag in index.allTags() {
            let url = SSDBlockStore.fileURL(root: config.root, tag16Hex: tag.hexString)
            if SSDBlockStore.indexedBlockFileStatus(at: url, under: config.root) != .regular {
                _ = index.remove(tag16: tag)
                missing.append(tag)
            }
        }
        return missing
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
        forgetValidatedDurableFile(tag16: tag)
    }

    func scanOnDisk(maximumScanHeaderBytes: Int = SSDBlockStore.defaultMaximumScanHeaderBytes) {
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
        forgetAllValidatedDurableFiles()
        if config.pinnedRecoveryScan {
            #if canImport(Darwin)
            scanOnDiskWithPinnedRecoveryIO(maximumScanHeaderBytes: maximumScanHeaderBytes)
            return
            #endif
        }
        var remainingHeaderBytes = maximumScanHeaderBytes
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
                let header: SSDBlockStore.ParsedHeader
                do {
                    header = try SSDBlockStore.readHeaderOnly(
                        from: file, maximumMetadataBytes: SSDBlockStore.defaultMaximumMetadataBytes,
                        maximumWrappedDEKBytes: SSDBlockStore.exactWrappedDEKBytes,
                        beforeRead: { count in
                            guard count <= remainingHeaderBytes else {
                                throw SSDBlockStoreError.sizeOverflow("startup scan header budget exceeded")
                            }
                            remainingHeaderBytes -= count
                        })
                } catch SSDBlockStoreError.sizeOverflow {
                    // An exhausted budget leaves a partial index: discard it and
                    // keep SSD reuse unavailable for this scan.
                    markScanFailed()
                    return
                } catch {
                    removeCorrupt(tag)
                    continue
                }
                guard case let metadata = header.metadata, let fullTag = SSDPrefixCache.hexDecode(metadata.lookupTag),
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
                             parent: metadata.parentCommitment.map { _ in Data() }, writtenAt: metadata.createdAt)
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

    func lastPinnedRecoveryScanStats() -> SSDRecoveryPinnedScanStats? {
        lock.withLock { pinnedRecoveryScanStats }
    }

    #if canImport(Darwin)
    private func scanOnDiskWithPinnedRecoveryIO(maximumScanHeaderBytes: Int) {
        let scanner = SSDRecoveryPinnedScanner(
            root: config.root,
            modelAggregateHash: identity.modelAggregateHash,
            layoutEpoch: SSDHybridCheckpointEnvelope.layoutEpoch(
                identity: identity, backendLayout: config.backendLayout),
            blockSize: PrefixCachePolicy.blockSize,
            ttlSeconds: config.ttlSeconds,
            nowSeconds: config.nowSeconds(),
            sweepNowSeconds: Int64(Date().timeIntervalSince1970),
            lookupKeys: lookupKeys,
            index: index,
            fileCoordinator: fileCoordinator,
            isClosed: { self.isClosed },
            removeCorrupt: { self.removeCorrupt($0) },
            removeExpired: { self.removeFile($0) },
            maximumScanHeaderBytes: maximumScanHeaderBytes)
        let completion = scanner.scan()
        let stats = completion.stats
        switch completion {
        case .completed:
            lock.withLock {
                pinnedRecoveryScanStats = stats
                if !closed {
                    scanReady = true
                    scanFailed = false
                }
            }
        case .failed:
            markScanFailed()
            lock.withLock { pinnedRecoveryScanStats = stats }
        case .closed:
            lock.withLock { pinnedRecoveryScanStats = stats }
        }
    }
    #endif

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

    /// Extend a registered receipt's proof chain to the donation's confirmed
    /// token vector, which includes the token after the deepest terminal
    /// generated-token checkpoint. The terminal block hash is absent from the
    /// prompt-only chain, so `publishReady` would skip it. Ignore a vector that
    /// is not longer than the registered chain or does not extend its prompt
    /// hashes.
    func extendReadyReceipt(requestID: CBv2RequestID?, tokens: [Int], cacheScope: String) {
        guard config.terminalGeneratedCheckpoint, let requestID else { return }
        let chain = hashes(tokens: tokens, scope: cacheScope)
        guard !chain.isEmpty else { return }
        let tags = chain.map { lookupKeys.checkpointTag(chainHash: $0, cacheSalt: cacheScope) }
        lock.withLock {
            guard !closed, let proof = readyReceipts[requestID],
                chain.count > proof.hashes.count,
                chain.starts(with: proof.hashes)
            else { return }
            proof.hashes = chain
            proof.tags = tags
        }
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
        let delivery = lock.withLock { () -> (ReadyReceipt, PrefixCacheReadyResult)? in
            guard !closed, let proof = readyReceipts[requestID],
                epochMatches(proof.epoch) else { return nil }
            guard !positions.isEmpty else { return nil }
            if !config.fullReadyAnchors {
                return parentReady(proof, positions: positions, now: now, fileCap: fileCap)
            }
            // Opt-in: announce the full currently durable anchor set for this
            // prompt chain, not only the boundary this request just wrote.
            // `positions` are already durable in the index before publication;
            // the scan is bounded to the wire limit.
            var anchors: [PrefixCacheAnchor] = []
            var maximumFileBytes = 0
            for offset in proof.hashes.indices {
                let position = (offset + 1) * PrefixCachePolicy.blockSize
                guard position > 0 else { continue }
                let tag = Data(proof.tags[offset].prefix(16))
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
                    chainHash: proof.hashes[offset].hexString, tokenCount: UInt64(position)))
            }
            guard !anchors.isEmpty else { return nil }
            if anchors.count > 16 {
                // Preserve the earliest shared checkpoint and the deepest 15
                // within the coordinator's 16-anchor explicit-checkpoint bound.
                anchors = Array(anchors.prefix(1)) + Array(anchors.suffix(15))
            }
            guard anchors != proof.announcedAnchors, let latest = anchors.last else { return nil }
            proof.announcedAnchors = anchors
            proof.anchors = anchors
            return (proof, PrefixCacheReadyResult(
                readyTokens: Int(latest.tokenCount), requiredRecomputeTokens: 0,
                expectedPrefillTokensSaved: Int(latest.tokenCount), tier: .ssd,
                stageMs: stageCost.estimatedMilliseconds(bytes: maximumFileBytes),
                finalAnchor: latest, readyAnchors: anchors))
        }
        if let delivery { delivery.0.callback(delivery.1) }
    }
}
