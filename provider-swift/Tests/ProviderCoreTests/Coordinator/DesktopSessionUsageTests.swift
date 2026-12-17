import Foundation
import Testing
@testable import ProviderCore

@Test func desktopSessionUsageAccumulatesConcurrentPromptsWithoutChangingWireStats() async throws {
    let stats = AtomicProviderStats()
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<100 {
            group.addTask {
                stats.addPromptTokensProcessed(120)
                stats.addTokensGenerated(30)
            }
        }
    }
    #expect(stats.promptTokensProcessed == 12_000)
    #expect(stats.snapshot().tokensGenerated == 3_000)
    let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(stats.snapshot())) as! [String: Any]
    #expect(wire["promptTokensProcessed"] == nil)
}

@Test func desktopSessionUsageDecodesOldDaemonAsUnknownInput() throws {
    let old = Data(#"{"requestsServed":12,"tokensGenerated":5641,"usageGaps":0}"#.utf8)
    let stats = try JSONDecoder().decode(DaemonState.Stats.self, from: old)
    #expect(stats.tokensGenerated == 5641)
    #expect(stats.promptTokensProcessed == nil)
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(stats)) as! [String: Any]
    #expect(encoded["promptTokensProcessed"] == nil)
}

@Test func desktopSessionUsageRoundTripsExplicitZeroAndLargeCounts() throws {
    for input: UInt64 in [0, 9_007_199_254_740_993] {
        let stats = DaemonState.Stats(requestsServed: 1, tokensGenerated: 30, promptTokensProcessed: input)
        let decoded = try JSONDecoder().decode(DaemonState.Stats.self, from: JSONEncoder().encode(stats))
        #expect(decoded.promptTokensProcessed == input)
    }
}

@Test func desktopSessionUsageJournalDeduplicatesAndSurvivesReopen() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("usage.json")
    let history = ProviderUsageHistory(url: url)
    let record = ProviderUsageRecord(id: "one", sessionStartedAt: 100, completedAt: 110, model: "test",
      inputTokens: 120, outputTokens: 30, cachedInputTokens: 80, reasoningTokens: 20, exact: true)
    #expect(try history.record(record))
    #expect(try !history.record(record))
    let restored = ProviderUsageHistory(url: url)
    #expect(try !restored.record(record))
    let digest = try #require(ProviderUsageHistory.requestDigester(historyURL: url))
    #expect(ProviderUsageHistory.read(url: url) == [record.storing(id: digest("one"))])
    let database = UsageJournal.databaseURL(for: url)
    let permissions = try FileManager.default.attributesOfItem(atPath: database.path)[.posixPermissions] as? NSNumber
    #expect(permissions?.intValue == 0o600)
    let otherSession = ProviderUsageRecord(id: "one", sessionStartedAt: 200, model: "test",
      inputTokens: 10, outputTokens: 5, cachedInputTokens: 999, reasoningTokens: 999, exact: false)
    #expect(otherSession.cachedInputTokens == 10)
    #expect(otherSession.reasoningTokens == 5)
    #expect(try restored.record(otherSession))
    #expect(ProviderUsageHistory.read(url: url).count == 2)
}

