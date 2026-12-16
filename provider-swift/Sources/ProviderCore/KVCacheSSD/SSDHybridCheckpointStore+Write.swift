import Foundation
import MLXLMCommon

extension SSDHybridCheckpointStore {
    final class WriteJob: @unchecked Sendable {
        let source: CBv2CompleteCheckpointExport
        private var envelope: SSDHybridCheckpointEnvelope?
        private let hostReservation: ProcessHostBufferReservation?
        private let stats: SSDHybridCheckpointStatsBox
        let tag: Data
        let epoch: String?
        let repeated: Bool
        let authenticatedFile: SSDAuthenticatedFileIdentity?
        /// Bytes this job holds against the optional queued-byte cap; nil
        /// while the cap is off. Released exactly once when `settle` removes
        /// the job's `writing` entry.
        let queuedBytes: Int?
        private let settlement: PrefixCacheDonationSettlement
        private let lock = NSLock()
        private var completion: (@Sendable ([Int]) -> Void)?

        init(source: CBv2CompleteCheckpointExport, envelope: SSDHybridCheckpointEnvelope,
             tag: Data, epoch: String?, repeated: Bool, authenticatedFile: SSDAuthenticatedFileIdentity?,
             settlement: PrefixCacheDonationSettlement,
             hostReservation: ProcessHostBufferReservation?, stats: SSDHybridCheckpointStatsBox,
             queuedBytes: Int?, completion: @escaping @Sendable ([Int]) -> Void) {
            self.source = source
            self.envelope = envelope
            self.hostReservation = hostReservation
            self.stats = stats
            self.tag = tag
            self.epoch = epoch
            self.repeated = repeated
            self.authenticatedFile = authenticatedFile
            self.queuedBytes = queuedBytes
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
            if !pipeline.submit(job) {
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
        // An entry past its TTL, or a delta whose parent chain expired or was
        // evicted, cannot be reused; admit its replacement as a fresh write.
        if index.chain(tag16: short, now: config.nowSeconds(), ttlSeconds: config.ttlSeconds) == nil {
            // Demand gate first: a fleet-novel checkpoint is skipped before any
            // budget is charged (`SSDHybridCheckpointStore+DemandAdmission`).
            // The tag was recorded above, so a local second sighting qualifies.
            if let refusal = demand.refusal {
                return .refused(refusal)
            }
            // Novel writes use a 90% sub-budget, leaving capacity for known
            // repeat demand. Durable duplicates consume no write budget. The
            // writer rechecks after queueing, since this admission is advisory.
            let admissionBytes: Int
            if config.exactBudgetAdmission {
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
            if let refusal = Self.writeRefusal(
                rateLimiter.admission(bytes: admissionBytes, repeated: demand.repeated))
            {
                return .refused(refusal)
            }
        }
        var queuedBytes: Int?
        var refusalLimit: SSDCompleteWriteQueueRefusalLimit?
        let donorBytes: Int? = config.completeWriteQueueMaxBytes == nil ? nil
            : Self.fullDonorBytes(manifest: manifest, envelope: envelope)
        let refusal: PrefixCacheDonationOutcome? = lock.withLock {
            guard !closed else { return .cacheClosed }
            guard let cap = config.completeWriteQueueMaxBytes else {
                guard !writing.contains(short) else { return .alreadyQueued }
                guard writing.count < SSDPrefixCachePolicy.writeQueueMaxJobs else { return .writeQueueFull }
                writing.insert(short)
                return nil
            }
            guard !writing.contains(short) else { return .alreadyQueued }
            guard writing.count < SSDPrefixCachePolicy.writeQueueMaxJobs else {
                writeQueueCountRefusals += 1
                refusalLimit = .jobs
                return .writeQueueFull
            }
            let hostBytes: Int
            if let hostReservation {
                guard let value = Int(exactly: hostReservation.bytes) else {
                    writeQueueByteRefusals += 1
                    refusalLimit = .bytes
                    return .writeQueueFull
                }
                hostBytes = value
            } else {
                hostBytes = 0
            }
            guard let donorBytes else {
                writeQueueByteRefusals += 1
                refusalLimit = .bytes
                return .writeQueueFull
            }
            let (jobBytes, jobOverflow) = donorBytes.addingReportingOverflow(hostBytes)
            let (total, totalOverflow) = queuedWriteBytes.addingReportingOverflow(jobBytes)
            guard !jobOverflow, !totalOverflow, total <= cap else {
                writeQueueByteRefusals += 1
                refusalLimit = .bytes
                return .writeQueueFull
            }
            queuedWriteBytes = total
            peakQueuedWriteBytes = max(peakQueuedWriteBytes, total)
            queuedBytes = jobBytes
            writing.insert(short)
            return nil
        }
        if let refusalLimit {
            SSDWriteAdmissionMetrics.shared.recordCompleteWriteQueueRefusal(refusalLimit)
        }
        if let refusal { return .refused(refusal) }
        let epoch = config.epochStore?.current
        let alreadyAuthenticated = lock.withLock { () -> SSDAuthenticatedFileIdentity? in
            guard let requestID, let proof = authenticatedReceipts[requestID], proof.epoch == epoch else { return nil }
            return proof.files[short]
        }
        return .ready(WriteJob(
            source: source, envelope: envelope, tag: tag, epoch: epoch, repeated: demand.repeated,
            authenticatedFile: alreadyAuthenticated, settlement: settlement,
            hostReservation: hostReservation, stats: statsBox,
            queuedBytes: queuedBytes, completion: completion))
    }

    /// Full donor state charged against the optional queued-byte cap: every
    /// checkpoint tensor's logical bytes plus the stored manifest, even for a
    /// delta envelope that stores only part of the state on disk. Nil on
    /// integer overflow (a byte-cap refusal).
    private static func fullDonorBytes(
        manifest: CBv2CompleteCheckpointManifest, envelope: SSDHybridCheckpointEnvelope
    ) -> Int? {
        var sum = 0
        for tensor in manifest.tensors {
            let (next, overflow) = sum.addingReportingOverflow(tensor.byteCount)
            guard !overflow else { return nil }
            sum = next
        }
        let (total, overflow) = sum.addingReportingOverflow(envelope.manifestBytes.count)
        return overflow ? nil : total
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
                        backendLayout: config.backendLayout))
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
        let deviceActivity = kvBudget?.serviceBudget.beginUnboundedActivity()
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
            performWrite(job, access: access, result: &result)
        } catch {
            result.outcome = .cacheClosed
        }
        statsBox.update { $0.writeMilliseconds += Self.milliseconds(since: started) }
        // The helper has dropped metadata, plaintext, ciphertext and returned
        // native Data. finish then drops the queued envelope before host refund.
        settle(job, positions: result.positions, outcome: result.outcome)
    }

