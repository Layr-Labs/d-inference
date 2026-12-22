import Foundation

extension ProviderLoop {
    var autopilotSettings: ModelAutopilotSettings {
        autopilotSettingsOverride ?? loopConfig.config.backend.modelAutopilot
    }

    /// A control-only cluster member holds no solo residency to place, so
    /// saved consent never applies to it: it advertises no participation and
    /// its handlers refuse a lease or command that arrives anyway.
    var autopilotConsented: Bool {
        autopilotSettings.hasConsent && !loopConfig.config.coordinator.privateOnly
            && !isClusterMember
    }

    /// Keep exact cached consent separate from ordinary selected-model updates.
    /// Older coordinators inspect enabled/selected_models even when they do not
    /// understand protocol 3, so suspend wire participation until the
    /// successor joins the Autopilot set: an operator refresh, or its own
    /// verified prefetch.
    var autopilotNeedsInventoryRefresh: Bool {
        autopilotConsented && autopilotSuccessorNeedsInventoryRefresh
            && !ordinaryServingModelIDs.isSubset(of: Set(autopilotModelSet))
    }

    var autopilotManagesResidency: Bool {
        modelAutopilotEnabled || (autopilotConsented && autopilotSettings.paused)
    }

    /// Pins belong to live residency control, an explicit pause, or an accepted
    /// operation. Saved consent alone must not block the restored idle policy.
    var autopilotProtectsPins: Bool {
        autopilotManagesResidency || autopilotCommand != nil
    }

    var autopilotOperationView: DaemonState.AutopilotOperation? {
        let last = autopilotLastCommandId.flatMap { autopilotHistory[$0]?.command }
        guard let command = autopilotCommand ?? last else { return nil }
        return .init(reason: command.reason ?? "coordinator placement", target: command.loadModelId,
            releasing: command.unloadModelIds, elapsedMs: autopilotCommand == nil ? autopilotLastElapsedMs : nil)
    }

    var autopilotPhase: String {
        if autopilotCommand != nil { return modelAutopilotEnabled ? "transitioning" : "recovering" }
        if !autopilotConsented { return "off" }
        if autopilotSettings.paused { return "paused" }
        if autopilotNeedsInventoryRefresh { return "waiting_inventory" }
        if autopilotControlIsValid && autopilotControl?.observeOnly == true { return "shadow" }
        return modelAutopilotEnabled ? "active" : "waiting"
    }

    func autopilotAllowsModel(_ id: String) -> Bool {
        if ordinaryServingModelIDs.contains(id) { return true }
        if !autopilotSettings.enabled {
            return autopilotInventoryModels[id] == nil && operatorFilterAllows(id)
        }
        // Inventory is observational until a valid live lease. Never let
        // waiting, shadow, paused, expired or disconnected control widen it.
        return modelAutopilotEnabled && autopilotSetAllows(id)
            && autopilotInventoryModels[id] != nil
    }

    /// Connection loss and lease expiry both restore the saved idle policy.
    /// The idle tick still defers to accepted commands; explicit pause retains
    /// residency ownership even while the coordinator is unavailable.
    /// Returns `true` when clearing control withdrew at least one non-ordinary
    /// inventory model from `advertisedModels`.
    @discardableResult
    func clearAutopilotControl(relaxReserveAsync: Bool = true) -> Bool {
        guard autopilotControl != nil else { return false }
        autopilotControl = nil
        let withdrew = withdrawInactiveAutopilotModels()
        autopilotGeneration &+= 1
        startIdleMonitor()
        publishModelAutopilotSnapshot()
        if withdrew && relaxReserveAsync && !isShuttingDown {
            Task { [weak self] in
                await self?.relaxAutopilotReserveAfterWithdrawal()
            }
        }
        return withdrew
    }

    /// Relaxes the process activation reserve and regrows surviving slots' KV
    /// grants after non-ordinary Autopilot inventory models leave
    /// `advertisedModels` (e.g. failed target cleanup or control lease clear).
    func relaxAutopilotReserveAfterWithdrawal() async {
        guard !isShuttingDown else { return }
        await refreshActivationReserve()
        if autopilotCommand == nil {
            await resliceGrowSurvivors()
        }
    }

    /// Only the daemon started with this config path reads live policy changes.
    /// Tests and embedded loops with no path never read the user's config.
    func refreshAutopilotSettings() {
        // Withdrawn consent or a pause clears Autopilot's exclusions; a local clear is read here too.
        defer { refreshAutopilotExclusions() }
        guard let path = loopConfig.configPath,
              let config = try? ConfigManager.load(from: path) else { return }
        // A configuration change: every model waiting in the selected-model
        // recovery is checked again, as after an unload.
        if config.backend.enabledModels != savedEnabledModels || config.backend.modelAutopilot != autopilotSettings {
            selectedModelRecovery.makeAllDue(now: .now)
        }
        savedEnabledModels = config.backend.enabledModels
        // Download settings are provider configuration, never consent: they
        // change no control, lease or revision.
        let downloads = config.backend.autopilotDownloads ?? .init()
        if downloads != autopilotDownloadSettings {
            autopilotDownloadSettingsOverride = downloads
            refreshAutopilotDownloadStorage(force: true)
            publishModelAutopilotSnapshot()
        }
        let settings = config.backend.modelAutopilot
        guard settings != autopilotSettings else { return }
        let previouslyManaged = autopilotManagesResidency
        let hadControl = autopilotControl != nil
        autopilotSettingsOverride = settings
        if ordinaryServingModelIDs.isSubset(of: Set(autopilotModelSet)) {
            autopilotSuccessorNeedsInventoryRefresh = false
        }
        autopilotControl = nil
        let withdrew = withdrawInactiveAutopilotModels()
        dropAutopilotCachedBuildsWithoutConsent()
        autopilotGeneration &+= 1
        // Disabling / pausing does not cancel an accepted mutation. Its owner
        // finishes and publishes actual capacity before ordinary changes resume.
        if hadControl || previouslyManaged != autopilotManagesResidency { startIdleMonitor() }
        publishModelAutopilotSnapshot()
        if withdrew && !isShuttingDown {
            Task { [weak self] in
                await self?.relaxAutopilotReserveAfterWithdrawal()
            }
        }
    }

    func handleAutopilotControl(_ control: ModelAutopilotControl) async {
        refreshAutopilotSettings()
        if autopilotNeedsInventoryRefresh {
            if clearAutopilotControl(relaxReserveAsync: false) {
                await relaxAutopilotReserveAfterWithdrawal()
            }
            return
        }
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        guard autopilotConsented, control.revision == autopilotSettings.revision,
              !control.sessionId.isEmpty, control.sessionId.utf8.count <= 128,
              control.expiresAtMs <= now + 200_000 else { return }
        let previouslyManaged = autopilotManagesResidency
        var withdrew = false
        if control.enabled && control.expiresAtMs > now && !autopilotSettings.paused {
            autopilotControl = control
            autopilotGeneration &+= 1
            if previouslyManaged != autopilotManagesResidency
                || (!autopilotManagesResidency && idleMonitorTask == nil) { startIdleMonitor() }
        } else {
            withdrew = clearAutopilotControl(relaxReserveAsync: false)
        }
        if withdrawInactiveAutopilotModels() { withdrew = true }
        restoreAutopilotResidentModels()
        await refreshActivationReserve()
        if withdrew && autopilotCommand == nil {
            await resliceGrowSurvivors()
        }
        await updateAggregateCapacity()
        await coordinatorClient?.sendEventHeartbeat()
        writeDaemonState()
    }
}
