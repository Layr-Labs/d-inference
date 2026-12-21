// Copyright © 2026 Eigen Labs.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Counters from one pinned-directory recovery scan. The parent Foundation
/// scan path never populates them.
struct SSDRecoveryPinnedScanStats: Codable, Equatable, Sendable {
    var fanoutsEnumerated = 0
    var filesInspected = 0
    var filesIndexed = 0
    var corruptFilesRemoved = 0
    var expiredFilesRemoved = 0
    var staleTempsSwept = 0
}

enum SSDRecoveryPinnedScanCompletion: Sendable {
    case completed(SSDRecoveryPinnedScanStats)
    case failed(SSDRecoveryPinnedScanStats)
    case closed(SSDRecoveryPinnedScanStats)

    var stats: SSDRecoveryPinnedScanStats {
        switch self {
        case .completed(let stats), .failed(let stats), .closed(let stats):
            return stats
        }
    }
}

#if canImport(Darwin)
/// Recovery I/O for one model root: open and validate the root once, then
/// enumerate both the orphan-temp sweep and the header index scan through
/// descriptor-relative `readdir`/`fstatat`/`openat` calls with no pathname
/// re-walk per entry. Every directory and file access keeps the parent's
/// no-follow, regular-file, volume-validation, coordinator-lease, TTL, corrupt
/// drop, delta-parent-pairing and cumulative header-budget semantics. The
/// switch defaults ON (`=0` restores the parent scan untouched).
struct SSDRecoveryPinnedScanner {
    let root: URL
    let modelAggregateHash: String
    let layoutEpoch: String
    let blockSize: Int
    let ttlSeconds: Int64
    let nowSeconds: Int64
    let sweepNowSeconds: Int64
    let lookupKeys: SSDLookupKeys
    let index: SSDBlockIndex
    let fileCoordinator: SSDCheckpointFileCoordinator
    let isClosed: () -> Bool
    let removeCorrupt: (Data) -> Void
    let removeExpired: (Data) -> Void
    /// Header bytes the whole scan may read before it fails, as the parent
    /// scan charges them (`SSDBlockStore.defaultMaximumScanHeaderBytes`).
    var maximumScanHeaderBytes = SSDBlockStore.defaultMaximumScanHeaderBytes

    private enum FileAction { case next, failed, closed }
    private enum FanoutAction { case finished, failed, closed }

    func scan() -> SSDRecoveryPinnedScanCompletion {
        var stats = SSDRecoveryPinnedScanStats()
        // The parent scan sweeps stale temp files before listing fanouts. A
        // sweep failure removes nothing and never fails the scan.
        stats.staleTempsSwept = sweepStaleTemps()
        let modelFD: Int32
        do { modelFD = try SSDNoFollowIO.openDirectoryChain(root) }
        catch { return .failed(stats) }
        defer { Darwin.close(modelFD) }
        guard let rootNames = Self.directoryEntryNames(fd: modelFD) else {
            return .failed(stats)
        }
        var commitments: [String: Data] = [:]
        var parents: [Data: String] = [:]
        var remainingHeaderBytes = maximumScanHeaderBytes
        let expectedLayoutEpoch = layoutEpoch
        for fanoutName in rootNames where SSDBlockStore.isLowerHex(fanoutName, count: 2) {
            let fanoutURL = root.appendingPathComponent(fanoutName, isDirectory: true)
            switch scanFanout(
                modelFD: modelFD, fanoutName: fanoutName, fanoutURL: fanoutURL,
                expectedLayoutEpoch: expectedLayoutEpoch, stats: &stats,
                remainingHeaderBytes: &remainingHeaderBytes,
                commitments: &commitments, parents: &parents)
            {
            case .finished: continue
            case .failed: return .failed(stats)
            case .closed: return .closed(stats)
            }
        }
        // An unpaired delta stays unusable and ages out like any untouched file.
        for (tag, commitment) in parents {
            commitments[commitment].map { index.setParent(tag16: tag, parent: $0) }
        }
        return .completed(stats)
    }

