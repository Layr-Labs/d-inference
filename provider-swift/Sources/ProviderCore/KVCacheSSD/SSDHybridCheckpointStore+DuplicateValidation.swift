import Foundation
import MLXLMCommon

extension SSDHybridCheckpointStore {
    /// Concurrent prefills can reach the same prefix boundary using different
    /// chunk sizes. Keep the first complete checkpoint, including its original
    /// execution geometry; never compare its envelope to the donor's or combine
    /// tensors from the two executions.
    func validateDurableCheckpoint(_ job: WriteJob, at url: URL) throws {
        let incoming = job.source.manifest
        var metadata: SSDBlockMetadata?
        var storedEnvelope: SSDHybridCheckpointEnvelope?
        var authenticatedFile: SSDAuthenticatedFileIdentity?
        var isDelta = false
        let cachesIdentity = config.duplicateIdentityCache
        let onAuthenticatedFile: ((SSDAuthenticatedFileIdentity) -> Void)? =
            cachesIdentity ? { authenticatedFile = $0 } : nil
        statsBox.update { $0.filesRead += 1 }
        try SSDBlockStore.readStreaming(
            from: url, kekKey: kekKey,
            maximumChunkBytes: CBv2CompleteCheckpointManifest.maximumSegmentBytes,
            maximumPlaintextBytes: config.maxReadBytes,
            maximumMetadataBytes: 1 << 20, maximumWrappedDEKBytes: 60, requireEOF: true,
            checkCancellation: { try self.checkWrite(job) },
            onBytesRead: { count in
                self.statsBox.update { $0.bytesRead += count; $0.donationReadBytes += count }
            }, onAuthenticatedFile: onAuthenticatedFile,
            validateMetadata: { header in
                guard header.lookupTag == job.tag.hexString,
                    header.weightHash == self.identity.modelAggregateHash,
                    header.layoutEpoch == SSDHybridCheckpointEnvelope.layoutEpoch(
                        identity: self.identity, backendLayout: self.config.backendLayout),
                    header.blockSize == PrefixCachePolicy.blockSize,
                    let firstSize = header.chunkPlaintextSizes.first,
                    firstSize > 0, firstSize <= CBv2CompleteCheckpointManifest.maximumEncodedBytes
                else { throw CBv2CompleteCheckpointError.incompatibleCheckpoint }
                metadata = header
            }, consumeChunk: { index, bytes in
                if index == 0 {
                    let stored = try SSDHybridCheckpointEnvelope.decodeManifest(
                        bytes, promptTokens: incoming.prefixTokens, lookupKeys: self.lookupKeys)
                    guard stored.identity == incoming.identity,
                        stored.backendLayout == incoming.backendLayout,
                        stored.position == incoming.position,
                        stored.prefixTokens == incoming.prefixTokens,
                        stored.cacheSalt == incoming.cacheSalt,
                        stored.assistantCodecID == incoming.assistantCodecID,
                        stored.tensors == incoming.tensors,
                        stored.attentionLayers == incoming.attentionLayers,
                        let metadata,
                        metadata.parentCommitment == nil
                            || self.index.chain(tag16: Data(job.tag.prefix(16)),
                                                now: self.config.nowSeconds(),
                                                ttlSeconds: self.config.ttlSeconds) != nil
                    else { throw CBv2CompleteCheckpointError.incompatibleCheckpoint }
                    // A delta's chunk sizes are authenticated metadata; its chain resolved above.
                    if metadata.parentCommitment != nil { return isDelta = true }
                    let envelope = try SSDHybridCheckpointEnvelope(
                        manifest: stored, lookupKeys: self.lookupKeys, maximumPlaintextBytes: self.config.maxReadBytes)
                    guard bytes == envelope.manifestBytes,
                        envelope.matches(metadata, tag: job.tag, identity: self.identity,
                                         backendLayout: self.config.backendLayout)
                    else { throw CBv2CompleteCheckpointError.incompatibleCheckpoint }
                    storedEnvelope = envelope
                } else if !isDelta {
                    guard let storedEnvelope,
                        storedEnvelope.segments.indices.contains(index - 1),
                        bytes.count == storedEnvelope.segments[index - 1].bytes
                    else { throw CBv2CompleteCheckpointError.invalidSegment }
                }
            })
        // readStreaming authenticates every declared segment and requires EOF;
        // an authenticated manifest alone is not durable checkpoint evidence.
        guard storedEnvelope != nil || isDelta else { throw CBv2CompleteCheckpointError.incompleteTransfer }
        try checkWrite(job)
        if cachesIdentity, let authenticatedFile {
            let tag16 = Data(job.tag.prefix(16))
            if isDelta {
                // A delta is cacheable only with the parent chain that was
                // present at authentication; a chain removed during the read
                // must not become a chainless cached entry.
                if let parentChain = index.chain(tag16: tag16)?.tags {
                    recordValidatedDurableFile(
                        tag16: tag16, identity: authenticatedFile, epoch: job.epoch,
                        isDelta: true, parentChain: parentChain)
                }
            } else {
                recordValidatedDurableFile(
                    tag16: tag16, identity: authenticatedFile, epoch: job.epoch,
                    isDelta: false, parentChain: nil)
            }
        }
    }

    /// A file whose full authentication succeeded since its last change: a
    /// matching metadata-only identity proof answers a later un-staged
    /// duplicate without decrypting it again. Read attribution never populates
    /// this cache; only `validateDurableCheckpoint` does.
    func validatedDurableFile(tag16: Data, epoch: String?, now: Int64) -> SSDAuthenticatedFileIdentity? {
        guard config.duplicateIdentityCache else { return nil }
        let cached = lock.withLock { validatedDurableFiles[tag16] }
        guard let cached, cached.epoch == epoch else { return nil }
        if cached.isDelta {
            guard let parentChain = cached.parentChain,
                let fresh = index.chain(tag16: tag16, now: now, ttlSeconds: config.ttlSeconds)?.tags,
                fresh == parentChain
            else { return nil }
        }
        return cached.identity
    }

    func recordValidatedDurableFile(
        tag16: Data, identity: SSDAuthenticatedFileIdentity, epoch: String?, isDelta: Bool,
        parentChain: [Data]?
    ) {
        guard config.duplicateIdentityCache, !isDelta || parentChain != nil else { return }
        let epochIsCurrent = epochMatches(epoch)
        lock.withLock {
            guard !closed, epochIsCurrent else { return }
            if validatedDurableFiles.count >= Self.maximumValidatedDurableFiles,
                validatedDurableFiles[tag16] == nil,
                let oldest = validatedDurableFiles.keys.first
            {
                validatedDurableFiles.removeValue(forKey: oldest)
            }
            validatedDurableFiles[tag16] = ValidatedDurableFile(
                epoch: epoch, identity: identity, isDelta: isDelta, parentChain: parentChain)
        }
    }

    func forgetValidatedDurableFile(tag16: Data) {
        guard config.duplicateIdentityCache else { return }
        lock.withLock { _ = validatedDurableFiles.removeValue(forKey: tag16) }
    }

    func forgetAllValidatedDurableFiles() {
        guard config.duplicateIdentityCache else { return }
        lock.withLock { validatedDurableFiles.removeAll() }
    }

    static let maximumValidatedDurableFiles = 128
}
