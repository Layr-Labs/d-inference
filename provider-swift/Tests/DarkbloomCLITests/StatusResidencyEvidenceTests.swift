import Foundation
import ProviderCore
import Testing

@testable import darkbloom

/// `status` tells the four states apart: advertised (the daemon's set), warm (resident now), why an advertised
/// model is not warm (the daemon's last unload decision for it, or the model-slot limit), and nothing for a model
/// that never left. Always Ready (idle_timeout_mins = 0) turns off only the idle timeout: a slot-limit or memory
/// unload still shows as such.
@Suite("Status residency evidence")
struct StatusResidencyEvidenceTests {
    private func state(warm: [String], advertised: [String], unloads: [(String, ResidencyUnloadCause, Double)])
        -> DaemonState
    {
        var state = DaemonState(pid: 1, version: "test", writtenAt: 1_000, startedAt: 0, warmModels: warm,
                                advertisedModels: advertised)
        state.recentUnloads = unloads.isEmpty ? nil
            : unloads.map { DaemonState.UnloadRecord(model: $0.0, cause: $0.1.rawValue, at: $0.2) }
        return state
    }

    @Test func eachColdAdvertisedModelShowsItsLatestUnloadCause() {
        let lines = Status.unloadLines(
            state: state(warm: ["warm"], advertised: ["warm", "a", "b", "c"], unloads: [
                ("a", .idleTimeout, 100), ("b", .slotLimit, 200), ("a", .memory, 400), ("warm", .memory, 450)]),
            now: 1_000)
        #expect(lines == ["Last unloaded: a (memory needed to load another model, 10m ago); "
            + "b (every model slot in use for another load (max_model_slots), 13m ago)"])
    }

    @Test func alwaysReadyStillExplainsSlotAndMemoryUnloadsAndNamesNoIdleCause() {
        let lines = Status.unloadLines(
            state: state(warm: ["a"], advertised: ["a", "b", "c", "d"], unloads: [
                ("b", .slotLimit, 900), ("c", .memory, 950), ("d", .selectedRecovery, 990)]),
            now: 1_000)
        let text = lines.joined()
        #expect(text.contains("b (every model slot in use"))
        #expect(text.contains("c (memory needed"))
        #expect(text.contains("d (made room for a selected model"))
        #expect(!text.contains("idle timeout"))
    }

    @Test func nothingIsPrintedWithoutRecordsOrWhenEveryUnloadedModelIsWarmAgain() {
        #expect(Status.unloadLines(state: state(warm: ["a"], advertised: ["a"], unloads: []), now: 1).isEmpty)
        #expect(Status.unloadLines(
            state: state(warm: ["a"], advertised: ["a"], unloads: [("a", .memory, 1)]), now: 2).isEmpty)
    }

    @Test func anUnknownCauseFromANewerDaemonReadsAsOther() {
        var record = state(warm: [], advertised: ["a"], unloads: [])
        record.recentUnloads = [DaemonState.UnloadRecord(model: "a", cause: "something_new", at: 0)]
        #expect(Status.unloadLines(state: record, now: 60) == ["Last unloaded: a (other, 1m ago)"])
    }

    @Test func fourAdvertisedWithTheDefaultThreeSlotsCannotAllBeWarm() {
        let lines = Status.slotLimitLines(advertised: ["a", "b", "c", "d"], configuredMaxModelSlots: 3)
        #expect(lines.count == 1)
        #expect(lines.first?.contains("Model slots: 3 (max_model_slots); 4 models advertised, so at most 3") == true)
        #expect(Status.slotLimitLines(advertised: ["a", "b", "c"], configuredMaxModelSlots: 3).isEmpty)
        #expect(Status.slotLimitLines(advertised: ["a", "a", "b", "c"], configuredMaxModelSlots: 3).isEmpty)
        #expect(Status.slotLimitLines(advertised: nil, configuredMaxModelSlots: 1).isEmpty)
        #expect(BackendSettings().maxModelSlots == 3)
    }
}
