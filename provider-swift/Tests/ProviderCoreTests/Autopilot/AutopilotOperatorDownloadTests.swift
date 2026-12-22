import Foundation
import Testing
@testable import ProviderCore

/// A build the operator's own `darkbloom models download` completes while the
/// provider runs joins the Autopilot set as a restart would, without one. A
/// build this process downloaded (a coordinator prefetch or an Autopilot
/// download), a partial, stalled, failed or unverified build, and a Mac with
/// the switch off are left exactly as in 0.10.24.
@Suite("Autopilot operator downloads")
struct AutopilotOperatorDownloadRuleTests {
    private typealias E = AutopilotBuildEligibilityTests
    private static var catalog: [CatalogModel] { [E.entry("net/cli"), E.entry("net/prefetched"), E.entry("net/partial")] }
    private let settings = ModelAutopilotSettings(enabled: true, consentRecorded: true,
        selectedModels: ["saved/model"], revision: "r1")

    private func rule(catalog: [CatalogModel]?, recorded: [String: String] = [:],
                      settings: ModelAutopilotSettings? = nil) -> AutopilotStartInventory {
        AutopilotStartInventory(settings: settings ?? self.settings, catalog: catalog, recordedDownloads: recorded,
            memoryGb: 64, runtimeCapabilities: [])
    }

    private func found(_ rule: AutopilotStartInventory, _ local: [ModelInfo], inSet: Set<String> = ["saved/model"],
                       ordinary: Set<String> = [], tried: [String: String] = [:], publishedHere: Set<String> = [],
                       completed: [String: String]) -> (pending: AutopilotStartInventory.Pending, keys: [String: String]) {
        rule.operatorDownloadCandidates(local: local, inSet: inSet, ordinary: ordinary, tried: tried,
            publishedHere: { publishedHere.contains($0) }, completedSnapshot: { completed[$0] })
    }

    private static func hashed(_ id: String, _ hash: String?) -> ModelInfo {
        var model = E.local(id)
        model.weightHash = hash
        return model
    }

    @Test func aCompletedVerifiedOperatorDownloadJoinsAsARestartWould() {
        let start = rule(catalog: Self.catalog)
        let result = found(start, [E.local("net/cli")], completed: ["net/cli": "snap-1"])
        #expect(result.pending.models.map(\.id) == ["net/cli"])
        #expect(result.keys == ["net/cli": "snap-1"])
        // The join test is the start rule's own, on the same hashed build: a
        // restart afterwards reaches the same membership.
        let verified = Self.hashed("net/cli", E.hash)
        #expect(start.isCandidate(E.local("net/cli")))
        #expect(result.pending.rule.inventory(from: [verified]).map(\.id) == ["net/cli"])
        #expect(start.inventory(from: [verified]).map(\.id) == ["net/cli"])
    }

    @Test func partialStalledFailedOrUnverifiedBuildsNeverJoin() {
        let start = rule(catalog: Self.catalog)
        // No revision receipt: a partial, stalled or failed download published no complete snapshot.
        #expect(found(start, [E.local("net/partial")], completed: [:]).pending.models.isEmpty)
        // Complete, but not the catalog's current bytes: refused by the same verification.
        let result = found(start, [E.local("net/cli")], completed: ["net/cli": "snap-1"])
        #expect(result.pending.rule.inventory(from: [Self.hashed("net/cli", "old-bytes")]).isEmpty)
        #expect(result.pending.rule.inventory(from: [Self.hashed("net/cli", nil)]).isEmpty)
        // Off the catalog: never a candidate.
        #expect(found(start, [E.local("off/catalog")], completed: ["off/catalog": "snap-1"]).pending.models.isEmpty)
    }

