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

    public init(url: URL = defaultURL) {
        self.url = url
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

    public static func read(url: URL = defaultURL) -> [ProviderUsageRecord] {
        if let records = try? UsageJournal(url: url, readOnly: true).read() { return records }
        return (try? UsageJournal.legacySnapshot(at: url))?.records ?? []
    }

    /// Only batch work already waiting for the writer. No timer delays a lone request.
    public func enqueue(_ record: ProviderUsageRecord) {
        let schedule = pendingLock.withLock {
            pending.append(record)
            return pending.count == 1
        }
        guard schedule else { return }
        queue.async { [self] in
            let batch = pendingLock.withLock {
                defer { pending = [] }
                return pending
            }
            do { _ = try save(batch) }
            catch { ProviderLogger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "usage").warning("Local usage history could not be saved") }
        }
    }

    /// Returns false for a duplicate request in the same session.
    @discardableResult public func record(_ record: ProviderUsageRecord) throws -> Bool {
        try save([record])
    }

    private func save(_ records: [ProviderUsageRecord]) throws -> Bool {
        try writerLock.withLock {
            let (journal, key) = try currentWriter()
            return try journal.append(records, key: key)
        }
    }

    private func currentWriter() throws -> Writer {
        if let writer { return writer }
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attrs = try fm.attributesOfItem(atPath: directory.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { throw CocoaError(.fileWriteNoPermission) }
        let key = try Self.loadOrCreateKey(at: Self.keyURL(for: url))
        let journal = try UsageJournal(url: url, readOnly: false)
        try journal.migrate(from: url, key: key)
        writer = (journal, key)
        return (journal, key)
    }
}
