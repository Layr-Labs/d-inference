import Foundation

extension ProviderLoop {
    /// Default-off transactional selection path. `applyModelSelection` calls
    /// this only when `DARKBLOOM_MODEL_HOTSWAP_ARCH` is affirmatively set.
    ///
    /// It plans the retire/publish steps with `ModelHotSwapPlanner` before the
    /// first destructive unload (a target over the memory cap is refused with
    /// nothing retired), executes retirements in the plan's largest-first
    /// order, publishes the selection exactly as the parent path does, and
    /// schedules restoration of previously resident models if a retirement
    /// fails before publication.
    internal func applyModelSelectionHotSwap(
        _ selection: ProviderModelSwitchValidation.Result
    ) async throws {
        let models = selection.models
        try checkModelSwitchOwnership()
        try validateModelSwitchSelfTests(models)
        guard !isLoadingAny, modelsLoading.isEmpty else {
            throw ModelSelectionFailure("A model load is still in progress.")
        }
        isLoadingAny = true
        transitionGenerations.begin(.modelLoading)
        defer {
            isLoadingAny = false
            releaseLoadGateWaiters()
        }

        let snapshot = hotSwapSelectionSnapshot(models: models)
        let plan = ModelHotSwapPlanner.planSelection(
            models: snapshot.models, residents: snapshot.residents, memory: snapshot.memory)
        let body: ModelHotSwapPlanBody
        switch plan {
        case .refused(let refusal):
            throw ModelSelectionFailure(refusal.message)
        case .planned(let planned):
            body = planned
        }

        let next = Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0) })
        let retiring = Set(body.retirements.map(\.modelID))
        let reserve = UnifiedMemoryCap.resolvedActivationReserveBytes(modelIDs: models.map(\.id))
        await acquireResliceGate()
        let serviceable = await reserveRaiseKeepsSurvivorsServiceable(
            reserveBytes: reserve, excludingModelIDs: retiring)
        releaseResliceGate()
        try checkModelSwitchOwnership()
        guard serviceable else {
            throw ModelSelectionFailure(
                "The selected models' activation reserve would leave a resident model without enough KV memory. Choose a smaller serving set.")
        }

        var retiredResidents: [String] = []
        do {
            for retirement in body.retirements {
                let modelID = retirement.modelID
                let wasResident = modelSlots[modelID] != nil
                let wasUnloading = modelsUnloading.contains(modelID)
                guard wasResident || wasUnloading else { continue }
                _ = await unloadModel(modelID)
                if modelsUnloading.contains(modelID) {
                    await waitForModelUnload(modelID)
                }
                try checkModelSwitchOwnership()
                if wasResident, modelSlots[modelID] == nil {
                    retiredResidents.append(modelID)
                }
            }
        } catch {
            scheduleHotSwapResidentRestore(retiredResidents)
            throw error
        }

        await acquireResliceGate()
        defer { releaseResliceGate() }
        try checkModelSwitchOwnership()
        advertisedModels = next
        ordinaryServingModelIDs = Set(next.keys)
        operatorModelFilter = Set(next.keys)
        modelHashes = Dictionary(uniqueKeysWithValues: models.compactMap { model in
            model.weightHash.map { (model.id, $0) }
        })
        liveModelHashes = modelHashes
        modelHashFingerprints = selection.fingerprints
        if let error = lastModelLoadError, next[error.model] == nil { lastModelLoadError = nil }
        syncWarmModelState()
        await refreshActivationReserve()
        await resliceGrowSurvivorsLocked()
        await updateAggregateCapacity()
        persistLoadedModelSet()
        logger.info(
            "Hot-swap selection applied: \(models.count) selected, \(body.retirements.count) retired, \(body.loads.count) load(s) on demand")
    }

    private struct HotSwapSelectionSnapshot {
        let models: [ModelHotSwapModel]
        let residents: [ModelHotSwapResident]
        let memory: ModelHotSwapMemory
    }

    private func hotSwapSelectionSnapshot(
        models: [ModelInfo]
    ) -> HotSwapSelectionSnapshot {
        let physical = UInt64(loopConfig.hardware.memoryGb) * 1_073_741_824
        let reserve = UnifiedMemoryCap.loadReserveBytes(
            physicalBytes: physical,
            configReserveBytes: Self.memoryReserveBytes(
                forGiB: loopConfig.config.provider.memoryReserveGB))
        let headroom = Double(UnifiedMemoryCap.loadHeadroomBytes(modelIDs: models.map(\.id)))
            / ModelHotSwapMemory.gibibyte
        let memory = ModelHotSwapMemory.selection(
            totalBytes: physical, reserveBytes: reserve, headroomGb: headroom)

        let orderedSlots = modelSlots
            .map { (id: $0.key, at: $0.value.lastInferenceAt) }
            .sorted { $0.at < $1.at }
        var lruSeq: [String: UInt64] = [:]
        for (index, entry) in orderedSlots.enumerated() {
            lruSeq[entry.id] = UInt64(index)
        }
        let residents = modelSlots.map { modelID, slot -> ModelHotSwapResident in
            let weightsGb = Double(max(0, slot.sizing.weightsBytes))
                / ModelHotSwapMemory.gibibyte
            let coordinatorInFlight = requestToModel.values.filter { $0 == modelID }.count
            let inFlight = coordinatorInFlight + localReservations.count(modelID)
            return ModelHotSwapResident(
                id: modelID,
                weightHash: liveModelHashes[modelID],
                weightsGb: weightsGb,
                lastUsedSeq: lruSeq[modelID] ?? 0,
                inFlightRequests: inFlight,
                pinned: false)
        }
        let planModels = models.map {
            ModelHotSwapModel(
                id: $0.id, weightHash: $0.weightHash,
                estimatedMemoryGb: $0.estimatedMemoryGb)
        }
        return HotSwapSelectionSnapshot(
            models: planModels, residents: residents, memory: memory)
    }

    private func scheduleHotSwapResidentRestore(_ modelIDs: [String]) {
        guard !modelIDs.isEmpty else { return }
        logger.warning(
            "Hot-swap selection failed before publication; restoring \(modelIDs.count) retired resident model(s)")
        Task { [weak self] in
            await self?.restoreHotSwapResidents(modelIDs)
        }
    }

    private func restoreHotSwapResidents(_ modelIDs: [String]) async {
        for modelID in modelIDs {
            if isShuttingDown || Task.isCancelled { return }
            guard servingDrain.owner == nil || servingDrain.owner == .modelSwitch else { return }
            guard advertisedModels[modelID] != nil, modelSlots[modelID] == nil,
                  !modelsUnloading.contains(modelID)
            else { continue }
            do {
                try await ensureModelLoaded(modelId: modelID, allowEviction: true)
                logger.info("Hot-swap rollback restored resident model \(modelID)")
            } catch {
                logger.warning("Hot-swap rollback could not restore resident model \(modelID)")
            }
        }
    }
}
