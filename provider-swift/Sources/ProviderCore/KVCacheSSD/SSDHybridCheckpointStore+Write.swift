import Foundation
import MLXLMCommon

/// Throttles the write-path whole-root maintenance to at most one pass per root
/// per interval across every store in the process. The periodic 60 s sweep and
/// startup pass do not use this gate and always run.
private final class SSDWritePathMaintenanceGate: @unchecked Sendable {
    static let shared = SSDWritePathMaintenanceGate()
    static let minimumIntervalSeconds: Int64 = 5
    private let lock = NSLock()
    private var lastPassAt: [String: Int64] = [:]

    func admits(root: URL, nowSeconds: Int64) -> Bool {
        let key = root.standardizedFileURL.path
        return lock.withLock {
            if let last = lastPassAt[key], nowSeconds >= last,
                nowSeconds - last < Self.minimumIntervalSeconds {
                return false
            }
            lastPassAt[key] = nowSeconds
            return true
        }
    }
}

extension SSDHybridCheckpointStore {
    private struct WriteAdmissionFailure: Error {
        let outcome: PrefixCacheDonationOutcome
    }

    final class WriteJob: @unchecked Sendable {
        let source: CBv2CompleteCheckpointExport
        private var envelope: SSDHybridCheckpointEnvelope?
        private let hostReservation: ProcessHostBufferReservation?
        private let stats: SSDHybridCheckpointStatsBox
        let tag: Data
        let epoch: String?
        let repeated: Bool
        let priority: SSDWritePriority
        /// The next turn is expected (`SSDHeldFiles.Held.continues`).
        let continues: Bool
        /// A speculative first-sight write on its own lane.
        let speculative: Bool
        let authenticatedFile: SSDAuthenticatedFileIdentity?
        private let settlement: PrefixCacheDonationSettlement
        private let lock = NSLock()
        private var completion: (@Sendable ([Int]) -> Void)?

        init(source: CBv2CompleteCheckpointExport, envelope: SSDHybridCheckpointEnvelope,
             tag: Data, epoch: String?, repeated: Bool, priority: SSDWritePriority, continues: Bool = false,
             speculative: Bool = false, authenticatedFile: SSDAuthenticatedFileIdentity?,
             settlement: PrefixCacheDonationSettlement,
             hostReservation: ProcessHostBufferReservation?, stats: SSDHybridCheckpointStatsBox,
             completion: @escaping @Sendable ([Int]) -> Void) {
            self.source = source
            self.envelope = envelope
            self.hostReservation = hostReservation
            self.stats = stats
            self.tag = tag
            self.epoch = epoch
            self.repeated = repeated
            self.priority = priority
            self.continues = continues
            self.speculative = speculative
            self.authenticatedFile = authenticatedFile
            self.completion = completion
            self.settlement = settlement
        }

        func readEnvelope() -> SSDHybridCheckpointEnvelope? { lock.withLock { envelope } }

        func finish(_ positions: [Int], outcome: PrefixCacheDonationOutcome = .cacheClosed) {
            let callback = lock.withLock {
                defer { completion = nil; envelope = nil }
                return completion
            }
            guard let callback else { return }
            source.close()
            if let hostReservation {
                hostReservation.closeAfterDroppingBuffers()
                stats.update { $0.writeHostBytesInUse -= Int(hostReservation.bytes) }
            }
            settlement.settle(outcome)
            callback(positions)
        }
    }

