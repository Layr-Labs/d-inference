import Foundation

/// Pure, fail-closed validation before the runtime reserves the transition.
/// Runtime repeats this against live state after its memory-sampling await.
public enum ModelAutopilotPolicy {
    public static func rejection(command: ModelAutopilotCommand, snapshot: ModelAutopilotSnapshot,
                                 busy: Bool, nowMs: Int64) -> String? {
        guard snapshot.enabled, snapshot.protocolVersion == 3, snapshot.cachedOnly else { return "not_opted_in" }
        guard snapshot.active, !snapshot.observeOnly, !snapshot.paused, !snapshot.revision.isEmpty,
              command.revision == snapshot.revision, command.sessionId == snapshot.sessionId else { return "inactive_session" }
        if let target = command.loadModelId, !snapshot.selectedModels.contains(target) { return "model_not_selected" }
        if let reason = command.reason, !["demand", "bootstrap", "protected_floor", "idle_surplus"].contains(reason) { return "invalid_command" }
        guard !command.commandId.isEmpty, command.commandId.utf8.count <= 64,
              command.unloadModelIds.count <= 32,
              command.expectedResidentModels.count <= 32,
              Set(command.unloadModelIds).count == command.unloadModelIds.count,
              Set(command.expectedResidentModels).count == command.expectedResidentModels.count,
              command.loadModelId?.isEmpty != true,
              command.loadModelId != nil || !command.unloadModelIds.isEmpty,
              command.leaseSeconds >= 0, command.leaseSeconds <= 86_400,
              (0...86_400).contains(command.holdSeconds ?? 0),
              // A hold protects only a loaded target.
              (command.holdSeconds ?? 0) == 0 || command.loadModelId != nil,
              (0...86_400).contains(command.excludeSeconds ?? 0),
              // An exclusion keeps only unloaded models off.
              (command.excludeSeconds ?? 0) == 0 || !command.unloadModelIds.isEmpty,
              !command.unloadModelIds.contains(where: { $0.isEmpty }),
              !(command.loadModelId.map { command.unloadModelIds.contains($0) } ?? false)
        else { return "invalid_command" }
        guard Set(command.unloadModelIds).isSubset(of: Set(snapshot.selectedModels)) else { return "model_not_selected" }
        guard command.expiresAtMs > nowMs,
              command.expiresAtMs <= nowMs.addingReportingOverflow(300_000).partialValue
        else { return "expired_command" }
        guard !busy else { return "provider_busy" }
        let residents = Set(snapshot.residentModels.map(\.modelId))
        guard residents == Set(command.expectedResidentModels),
              Set(command.unloadModelIds).isSubset(of: residents)
        else { return "residency_changed" }
        guard Set(snapshot.pinnedModels).isDisjoint(with: command.unloadModelIds) else { return "pinned_model" }
        for victim in snapshot.residentModels where command.unloadModelIds.contains(victim.modelId) {
            guard victim.residentSeconds >= snapshot.minDwellSeconds,
                  victim.idleSeconds >= snapshot.minIdleSeconds else { return "minimum_dwell" }
        }
        let added = command.loadModelId.map { residents.contains($0) ? 0 : 1 } ?? 0
        guard residents.count - command.unloadModelIds.count + added <= snapshot.maxModelSlots else { return "slot_capacity" }
        return nil
    }
}