    private func scanFanout(
        modelFD: Int32, fanoutName: String, fanoutURL: URL, expectedLayoutEpoch: String,
        stats: inout SSDRecoveryPinnedScanStats, remainingHeaderBytes: inout Int,
        commitments: inout [String: Data], parents: inout [Data: String]
    ) -> FanoutAction {
        let fanoutFD = fanoutName.withCString {
            openat(modelFD, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fanoutFD >= 0 else { return .failed }
        defer { Darwin.close(fanoutFD) }
        do { try CacheStorage.validateOpenedDirectory(fanoutFD, at: fanoutURL) }
        catch { return .failed }
        guard let fileNames = Self.directoryEntryNames(fd: fanoutFD) else {
            return .failed
        }
        stats.fanoutsEnumerated += 1
        for fileName in fileNames {
            guard URL(fileURLWithPath: fileName).pathExtension == SSDBlockStore.fileExtension
            else { continue }
            if isClosed() { return .closed }
            let fileURL = fanoutURL.appendingPathComponent(fileName)
            // Scan inserts must obey the same file/index commit boundary.
            guard let access = fileCoordinator.tryAcquire(to: fileURL) else { continue }
            stats.filesInspected += 1
            let action = process(
                fileName: fileName, fanoutName: fanoutName, fanoutFD: fanoutFD,
                expectedLayoutEpoch: expectedLayoutEpoch, stats: &stats,
                remainingHeaderBytes: &remainingHeaderBytes,
                commitments: &commitments, parents: &parents)
            access.release()
            switch action {
            case .next: continue
            case .failed: return .failed
            case .closed: return .closed
            }
        }
        return .finished
    }

    private func process(
        fileName: String, fanoutName: String, fanoutFD: Int32, expectedLayoutEpoch: String,
        stats: inout SSDRecoveryPinnedScanStats, remainingHeaderBytes: inout Int,
        commitments: inout [String: Data], parents: inout [Data: String]
    ) -> FileAction {
        let stem = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        guard SSDBlockStore.isLowerHex(stem, count: 32), stem.hasPrefix(fanoutName),
            let tag = SSDPrefixCache.hexDecode(stem)
        else { return .failed }
        if isClosed() { return .closed }
        var info = stat()
        let statResult = fileName.withCString {
            fstatat(fanoutFD, $0, &info, AT_SYMLINK_NOFOLLOW)
        }
        guard statResult == 0 else {
            stats.corruptFilesRemoved += 1
            removeCorrupt(tag)
            return .next
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK { return .failed }
        guard type == S_IFREG else {
            stats.corruptFilesRemoved += 1
            removeCorrupt(tag)
            return .next
        }
        let fd = fileName.withCString {
            openat(fanoutFD, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else {
            stats.corruptFilesRemoved += 1
            removeCorrupt(tag)
            return .next
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else {
            stats.corruptFilesRemoved += 1
            removeCorrupt(tag)
            return .next
        }
        var remaining = remainingHeaderBytes
        let parsed: SSDBlockStore.ParsedHeader?
        do {
            parsed = try SSDBlockStore.readHeader(
                from: handle, maximumMetadataBytes: SSDBlockStore.defaultMaximumMetadataBytes,
                maximumWrappedDEKBytes: SSDBlockStore.exactWrappedDEKBytes,
                beforeRead: { count in
                    guard count <= remaining else {
                        throw SSDBlockStoreError.sizeOverflow("startup scan header budget exceeded")
                    }
                    remaining -= count
                })
        } catch SSDBlockStoreError.sizeOverflow {
            // The caller discards the partial index of a failed scan.
            return .failed
        } catch {
            parsed = nil
        }
        remainingHeaderBytes = remaining
        guard let header = parsed,
            case let metadata = header.metadata,
            let fullTag = SSDPrefixCache.hexDecode(metadata.lookupTag),
            metadata.weightHash == modelAggregateHash,
            metadata.layoutEpoch == expectedLayoutEpoch,
            metadata.blockSize == blockSize,
            metadata.lookupTag.hasPrefix(tag.hexString),
            opened.st_size >= 0
        else {
            stats.corruptFilesRemoved += 1
            removeCorrupt(tag)
            return .next
        }
        let size = Int(opened.st_size)
        let lastAccess = Int64(opened.st_mtimespec.tv_sec)
        guard nowSeconds - lastAccess < ttlSeconds else {
            stats.expiredFilesRemoved += 1
            removeExpired(tag)
            return .next
        }
        index.insert(tag16: tag, fileBytes: size, lastAccess: lastAccess,
                     parent: metadata.parentCommitment.map { _ in Data() })
        stats.filesIndexed += 1
        commitments[lookupKeys.checkpointParentCommitmentHex(
            parentTag: fullTag, parentFileIV: header.fileIV)] = tag
        parents[tag] = metadata.parentCommitment
        return .next
    }

    private func sweepStaleTemps() -> Int {
        guard SSDBlockStore.isSafeMaintenanceRoot(root),
            SSDBlockStore.isLowerHex(root.lastPathComponent, count: 12),
            let modelFD = try? SSDNoFollowIO.openDirectoryChain(root)
        else { return 0 }
        defer { Darwin.close(modelFD) }
        guard let rootNames = Self.directoryEntryNames(fd: modelFD) else { return 0 }
        var removed = 0
        for fanoutName in rootNames where SSDBlockStore.isLowerHex(fanoutName, count: 2) {
            let fanoutURL = root.appendingPathComponent(fanoutName, isDirectory: true)
            let fanoutFD = fanoutName.withCString {
                openat(modelFD, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            }
            guard fanoutFD >= 0 else { continue }
            guard let names = Self.directoryEntryNames(fd: fanoutFD) else {
                Darwin.close(fanoutFD)
                continue
            }
            for name in names where SSDBlockStore.isOwnedTempFileName(name, fanout: fanoutName) {
                var info = stat()
                guard name.withCString({
                    fstatat(fanoutFD, $0, &info, AT_SYMLINK_NOFOLLOW)
                }) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                    SSDBlockStore.isStaleTempFile(
                        modifiedAt: Int64(info.st_mtimespec.tv_sec), nowSeconds: sweepNowSeconds)
                else { continue }
                if SSDBlockStore.removeItemIfSafe(
                    at: fanoutURL.appendingPathComponent(name), under: root)
                {
                    removed += 1
                }
            }
            Darwin.close(fanoutFD)
        }
        return removed
    }

    /// Hidden entries are skipped, matching `contentsOfDirectory(...,
    /// options: [.skipsHiddenFiles])`.
    private static func directoryEntryNames(fd: Int32) -> [String]? {
        let streamFD = dup(fd)
        guard streamFD >= 0 else { return nil }
        guard let directory = fdopendir(streamFD) else {
            Darwin.close(streamFD)
            return nil
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                return errno == 0 ? names : nil
            }
            guard let name = withUnsafeBytes(of: entry.pointee.d_name, { bytes in
                String(validatingCString: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }) else { continue }
            if name == "." || name == ".." || name.hasPrefix(".") { continue }
            names.append(name)
        }
    }
}
#endif