    public func donate(
        _ source: CBv2CompleteCheckpointExport, requestID: CBv2RequestID?,
        tokens: [Int], cacheSalt: String?, completion: @escaping @Sendable ([Int]) -> Void
    ) {
        if MemoryOnlyReceipt.contains(requestID), let memoryOnlyTier {
            return memoryOnlyTier.donate(
                source, requestID: requestID, tokens: tokens, cacheSalt: cacheSalt, completion: completion)
        }
        // A memory-only request's capture is released unwritten; it is not a
        // donation opportunity, so it settles no outcome.
        guard !MemoryOnlyReceipt.refusesEngineCall(requestID) else {
            source.close()
            completion([])
            return
        }
        let settlement = PrefixCacheDonationSettlement(recorder: donationRecorder)
        guard !isClosed else {
            source.close()
            settlement.settle(.cacheClosed)
            completion([])
            return
        }
        let hostReservation: ProcessHostBufferReservation?
        if source.usesProcessMemoryOwner || source.manifest.backendLayout == CBv2CompleteCheckpointManifest.diffusionBlockLayout {
            guard let kvBudget,
                let reservation = kvBudget.reserveHostBuffers(bytes: UInt64(Self.ioScratchBytes))
            else {
                statsBox.update { $0.writeHostCapacityRefusals += 1 }
                source.close()
                settlement.settle(.hostMemoryUnavailable)
                completion([])
                return
            }
            hostReservation = reservation
            statsBox.update {
                $0.writeHostBytesInUse += Self.ioScratchBytes
                $0.peakWriteHostBytes = max($0.peakWriteHostBytes, $0.writeHostBytesInUse)
            }
        } else {
            hostReservation = nil
        }
        let preparation = prepareWriteJob(
            source, requestID: requestID, tokens: tokens, cacheSalt: cacheSalt,
            hostReservation: hostReservation, settlement: settlement, completion: completion)
        // The preparation helper has dropped temporary encoded/hash buffers.
        // Only an accepted job's envelope may now retain provider-owned Data.
        switch preparation {
        case .refused, .withheld:
            source.close()
            if let hostReservation {
                hostReservation.closeAfterDroppingBuffers()
                statsBox.update { $0.writeHostBytesInUse -= Int(hostReservation.bytes) }
            }
            if case .refused(let outcome) = preparation { settlement.settle(outcome) }
            completion([])
        case .ready(let job):
            if !(job.speculative ? speculativePipeline : pipeline).submit(job) {
                settle(job, positions: [], outcome: isClosed ? .cacheClosed : .writeQueueFull)
            }
        }
    }

    private enum WritePreparation {
        case ready(WriteJob)
        case refused(PrefixCacheDonationOutcome)
        /// A memory-only request past the entry gate; nothing is written.
        case withheld
    }