    private func performWrite(_ job: WriteJob, access: SSDCheckpointFileCoordinator.Access,
                              result: inout WriteResult) {
        guard let envelope = job.readEnvelope() else { result.outcome = .cacheClosed; return }
        let short = Data(job.tag.prefix(16))
        let url = SSDBlockStore.fileURL(root: config.root, tag16Hex: short.hexString)
        guard !isClosed, !Task.isCancelled else { result.outcome = .cacheClosed; return }
        guard hasSafeRoot else { result.outcome = .unsafeCacheRoot; return }
        guard epochMatches(job.epoch) else { result.outcome = .cacheEpochChanged; return }
        let metadata = envelope.metadata(
            tag: job.tag, identity: identity, createdAt: config.nowSeconds(), backendLayout: config.backendLayout)
        var authenticatingExistingFile = false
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
            } else if alreadyDurable {
                authenticatingExistingFile = true
                // A ready receipt must never rely on an advisory index entry.
                // Reauthenticate changed timestamps too: another legitimate
                // hit may have updated sliding recency since this stage.
                try validateDurableCheckpoint(job, at: url)
            } else {
                if let space = SSDPrefixCache.volumeSpace(at: config.root) {
                    let floor = SSDPrefixCachePolicy.lowDiskFloorBytes(volumeCapacityBytes: space.capacity)
                    guard space.free >= floor, space.free - floor >= envelope.plaintextBytes else {
                        result.outcome = .diskSpaceInsufficient; return
                    }
                }
                let budgetBytes = try SSDBlockStore.serializedByteCount(metadata: metadata)
                if let refusal = Self.writeRefusal(rateLimiter.consume(bytes: budgetBytes, repeated: job.repeated)) {
                    result.outcome = refusal; return
                }
                let written = try SSDBlockStore.writeStreaming(
                    to: url, metadata: metadata, kekKey: kekKey,
                    maximumChunkBytes: CBv2CompleteCheckpointManifest.maximumSegmentBytes,
                    strictFsync: config.strictFsync,
                    chunk: { index in
                        try self.checkWrite(job)
                        if index == 0 { return envelope.manifestBytes }
                        let segment = envelope.segments[index - 1]
                        self.statsBox.update { $0.maximumSegmentBytes = max($0.maximumSegmentBytes, segment.bytes) }
                        let offset = envelope.completeOffset(of: segment)
                        return try SSDHybridCheckpointEnvelope.storedSegment(
                            try job.source.readSegment(
                                tensorIndex: segment.tensor, byteOffset: offset, maximumBytes: segment.bytes),
                            manifest: job.source.manifest, tensor: segment.tensor, offset: offset)
                    })
                lock.withLock { beforeWriteIndexForTesting }?(url, false)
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
                let indexed = removalLock.withLock {
                    guard SSDBlockStore.indexedBlockFileStatus(at: url, under: config.root) == .regular else {
                        return false
                    }
                    index.insert(tag16: short, fileBytes: written, lastAccess: config.nowSeconds(),
                                 parent: envelope.parent?.tag16)
                    return true
                }
                guard indexed else { result.outcome = .cacheEntryEvicted; return }
                // Keep parents as recent as their children; a fixed TTL keeps
                // each file's write time, and a child outliving its parent
                // is never a candidate.
                if config.ttlMode.refreshesOnHit {
                    index.touch(tags16: index.chain(tag16: short)?.tags ?? [], now: config.nowSeconds())
                }
                statsBox.update { $0.filesWritten += 1; $0.bytesWritten += written }
                if envelope.parent != nil { statsBox.update { $0.deltaFilesWritten += 1 } }
            }
            if alreadyDurable { lock.withLock { beforeWriteIndexForTesting }?(url, true) }
            // The durable file and its index entry now form one committed
            // entry. Retirement may remove both, including this new victim.
            access.release()
            config.maintainWholeRoot()
            _ = diskBudget.enforce(budgetBytes: config.diskBudgetBytes())
            let durable = index.contains(tag16: short)
                && SSDBlockStore.indexedBlockFileStatus(at: url, under: config.root) == .regular
            if !isClosed, epochMatches(job.epoch), durable {
                result.positions = [job.source.manifest.position]
                result.outcome = alreadyDurable ? .alreadyDurable : .donated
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

    func settle(_ job: WriteJob, positions: [Int], outcome: PrefixCacheDonationOutcome = .cacheClosed) {
        let releasedBytes: Int? = lock.withLock { () -> Int? in
            guard writing.remove(Data(job.tag.prefix(16))) != nil else { return nil }
            return job.queuedBytes
        }
        if positions.isEmpty { statsBox.update { $0.writesDropped += 1 } }
        // The engine owns the later post-release ready notification. It must
        // first release the donor's backend and checkpoint aliases.
        job.finish(positions, outcome: outcome)
        // Release the queued-byte charge only after the donor and its host
        // reservation are closed, so a new donation cannot spend those bytes
        // while the old donor still holds its export buffers.
        if let releasedBytes {
            lock.withLock { queuedWriteBytes = max(0, queuedWriteBytes - releasedBytes) }
        }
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
