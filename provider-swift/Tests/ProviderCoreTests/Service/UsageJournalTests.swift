import Foundation
import Testing
@testable import ProviderCore

struct UsageJournalTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var url: URL { directory.appendingPathComponent("usage-history.json") }
    private var database: URL { UsageJournal.databaseURL(for: url) }

    private func row(_ number: Int) -> ProviderUsageRecord {
        ProviderUsageRecord(id: "request-\(number)", sessionStartedAt: 10, completedAt: Double(number),
                            model: "model", inputTokens: UInt64.max, outputTokens: 3,
                            cachedInputTokens: nil, reasoningTokens: 2, exact: true)
    }

    @Test func snapshotRollbackAndMigrationPreserveUniqueRecords() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = ProviderUsageHistory(url: url, environment: [ProviderUsageHistory.sqliteKey: "0"])
        #expect(try legacy.record(row(1)))
        #expect(FileManager.default.fileExists(atPath: url.path))
        let current = ProviderUsageHistory(url: url, environment: [:])
        #expect(try !current.record(row(1)))
        #expect(try current.record(row(2)))
        #expect(ProviderUsageHistory.read(url: url).count == 2)
    }

    @Test func fullJournalEvictsOldestWithoutRewritingSnapshot() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = (0..<4096).map(row)
        try JSONEncoder().encode(legacy).write(to: url)
        #expect(ProviderUsageHistory.read(url: url) == legacy)
        // Close the importer to checkpoint the initial WAL. Measure only subsequent inserts.
        #expect(try !ProviderUsageHistory(url: url).record(row(4095)))
        let snapshot = try JSONEncoder().encode(ProviderUsageHistory.read(url: url))
        let writer = ProviderUsageHistory(url: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let wal = database.path + "-wal"
        let initial = try? FileManager.default.attributesOfItem(atPath: wal)[.size] as? NSNumber
        #expect((initial?.intValue ?? 0) == 0)
        for n in 4096..<4128 { #expect(try writer.record(row(n))) }
        let attrs = try FileManager.default.attributesOfItem(atPath: wal)
        let growth = try #require(attrs[.size] as? NSNumber).intValue
        #expect(growth > 0 && growth < snapshot.count, "32 inserts must write less WAL than one old snapshot")
        print("Usage journal: 32 commits, WAL bytes", growth, "legacy snapshot bytes", snapshot.count)
        let rows = ProviderUsageHistory.read(url: url)
        #expect(rows.map(\.completedAt) == (32..<4128).map(Double.init))
        #expect(rows.last?.inputTokens == UInt64.max)
        #expect(rows.allSatisfy { ProviderUsageHistory.isDigest($0.id) })
        #expect(try writer.record(row(0)), "an evicted record can be recorded again")
    }

    @Test func interruptedImportRetriesWithoutDuplicates() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try ProviderUsageHistory.loadOrCreateKey(at: ProviderUsageHistory.keyURL(for: url))
        let digest = try #require(ProviderUsageHistory.requestDigester(historyURL: url))
        let digested = row(1).storing(id: digest(row(1).id))
        let old = try JSONEncoder().encode([row(0), digested])
        try old.write(to: url)
        #expect(try ProviderUsageHistory(url: url).record(row(2)))
        // Restore the exact pre-unlink state after a committed import.
        try old.write(to: url)
        #expect(try !ProviderUsageHistory(url: url).record(row(1)))
        let rows = ProviderUsageHistory.read(url: url)
        #expect(rows.map(\.completedAt) == [0, 1, 2])
        #expect(rows.contains(digested))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// A JSON journal that can never be read is discarded, as the earlier writer replaced one,
    /// instead of failing the import, and so every later record, again and again.
    @Test(arguments: [Data(), Data("[".utf8)])
    func unreadableLegacyJournalIsDiscarded(contents: Data) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try contents.write(to: url)
        #expect(try ProviderUsageHistory(url: url).record(row(1)))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(ProviderUsageHistory.read(url: url).map(\.completedAt) == [1])
    }

    @Test func legacyPathThatCannotBeRemovedDoesNotBlockRecording() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(try ProviderUsageHistory(url: url).record(row(1)))
        #expect(try ProviderUsageHistory(url: url).record(row(2)))
        #expect(ProviderUsageHistory.read(url: url).map(\.completedAt) == [1, 2])
    }

    /// An older provider still running beside this one keeps rewriting the JSON journal.
    @Test func desktopSeesRecordsAnOlderVersionStillWrites() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = ProviderUsageHistory(url: url)
        #expect(try writer.record(row(0)))
        #expect(try writer.record(row(1)))
        let digest = try #require(ProviderUsageHistory.requestDigester(historyURL: url))
        // Its snapshot repeats a record this journal holds; the last one predates digested IDs.
        let older = [row(1), row(2)].map { $0.storing(id: digest($0.id)) } + [row(3)]
        try JSONEncoder().encode(older).write(to: url)
        let rows = ProviderUsageHistory.read(url: url)
        #expect(rows.map(\.completedAt) == [0, 1, 2, 3])
        #expect(rows.allSatisfy { ProviderUsageHistory.isDigest($0.id) })
        #expect(rows.last?.id == digest(row(3).id))
    }

    @Test func importIntoFullJournalDoesNotReviveEvictedRecords() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode((0..<4096).map(row)).write(to: url)
        #expect(try ProviderUsageHistory(url: url).record(row(4096)), "evicts record 0")
        // A downgraded or concurrent older provider writes its window again, plus one new record.
        try JSONEncoder().encode((0..<4095).map(row) + [row(5000)]).write(to: url)
        #expect(try ProviderUsageHistory(url: url).record(row(5001)))
        let rows = ProviderUsageHistory.read(url: url)
        #expect(rows.map(\.completedAt) == (3...4096).map(Double.init) + [5000, 5001])
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func failedBatchIsRetriedAheadOfLaterRecords() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: directory) }
        // The journal's directory cannot be created while a file holds its name.
        try Data().write(to: directory)
        let writer = ProviderUsageHistory(url: url)
        writer.initialRetryDelay = 0.05
        for n in 0..<3 { writer.enqueue(row(n)) }
        try await Task.sleep(for: .milliseconds(100))
        writer.enqueue(row(3))
        try fm.removeItem(at: directory)
        let deadline = ContinuousClock.now + .seconds(5)
        while ProviderUsageHistory.read(url: url).count < 4 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(ProviderUsageHistory.read(url: url).map(\.completedAt) == [0, 1, 2, 3])
    }

    @Test(arguments: 0..<16)
    func concurrentWritersRetainEachOthersRecords(attempt: Int) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writers = (0..<2).map { _ in ProviderUsageHistory(url: url) }
        let records = (0..<8).map(row)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, writer) in writers.enumerated() {
                let unique = row(records.count + attempt * 2 + index)
                group.addTask {
                    for record in records { try writer.record(record) }
                    #expect(try writer.record(unique))
                }
            }
            try await group.waitForAll()
        }
        let times = ProviderUsageHistory.read(url: url).map(\.completedAt)
        #expect(Array(times.prefix(records.count)) == records.map(\.completedAt))
        #expect(times.dropFirst(records.count).sorted() == [Double(8 + attempt * 2), Double(9 + attempt * 2)])
    }

    @Test func queuedBurstIsVisibleToDesktopWithoutAnotherRequest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = ProviderUsageHistory(url: url)
        for n in 0..<128 {
            writer.enqueue(row(n))
            writer.enqueue(row(n))
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while ProviderUsageHistory.read(url: url).count < 128 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(ProviderUsageHistory.read(url: url).map(\.completedAt) == (0..<128).map(Double.init))
    }

    /// A link in the journal's place is moved aside, never followed, and a new journal started.
    @Test func setsLinkedJournalAsideWithoutTouchingItsTarget() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: directory) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("unrelated")
        let original = Data("keep".utf8)
        try original.write(to: target)
        try fm.createSymbolicLink(at: url, withDestinationURL: target)
        for (attempt, suffix) in ["", "-shm", "-wal", "-journal"].enumerated() {
            let link = database.path + suffix
            try? fm.removeItem(atPath: link)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: target.path)
            #expect(try ProviderUsageHistory(url: url).record(row(attempt)))
            #expect(try Data(contentsOf: target) == original)
            var info = stat()
            #expect(lstat(link, &info) != 0 || info.st_mode & S_IFMT == S_IFREG)
            #expect(ProviderUsageHistory.read(url: url).map(\.completedAt) == [Double(attempt)])
        }
        var info = stat()
        #expect(lstat(url.path, &info) != 0, "the linked earlier journal is removed, not its target")
        #expect(try fm.contentsOfDirectory(atPath: directory.path).contains { $0.contains(".unusable-") })
    }

    @Test func corruptJournalIsSetAsideAndReplaced() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: directory) }
        #expect(try ProviderUsageHistory(url: url).record(row(0)))
        let handle = try FileHandle(forWritingTo: database)
        try handle.write(contentsOf: Data(repeating: 0x5a, count: 4096))
        try handle.close()
        #expect(ProviderUsageHistory.read(url: url).isEmpty)
        #expect(try ProviderUsageHistory(url: url).record(row(1)))
        #expect(ProviderUsageHistory.read(url: url).map(\.completedAt) == [1])
        #expect(try fm.contentsOfDirectory(atPath: directory.path).contains { $0.contains(".unusable-") })
    }

    /// The desktop refuses a loosened journal; the writer's next record restores owner-only modes.
    @Test func loosenedModesAreRestored() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = ProviderUsageHistory(url: url)
        #expect(try writer.record(row(0)))
        let files = ["", "-wal", "-shm"].map { database.path + $0 }.filter { FileManager.default.fileExists(atPath: $0) }
        #expect(files.count == 3)
        for file in files { chmod(file, 0o644) }
        #expect(ProviderUsageHistory.read(url: url).isEmpty)
        #expect(try writer.record(row(1)))
        for file in files {
            let mode = try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o600)
        }
        #expect(ProviderUsageHistory.read(url: url).map(\.completedAt) == [0, 1])
    }

    /// A running writer whose journal is deleted starts a new one, not adopting the old WAL;
    /// one replaced by a link is set aside without following it.
    @Test(arguments: [(["", "-wal", "-shm"], false), ([""], false), ([""], true)])
    func deletedJournalIsRecreatedWhileTheWriterRuns(deleted: [String], linked: Bool) throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: directory) }
        let writer = ProviderUsageHistory(url: url)
        #expect(try writer.record(row(0)))
        for suffix in deleted { try fm.removeItem(atPath: database.path + suffix) }
        let target = directory.appendingPathComponent("unrelated")
        if linked {
            try Data("keep".utf8).write(to: target)
            try fm.createSymbolicLink(atPath: database.path, withDestinationPath: target.path)
        }
        #expect(try writer.record(row(1)))
        #expect(ProviderUsageHistory.read(url: url).map(\.completedAt) == [1])
        #expect(try writer.record(row(2)))
        #expect(ProviderUsageHistory.read(url: url).map(\.completedAt) == [1, 2])
        if linked { #expect(try Data(contentsOf: target) == Data("keep".utf8)) }
    }
}