    private func prepareWriteJob(
        _ source: CBv2CompleteCheckpointExport, requestID: CBv2RequestID?,
        tokens: [Int], cacheSalt: String?, hostReservation: ProcessHostBufferReservation?,
        settlement: PrefixCacheDonationSettlement,
        completion: @escaping @Sendable ([Int]) -> Void
    ) -> WritePreparation {
        guard !MemoryOnlyReceipt.refusesTierAccess(requestID) else { return .withheld }
        guard !isClosed else { return .refused(.cacheClosed) }
        guard hasSafeRoot else { return .refused(.unsafeCacheRoot) }
        let manifest = source.manifest
        let nativeMedia = config.backendLayout == CBv2CompleteCheckpointManifest.diffusionBlockLayout
            && manifest.mediaIdentity != nil
        guard manifest.position >= config.minEffectiveTokens else { return .refused(.belowEffectiveTokenFloor) }
        guard manifest.position > 0, nativeMedia || manifest.position % PrefixCachePolicy.blockSize == 0 else {
            return .refused(.noCompleteBlock)
        }
        guard manifest.identity == identity, manifest.backendLayout == config.backendLayout,
            manifest.cacheSalt == cacheSalt,
            (manifest.backendLayout == CBv2CompleteCheckpointManifest.diffusionBlockLayout
                ? manifest.position <= tokens.count : manifest.position < tokens.count),
            tokens.starts(with: manifest.prefixTokens)
        else { return .refused(.incompleteLayerState) }
        if config.terminalGeneratedCheckpoint {
            extendReadyReceipt(requestID: requestID, tokens: tokens, cacheScope: cacheSalt ?? "")
        }
        let envelope: SSDHybridCheckpointEnvelope
        do {
            envelope = try deltaEnvelope(requestID: requestID, manifest: manifest)
                ?? SSDHybridCheckpointEnvelope(
                    manifest: manifest, lookupKeys: lookupKeys, maximumPlaintextBytes: config.maxReadBytes)
        } catch SSDHybridCheckpointEnvelope.EncodingError.sizeExceeded {
            return .refused(.stageSizeExceeded)
        } catch {
            return .refused(.incompleteLayerState)
        }
        let digest: Data
        if nativeMedia {
            guard manifest.chunkSize == config.nativePrefillChunkSize,
                let values = try? NativeDiffusionCheckpointKeys.hashes(tokens: manifest.prefixTokens,
                    positions: [manifest.position], promptContractID: identity.promptContractID, scope: cacheSalt ?? ""),
                let value = values[manifest.position] else { return .refused(.incompleteLayerState) }
            digest = value
        } else {
            guard let chain = donationHashes(tokens: tokens, scope: cacheSalt ?? "",
                                              checkpointPosition: manifest.position)
            else { return .refused(.noCompleteBlock) }
            let offset = manifest.position / PrefixCachePolicy.blockSize - 1
            guard chain.indices.contains(offset) else { return .refused(.noCompleteBlock) }
            digest = chain[offset]
        }
        let tag = lookupKeys.checkpointTag(chainHash: digest, cacheSalt: cacheSalt ?? "")
        let short = Data(tag.prefix(16))
        let localRepeat = writeDemand.observe(short, now: config.nowSeconds())
        let demand = donationWritePolicy(requestID: requestID, localRepeat: localRepeat,
                                        checkpointPosition: manifest.position)
        let durable = index.chain(tag16: short, now: config.nowSeconds(), ttlSeconds: config.ttlSeconds) != nil
        // A durable duplicate only revalidates; it is never a speculative write.
        let speculative = demand.speculative && !durable
        if !durable {
            // Demand gate first: a fleet-novel checkpoint is skipped before any
            // budget is charged (`SSDHybridCheckpointStore+DemandAdmission`).
            // The tag was recorded above, so a local second sighting qualifies.
            if let refusal = demand.refusal {
                return .refused(refusal)
            }
            // A checkpoint that can wait in memory spends no write budget.
            if !mayHold(bytes: envelope.plaintextBytes, speculative: speculative) {
                // Novel writes use a 90% sub-budget, leaving capacity for known
                // repeat demand. Durable duplicates consume no write budget. The
                // writer rechecks after queueing, since this admission is advisory.
                let admissionBytes: Int
                if config.losslessCompression {
                    let projected = envelope.metadata(
                        tag: tag, identity: identity, createdAt: config.nowSeconds(), backendLayout: config.backendLayout,
                        chunkCodec: SSDLosslessChunkCodec.identity)
                    guard let minimum = try? SSDBlockStore.minimumEncodedByteCount(metadata: projected) else {
                        return .refused(.incompleteLayerState)
                    }
                    admissionBytes = minimum
                } else if config.exactBudgetAdmission {
                    let projected = envelope.metadata(
                        tag: tag, identity: identity, createdAt: config.nowSeconds(),
                        backendLayout: config.backendLayout)
                    guard let serialized = try? SSDBlockStore.serializedByteCount(metadata: projected) else {
                        return .refused(.incompleteLayerState)
                    }
                    admissionBytes = serialized
                } else {
                    admissionBytes = envelope.plaintextBytes
                }
                let budgetRefusal = speculative
                    ? speculativeAdmissionRefusal(plaintextBytes: envelope.plaintextBytes)
                    : Self.writeRefusal(rateLimiter.admission(
                        bytes: admissionBytes, repeated: demand.repeated, priority: demand.priority))
                if let budgetRefusal {
                    return .refused(budgetRefusal)
                }
            }
        }
        let refusal: PrefixCacheDonationOutcome? = lock.withLock {
            guard !closed else { return .cacheClosed }
            guard !writing.contains(short) else { return .alreadyQueued }
            if speculativeWriting.contains(short) {
                // The queued speculative job becomes this proven write: it is
                // charged as one and never refused or withdrawn as speculative.
                if !speculative, promotedSpeculative.updateValue(demand.repeated, forKey: short) == nil {
                    statsBox.update { $0.speculativePromoted += 1 }
                }
                return .alreadyQueued
            }
            if speculative {
                // Its own lane, so admission never depends on the proven
                // writer's queue. Once that lane is full the write is
                // refused as if it had never been admitted.
                guard speculativeWriting.count < SSDPrefixCachePolicy.speculativeWriteQueueMaxJobs else {
                    statsBox.update { $0.speculativeRefusedBusy += 1 }
                    return .skippedNovel
                }
                speculativeWriting.insert(short)
                return nil
            }
            guard writing.count < SSDPrefixCachePolicy.writeQueueMaxJobs else { return .writeQueueFull }
            writing.insert(short)
            return nil
        }
        if let refusal { return .refused(refusal) }
        let epoch = config.epochStore?.current
        let alreadyAuthenticated = lock.withLock { () -> SSDAuthenticatedFileIdentity? in
            guard let requestID, let proof = authenticatedReceipts[requestID], proof.epoch == epoch else { return nil }
            return proof.files[short]
        }
        return .ready(WriteJob(
            source: source, envelope: envelope, tag: tag, epoch: epoch, repeated: demand.repeated,
            priority: demand.priority, continues: demand.continues, speculative: speculative, authenticatedFile: alreadyAuthenticated, settlement: settlement,
            hostReservation: hostReservation, stats: statsBox, completion: completion))
    }

