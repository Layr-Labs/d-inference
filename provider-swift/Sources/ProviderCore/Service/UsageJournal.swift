import CryptoKit
import Darwin
import Foundation
import SQLite3

/// One writer connection per ProviderUsageHistory, serialized by its lock.
/// The desktop opens short-lived read-only connections to the same WAL.
final class UsageJournal {
    private let db: OpaquePointer
    private static let capacity = 4096

    static func databaseURL(for url: URL) -> URL {
        let base = url.pathExtension == "json" ? url.deletingPathExtension() : url
        return base.appendingPathExtension("sqlite3")
    }

    init(url: URL, readOnly: Bool) throws {
        let file = Self.databaseURL(for: url)
        // Foundation can shorten /private/var back to /var, which SQLite's
        // NOFOLLOW rejects. Canonicalize only the parent, never the file.
        guard let directory = realpath(file.deletingLastPathComponent().path, nil) else {
            throw CocoaError(.fileReadNoPermission)
        }
        defer { free(directory) }
        let path = String(cString: directory) + "/" + file.lastPathComponent
        if !readOnly {
            // SQLite derives the permissions of its sidecars from the database.
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if fd >= 0 { close(fd) }
            else if errno != EEXIST { throw CocoaError(.fileWriteNoPermission) }
        }
        for suffix in ["", "-wal", "-shm", "-journal"] {
            var info = stat()
            if lstat(path + suffix, &info) != 0 {
                if errno == ENOENT && !suffix.isEmpty { continue }
                throw CocoaError(.fileReadNoPermission)
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw CocoaError(.fileReadNoPermission) }
        }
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

    // Two first opens can both hold a shared lock. SQLite can skip its busy
    // handler for that lock upgrade, so release the statement and retry.
    private func enableWAL() throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            let statement = try prepare("PRAGMA journal_mode=WAL")
            let status = sqlite3_step(statement)
            let enabled = status == SQLITE_ROW && sqlite3_column_text(statement, 0).map {
                String(cString: $0) == "wal"
            } == true
            sqlite3_finalize(statement)
            if enabled { return }
            guard status == SQLITE_BUSY, ContinuousClock.now < deadline else { throw CocoaError(.fileWriteUnknown) }
            sqlite3_sleep(10)
        }
    }

    static func legacySnapshot(at url: URL) throws -> (records: [ProviderUsageRecord], inode: ino_t)? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let byteLimit = 4_000_000
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_size <= byteLimit, let data = try handle.read(upToCount: byteLimit + 1),
              data.count <= byteLimit else { throw CocoaError(.fileReadNoPermission) }
        return (try JSONDecoder().decode([ProviderUsageRecord].self, from: data), info.st_ino)
    }

    /// Commit before retiring the JSON. After a crash in between, the unique
    /// constraint makes a retry harmless. Also pick up history written by a downgrade.
    func migrate(from url: URL, key: SymmetricKey) throws {
        let imported = try transaction { () -> ino_t? in
            try execute("""
                CREATE TABLE IF NOT EXISTS usage (
                    sequence INTEGER PRIMARY KEY,
                    digest TEXT NOT NULL,
                    session REAL NOT NULL,
                    record BLOB NOT NULL,
                    UNIQUE(digest, session)
                )
                """)
            guard let legacy = try Self.legacySnapshot(at: url) else { return nil }
            _ = try insert(legacy.records.suffix(Self.capacity).map { row in
                ProviderUsageHistory.isDigest(row.id) ? row : row.storing(id: ProviderUsageHistory.digest(row.id, key: key))
            })
            return legacy.inode
        }
        var current = stat()
        if let imported, lstat(url.path, &current) == 0, current.st_ino == imported,
           unlink(url.path) != 0 && errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
    }

    func append(_ records: [ProviderUsageRecord], key: SymmetricKey) throws -> Bool {
        let rows = records.map { $0.storing(id: ProviderUsageHistory.digest($0.id, key: key)) }
        return try transaction {
            try insert(rows)
        }
    }

    private func insert(_ rows: [ProviderUsageRecord]) throws -> Bool {
        let statement = try prepare("""
            INSERT INTO usage(digest,session,record) VALUES(?,?,?)
            ON CONFLICT(digest,session) DO NOTHING
            """)
        defer { sqlite3_finalize(statement) }
        // JSON preserves the full UInt64 token counts, including values above Int64.max.
        let encoder = JSONEncoder()
        var changed = false
        for row in rows {
            let data = try encoder.encode(row)
            try row.id.withCString { id in
                try data.withUnsafeBytes { bytes in
                    defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                    guard sqlite3_bind_text(statement, 1, id, -1, nil) == SQLITE_OK,
                          sqlite3_bind_double(statement, 2, row.sessionStartedAt) == SQLITE_OK,
                          sqlite3_bind_blob(statement, 3, bytes.baseAddress, Int32(bytes.count), nil) == SQLITE_OK,
                          sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
                    if sqlite3_changes(db) > 0 { changed = true }
                }
            }
        }
        // Rowids are consecutive: duplicates do not allocate a row, and only
        // the oldest rows are removed. Keep arrival order even across sessions.
        if changed {
            try execute("DELETE FROM usage WHERE sequence <= (SELECT max(sequence) FROM usage) - \(Self.capacity)")
        }
        return changed
    }

    func read() throws -> [ProviderUsageRecord] {
        let statement = try prepare("SELECT record FROM usage ORDER BY sequence DESC LIMIT \(Self.capacity)")
        defer { sqlite3_finalize(statement) }
        let decoder = JSONDecoder()
        var rows: [ProviderUsageRecord] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_blob(statement, 0) else { throw CocoaError(.fileReadCorruptFile) }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                rows.append(try decoder.decode(ProviderUsageRecord.self, from: data))
            case SQLITE_DONE: return rows.reversed()
            default: throw CocoaError(.fileReadUnknown)
            }
        }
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

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CocoaError(.fileReadUnknown)
        }
        return statement
    }
}
