import CryptoKit
import Darwin
import Foundation
import SQLite3

/// Why the writer cannot use its journal as it stands.
enum UsageJournalFailure: Error {
    /// Corrupt, or not an owner-only regular file with a single link: set it aside and start a new
    /// journal. Names the database judged, so one another writer has already replaced is kept.
    case unusable(UsageJournal.FileIdentity)
    /// The path no longer names the open database (deleted or replaced): reopen it.
    case moved
}

/// One writer connection per ProviderUsageHistory, serialized by its lock.
/// The desktop opens short-lived read-only connections to the same WAL.
final class UsageJournal {
    struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
        /// What `path` itself names, a link rather than its target; nil when nothing does.
        init?(at path: String) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            self.init(info)
        }
    }

    /// The JSON journal an earlier version wrote.
    enum LegacyJournal {
        case readable([ProviderUsageRecord], FileIdentity)
        /// Never readable as it stands: not this user's regular file within the size limit, or not a journal.
        case unusable(FileIdentity?)

        var records: [ProviderUsageRecord]? {
            if case .readable(let records, _) = self { return records }
            return nil
        }

        /// The file judged, so only it is removed; nil when the path could not be examined.
        var identity: FileIdentity? {
            switch self {
            case .readable(_, let identity): identity
            case .unusable(let identity): identity
            }
        }
    }

    static let capacity = 4096
    private static let sidecars = ["-wal", "-shm", "-journal"]
    private let db: OpaquePointer
    private let path: String
    private let identity: FileIdentity

    static func databaseURL(for url: URL) -> URL {
        let base = url.pathExtension == "json" ? url.deletingPathExtension() : url
        return base.appendingPathExtension("sqlite3")
    }

    init(url: URL, readOnly: Bool) throws {
        path = try Self.databasePath(for: url)
        if !readOnly { try Self.create(path) }
        identity = try Self.validate(path, repair: !readOnly)
        var handle: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw CocoaError(.fileReadUnknown)
        }
        db = handle
        sqlite3_busy_timeout(db, 1000)
        if !readOnly {
            // Small pages limit the bytes dirtied by a single request and its unique index.
            try execute("PRAGMA page_size=1024")
            try enableWAL()
            try execute("PRAGMA synchronous=FULL")
        }
    }

    deinit { sqlite3_close(db) }

    /// Foundation can shorten /private/var back to /var, which SQLite's NOFOLLOW rejects.
    /// Canonicalize only the parent, never the file.
    private static func databasePath(for url: URL) throws -> String {
        let file = databaseURL(for: url)
        guard let directory = realpath(file.deletingLastPathComponent().path, nil) else {
            throw CocoaError(.fileReadNoPermission)
        }
        defer { free(directory) }
        return String(cString: directory) + "/" + file.lastPathComponent
    }

    /// SQLite derives the permissions of its sidecars from the database, so create it owner-only.
    /// A new database must not adopt a WAL or rollback journal a deleted one left behind, which
    /// SQLite would replay into it: remove sidecars born before it. A concurrent writer's are newer.
    private static func create(_ path: String) throws {
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == EEXIST { return }
            throw CocoaError(.fileWriteNoPermission)
        }
        defer { close(fd) }
        var created = stat()
        guard fstat(fd, &created) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let born = (created.st_birthtimespec.tv_sec, created.st_birthtimespec.tv_nsec)
        for suffix in sidecars {
            var info = stat()
            if lstat(path + suffix, &info) == 0, (info.st_birthtimespec.tv_sec, info.st_birthtimespec.tv_nsec) < born {
                unlink(path + suffix)
            }
        }
    }

    /// The database's identity, once it and each sidecar present is this user's regular file with a
    /// single link and an owner-only mode. A writer restores a loosened mode; anything else is unusable.
    private static func validate(_ path: String, repair: Bool) throws -> FileIdentity {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw CocoaError(errno == ENOENT ? .fileReadNoSuchFile : .fileReadNoPermission)
        }
        let identity = FileIdentity(info)
        for suffix in [""] + sidecars {
            if !suffix.isEmpty, lstat(path + suffix, &info) != 0 {
                guard errno == ENOENT else { throw CocoaError(.fileReadNoPermission) }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
                  info.st_mode & 0o077 == 0 || repair && restoreOwnerOnly(path + suffix, info) else {
                throw UsageJournalFailure.unusable(identity)
            }
        }
        return identity
    }

    /// Makes the file `lstat` described owner-only, through a descriptor so a swapped path is never followed.
    private static func restoreOwnerOnly(_ path: String, _ described: stat) -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 && FileIdentity(info) == FileIdentity(described) && fchmod(fd, 0o600) == 0
    }

    /// Moves an unusable journal aside under one new name, the sidecars before the database, so a
    /// database at the path never pairs with another's WAL. Keeps a database another writer has
    /// already put in its place.
    static func quarantine(url: URL, database: FileIdentity) throws {
        let path = try databasePath(for: url)
        guard FileIdentity(at: path) == database else { return }
        let aside = path + ".unusable-" + UUID().uuidString
        for suffix in sidecars + [""] {
            guard rename(path + suffix, aside + suffix) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    /// Keeps the WAL when this connection closes instead of deleting it by name: after a move the
    /// path may name another database's.
    func retire() {
        var persist: Int32 = 1
        sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persist)
    }

    // Two first opens can both hold a shared lock. SQLite can skip its busy
    // handler for that lock upgrade, so release the statement and retry.
    // A filesystem without WAL support keeps the rollback journal; readers then wait on the writer's lock.
    private func enableWAL() throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            let statement = try prepare("PRAGMA journal_mode=WAL")
            let status = sqlite3_step(statement)
            let code = sqlite3_extended_errcode(db)
            sqlite3_finalize(statement)
            if status == SQLITE_ROW { return }
            guard status == SQLITE_BUSY, ContinuousClock.now < deadline else { throw failure(code) }
            sqlite3_sleep(10)
        }
    }

    /// The JSON journal at `url`, or nil when there is none. Throws only for errors that may pass
    /// (descriptor or memory exhaustion, I/O), so its import is retried rather than abandoned.
    static func legacyJournal(at url: URL) throws -> LegacyJournal? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let error = errno
            if error == ENOENT { return nil }
            if transientErrors.contains(error) { throw CocoaError(.fileReadUnknown) }
            return .unusable(FileIdentity(at: url.path))
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let byteLimit = 4_000_000
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        let identity = FileIdentity(info)
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size <= byteLimit else {
            return .unusable(identity)
        }
        let data = try handle.read(upToCount: byteLimit + 1) ?? Data()
        guard data.count <= byteLimit,
              let records = try? JSONDecoder().decode([ProviderUsageRecord].self, from: data) else { return .unusable(identity) }
        return .readable(records, identity)
    }

    private static let transientErrors: Set<Int32> = [EINTR, EAGAIN, EIO, ENOMEM, EMFILE, ENFILE, ENOBUFS, ETIMEDOUT]

    /// Commit before retiring the JSON. After a crash in between, the unique
    /// constraint makes a retry harmless. Also pick up history written by a downgrade.
    /// A JSON journal that can never be read is removed, as the earlier writer replaced one.
    func migrate(from url: URL, key: SymmetricKey) throws {
        let legacy = try transaction { () -> LegacyJournal? in
            try execute("""
                CREATE TABLE IF NOT EXISTS usage (
                    sequence INTEGER PRIMARY KEY,
                    digest TEXT NOT NULL,
                    session REAL NOT NULL,
                    record BLOB NOT NULL,
                    UNIQUE(digest, session)
                )
                """)
            let legacy = try Self.legacyJournal(at: url)
            if let records = legacy?.records {
                try importRows(records.suffix(Self.capacity).map { row in
                    ProviderUsageHistory.isDigest(row.id) ? row : row.storing(id: ProviderUsageHistory.digest(row.id, key: key))
                })
            }
            return legacy
        }
        guard let legacy else { return }
        if case .unusable = legacy {
            ProviderUsageHistory.warn("An unreadable earlier local usage history was discarded")
        }
        if let identity = legacy.identity, FileIdentity(at: url.path) == identity, unlink(url.path) != 0 {
            ProviderUsageHistory.warn("The earlier local usage history could not be removed")
        }
    }

    /// Imports rows in their arrival order. Into a journal that already holds rows (a downgrade, or
    /// an older version running beside this one), rows older than its oldest go before it: the next
    /// eviction removes them first, so a row this journal evicted does not return and push out a newer one.
    private func importRows(_ rows: [ProviderUsageRecord]) throws {
        var changed: Bool
        if let oldest = try oldestRow() {
            let isOlder = { (row: ProviderUsageRecord) in row.completedAt < oldest.completedAt }
            changed = try insert(rows.filter(isOlder).reversed(), below: oldest.sequence)
            changed = try insert(rows.filter { !isOlder($0) }) || changed
        } else {
            changed = try insert(rows)
        }
        if changed { try evict() }
    }

    func append(_ records: [ProviderUsageRecord], key: SymmetricKey) throws -> Bool {
        // Another process may have deleted, replaced or loosened the files since this connection opened.
        guard FileIdentity(at: path) == identity else { throw UsageJournalFailure.moved }
        _ = try Self.validate(path, repair: true)
        let rows = records.map { $0.storing(id: ProviderUsageHistory.digest($0.id, key: key)) }
        return try transaction {
            let changed = try insert(rows)
            if changed { try evict() }
            return changed
        }
    }

    /// Inserts each row not already recorded for its session, appended or, given `below`, in
    /// sequences descending from just below it. Duplicates take no sequence, so rowids stay consecutive.
    private func insert<Rows: Sequence<ProviderUsageRecord>>(_ rows: Rows, below first: Int64? = nil) throws -> Bool {
        let statement = try prepare("""
            INSERT INTO usage(sequence,digest,session,record) VALUES(?,?,?,?)
            ON CONFLICT(digest,session) DO NOTHING
            """)
        defer { sqlite3_finalize(statement) }
        // JSON preserves the full UInt64 token counts, including values above Int64.max.
        let encoder = JSONEncoder()
        var sequence = first.map { $0 - 1 }
        var changed = false
        for row in rows {
            let data = try encoder.encode(row)
            try row.id.withCString { id in
                try data.withUnsafeBytes { bytes in
                    defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                    let bound = sequence.map { sqlite3_bind_int64(statement, 1, $0) } ?? sqlite3_bind_null(statement, 1)
                    guard bound == SQLITE_OK,
                          sqlite3_bind_text(statement, 2, id, -1, nil) == SQLITE_OK,
                          sqlite3_bind_double(statement, 3, row.sessionStartedAt) == SQLITE_OK,
                          sqlite3_bind_blob(statement, 4, bytes.baseAddress, Int32(bytes.count), nil) == SQLITE_OK,
                          sqlite3_step(statement) == SQLITE_DONE else { throw failure(sqlite3_extended_errcode(db)) }
                    if sqlite3_changes(db) > 0 {
                        changed = true
                        sequence = sequence.map { $0 - 1 }
                    }
                }
            }
        }
        return changed
    }

    /// Only the oldest rows are removed. Keep arrival order even across sessions.
    private func evict() throws {
        try execute("DELETE FROM usage WHERE sequence <= (SELECT max(sequence) FROM usage) - \(Self.capacity)")
    }

    /// The first row's sequence and completion time; nil when empty or when that row does not
    /// decode, so nothing is ordered against it.
    private func oldestRow() throws -> (sequence: Int64, completedAt: Double)? {
        let statement = try prepare("SELECT sequence, record FROM usage ORDER BY sequence LIMIT 1")
        defer { sqlite3_finalize(statement) }
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            guard let row = try? decode(statement, column: 1, with: JSONDecoder()) else { return nil }
            return (sqlite3_column_int64(statement, 0), row.completedAt)
        case SQLITE_DONE: return nil
        default: throw failure(sqlite3_extended_errcode(db))
        }
    }

    func read() throws -> [ProviderUsageRecord] {
        let statement = try prepare("SELECT record FROM usage ORDER BY sequence DESC LIMIT \(Self.capacity)")
        defer { sqlite3_finalize(statement) }
        let decoder = JSONDecoder()
        var rows: [ProviderUsageRecord] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(try decode(statement, column: 0, with: decoder))
            case SQLITE_DONE: return rows.reversed()
            default: throw failure(sqlite3_extended_errcode(db))
            }
        }
    }

    private func decode(_ statement: OpaquePointer, column: Int32, with decoder: JSONDecoder) throws -> ProviderUsageRecord {
        guard let bytes = sqlite3_column_blob(statement, column) else { throw CocoaError(.fileReadCorruptFile) }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        return try decoder.decode(ProviderUsageRecord.self, from: data)
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Corruption makes the journal unusable and a moved database needs reopening; anything else may pass.
    private func failure(_ code: Int32) -> Error {
        if code == SQLITE_READONLY | (4 << 8) { return UsageJournalFailure.moved } // SQLITE_READONLY_DBMOVED
        switch code & 0xff {
        case SQLITE_CORRUPT, SQLITE_NOTADB: return UsageJournalFailure.unusable(identity)
        default: return CocoaError(.fileWriteUnknown)
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure(sqlite3_extended_errcode(db)) }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure(sqlite3_extended_errcode(db))
        }
        return statement
    }
}