    /// A request that consumed a restore shares its rows byte for byte, so it
    /// extends the restored file, or the chain's root once the chain is full.
    /// Every link must be within its TTL. Under a fixed TTL a child is reused
    /// only until its oldest link expires, so a chain with less than half a
    /// TTL left gets a full checkpoint instead. Because `SSDBlockIndex.chain`
    /// sums raw on-disk file bytes across links (preserving header-only scans
    /// without decrypting manifests), a candidate delta must fit both
    /// `maxReadBytes` and `maxStageMillis` under that conservative sum;
    /// otherwise the turn rebases onto the root or falls back to a standalone
    /// checkpoint so `candidate()` never skips what was just written.
    private func deltaEnvelope(requestID: CBv2RequestID?, manifest: CBv2CompleteCheckpointManifest)
        -> SSDHybridCheckpointEnvelope? {
        guard config.incrementalCheckpoints, let requestID,
            let restored = lock.withLock({ restoredCheckpoints[requestID] }), restored.consumed else { return nil }
        let ttl = config.ttlSeconds
        let parentTTL = config.ttlMode.refreshesOnHit || ttl <= 0 ? ttl : max(1, ttl - ttl / 2)
        let now = config.nowSeconds()
        let placeholderTag = Data(count: 32)
        for parent in restored.files {
            guard let chain = index.chain(tag16: parent.tag16, now: now, ttlSeconds: parentTTL),
                chain.tags.count < SSDCheckpointDeltaLayout.maximumChainFiles,
                let envelope = try? SSDHybridCheckpointEnvelope(
                    manifest: manifest, lookupKeys: lookupKeys, maximumPlaintextBytes: config.maxReadBytes,
                    parent: parent),
                let deltaFileBytes = try? SSDBlockStore.serializedByteCount(
                    metadata: envelope.metadata(
                        tag: placeholderTag, identity: identity, createdAt: now,
                        backendLayout: config.backendLayout,
                        chunkCodec: config.losslessCompression ? SSDLosslessChunkCodec.identity : nil))
            else { continue }
            let (projectedPlaintext, plaintextOverflow) = chain.bytes.addingReportingOverflow(envelope.plaintextBytes)
            let (projectedFileBytes, fileOverflow) = chain.bytes.addingReportingOverflow(deltaFileBytes)
            guard !plaintextOverflow, projectedPlaintext <= config.maxReadBytes,
                !fileOverflow,
                SSDPrefixCachePolicy.estimatedStageMillis(bytes: projectedFileBytes) <= config.maxStageMillis
            else { continue }
            return envelope
        }
        return nil
    }

    /// Advisory speculative gates; the writer repeats both before spending
    /// anything. A refusal settles `skipped_novel`, exactly as without the
    /// admission: no bytes or budget were spent.
    private func speculativeAdmissionRefusal(plaintextBytes: Int) -> PrefixCacheDonationOutcome? {
        guard rateLimiter.speculativeAdmission(bytes: plaintextBytes) == .accepted else {
            statsBox.update { $0.speculativeRefusedBudget += 1 }
            return .skippedNovel
        }
        guard speculativeFitsDiskBudget(bytes: plaintextBytes) else {
            statsBox.update { $0.speculativeRefusedDisk += 1 }
            return .skippedNovel
        }
        return nil
    }

    /// A speculative file must fit the box-wide disk budget as it stands; it
    /// never makes room by evicting another entry.
    private func speculativeFitsDiskBudget(bytes: Int) -> Bool {
        diskBudget.totalBytes + bytes <= config.diskBudgetBytes()
    }

    private static func writeRefusal(_ decision: SSDWriteRateLimiter.Decision) -> PrefixCacheDonationOutcome? {
        switch decision {
        case .accepted: nil
        case .rateLimited: .writeRateLimited
        case .priorityLimited: .writePriorityLimited
        }
    }

    private struct WriteResult {
        var positions: [Int] = []
        var outcome: PrefixCacheDonationOutcome = .writeFailed
    }

