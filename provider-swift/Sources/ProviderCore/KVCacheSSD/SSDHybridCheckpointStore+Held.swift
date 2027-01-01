// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// New checkpoints wait in memory (`SSDHeldFiles`) instead of going to disk.
extension SSDHybridCheckpointStore: SSDHeldFileOwner {
    /// Whether this checkpoint may wait in memory. It then needs no write
    /// budget and no disk space.
    func mayHold(bytes: Int, speculative: Bool) -> Bool {
        !speculative && config.heldFiles?.accepts(bytes: bytes, ledger: kvBudget) == true
    }

    /// Produces the file's bytes in memory; nil when there is no room.
    func hold(_ job: WriteJob, envelope: SSDHybridCheckpointEnvelope, metadata: SSDBlockMetadata, url: URL) throws -> Int? {
        guard let held = config.heldFiles, !job.speculative,
            let room = held.makeRoom(
                bytes: try SSDBlockStore.serializedByteCount(metadata: metadata), now: config.nowSeconds(), ledger: kvBudget)
        else { return nil }
        let encoded: (pieces: [Data], memory: SSDHeldMemory)
        do {
            encoded = try SSDBlockStore.encodePieces(
                metadata: metadata, kekKey: kekKey,
                maximumChunkBytes: CBv2CompleteCheckpointManifest.maximumSegmentBytes,
                elementBytes: { Self.elementBytes(job: job, envelope: envelope, chunk: $0) },
                chunk: { try storedChunk(job: job, envelope: envelope, index: $0) })
        } catch {
            held.cancel(room)
            throw error
        }
        let file = held.insert(
            encoded.pieces, memory: encoded.memory, url: url, tag16: Data(job.tag.prefix(16)), now: config.nowSeconds(),
            ttlSeconds: config.ttlSeconds, priority: job.priority, continues: job.continues, owner: self, room: room,
            ledger: kvBudget)
        if let parent = envelope.parent {
            held.touch((index.chain(tag16: parent.tag16)?.tags ?? [parent.tag16]).map(fileURL), now: config.nowSeconds())
        }
        return file.bytes
    }

    /// A file somebody read, or one to be continued, is worth its write, though
    /// for mere room only while that is recent; anything else is let go. A file
    /// in use stays, and so does one whose write the limit cut off.
    func settleHeldFile(_ held: SSDHeldFiles.Held, closing: Bool, until end: ContinuousClock.Instant?) {
        guard let access = fileCoordinator.tryAcquire(to: held.url) else { return }
        defer { access.release() }
        if closing ? held.outlivesMemory : held.isWanted(now: config.nowSeconds()), !isClosed, hasSafeRoot,
            persistHeldFile(held, until: end) {
            config.heldFiles?.remove(held.url, ifHolding: held.file, as: .persisted)
            return
        }
        if let end, ContinuousClock.now >= end { return }
        removalLock.withLock {
            guard config.heldFiles?.remove(held.url, ifHolding: held.file) == true else { return }
            _ = index.remove(tag16: held.tag16)
        }
    }

    func forgetHeldFile(tag16: Data) { forgetMissing(tag16) }

    /// An unload keeps what was used or will be continued; a reload in this
    /// process finds it on disk. `close` lets go of whatever still waits.
    func settleHeldFiles() async {
        guard let held = config.heldFiles, !isClosed else { return }
        await Task.detached(priority: .userInitiated) { [self] in
            held.settleWanted(owner: self, within: SSDHeldFilesPolicy.settleLimit)
        }.value
    }

    /// The held bytes are the file; nothing is encoded or read from the engine.
    /// It goes past macOS's file cache in parts (`SSDHeldMemory.writeDirectly`),
    /// so its memory is only given back once the disk has the file, and `end`
    /// stops one of several GB on a slow disk soon; its temporary file is removed.
    private func persistHeldFile(_ held: SSDHeldFiles.Held, until end: ContinuousClock.Instant?) -> Bool {
        if let space = SSDPrefixCache.volumeSpace(at: config.root) {
            let floor = SSDPrefixCachePolicy.lowDiskFloorBytes(volumeCapacityBytes: space.capacity)
            guard space.free >= floor, space.free - floor >= held.file.bytes else { return false }
        }
        guard rateLimiter.consume(bytes: held.file.bytes, repeated: true, priority: .proven) == .accepted,
            let written = try? SSDNoFollowIO.writeAtomically(to: held.url, strictFsync: config.strictFsync, writer: { handle in
                let start = ContinuousClock.now
                defer {
                    let bytes = Int(lseek(handle.fileDescriptor, 0, SEEK_END))
                    config.heldFiles?.recordWrite(bytes: max(0, bytes), took: start.duration(to: .now))
                }
                #if DEBUG
                let before = beforeWriteChunkForTesting
                #else
                let before: ((Int) -> Void)? = nil
                #endif
                guard let memory = held.file.memory else { throw CocoaError(.fileWriteUnknown) }
                try memory.writeDirectly(to: handle.fileDescriptor, until: end, beforePart: before)
            })
        else { return false }
        statsBox.update { $0.filesWritten += 1; $0.bytesWritten += written }
        return true
    }

    static func elementBytes(job: WriteJob, envelope: SSDHybridCheckpointEnvelope, chunk index: Int) -> Int {
        guard index > 0 else { return 1 }
        switch job.source.manifest.tensors[envelope.segments[index - 1].tensor].dtype {
        case .bfloat16, .float16: return 2
        case .float32, .int32: return 4
        default: return 1
        }
    }

    /// Chunk `index` of the file: the manifest, then one tensor segment each.
    func storedChunk(job: WriteJob, envelope: SSDHybridCheckpointEnvelope, index: Int) throws -> Data {
        #if DEBUG
        beforeWriteChunkForTesting?(index)
        #endif
        try checkWrite(job)
        if index == 0 { return envelope.manifestBytes }
        let segment = envelope.segments[index - 1]
        statsBox.update { $0.maximumSegmentBytes = max($0.maximumSegmentBytes, segment.bytes) }
        let offset = envelope.completeOffset(of: segment)
        return try SSDHybridCheckpointEnvelope.storedSegment(
            try job.source.readSegment(tensorIndex: segment.tensor, byteOffset: offset, maximumBytes: segment.bytes),
            manifest: job.source.manifest, tensor: segment.tensor, offset: offset,
            fast: config.fastCheckpointCodec)
    }
}
