import Foundation
import Testing
@testable import ProviderCore

@Suite("Autopilot snapshot persistence and wire coding")
struct AutopilotSnapshotCodingTests {
    private func snapshot() -> ModelAutopilotSnapshot {
        var value = ModelAutopilotSnapshot(enabled: true, minDwellSeconds: 180,
            pinnedModels: ["gemma"], maxModelSlots: 3,
            residentModels: [.init(modelId: "gemma", residentSeconds: 120, idleSeconds: 60,
                weightsGb: 17.4, residentGb: 14.8)], freeForLoadNoEvictGb: 22,
            activeCommandId: "active", lastCommandId: "previous", lastCommandStatus: .succeeded)
        value.consentEnabled = true
        value.observeOnly = true
        value.sessionId = "test-session"
        value.revision = "test-revision"
        value.selectedModels = ["gemma", "qwen"]
        value.loadHistory = [.init(modelId: "gemma", loadMs: 2000, measuredAtMs: 10000, weightHash: "test-hash")]
        value.lastElapsedMs = 3000
        value.lastReleaseMs = 1000
        value.lastLoadMs = 2000
        return value
    }

    @Test func enrolledDaemonStateRemainsReadable() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("autopilot-state-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let expected = snapshot()
        let state = DaemonState(pid: 123, processIdentity: .init(pid: 123, startTimeMicros: 90_000_000),
            version: "test", writtenAt: 100, startedAt: 90, warmModels: ["gemma"],
            lifecycle: .init(outcome: .serving), autopilot: expected, autopilotPhase: "shadow")
        DaemonStateFile.write(state, to: url)
        let actual = try #require(DaemonStateFile.read(from: url))
        #expect(actual == state)
        #expect(actual.processIdentity == state.processIdentity)
        #expect(actual.lifecycle?.outcome == .serving)
        #expect(actual.pid == 123)
        #expect(actual.warmModels == ["gemma"])
        #expect(actual.autopilot == expected)
        #expect(actual.autopilotPhase == "shadow")
    }