    func write(_ job: WriteJob) async {
        // Export readSegment can perform device materialization/readback on
        // this background worker, independently of the original request.
        let deviceActivity = kvBudget?.serviceBudget.beginUnboundedActivity(prefixStoreTransfer: true)
        defer { deviceActivity?.finish() }
        let started = ContinuousClock.now
        var result = WriteResult()
        let url = SSDBlockStore.fileURL(root: config.root, tag16Hex: Data(job.tag.prefix(16)).hexString)
        let access = fileCoordinator.makeAccess(to: url)
        do {
            try await access.acquire()
            // Early exits also release. performWrite releases before budget
            // maintenance so self-eviction still works and lock order is safe.
            defer { access.release() }
            await performWrite(job, access: access, result: &result)
        } catch {
            result.outcome = .cacheClosed
        }
        statsBox.update { $0.writeMilliseconds += Self.milliseconds(since: started) }
        // The helper has dropped metadata, plaintext, ciphertext and returned
        // native Data. finish then drops the queued envelope before host refund.
        settle(job, positions: result.positions, outcome: result.outcome)
    }

    /// A speculative job runs at background priority; its steps that hold a
    /// lock other writers or lookups take run at serving priority instead, so
    /// a starved background thread never holds one.
    private func atServingPriority<T: Sendable>(_ speculative: Bool, _ body: @escaping @Sendable () -> T) async -> T {
        guard speculative else { return body() }
        return await Task.detached(priority: .medium) { body() }.value
    }