    @Test func aBuildThisProcessDownloadedKeepsItsOwnPath() {
        // A coordinator prefetch or an Autopilot download publishes through this process.
        #expect(found(rule(catalog: Self.catalog), [E.local("net/prefetched")], publishedHere: ["net/prefetched"],
            completed: ["net/prefetched": "snap-1"]).pending.models.isEmpty)
        // A recorded Autopilot download from an earlier process is not one either.
        #expect(found(rule(catalog: Self.catalog, recorded: ["net/prefetched": E.hash]), [E.local("net/prefetched")],
            completed: ["net/prefetched": "snap-1"]).pending.models.isEmpty)
    }

    @Test func theSetTheSelectionAndOrdinaryBuildsAreLeftAlone() {
        let start = rule(catalog: Self.catalog + [E.entry("saved/model"), E.entry("net/ordinary")])
        let completed = ["saved/model": "s0", "net/ordinary": "s1", "net/cli": "s2"]
        #expect(found(start, [E.local("saved/model"), E.local("net/ordinary"), E.local("net/cli")],
            inSet: ["net/cli"], ordinary: ["net/ordinary"], completed: completed).pending.models.isEmpty)
        // The persisted selection is the start path's, even outside the set.
        #expect(found(start, [E.local("saved/model")], inSet: [], completed: completed).pending.models.isEmpty)
    }

    @Test func eachSnapshotIsTriedOnce() {
        let start = rule(catalog: Self.catalog)
        let local = [E.local("net/cli")]
        #expect(found(start, local, tried: ["net/cli": "snap-1"], completed: ["net/cli": "snap-1"]).pending.models.isEmpty)
        #expect(found(start, local, tried: ["net/cli": "snap-1"], completed: ["net/cli": "snap-2"]).pending.models.map(\.id)
            == ["net/cli"])
        #expect(found(start, local + local, completed: ["net/cli": "snap-1"]).pending.models.count == 1)
    }

    @Test func withoutConsentOrWithoutTheCatalogNothingJoins() {
        #expect(found(rule(catalog: Self.catalog, settings: .init()), [E.local("net/cli")],
            completed: ["net/cli": "snap-1"]).pending.models.isEmpty)
        #expect(found(rule(catalog: nil, recorded: ["net/cli": E.hash]), [E.local("net/cli")],
            completed: ["net/cli": "snap-1"]).pending.models.isEmpty)
    }

    @Test func theSwitchIsOnByDefaultAndWrittenOnlyWhenOff() throws {
        let decoder = JSONDecoder()
        #expect(try decoder.decode(AutopilotDownloadSettings.self, from: Data("{}".utf8)).joinOperatorDownloads)
        let off = try decoder.decode(AutopilotDownloadSettings.self,
            from: Data(#"{"join_operator_downloads": false}"#.utf8))
        #expect(off.joinOperatorDownloads == false)
        #expect(off.enabled)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(AutopilotDownloadSettings()), as: UTF8.self) == #"{"enabled":true}"#)
        #expect(String(decoding: try encoder.encode(off), as: UTF8.self)
            == #"{"enabled":true,"join_operator_downloads":false}"#)
    }

    @Test func onlyThisProcessOwnPublicationsAreRecorded() {
        let record = ModelRevisionsPublishedInProcess()
        #expect(record.contains("net/cli") == false)
        record.record("net/prefetched")
        #expect(record.contains("net/prefetched"))
        #expect(record.contains("net/cli") == false)
    }
}

/// On a running provider, beside the other fixture tests (one model cache at a time).
extension AutopilotDownloadTests {
    /// A finished operator download of `id`, with the downloader's revision
    /// receipt unless `receipt` is false, and the start rule whose catalog
    /// lists its current bytes.
    private static func operatorBuild(_ fixture: AutopilotDownloadFixture, _ id: String,
                                      receipt: Bool = true) throws -> AutopilotStartInventory {
        let snapshot = try fixture.writeBuild(id)
        let hash = try #require(WeightHasher.computeHash(snapshotDir: snapshot, modelID: id))
        if receipt {
            let manifest = ModelManifest(schemaVersion: 1, modelID: id, version: "v1", r2Prefix: "v2/\(id)",
                aggregateSHA256: hash, totalSizeBytes: 512, fileCount: 1,
                files: [ManifestFile(path: "model.safetensors", sizeBytes: 512, sha256: hash, role: "weight")],
                createdAt: Date(timeIntervalSince1970: 0))
            try ModelDownloader.writeRevisionReceipt(manifest, at: snapshot)
        }
        return AutopilotStartInventory(
            settings: ModelAutopilotSettings(enabled: true, consentRecorded: true,
                selectedModels: [AutopilotDownloadFixture.saved], revision: AutopilotDownloadFixture.revision),
            catalog: [AutopilotBuildEligibilityTests.entry(id, weightHash: hash)], recordedDownloads: [:],
            memoryGb: 64, runtimeCapabilities: [])
    }

    private static func rescanOperatorDownloads(_ loop: ProviderLoop) async {
        await loop.rescanAutopilotOperatorDownloads()
        await loop.autopilotOperatorRescan?.value
    }

    private static func operatorTestID(_ label: String) -> String {
        "darkbloom-test/\(label)-\(UUID().uuidString.prefix(8).lowercased())"
    }

    @Test func aCompletedOperatorDownloadJoinsWithoutARestart() async throws {
        let id = Self.operatorTestID("operator")
        let probe = try await AutopilotDownloadFixture.make()
        let rule = try Self.operatorBuild(probe, id)
        probe.release()
        let fixture = try await AutopilotDownloadFixture.make(startRule: rule)
        defer { fixture.release() }
        _ = try Self.operatorBuild(fixture, id)
        #expect(await fixture.loop.autopilotSetAllows(id) == false)
        await Self.rescanOperatorDownloads(fixture.loop)
        #expect(await fixture.loop.autopilotSetAllows(id))
        #expect(await fixture.loop.autopilotInventoryAwaitingRegistration.contains(id))
    }

    @Test func aBuildThisProcessPublishedOrAPartialOneNeverJoins() async throws {
        let prefetched = Self.operatorTestID("prefetched")
        let partial = Self.operatorTestID("partial")
        let probe = try await AutopilotDownloadFixture.make()
        let prefetchedRule = try Self.operatorBuild(probe, prefetched)
        let partialRule = try Self.operatorBuild(probe, partial, receipt: false)
        probe.release()
        ModelRevisionsPublishedInProcess.shared.record(prefetched)
        for (rule, id, receipt) in [(prefetchedRule, prefetched, true), (partialRule, partial, false)] {
            let fixture = try await AutopilotDownloadFixture.make(startRule: rule)
            _ = try Self.operatorBuild(fixture, id, receipt: receipt)
            await Self.rescanOperatorDownloads(fixture.loop)
            #expect(await fixture.loop.autopilotSetAllows(id) == false)
            fixture.release()
        }
    }

    @Test func withTheSwitchOffTheProviderDoesNotLook() async throws {
        let id = Self.operatorTestID("switch-off")
        let probe = try await AutopilotDownloadFixture.make()
        let rule = try Self.operatorBuild(probe, id)
        probe.release()
        let fixture = try await AutopilotDownloadFixture.make(
            downloads: AutopilotDownloadSettings(joinOperatorDownloads: false), startRule: rule)
        defer { fixture.release() }
        _ = try Self.operatorBuild(fixture, id)
        await Self.rescanOperatorDownloads(fixture.loop)
        #expect(await fixture.loop.autopilotSetAllows(id) == false)
        #expect(await fixture.loop.autopilotOperatorRescanAt == nil)
    }
}
