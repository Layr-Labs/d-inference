// Copyright © 2026 Eigen Labs.

import Foundation

/// ProviderLoop -- Autopilot's expiring exclusions (`AutopilotExclusions`).
///
/// An operation that unloads a model with `exclude_seconds` keeps it off this
/// Mac until the expiry. Every IMPLICIT load is refused or skipped meanwhile:
/// the selected-model recovery (`selectedModelRecoveryApplies`), the next
/// start's preload plan (`startupPreloadPlan`), the coordinator's `load_model`
/// and `prefetch_model` (and the download-then-load it starts), and a network
/// request's cold load (refused as busy before acceptance). Every model list
/// sent to the coordinator leaves it out while it is not resident
/// (`AutopilotExclusionFilter`), and it is listed again with a `models_update`
/// when the exclusion ends. An EXPLICIT Autopilot operation that loads the model
/// clears its exclusion first: the newest explicit command wins. The owner's
/// local requests are never refused.
extension ProviderLoop {
    /// Beside the loaded-models file this loop uses, so a loop given a test
    /// location for that file never touches the operator's real store.
    func autopilotExclusionsFileURL() -> URL {
        autopilotExclusionsFileOverride
            ?? loadedModelsFileOverride?.deletingLastPathComponent().appendingPathComponent("autopilot-exclusions.json")
            ?? AutopilotExclusionStore.path()
    }

    /// Whether `id` is kept off this Mac now. Only under saved consent while
    /// Autopilot is not paused, and never for a model the operator keeps: an
    /// Autopilot pin, the `model` pin (both in `autopilotPinnedModels`) or a
    /// `preload_models` entry.
    func autopilotExcludes(_ id: String) -> Bool {
        guard autopilotConsented, !autopilotSettings.paused,
              !autopilotPinnedModels.contains(id),
              !loopConfig.config.backend.preloadModels.contains(id)
        else { return false }
        return autopilotExclusions.excludes(id, nowMs: Self.autopilotNowMs)
    }

    /// The active exclusions the snapshot reports, by model.
    var reportedAutopilotExclusions: [ModelAutopilotHold] {
        autopilotExclusions.active(nowMs: Self.autopilotNowMs).keys
            .filter { autopilotExcludes($0) }
            .sorted()
            .compactMap { id in autopilotExclusions.expiresAtMs[id].map { ModelAutopilotHold(modelId: id, expiresAtMs: $0) } }
    }

    /// Reads the store: at start, on every policy refresh and on the capacity
    /// tick, so a local `darkbloom autopilot clear-exclusion` takes effect.
    /// Withdrawn consent or a pause clears the store. Only a serving loop reads
    /// or writes the file.
    func refreshAutopilotExclusions() {
        guard loadedModelsPersistenceEnabled else { return }
        let url = autopilotExclusionsFileURL()
        let read = AutopilotExclusionStore.read(from: url)
        if read.unreadable { logger.warning("Autopilot exclusion store unreadable; no exclusions apply") }
        let nowMs = Self.autopilotNowMs
        if !autopilotConsented || autopilotSettings.paused {
            autopilotExclusions = read.exclusions.expiresAtMs.isEmpty ? read.exclusions
                : AutopilotExclusionStore.update(at: url, nowMs: nowMs) { $0.clear() }
        } else if read.exclusions.active(nowMs: nowMs) != read.exclusions.expiresAtMs {
            autopilotExclusions = AutopilotExclusionStore.update(at: url, nowMs: nowMs) { _ in }
        } else {
            autopilotExclusions = read.exclusions
        }
        syncAutopilotExclusionFilter()
    }

    /// On the capacity tick: re-reads the store; a model whose exclusion ended
    /// (expiry or a local clear) is listed again on the live session with a
    /// `models_update`, the path that adds a model without re-registering
    /// (`ProviderLoop+PrefetchPublication.swift`, `advertiseModel`).
    func relistEndedAutopilotExclusions() {
        guard loadedModelsPersistenceEnabled else { return }
        let hiddenBefore = autopilotHiddenModels
        refreshAutopilotExclusions()
        for id in hiddenBefore.subtracting(autopilotHiddenModels).sorted() {
            if let info = advertisedModels[id] { outboundSend?.send(.modelsUpdate(models: [info])) }
        }
    }

    /// After an operation unloaded `victim`: records the command's exclusion,
    /// if it asked for one, and takes the model out of the recovery.
    func recordAutopilotExclusion(_ victim: String, by command: ModelAutopilotCommand) {
        guard let seconds = command.excludeSeconds, seconds > 0 else { return }
        let nowMs = Self.autopilotNowMs
        if loadedModelsPersistenceEnabled {
            autopilotExclusions = AutopilotExclusionStore.update(at: autopilotExclusionsFileURL(), nowMs: nowMs) {
                $0.record([victim], seconds: seconds, nowMs: nowMs)
            }
        } else {
            autopilotExclusions.record([victim], seconds: seconds, nowMs: nowMs)
        }
        selectedModelRecovery.remove(victim)
        syncAutopilotExclusionFilter()
    }

    /// An explicit Autopilot operation that loads `target` clears its exclusion
    /// first: the newest explicit coordinator command wins.
    func clearAutopilotExclusionForExplicitLoad(_ target: String) {
        guard autopilotExclusions.expiresAtMs[target] != nil else { return }
        if loadedModelsPersistenceEnabled {
            autopilotExclusions = AutopilotExclusionStore.update(at: autopilotExclusionsFileURL(),
                                                                 nowMs: Self.autopilotNowMs) { $0.remove([target]) }
        } else {
            autopilotExclusions.remove([target])
        }
        syncAutopilotExclusionFilter()
    }

    /// The ids every model list leaves out: kept off and not resident. Only
    /// the loop `run()` started publishes them to the process-wide filter.
    func syncAutopilotExclusionFilter() {
        autopilotHiddenModels = Set(reportedAutopilotExclusions.map(\.modelId).filter { modelSlots[$0] == nil })
        if publishesAutopilotExclusionFilter { AutopilotExclusionFilter.set(autopilotHiddenModels) }
    }

    /// Tests only: an exclusion of `seconds` for `id`, stored as an operation's unload records it.
    func setAutopilotExclusionForTesting(_ id: String, seconds: Int) {
        let nowMs = Self.autopilotNowMs
        if loadedModelsPersistenceEnabled {
            autopilotExclusions = AutopilotExclusionStore.update(at: autopilotExclusionsFileURL(), nowMs: nowMs) {
                $0.record([id], seconds: seconds, nowMs: nowMs)
            }
        } else {
            autopilotExclusions.record([id], seconds: seconds, nowMs: nowMs)
        }
        syncAutopilotExclusionFilter()
    }

    /// Tests only: the live session's send, as serving installs it.
    func setOutboundSendForTesting(_ send: SendHandle) {
        outboundSend = send
    }
}