    @Test func newSnapshotsRemainReadableByThePreUpdateWatchdog() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let expected = DaemonState(pid: 123, version: "0.9.16", writtenAt: 100, startedAt: 90,
            autopilot: snapshot(), autopilotPhase: "shadow")
        let data = try encoder.encode(expected)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["autopilot"] == nil)
        #expect(json["autopilot_state"] != nil)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let old = try decoder.decode(LegacyAutopilotDaemonState.self, from: data)
        #expect(old.version == "0.9.16")
        #expect(old.writtenAt == 100)
        #expect(old.autopilot == nil)
        #expect(try decoder.decode(DaemonState.self, from: data) == expected)
    }

    @Test func previousReleaseSnapshotsStillDecodeIncludingAutopilot() throws {
        let expected = DaemonState(pid: 123, version: "0.9.15", writtenAt: 100, startedAt: 90,
            autopilot: snapshot(), autopilotPhase: "shadow")
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var old = try #require(JSONSerialization.jsonObject(with: encoder.encode(expected)) as? [String: Any])
        old["autopilot"] = old.removeValue(forKey: "autopilot_state")
        let data = try JSONSerialization.data(withJSONObject: old)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        #expect(throws: DecodingError.self) { try decoder.decode(LegacyAutopilotDaemonState.self, from: data) }
        #expect(try decoder.decode(DaemonState.self, from: data) == expected)
    }

    @Test(arguments: [false, true], [false, true])
    func snapshotDecodesWireAndDaemonKeyStrategies(convertSnakeCase: Bool, consentEnabled: Bool) throws {
        var expected = snapshot()
        expected.consentEnabled = consentEnabled
        let data = try JSONEncoder().encode(expected)
        let decoder = JSONDecoder()
        if convertSnakeCase { decoder.keyDecodingStrategy = .convertFromSnakeCase }
        #expect(try decoder.decode(ModelAutopilotSnapshot.self, from: data) == expected)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["observe_only"] as? Bool == true)
        #expect(json["observeOnly"] == nil)
        #expect(json["consent_enabled"] as? Bool == consentEnabled)
        #expect(json["consentEnabled"] == nil)
        #expect(json["protocol"] as? Int == 3)
        let residents = try #require(json["resident_models"] as? [[String: Any]])
        #expect(residents.first?["resident_gb"] as? Double == 14.8)
        let history = try #require(json["load_history"] as? [[String: Any]])
        #expect(history.first?["weight_hash"] as? String == "test-hash")
    }

    @Test(arguments: [false, true], [false, true])
    func absentOptionalFieldsRemainAbsent(convertSnakeCase: Bool, enabled: Bool) throws {
        let expected = ModelAutopilotSnapshot(enabled: enabled)
        let data = try JSONEncoder().encode(expected)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["consent_enabled"] == nil)
        #expect(json["consentEnabled"] == nil)
        #expect(json["plannable"] == nil && json["unplannable_reason"] == nil)
        let decoder = JSONDecoder()
        if convertSnakeCase { decoder.keyDecodingStrategy = .convertFromSnakeCase }
        let decoded = try decoder.decode(ModelAutopilotSnapshot.self, from: data)
        #expect(decoded == expected)
        #expect(decoded.consentEnabled == nil)
        #expect(decoded.plannable == nil && decoded.unplannableReason == nil)
    }

    /// A snapshot written before the planning fields (an older provider's heartbeat, an older daemon-state file)
    /// still decodes, as plannable.
    @Test(arguments: [false, true])
    func aSnapshotWithoutPlanningFieldsStillDecodes(convertSnakeCase: Bool) throws {
        var current = snapshot()
        current.plannable = false
        current.unplannableReason = ModelAutopilotUnplannableReason.shippingProfile.rawValue
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
        #expect(json["plannable"] as? Bool == false && json["unplannable_reason"] as? String == "shipping_profile")
        json["plannable"] = nil
        json["unplannable_reason"] = nil
        let decoder = JSONDecoder()
        if convertSnakeCase { decoder.keyDecodingStrategy = .convertFromSnakeCase }
        let old = try JSONSerialization.data(withJSONObject: json)
        let decoded = try decoder.decode(ModelAutopilotSnapshot.self, from: old)
        #expect(decoded == snapshot())
        #expect(decoded.plannable == nil && decoded.unplannableReason == nil)
    }

    /// `plannable: false` and its closed reason round-trip under both key strategies and through the daemon-state
    /// file.
    @Test(arguments: [false, true])
    func planningFieldsUseSnakeCaseAndDecodeBothKeyStrategies(convertSnakeCase: Bool) throws {
        var expected = snapshot()
        expected.plannable = false
        expected.unplannableReason = ModelAutopilotUnplannableReason.shippingProfile.rawValue
        let data = try JSONEncoder().encode(expected)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["plannable"] as? Bool == false)
        #expect(json["unplannable_reason"] as? String == "shipping_profile")
        #expect(json["unplannableReason"] == nil)
        let decoder = JSONDecoder()
        if convertSnakeCase { decoder.keyDecodingStrategy = .convertFromSnakeCase }
        #expect(try decoder.decode(ModelAutopilotSnapshot.self, from: data) == expected)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("autopilot-plannable-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let state = DaemonState(pid: 123, version: "test", writtenAt: 100, startedAt: 90, autopilot: expected)
        DaemonStateFile.write(state, to: url)
        #expect(try #require(DaemonStateFile.read(from: url)).autopilot == expected)
        #expect(ModelAutopilotUnplannableReason.allCases.map(\.rawValue) == ["shipping_profile"])
    }

    @Test(arguments: [false, true])
    func providerReportFieldsUseSnakeCaseAndDecodeBothKeyStrategies(convertSnakeCase: Bool) throws {
        var expected = snapshot()
        expected.capabilities = ["inventory_adoption", "placement_holds", "busy_reasons"]
        expected.adoptedModels = ["qwen"]
        expected.heldModels = [.init(modelId: "gemma", expiresAtMs: 1_000)]
        expected.busyReasons = ["startup_preload", "load_gate"]
        expected.busyReason = "startup_preload"
        expected.busySinceMs = 500
        expected.transitionStalls = [.init(transition: "startup_preload", count: 2, lastAgeMs: 601_000)]
        let data = try JSONEncoder().encode(expected)
        let decoder = JSONDecoder()
        if convertSnakeCase { decoder.keyDecodingStrategy = .convertFromSnakeCase }
        #expect(try decoder.decode(ModelAutopilotSnapshot.self, from: data) == expected)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["adopted_models"] as? [String] == ["qwen"])
        #expect(json["busy_reason"] as? String == "startup_preload")
        #expect(json["busy_since_ms"] as? Int == 500)
        let held = try #require(json["held_models"] as? [[String: Any]])
        #expect(held.first?["model_id"] as? String == "gemma")
        #expect(held.first?["expires_at_ms"] as? Int == 1_000)
        let stalls = try #require(json["transition_stalls"] as? [[String: Any]])
        #expect(stalls.first?["last_age_ms"] as? Int == 601_000)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("autopilot-report-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let state = DaemonState(pid: 123, version: "test", writtenAt: 100, startedAt: 90, autopilot: expected)
        DaemonStateFile.write(state, to: url)
        #expect(try #require(DaemonStateFile.read(from: url)).autopilot == expected)
    }

    @Test(arguments: [false, true])
    func missingRequiredFieldsAreStillRejected(convertSnakeCase: Bool) throws {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as? [String: Any])
        json.removeValue(forKey: "observe_only")
        let data = try JSONSerialization.data(withJSONObject: json)
        let decoder = JSONDecoder()
        if convertSnakeCase { decoder.keyDecodingStrategy = .convertFromSnakeCase }
        #expect(throws: DecodingError.self) { try decoder.decode(ModelAutopilotSnapshot.self, from: data) }
    }
}