    private func performWrite(_ job: WriteJob, access: SSDCheckpointFileCoordinator.Access,
                              result: inout WriteResult) async {
        guard let envelope = job.readEnvelope() else { result.outcome = .cacheClosed; return }
        let short = Data(job.tag.prefix(16))
        let url = SSDBlockStore.fileURL(root: config.root, tag16Hex: short.hexString)
        guard !isClosed, !Task.isCancelled else { result.outcome = .cacheClosed; return }
        guard hasSafeRoot else { result.outcome = .unsafeCacheRoot; return }
        guard epochMatches(job.epoch) else { result.outcome = .cacheEpochChanged; return }
        let metadata = envelope.metadata(
            tag: job.tag, identity: identity, createdAt: config.nowSeconds(), backendLayout: config.backendLayout,
            chunkCodec: config.losslessCompression ? SSDLosslessChunkCodec.identity : nil)
        var authenticatingExistingFile = false
        var speculativeBytes: Int?
        do {
            // A delta is written only on a parent chain still within its TTL.
            if let parent = envelope.parent,
                index.chain(tag16: parent.tag16, now: config.nowSeconds(), ttlSeconds: config.ttlSeconds) == nil
            {
                result.outcome = .cacheEntryEvicted; return
            }
            // An entry past its TTL, or a delta whose parent chain is no longer
            // fresh and intact, cannot be reused; rewrite it instead of
            // validating or dropping the replacement.
            let alreadyDurable = index.chain(
                tag16: short, now: config.nowSeconds(), ttlSeconds: config.ttlSeconds) != nil
            if alreadyDurable, job.authenticatedFile?.matches(url: url) == true {
                // This submission already authenticated all bytes during its
                // stage. Identity and epoch remain unchanged; no second read.
            } else if alreadyDurable, config.duplicateIdentityCache,
                validatedDurableFile(tag16: short, epoch: job.epoch, now: config.nowSeconds())?
                    .matches(url: url) == true
            {
                // A previous duplicate donation fully authenticated this
                // unchanged file; its metadata-only proof still matches, so
                // no second decrypt. Any touch, replacement or removal forces
                // validation again.
            } else if alreadyDurable {
                authenticatingExistingFile = true
                // A ready receipt must never rely on an advisory index entry.
                // Reauthenticate changed timestamps too: another legitimate
                // hit may have updated sliding recency since this stage.
                try validateDurableCheckpoint(job, at: url)
            } else {
                let written: Int
                let held = try hold(job, envelope: envelope, metadata: metadata, url: url)
                if let held {
                    written = held
                } else {
                    if let space = SSDPrefixCache.volumeSpace(at: config.root) {
                        let floor = SSDPrefixCachePolicy.lowDiskFloorBytes(volumeCapacityBytes: space.capacity)
                        let required = config.losslessCompression
                            ? try SSDBlockStore.minimumEncodedByteCount(metadata: metadata) : envelope.plaintextBytes
                        guard space.free >= floor, space.free - floor >= required else {
                            result.outcome = .diskSpaceInsufficient; return
                        }
                    }
                    let budgetBytes = try SSDBlockStore.serializedByteCount(metadata: metadata)
                    let promotedRepeat = job.speculative ? lock.withLock { promotedSpeculative[short] } : nil
                    if job.speculative, promotedRepeat == nil {
                        let refusal: PrefixCacheDonationOutcome? = await atServingPriority(true) { [self] in
                            guard speculativeFitsDiskBudget(bytes: budgetBytes) else {
                                statsBox.update { $0.speculativeRefusedDisk += 1 }
                                return .skippedNovel
                            }
                            guard rateLimiter.consumeSpeculative(bytes: budgetBytes) == .accepted else {
                                statsBox.update { $0.speculativeRefusedBudget += 1 }
                                return .skippedNovel
                            }
                            return nil
                        }
                        if let refusal { result.outcome = refusal; return }
                        speculativeBytes = 0
                    } else if job.speculative || !config.losslessCompression {
                        let repeated = promotedRepeat ?? job.repeated
                        let decision = await atServingPriority(job.speculative) { [self] in
                            rateLimiter.consume(bytes: budgetBytes, repeated: repeated, priority: job.priority)
                        }
                        if let refusal = Self.writeRefusal(decision) { result.outcome = refusal; return }
                    }
                    written = try SSDBlockStore.writeStreaming(
                        to: url, metadata: metadata, kekKey: kekKey,
                        maximumChunkBytes: CBv2CompleteCheckpointManifest.maximumSegmentBytes,
                        strictFsync: config.strictFsync,
                        elementBytes: { Self.elementBytes(job: job, envelope: envelope, chunk: $0) },
                        beforeBytesWrite: { bytes in
                            try self.admitStreamedWrite(bytes: bytes, job: job)
                        },
                        chunk: { try self.storedChunk(job: job, envelope: envelope, index: $0) })
                }
                lock.withLock { beforeWriteIndexForTesting }?(url, false)
                // A held file without an index entry is only memory: never keep it.
                var indexedHeld = held == nil
                defer { if !indexedHeld { SSDHeldFiles.remove(url) } }
                guard !isClosed else { result.outcome = .cacheClosed; return }
                guard epochMatches(job.epoch) else { result.outcome = .cacheEpochChanged; return }
                #if DEBUG
                afterPublishBeforeIndexForTesting?()
                #endif
                // Publish-to-index is atomic with respect to removals: every
                // unlink (budget eviction, TTL sweep, corrupt drop, whole-root
                // maintenance) holds `removalLock`, so the file is either still
                // present here and indexed before any later removal can
                // reconcile it, or already gone and never advertised.
                let parent = envelope.parent?.tag16
                let indexed = await atServingPriority(job.speculative) { [self] in
                    let indexed = removalLock.withLock {
                        guard SSDBlockStore.indexedBlockFileStatus(at: url, under: config.root) == .regular else {
                            return false
                        }
                        index.insert(tag16: short, fileBytes: written, lastAccess: config.nowSeconds(),
                                     parent: parent)
                        return true
                    }
                    return indexed
                }
                guard indexed else { result.outcome = .cacheEntryEvicted; return }
                indexedHeld = true
                // Keep parents as recent as their children; a fixed TTL keeps
                // each file's write time, and a child outliving its parent
                // is never a candidate.
                if config.ttlMode.refreshesOnHit {
                    index.touch(tags16: index.chain(tag16: short)?.tags ?? [], now: config.nowSeconds())
                }
                if held == nil { statsBox.update { $0.filesWritten += 1; $0.bytesWritten += written } }
                if parent != nil { statsBox.update { $0.deltaFilesWritten += 1 } }
                if speculativeBytes != nil { speculativeBytes = written }
            }
            if alreadyDurable { lock.withLock { beforeWriteIndexForTesting }?(url, true) }
            // The durable file and its index entry now form one committed
            // entry. Retirement may remove both, including this new victim.
            access.release()
            let speculativeFile = job.speculative && lock.withLock { promotedSpeculative[short] } == nil
            let withdrawn = await atServingPriority(job.speculative) { [self] in
                var withdrawn = false
                if speculativeFile {
                    // Whole-root maintenance evicts oldest-first, so a
                    // speculative file leaves it to proven writes and the
                    // periodic maintainer. If this file, or a write that landed
                    // meanwhile, left the budget exceeded, withdraw it rather
                    // than evict an older entry. Retirement skips a file a
                    // reader holds; that rare case falls to enforcement.
                    withdrawn = diskBudget.totalBytes > config.diskBudgetBytes()
                        && !retireOwnedEntries([url]).isEmpty
                } else if SSDWritePathMaintenanceGate.shared.admits(
                    root: config.dedicatedRoot, nowSeconds: config.nowSeconds()) {
                    config.maintainWholeRoot()
                }
                _ = diskBudget.enforce(budgetBytes: config.diskBudgetBytes())
                return withdrawn
            }
            if withdrawn {
                speculativeBytes = nil
                statsBox.update { $0.speculativeWithdrawn += 1 }
            } else if !speculativeFile {
                speculativeBytes = nil
            }
            let durable = index.contains(tag16: short)
                && SSDBlockStore.indexedBlockFileStatus(at: url, under: config.root) == .regular
            if !isClosed, epochMatches(job.epoch), durable {
                result.positions = [job.source.manifest.position]
                result.outcome = alreadyDurable ? .alreadyDurable : .donated
                if let speculativeBytes {
                    statsBox.update { $0.speculativeFilesWritten += 1; $0.speculativeBytesWritten += speculativeBytes }
                }
            } else if isClosed {
                result.outcome = .cacheClosed
            } else if !durable {
                // Routine retirement can remove this endpoint without changing
                // the identity of other checkpoints. Never publish the victim.
                result.outcome = .cacheEntryEvicted
            } else if !epochMatches(job.epoch) {
                result.outcome = .cacheEpochChanged
            } else {
                // A concurrent state transition may have settled between the
                // reads above. Never manufacture READY from the failed gate.
                result.outcome = .writeFailed
            }
        } catch {
            if isClosed {
                result.outcome = .cacheClosed
            } else if !epochMatches(job.epoch) {
                result.outcome = .cacheEpochChanged
            } else if let failure = error as? WriteAdmissionFailure {
                result.outcome = failure.outcome
            } else if authenticatingExistingFile && !(error is CancellationError) {
                // An advertised file failed reauthentication. Revoke its
                // evidence before removal, exactly as the lookup path does.
                result.outcome = .existingCacheUnreadable
                removeCorrupt(short)
            } else if Task.isCancelled || error is CancellationError {
                result.outcome = .cacheClosed
            } else {
                result.outcome = Self.freshWriteFailureOutcome(error)
                // Atomic creation did not publish an index entry or receipt.
                // Do not call removeCorrupt: there is no advertised file to
                // revoke or index entry to drop, and a transient write
                // failure is not corruption. A later donation may retry
                // after the condition clears.
            }
        }
    }

