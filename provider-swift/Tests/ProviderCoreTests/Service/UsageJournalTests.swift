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

    @Test func failedMigrationPreservesSourceAndRetries() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let partial = Data("[".utf8)
        try partial.write(to: url)
        let writer = ProviderUsageHistory(url: url)
        #expect(throws: (any Error).self) { try writer.record(row(1)) }
        #expect(try Data(contentsOf: url) == partial)
        try JSONEncoder().encode([row(0)]).write(to: url)
        #expect(try writer.record(row(1)))
        #expect(ProviderUsageHistory.read(url: url).map(\.completedAt) == [0, 1])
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

    @Test func refusesLinkedDatabaseAndSidecars() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: directory) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("unrelated")
        let original = Data("keep".utf8)
        try original.write(to: target)
        for suffix in ["", "-shm", "-wal", "-journal"] {
            let link = URL(fileURLWithPath: database.path + suffix)
            try fm.createSymbolicLink(at: link, withDestinationURL: target)
            #expect(throws: (any Error).self) { try ProviderUsageHistory(url: url).record(row(1)) }
            #expect(try Data(contentsOf: target) == original)
            try fm.removeItem(at: link)
        }
    }
}
