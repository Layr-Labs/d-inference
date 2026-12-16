import Foundation
#if canImport(os)
import os
#endif

/// Durable, random generation for one model's reusable SSD cache. The record is
/// descriptor-read/written without following links; binding drift wipes DBK3
/// blocks before a new epoch can be advertised.
final class SSDCacheEpochStore: @unchecked Sendable {
    private final class EpochLedger: @unchecked Sendable {
        private let lock = NSLock()
        private var epochByRoot: [String: String] = [:]

        func publish(root: String, epoch: String?) {
            lock.withLock {
                epochByRoot[root] = epoch
            }
        }

        func current(root: String) -> String? {
            lock.withLock { epochByRoot[root] }
        }

        /// Clears only the generation the caller owned; a concurrent
        /// initialization/rotation publishing a newer epoch is never clobbered.
        func clearIfCurrent(root: String, epoch: String) {
            lock.withLock {
                if epochByRoot[root] == epoch { epochByRoot[root] = nil }
            }
        }
    }

    struct Binding: Codable, Equatable, Sendable {
        let modelId: String
        let modelAggregateHash: String
        let promptContractId: String
        let blockHashVersion: String
        let blockSize: Int
        let layoutEpoch: String
        let keyFingerprint: String
    }

    private struct Record: Codable {
        let schema: String
        let epoch: String
        let binding: Binding
        let nextSequence: UInt64
    }

    private struct ReadResult {
        let exists: Bool
        let record: Record?
    }

    private static let fileName = "cache-epoch.json"
    private static let schema = "darkbloom.cache-epoch.v1"
    private static let invalidatingSchema = "darkbloom.cache-epoch.invalidating.v1"
    private static let maxRecordBytes = 64 * 1024
    private static let epochs = EpochLedger()
    private static let recordLock = NSLock()
    #if canImport(os)
    private static let logger = Logger(
        subsystem: BuildEnvironment.current.logSubsystem, category: "ssd_cache_epoch_store")
    #endif

    private let lock = NSLock()
    private let root: URL
    private let rootKey: String
    private let binding: Binding
    private var epoch: String?
    /// Logs once per run of consecutive read failures; a budget pass retries
    /// per victim. Guarded by `lock`.
    private var loggedRecordReadFailure = false

    init(root: URL, binding: Binding) throws {
        self.root = root
        self.rootKey = Self.canonicalRootKey(root)
        self.binding = binding
        let url = root.appendingPathComponent(Self.fileName)
        let rootKey = self.rootKey
        let selectedEpoch = try Self.recordLock.withLock {
            let existing = try Self.readRecord(at: url)
            if let record = existing.record,
                record.schema == Self.schema,
                record.binding == binding,
                Self.validEpoch(record.epoch),
                record.nextSequence > 0,
                record.nextSequence < UInt64.max
            {
                Self.epochs.publish(root: rootKey, epoch: record.epoch)
                return record.epoch
            }

            if existing.exists {
                // Persist and publish invalidation before deleting any block.
                // Keeping the previous binding in this intermediate record
                // makes a crash during the wipe retry the destructive rebuild
                // on the next initialization.
                if let record = existing.record {
                    let invalidatingEpoch = Self.newEpoch()
                    try Self.write(
                        record: Record(
                            schema: Self.invalidatingSchema,
                            epoch: invalidatingEpoch,
                            binding: record.binding,
                            nextSequence: 1),
                        to: url)
                    Self.epochs.publish(root: rootKey, epoch: invalidatingEpoch)
                } else {
                    Self.epochs.publish(root: rootKey, epoch: nil)
                }
                try Self.removeAllBlockFiles(under: root)
            } else {
                // A concurrently removed metadata record cannot leave an
                // in-process owner advertising its now-unverifiable epoch.
                Self.epochs.publish(root: rootKey, epoch: nil)
            }

            let fresh = Self.newEpoch()
            try Self.write(
                record: Record(
                    schema: Self.schema,
                    epoch: fresh,
                    binding: binding,
                    nextSequence: 1),
                to: url)
            Self.epochs.publish(root: rootKey, epoch: fresh)
            return fresh
        }
        self.epoch = selectedEpoch
    }

    var current: String? {
        guard let ownedEpoch = lock.withLock({ epoch }),
            Self.epochs.current(root: rootKey) == ownedEpoch
        else { return nil }
        return ownedEpoch
    }

    private enum SequenceIssue {
        case issued(UInt64)
        case transientFailure
        case refuted
    }