    private func admitStreamedWrite(bytes: Int, job: WriteJob) throws {
        try checkWrite(job)
        // Raw files paid their complete known size before the stream began.
        // Compressed files pay their actual encrypted size segment by segment.
        guard config.losslessCompression, !job.speculative else { return }
        if let space = SSDPrefixCache.volumeSpace(at: config.root) {
            let floor = SSDPrefixCachePolicy.lowDiskFloorBytes(volumeCapacityBytes: space.capacity)
            guard space.free >= floor, space.free - floor >= bytes else {
                throw WriteAdmissionFailure(outcome: .diskSpaceInsufficient)
            }
        }
        if let refusal = Self.writeRefusal(rateLimiter.consume(
            bytes: bytes, repeated: job.repeated, priority: job.priority)) {
            throw WriteAdmissionFailure(outcome: refusal)
        }
    }

    func settle(_ job: WriteJob, positions: [Int], outcome: PrefixCacheDonationOutcome = .cacheClosed) {
        lock.withLock {
            let short = Data(job.tag.prefix(16))
            if job.speculative {
                speculativeWriting.remove(short)
                promotedSpeculative.removeValue(forKey: short)
            } else {
                writing.remove(short)
            }
        }
        if positions.isEmpty { statsBox.update { $0.writesDropped += 1 } }
        // The engine owns the later post-release ready notification. It must
        // first release the donor's backend and checkpoint aliases.
        job.finish(positions, outcome: outcome)
    }

    func checkWrite(_ job: WriteJob) throws {
        guard !isClosed, !Task.isCancelled, epochMatches(job.epoch) else { throw CancellationError() }
    }

    func epochMatches(_ epoch: String?) -> Bool {
        guard let store = config.epochStore else { return true }
        guard let epoch else { return false }
        return store.current == epoch
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
    }
}
