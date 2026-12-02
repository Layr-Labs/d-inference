import Foundation
import ProviderCore
import Testing

@testable import darkbloom

/// The residency line a support report carries lets a reader tell a load failure (a failure record with its time),
/// an unload (its cause and time) and no dispatch (the link up, no request since a time) apart, without any log
/// text: the model-load failure's message, paths and URLs never appear.
@Suite("Report residency line")
struct ReportResidencyEvidenceTests {
    private func object(_ data: Data) throws -> [String: Any] {
        #expect(data.last == UInt8(ascii: "\n"))
        #expect(data.filter { $0 == UInt8(ascii: "\n") }.count == 1)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func noStateFileIsSaidPlainly() throws {
        let line = try object(ReportResidencyEvidence.line(state: nil))
        #expect(line["source"] as? String == "darkbloom.residency_state")
        #expect(line["state"] as? String == "absent")
        #expect(line.count == 2)
    }

    @Test func stagesAreSeparableAndNoMessageOrPathIsIncluded() throws {
        var state = DaemonState(
            pid: 7, version: "0.10.21", writtenAt: 5_000, startedAt: 1_000,
            warmModels: ["acme/warm"], advertisedModels: ["acme/warm", "acme/cold", "/Users/someone/models/local"],
            servingSelection: ["acme/warm", "acme/cold"],
            lastModelLoadError: .init(model: "acme/cold", message: "Insufficient memory at /Users/someone/x", at: 4_000),
            coordinatorConnection: .init(connected: true, since: 1_100, connections: 1, lastRequestAt: 3_000))
        state.recentUnloads = [
            .init(model: "acme/cold", cause: ResidencyUnloadCause.memory.rawValue, at: 3_500),
            .init(model: "acme/warm", cause: "something_new", at: 3_600),
            .init(model: "https://example.invalid/model", cause: "slot_limit", at: 3_700),
        ]
        let data = ReportResidencyEvidence.line(state: state)
        let text = String(decoding: data, as: UTF8.self)
        for leak in ["/Users/", "Insufficient memory", "example.invalid"] { #expect(!text.contains(leak)) }
        let line = try object(data)
        #expect(line["state"] as? String == "present")
        #expect(line["advertised_models"] as? [String] == ["acme/cold", "acme/warm"])
        #expect(line["selected_models"] as? [String] == ["acme/cold", "acme/warm"])
        #expect(line["warm_models"] as? [String] == ["acme/warm"])
        #expect(line["unshown_models"] as? Int == 2)
        let unloads = try #require(line["recent_unloads"] as? [[String: Any]])
        #expect(unloads.map { $0["cause"] as? String } == ["memory", "other"])
        let failure = try #require(line["last_model_load_failure"] as? [String: Any])
        #expect(failure["model"] as? String == "acme/cold" && failure["at"] as? Int == 4_000 && failure.count == 2)
        #expect(line["coordinator_connected"] as? Bool == true)
        #expect(line["coordinator_last_request_at"] as? Int == 3_000)
    }

    /// Model IDs are shown only by an allow pattern (catalog-style org/name); every other shape is only counted.
    @Test(arguments: residencyAllowPatternRows)
    func modelIDsAreShownOnlyByAnAllowPattern(id: String, shown: Bool) throws {
        #expect(ReportResidencyEvidence.isSafeToShow(id) == shown, "\(id.debugDescription)")
        let state = DaemonState(pid: 1, version: "t", writtenAt: 1, startedAt: 1, warmModels: [id],
                                advertisedModels: [id])
        let line = try object(ReportResidencyEvidence.line(state: state))
        #expect((line["warm_models"] as? [String] ?? []).contains(id) == shown)
        #expect((line["advertised_models"] as? [String] ?? []).contains(id) == shown)
        #expect(line["unshown_models"] as? Int == (shown ? 0 : 2))
    }

    /// A model the provider never advertised (loaded only on this Mac, say through the local API) is only counted,
    /// even with a catalog-style ID: as warm, selected, unloaded and as the last model-load failure.
    @Test func aModelThatWasNeverAdvertisedIsOnlyCounted() throws {
        var state = DaemonState(
            pid: 7, version: "t", writtenAt: 5_000, startedAt: 1_000,
            warmModels: ["acme/served", "acme-internal-legal-v2"], advertisedModels: ["acme/served"],
            servingSelection: ["acme/served", "acme-internal-legal-v2"],
            lastModelLoadError: .init(model: "acme-internal-legal-v2", message: "load failed", at: 4_000))
        state.recentUnloads = [.init(model: "acme-internal-legal-v2", cause: "memory", at: 3_500)]
        let data = ReportResidencyEvidence.line(state: state)
        #expect(!String(decoding: data, as: UTF8.self).contains("acme-internal-legal-v2"))
        let line = try object(data)
        #expect(line["advertised_models"] as? [String] == ["acme/served"])
        #expect(line["warm_models"] as? [String] == ["acme/served"])
        #expect(line["selected_models"] as? [String] == ["acme/served"])
        #expect((line["recent_unloads"] as? [Any])?.isEmpty == true)
        #expect(line["last_model_load_failure"] == nil)
        #expect(line["unshown_models"] as? Int == 4)
    }
}

/// The allow-pattern rows (model ID, shown), typed up front: as one untyped tuple literal in the test's arguments,
/// the compiler could not type-check them in reasonable time.
private let residencyAllowPatternRows: [(String, Bool)] = {
    let x64: String = String(repeating: "x", count: 64)
    let x65: String = String(repeating: "x", count: 65)
    let org128: String = "o/" + String(repeating: "x", count: 128)
    let org129: String = "o/" + String(repeating: "x", count: 129)
    let shown: [String] = [
        "gemma-4-26b-qat-4bit", "mlx-community/gemma-4-26B-A4B-it-qat-4bit", "thinkingmachines/Inkling-2-Mini",
        x64, org128,
    ]
    let counted: [String] = [
        x65, org129, "a@b", "C:x", "a/b/c", "x?y", "%2F", "a/..", "a/.hidden", "a+b", "a..b", "/Users/someone/m", "~/m",
        "https://example.invalid/m", "has space", "", "caf\u{e9}",
    ]
    let shownRows: [(String, Bool)] = shown.map { id in (id, true) }
    let countedRows: [(String, Bool)] = counted.map { id in (id, false) }
    return shownRows + countedRows
}()
