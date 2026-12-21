import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Usage metadata only: never prompts, output text, credentials, or request bodies.
public struct ProviderUsageRecord: Codable, Sendable, Equatable {
    /// The request ID when recorded; the journal stores, and `read` returns,
    /// a keyed digest of it (`ProviderUsageHistory.record`, `requestDigester`).
    public let id: String
    public let sessionStartedAt: Double
    public let completedAt: Double
    public let model: String
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let cachedInputTokens: UInt64?
    public let reasoningTokens: UInt64?
    public let exact: Bool

    public init(id: String, sessionStartedAt: Double, completedAt: Double = Date().timeIntervalSince1970,
                model: String, inputTokens: UInt64, outputTokens: UInt64,
                cachedInputTokens: UInt64?, reasoningTokens: UInt64?, exact: Bool) {
        self.id = id; self.sessionStartedAt = sessionStartedAt; self.completedAt = completedAt
        self.model = model; self.inputTokens = inputTokens; self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens.map { min($0, inputTokens) }
        self.reasoningTokens = reasoningTokens.map { min($0, outputTokens) }; self.exact = exact
    }

    func storing(id: String) -> ProviderUsageRecord {
        ProviderUsageRecord(id: id, sessionStartedAt: sessionStartedAt, completedAt: completedAt, model: model,
                            inputTokens: inputTokens, outputTokens: outputTokens, cachedInputTokens: cachedInputTokens,
                            reasoningTokens: reasoningTokens, exact: exact)
    }
}

