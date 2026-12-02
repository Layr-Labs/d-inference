import Foundation

/// Why a resident model left memory, as a closed set. The cause is public (a notice line, which unified logging keeps
/// on disk and a support report carries); which model it was stays in the daemon's own state file for `status`.
/// Before this, each cause was only a private info line, which unified logging keeps in memory and redacts, so an
/// advertised model that was not warm could not be explained after the fact.
public enum ResidencyUnloadCause: String, Codable, Sendable, CaseIterable {
    /// `[backend] idle_timeout_mins` elapsed with no request (never with Always Ready, 0).
    case idleTimeout = "idle_timeout"
    /// Every model slot (`max_model_slots`, capped by the advertised count) was in use and another model loaded.
    case slotLimit = "slot_limit"
    /// Free memory was short for another model's load, so the least recently used idle model left.
    case memory = "memory"
    /// An idle model outside the selection made room for a selected model that was waiting to load.
    case selectedRecovery = "selected_recovery"
    /// An Autopilot command unloaded it.
    case autopilot = "autopilot"
    /// An older Autopilot build that a release retired.
    case supersededBuild = "superseded_build"

    var publicNotice: ProviderOperationalMessage {
        switch self {
        case .idleTimeout: .modelUnloadIdleTimeout
        case .slotLimit: .modelUnloadSlotLimit
        case .memory: .modelUnloadMemory
        case .selectedRecovery: .modelUnloadSelectedRecovery
        case .autopilot: .modelUnloadAutopilot
        case .supersededBuild: .modelUnloadSupersededBuild
        }
    }

    /// The words `status` prints after the model.
    public var statusText: String {
        switch self {
        case .idleTimeout: "idle timeout (idle_timeout_mins)"
        case .slotLimit: "every model slot in use for another load (max_model_slots)"
        case .memory: "memory needed to load another model"
        case .selectedRecovery: "made room for a selected model"
        case .autopilot: "Autopilot command"
        case .supersededBuild: "older Autopilot build retired"
        }
    }
}

extension ProviderLoop {
    /// At most this many unloads are kept for `status`, oldest dropped first.
    static let recentUnloadLimit = 8

    /// Records why `modelId` was unloaded: one public notice naming the cause only, and the model, cause and time in
    /// the daemon state (`DaemonState.recentUnloads`). Called only after `unloadModel` returned true, so a record never
    /// describes an unload that did not happen (`unloadModel` declines when a request arrived or the model got busy);
    /// `status` reads it next to the live warm set.
    internal func noteResidencyUnload(_ modelId: String, cause: ResidencyUnloadCause, at now: Date = Date()) {
        logger.notice(cause.publicNotice)
        recentUnloads.append(.init(model: modelId, cause: cause.rawValue, at: now.timeIntervalSince1970))
        if recentUnloads.count > Self.recentUnloadLimit {
            recentUnloads.removeFirst(recentUnloads.count - Self.recentUnloadLimit)
        }
    }
}