private func expectNoRawIDs(_ ids: [String], at url: URL) throws {
    #expect(!FileManager.default.fileExists(atPath: url.path))
    let database = UsageJournal.databaseURL(for: url)
    #expect(FileManager.default.fileExists(atPath: database.path))
    for suffix in ["", "-wal", "-shm"] {
        let file = URL(fileURLWithPath: database.path + suffix)
        guard FileManager.default.fileExists(atPath: file.path) else { continue }
        let bytes = try Data(contentsOf: file)
        for id in ids { #expect(bytes.range(of: Data(id.utf8)) == nil) }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}

/// The journal holds a keyed digest of each request ID, never the ID; its key is an owner-only file beside it.
@Test func desktopSessionUsageJournalStoresNoRawRequestIDs() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("usage.json")
    #expect(ProviderUsageHistory.requestDigester(historyURL: url) == nil, "no key before the first record")
    let requestID = "req-7f3c2a9e-raw-request-id"
    let record = ProviderUsageRecord(id: requestID, sessionStartedAt: 100, completedAt: 110, model: "test",
      inputTokens: 12, outputTokens: 3, cachedInputTokens: nil, reasoningTokens: nil, exact: true)
    #expect(try ProviderUsageHistory(url: url).record(record))

    try expectNoRawIDs([requestID], at: url)
    let stored = try #require(ProviderUsageHistory.read(url: url).first)
    #expect(ProviderUsageHistory.isDigest(stored.id))
    let digest = try #require(ProviderUsageHistory.requestDigester(historyURL: url))
    #expect(stored.id == digest(requestID))
    #expect(digest(requestID) != digest("req-other"))

    let keyURL = ProviderUsageHistory.keyURL(for: url)
    #expect(keyURL.lastPathComponent == "usage-history.key")
    let attributes = try FileManager.default.attributesOfItem(atPath: keyURL.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    #expect((attributes[.size] as? NSNumber)?.intValue == 32)
    // Another journal's key digests the same ID differently.
    let otherDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: otherDirectory) }
    let otherURL = otherDirectory.appendingPathComponent("usage.json")
    #expect(try ProviderUsageHistory(url: otherURL).record(record))
    #expect(ProviderUsageHistory.read(url: otherURL).first?.id != stored.id)
}

/// A journal an earlier version wrote with raw request IDs is digested on the next write, and still deduplicates.
@Test func desktopSessionUsageJournalDigestsEarlierRawRequestIDs() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let url = directory.appendingPathComponent("usage.json")
    let legacy = ProviderUsageRecord(id: "legacy-request", sessionStartedAt: 100, completedAt: 110, model: "test",
      inputTokens: 12, outputTokens: 3, cachedInputTokens: nil, reasoningTokens: nil, exact: true)
    try JSONEncoder().encode([legacy]).write(to: url)
    let history = ProviderUsageHistory(url: url)
    #expect(try !history.record(legacy), "the same request in the same session is already recorded")
    let next = ProviderUsageRecord(id: "next-request", sessionStartedAt: 100, completedAt: 120, model: "test",
      inputTokens: 1, outputTokens: 1, cachedInputTokens: nil, reasoningTokens: nil, exact: true)
    #expect(try history.record(next))
    try expectNoRawIDs(["legacy-request", "next-request"], at: url)
    let digest = try #require(ProviderUsageHistory.requestDigester(historyURL: url))
    #expect(ProviderUsageHistory.read(url: url).map(\.id) == [digest("legacy-request"), digest("next-request")])
}

/// A key file that is not this user's 32-byte regular file is not read; recording replaces it.
@Test func desktopSessionUsageJournalReplacesAnUnusableKey() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let url = directory.appendingPathComponent("usage.json")
    let keyURL = ProviderUsageHistory.keyURL(for: url)
    try Data("short".utf8).write(to: keyURL)
    #expect(ProviderUsageHistory.requestDigester(historyURL: url) == nil)
    let record = ProviderUsageRecord(id: "request", sessionStartedAt: 1, completedAt: 2, model: "test",
      inputTokens: 1, outputTokens: 1, cachedInputTokens: nil, reasoningTokens: nil, exact: true)
    #expect(try ProviderUsageHistory(url: url).record(record))
    let digest = try #require(ProviderUsageHistory.requestDigester(historyURL: url))
    #expect(ProviderUsageHistory.read(url: url).first?.id == digest("request"))

    // A symbolic link in place of the key is not followed.
    let target = directory.appendingPathComponent("target.key")
    try Data(repeating: 7, count: 32).write(to: target)
    try FileManager.default.removeItem(at: keyURL)
    try FileManager.default.createSymbolicLink(at: keyURL, withDestinationURL: target)
    #expect(ProviderUsageHistory.requestDigester(historyURL: url) == nil)
}

@Test func desktopSessionUsageSubsetsDoNotIncreaseTheTotal() {
    let stats = AtomicProviderStats()
    stats.addPromptTokensProcessed(120); stats.addTokensGenerated(30)
    stats.addCachedInputTokens(80); stats.addReasoningTokens(20)
    #expect(stats.promptTokensProcessed + stats.tokensGenerated == 150)
    #expect(stats.cachedInputTokens == 80)
    #expect(stats.reasoningTokens == 20)
}