/// A bounded, owner-only journal shared by the provider and desktop reader.
/// Readers see a committed SQLite snapshot while the provider appends new records.
/// A journal that cannot be used as it stands is reopened or set aside and started anew,
/// rather than failing every later write.
/// Each record's `id` is the HMAC-SHA256 (hex) of the request ID under a random
/// per-install key in an owner-only file beside it (`keyURL`); a reader that
/// joins on request IDs digests its own with `requestDigester`. A journal an
/// earlier version wrote keeps its raw request IDs until the next `record`.
public final class ProviderUsageHistory: @unchecked Sendable {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".darkbloom/usage-history.json")
    }
    /// The digest key's file for the journal at `historyURL`.
    public static func keyURL(for historyURL: URL) -> URL {
        historyURL.deletingLastPathComponent().appendingPathComponent("usage-history.key")
    }
    private static let keyByteCount = 32
    private let queue = DispatchQueue(label: "dev.darkbloom.usage-history")
    private let writerLock = NSLock()
    private let url: URL
    private typealias Writer = (journal: UsageJournal, key: SymmetricKey)
    private var writer: Writer?
    private let pendingLock = NSLock()
    private var pending: [ProviderUsageRecord] = []
    private var flushScheduled = false
    /// The wait before retrying a batch that failed, doubling to `maximumRetryDelay`; used only on `queue`.
    private var retryDelay: TimeInterval = 0
    var initialRetryDelay: TimeInterval = 1
    private static let maximumRetryDelay: TimeInterval = 60

    static let sqliteKey = "DARKBLOOM_USAGE_SQLITE"
    private let useSQLite: Bool

    public convenience init(url: URL = defaultURL) {
        self.init(url: url, environment: ProcessInfo.processInfo.environment)
    }

    init(url: URL, environment: [String: String]) {
        self.url = url
        useSQLite = environment[Self.sqliteKey] != "0"
    }

    /// Digests request IDs as this journal stores them, or nil while it has no
    /// readable key (nothing has been recorded yet).
    public static func requestDigester(historyURL: URL = defaultURL) -> (@Sendable (String) -> String)? {
        guard let key = readKey(at: keyURL(for: historyURL)) else { return nil }
        return { digest($0, key: key) }
    }

    static func digest(_ requestID: String, key: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(requestID.utf8), using: key).hexString
    }

    /// A stored digest: 64 lowercase hexadecimal digits. Anything else is a
    /// raw request ID written before IDs were digested.
    static func isDigest(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// The key at `url`: a regular file of this user's, not a link, holding exactly 32 bytes.
    static func readKey(at url: URL) -> SymmetricKey? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid(),
              status.st_size == off_t(keyByteCount) else { return nil }
        var bytes = [UInt8](repeating: 0, count: keyByteCount)
        guard Darwin.read(descriptor, &bytes, keyByteCount) == keyByteCount else { return nil }
        return SymmetricKey(data: bytes)
    }

    /// The key at `url`, created (0600) when absent or unusable. A new key is
    /// written to a temporary file first and published with `link`, so a
    /// reader never sees a partial key and a concurrent writer's key wins once.
    static func loadOrCreateKey(at url: URL) throws -> SymmetricKey {
        if let key = readKey(at: url) { return key }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".usage-key-\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
        try handle.synchronize(); try handle.close()
        if link(temporary.path, url.path) != 0 {
            // Another writer's key, or an unusable file that is replaced.
            guard errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
            if readKey(at: url) == nil, rename(temporary.path, url.path) != 0 { throw CocoaError(.fileWriteUnknown) }
        }
        guard let key = readKey(at: url) else { throw CocoaError(.fileReadCorruptFile) }
        return key
    }

    /// The journal's records. While an older version still writes the JSON journal beside it, or
    /// after a downgrade, the JSON's records no writer has imported yet are included, newest last.
    public static func read(url: URL = defaultURL) -> [ProviderUsageRecord] {
        // Read the JSON first: a writer that imports it afterwards has committed its rows by the snapshot.
        let legacy = (try? UsageJournal.legacyJournal(at: url))?.records
        guard let journal = try? UsageJournal(url: url, readOnly: true).read() else { return legacy ?? [] }
        guard let legacy, !legacy.isEmpty else { return journal }
        let digester = requestDigester(historyURL: url)
        var recorded = Set(journal.map { "\($0.sessionStartedAt) \($0.id)" })
        let unimported = legacy
            .map { row in isDigest(row.id) ? row : digester.map { row.storing(id: $0(row.id)) } ?? row }
            .filter { recorded.insert("\($0.sessionStartedAt) \($0.id)").inserted }
        guard !unimported.isEmpty else { return journal }
        return Array((journal + unimported).sorted { $0.completedAt < $1.completedAt }.suffix(UsageJournal.capacity))
    }

    static func warn(_ message: String) {
        ProviderLogger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "usage").warning(message)
    }

    /// Only batch work already waiting for the writer. No timer delays a lone request. A batch that
    /// fails stays queued ahead of later records (the newest `UsageJournal.capacity` of them) and is
    /// retried with backoff, so one failed commit does not drop every record queued behind it.
    public func enqueue(_ record: ProviderUsageRecord) {
        let schedule = pendingLock.withLock {
            pending.append(record)
            if pending.count > UsageJournal.capacity { pending.removeFirst(pending.count - UsageJournal.capacity) }
            defer { flushScheduled = true }
            return !flushScheduled
        }
        if schedule { queue.async { [self] in flush() } }
    }

    private func flush() {
        let batch = pendingLock.withLock {
            defer { pending = [] }
            return pending
        }
        do {
            _ = try save(batch)
            retryDelay = 0
            let more = pendingLock.withLock {
                flushScheduled = !pending.isEmpty
                return flushScheduled
            }
            if more { queue.async { [self] in flush() } }
        } catch {
            Self.warn("Local usage history could not be saved")
            retryDelay = min(max(retryDelay * 2, initialRetryDelay), Self.maximumRetryDelay)
            pendingLock.withLock { pending = Array((batch + pending).suffix(UsageJournal.capacity)) }
            queue.asyncAfter(deadline: .now() + retryDelay) { [self] in flush() }
        }
    }

    /// Returns false for a duplicate request in the same session.
    @discardableResult public func record(_ record: ProviderUsageRecord) throws -> Bool {
        try save([record])
    }

    private func save(_ records: [ProviderUsageRecord]) throws -> Bool {
        try writerLock.withLock {
            if !useSQLite { return try saveSnapshot(records) }
            // Reopen a journal that moved, or set an unusable one aside and start anew. What replaced
            // a moved journal can itself be unusable, so allow both in turn.
            var recoveries = 0
            while true {
                do {
                    let (journal, key) = try currentWriter()
                    return try journal.append(records, key: key)
                } catch let failure as UsageJournalFailure where recoveries < 2 {
                    recoveries += 1
                    writer?.journal.retire()
                    writer = nil
                    if case .unusable(let database) = failure {
                        try UsageJournal.quarantine(url: url, database: database)
                        Self.warn("Local usage history was unusable and has been set aside")
                    }
                }
            }
        }
    }

    private func saveSnapshot(_ batch: [ProviderUsageRecord]) throws -> Bool {
        let key = try prepareKey()
        var rows = Self.read(url: url).map {
            Self.isDigest($0.id) ? $0 : $0.storing(id: Self.digest($0.id, key: key))
        }
        var seen = Set(rows.map { "\($0.sessionStartedAt) \($0.id)" })
        let before = rows.count
        for row in batch {
            let stored = row.storing(id: Self.digest(row.id, key: key))
            if seen.insert("\(stored.sessionStartedAt) \(stored.id)").inserted { rows.append(stored) }
        }
        guard rows.count != before else { return false }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".usage-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: JSONEncoder().encode(Array(rows.suffix(UsageJournal.capacity))))
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return true
    }

    private func prepareKey() throws -> SymmetricKey {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attrs = try fm.attributesOfItem(atPath: directory.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { throw CocoaError(.fileWriteNoPermission) }
        return try Self.loadOrCreateKey(at: Self.keyURL(for: url))
    }

    private func currentWriter() throws -> Writer {
        if let writer { return writer }
        let key = try prepareKey()
        let journal = try UsageJournal(url: url, readOnly: false)
        try journal.migrate(from: url, key: key)
        writer = (journal, key)
        return (journal, key)
    }
}
