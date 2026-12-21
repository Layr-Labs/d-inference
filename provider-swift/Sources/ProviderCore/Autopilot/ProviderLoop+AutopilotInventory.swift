import Foundation

extension ProviderLoop {
    func autopilotModelInfo(_ id: String) -> ModelInfo? {
        advertisedModels[id] ?? autopilotInventoryModels[id]
    }

    /// Withdraws non-ordinary Autopilot inventory models from `advertisedModels`:
    ///   * Without a live control lease (`!modelAutopilotEnabled`), any
    ///     non-ordinary inventory model that is neither the active command's
    ///     load target, awaiting startup relaunch settlement, nor a validly
    ///     adopted resident slot is withdrawn.
    ///   * Even WITH a live control lease (`modelAutopilotEnabled == true`),
    ///     any non-ordinary inventory model with no resident slot
    ///     (`modelSlots[id] == nil`) that is neither the active command's load
    ///     target nor awaiting startup relaunch settlement is withdrawn so
    ///     unloaded or failed-load targets never leak in `advertisedModels`
    ///     (which would disable warm-direct WorkFIFO and inflate
    ///     `resolvedActivationReserveBytes`).
    /// Returns `true` when at least one model was removed from `advertisedModels`.
    @discardableResult
    func withdrawInactiveAutopilotModels() -> Bool {
        var withdrewAny = false
        for id in Array(advertisedModels.keys)
        where autopilotInventoryModels[id] != nil && !ordinaryServingModelIDs.contains(id)
            && autopilotCommand?.loadModelId != id
            && !autopilotRelaunchKept.contains(id) {
            if modelSlots[id] == nil || (!modelAutopilotEnabled && !autopilotAdoptionIsValid(id)) {
                advertisedModels.removeValue(forKey: id)
                withdrewAny = true
            }
        }
        return withdrewAny
    }

    /// A new lease may resume already resident models. These IDs already belong
    /// to the reserve basis; cold candidates require an explicit owned command.
    func restoreAutopilotResidentModels() {
        guard modelAutopilotEnabled else { return }
        for id in modelSlots.keys where autopilotSetAllows(id) && advertisedModels[id] == nil {
            if let model = autopilotInventoryModels[id], failedSelfTestHashes[id] == nil,
                !retiringModels.contains(id) { advertisedModels[id] = model }
        }
    }

    /// True when the target cannot be published after its victims retire:
    /// not in the inventory, no weight hash, a recorded failed self-test, or
    /// mid-retirement. Checked before any victim is unloaded.
    func autopilotTargetUnavailable(_ target: String) -> Bool {
        guard let model = autopilotInventoryModels[target], model.weightHash?.isEmpty == false else { return true }
        return failedSelfTestHashes[target] != nil || retiringModels.contains(target)
    }

    func autopilotTargetReserve(_ target: String) -> UInt64 {
        UnifiedMemoryCap.resolvedActivationReserveBytes(
            modelIDs: Array(advertisedModels.keys) + Array(modelSlots.keys)
                + Array(modelsLoading) + [target])
    }

    /// Prove that the target's floor leaves all non-victims serviceable before
    /// the first destructive step. The owned command excludes competing loads.
    func preflightAutopilotTarget(_ command: ModelAutopilotCommand) async throws {
        guard let target = command.loadModelId, advertisedModels[target] == nil else { return }
        await acquireResliceGate()
        defer { releaseResliceGate() }
        try checkAutopilotLoadOwnership(command.commandId)
        guard await reserveRaiseKeepsSurvivorsServiceable(
            reserveBytes: autopilotTargetReserve(target),
            excludingModelIDs: Set(command.unloadModelIds)) else {
            throw InferenceError.modelLoadFailed("autopilot_activation_reserve")
        }
        try checkAutopilotLoadOwnership(command.commandId)
    }

    /// Publish only the accepted command's target, after its victims retire.
    /// Match ordinary verified publication: own the reslice gate, check live
    /// survivors, pin the reserve across suspension, raise, then advertise.
    func prepareAutopilotTarget(_ command: ModelAutopilotCommand) async throws {
        guard let target = command.loadModelId, advertisedModels[target] == nil else { return }
        guard !autopilotTargetUnavailable(target), let model = autopilotInventoryModels[target] else {
            throw InferenceError.modelLoadFailed("model_not_cached")
        }
        await acquireResliceGate()
        defer { releaseResliceGate() }
        try checkAutopilotLoadOwnership(command.commandId)
        let reserve = autopilotTargetReserve(target)
        guard modelsLoading.isEmpty,
            await reserveRaiseKeepsSurvivorsServiceable(reserveBytes: reserve) else {
            throw InferenceError.modelLoadFailed("autopilot_activation_reserve")
        }
        try checkAutopilotLoadOwnership(command.commandId)
        beginModelAdvertisementOccurrence(target)
        pendingAdvertise.insert(target)
        await pushActivationReserve(reserve)
        do {
            try checkAutopilotLoadOwnership(command.commandId)
            guard !retiringModels.contains(target), failedSelfTestHashes[target] == nil,
                autopilotInventoryModels[target] == model else {
                throw InferenceError.modelLoadFailed("model_inventory_changed")
            }
            advertisedModels[target] = model
            pendingAdvertise.remove(target)
            await refreshActivationReserve()
            await resliceGrowSurvivorsLocked()
        } catch {
            pendingAdvertise.remove(target)
            await refreshActivationReserve()
            throw error
        }
    }
}