    func takeNextSequence(expectedEpoch: String) -> UInt64? {
        guard let ownedEpoch = lock.withLock({ epoch }),
            ownedEpoch == expectedEpoch,
            current == ownedEpoch
        else { return nil }
        let issue: SequenceIssue = Self.recordLock.withLock {
            let url = root.appendingPathComponent(Self.fileName)
            let existing: ReadResult
            do {
                existing = try Self.readRecord(at: url)
            } catch SSDBlockStoreError.ioFailure {
                // The path was observed non-regular/unsafe or the record was
                // oversized, so its content cannot be trusted.
                return .refuted
            } catch {
                // A failed status/open/read says nothing about record content.
                // Keep ownership, refuse this sequence, and retry next receipt.
                return .transientFailure
            }
            guard let record = existing.record,
                record.schema == Self.schema,
                record.epoch == ownedEpoch,
                record.binding == binding,
                record.nextSequence > 0,
                record.nextSequence < UInt64.max
            else {
                // A record that was read and is missing, unparseable, or names
                // another schema/epoch/binding/sequence refutes ownership.
                // Disown so the capability withdraws instead of silently
                // dropping every receipt under an unverifiable epoch.
                return .refuted
            }
            do {
                try Self.write(
                    record: Record(
                        schema: record.schema,
                        epoch: record.epoch,
                        binding: record.binding,
                        nextSequence: record.nextSequence + 1),
                    to: url)
                return .issued(record.nextSequence)
            } catch {
                return .transientFailure
            }
        }
        switch issue {
        case .issued(let sequence):
            return sequence
        case .transientFailure:
            return nil
        case .refuted:
            lock.withLock {
                guard epoch == ownedEpoch else { return }
                epoch = nil
                // A rotation or fresh initialization may have published a
                // newer epoch after this read; clear only our own generation
                // atomically so it is never clobbered.
                Self.epochs.clearIfCurrent(root: rootKey, epoch: ownedEpoch)
            }
            return nil
        }
    }

    /// Explicit full clear: mint a new generation so the coordinator discards
    /// every holder it recorded under the old one. Per-file removals (budget
    /// eviction, TTL expiry, corrupt-file drops) must NOT rotate: the
    /// surviving files stay readable and the coordinator reconciles a removed
    /// one through an ordinary lookup miss (`miss_invalidation`). A
    /// persistence failure disables v2 advertisement instead of exposing an
    /// unpersisted generation.
    @discardableResult
    func rotate() -> String? {
        guard performOwnedDestructiveChange({}) != nil else { return nil }
        return current
    }

    /// Known-entry capacity/TTL retirement does not change the identity of
    /// surviving authenticated state. Serialize with binding replacement and
    /// destructive maintenance, but keep the epoch and sequence monotonic.
    /// Holders are advisory: deleted entries fail authenticated lookup and their
    /// hints are removed by miss invalidation or bounded coordinator TTL.
    func performOwnedRetirement<T>(_ body: () -> T) -> T? {
        lock.withLock {
            guard let ownedEpoch = epoch,
                Self.epochs.current(root: rootKey) == ownedEpoch else { return nil }
            return Self.recordLock.withLock {
                guard ownedRecordStillCurrentLocked(epoch: ownedEpoch) else { return nil }
                return body()
            }
        }
    }

    /// Serializes epoch replacement, destructive I/O, and publication for an
    /// active cache. Constructors and unloaded-root maintenance share the same
    /// record lock, while the in-process ledger is unavailable during `body`
    /// so no receipt or sequence can be issued under either generation while
    /// the whole root is being rebuilt. Only whole-root clears use this.
    func performOwnedDestructiveChange<T>(_ body: () -> T) -> T? {
        lock.withLock {
            guard let ownedEpoch = epoch,
                Self.epochs.current(root: rootKey) == ownedEpoch
            else {
                epoch = nil
                return nil
            }
            let fresh = Self.newEpoch()
            return Self.recordLock.withLock {
                guard ownedRecordStillCurrentLocked(epoch: ownedEpoch) else { return nil }
                do {
                    let url = root.appendingPathComponent(Self.fileName)
                    try Self.write(
                        record: Record(
                            schema: Self.schema,
                            epoch: fresh,
                            binding: binding,
                            nextSequence: 1),
                        to: url)
                    epoch = fresh
                    Self.epochs.publish(root: rootKey, epoch: nil)
                    let result = body()
                    Self.epochs.publish(root: rootKey, epoch: fresh)
                    return result
                } catch {
                    epoch = nil
                    Self.epochs.publish(root: rootKey, epoch: nil)
                    return nil
                }
            }
        }
    }

    /// Rereads the durable record before an owned operation. A record that was
    /// read and is missing, unparseable, or names another schema, epoch or
    /// binding refutes ownership and disowns this instance. A read that fails
    /// (I/O error, busy or temporarily unopenable parent/file) says nothing
    /// about the record, so the operation is refused and ownership is kept;
    /// the next owned operation rereads. Caller holds `lock`, then `recordLock`.
    private func ownedRecordStillCurrentLocked(epoch ownedEpoch: String) -> Bool {
        let existing: ReadResult
        do {
            existing = try Self.readRecord(at: root.appendingPathComponent(Self.fileName))
        } catch SSDBlockStoreError.ioFailure {
            // A successfully observed non-regular/unsafe path or an oversized
            // record refutes ownership. Failed parent opens and status probes
            // carry typed POSIX failures and take the retryable branch below.
            epoch = nil
            Self.epochs.clearIfCurrent(root: rootKey, epoch: ownedEpoch)
            return false
        } catch {
            // The open or read itself failed, so the record was not read.
            if !loggedRecordReadFailure {
                loggedRecordReadFailure = true
                #if canImport(os)
                Self.logger.warning(
                    "ssd cache epoch (\(self.binding.modelId, privacy: .public)): epoch record read failed (\(String(describing: error), privacy: .public)) — owned operation refused, epoch kept until the next reread")
                #endif
            }
            return false
        }
        loggedRecordReadFailure = false
        guard let record = existing.record,
            record.schema == Self.schema,
            record.epoch == ownedEpoch,
            record.binding == binding,
            record.nextSequence > 0,
            record.nextSequence < UInt64.max
        else {
            epoch = nil
            Self.epochs.clearIfCurrent(root: rootKey, epoch: ownedEpoch)
            return false
        }
        return true
    }

    /// Serializes per-file deletion on an unloaded root with store
    /// initialization. The epoch record is validated but never rewritten: no
    /// active store advertises this root, the coordinator already dropped the
    /// model's holders when its capability disappeared (`capability_change`),
    /// and the next `scanOnDisk` indexes the survivors under the same epoch,
    /// keeping `nextSequence` monotonic across the unload/reload. A missing
    /// record means orphaned files that the body may remove; an unreadable or
    /// foreign-schema record is left for the next initialization to rebuild.
    /// An invalidating record (a wipe that was interrupted or failed) already
    /// condemns every block of the root, so deletions run under it too: the
    /// next initialization still repeats the wipe, and until then the root's
    /// files keep their TTL.
    static func performUnloadedDestructiveChange(
        root: URL,
        _ body: () -> Void
    ) -> Bool {
        recordLock.withLock {
            let url = root.appendingPathComponent(fileName)
            guard let existing = try? readRecord(at: url) else { return false }
            guard existing.exists else {
                body()
                return true
            }
            guard let record = existing.record,
                record.schema == schema || record.schema == invalidatingSchema,
                validEpoch(record.epoch)
            else { return false }
            body()
            return true
        }
    }

    private static func canonicalRootKey(_ root: URL) -> String {
        root.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func readRecord(at url: URL) throws -> ReadResult {
        switch try SSDNoFollowIO.checkedRegularFileStatus(at: url) {
        case .missing:
            return ReadResult(exists: false, record: nil)
        case .invalid:
            throw SSDBlockStoreError.ioFailure("cache epoch path is not a regular file")
        case .regular:
            let handle = try SSDNoFollowIO.openRegularFileForReading(at: url)
            defer { try? handle.close() }
            // Read at most the limit plus one sentinel byte. Checking after
            // readToEnd() allowed corrupt metadata to allocate without a bound.
            guard var data = try handle.read(upToCount: maxRecordBytes + 1) else {
                throw SSDBlockStoreError.ioFailure("cache epoch record is oversized")
            }
            while data.count <= maxRecordBytes {
                guard let chunk = try handle.read(upToCount: maxRecordBytes + 1 - data.count),
                    !chunk.isEmpty else { break }
                data.append(chunk)
            }
            guard data.count <= maxRecordBytes else {
                throw SSDBlockStoreError.ioFailure("cache epoch record is oversized")
            }
            return ReadResult(
                exists: true,
                record: try? JSONDecoder().decode(Record.self, from: data))
        }
    }

    private static func write(record: Record, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try SSDNoFollowIO.writeMetadataAtomically(
            to: url, data: encoder.encode(record))
    }

    private static func removeAllBlockFiles(under root: URL) throws {
        let fm = FileManager.default
        let directories = try fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles])
        for directory in directories
        where SSDBlockStore.isLowerHex(directory.lastPathComponent, count: 2) {
            let values = try directory.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw SSDBlockStoreError.ioFailure("unsafe cache fanout during epoch rotation")
            }
            let files = try fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles])
            for file in files where file.pathExtension == SSDBlockStore.fileExtension {
                try removeStaleBlock(at: file, under: root)
            }
        }
    }

    /// Per-file removals do not hold `recordLock`, so a superseded instance
    /// that passed its ownership check can unlink a listed block before this
    /// wipe reaches it. A block that is already gone is what the wipe wants;
    /// one that is still present but cannot be removed (or was replaced by a
    /// link, device or directory) still fails the rebuild.
    static func removeStaleBlock(at file: URL, under root: URL) throws {
        if SSDBlockStore.removeItemIfSafe(at: file, under: root) { return }
        guard SSDNoFollowIO.regularFileStatus(at: file) == .missing else {
            throw SSDBlockStoreError.ioFailure(
                "failed to remove stale block during epoch rotation")
        }
    }

    private static func newEpoch() -> String {
        UUID().uuidString.lowercased()
    }

    private static func validEpoch(_ value: String) -> Bool {
        UUID(uuidString: value) != nil && value == value.lowercased()
    }
}
