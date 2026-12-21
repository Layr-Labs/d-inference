import Foundation

extension ProviderLoop {
    var modelAutopilotEnabled: Bool {
        autopilotControlIsValid && autopilotControl?.observeOnly == false
    }

    var autopilotControlIsValid: Bool {
        guard autopilotConsented, !autopilotNeedsInventoryRefresh, !autopilotSettings.paused, let control = autopilotControl else { return false }
        return control.enabled && control.revision == autopilotSettings.revision
            && control.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000)
    }

    /// Whether Autopilot may place other models onto this Mac: not while this process applied a shipping profile
    /// at start, which loads no model but the one it was decided for (`SDKFeatureDefaults.shippingProfileRefusal`).
    /// A consented snapshot reports `plannable: false` with its reason (`attachAutopilotProviderReport`).
    var autopilotPlannable: Bool { appliedShippingProfile?.limitsLoads != true }

    var autopilotPinnedModels: Set<String> {
        var pins = Set(autopilotSettings.pinnedModels)
        if let model = loopConfig.config.backend.model, !model.isEmpty { pins.insert(model) }
        return pins
    }

    func publishModelAutopilotSnapshot() {
        reconcileAutopilotPlacements()
        loadAutopilotTimingHistory()
        let now = ContinuousClock.now
        autopilotResidentSince = autopilotResidentSince.filter { modelSlots[$0.key] != nil }
        autopilotLeaseUntil = autopilotLeaseUntil.filter { modelSlots[$0.key] != nil }
        for id in modelSlots.keys where autopilotResidentSince[id] == nil {
            autopilotResidentSince[id] = now
        }
        var snapshot = ModelAutopilotSnapshot(
            enabled: autopilotConsented && !autopilotNeedsInventoryRefresh,
            consentEnabled: autopilotSettings.hasConsent,
            minDwellSeconds: autopilotSettings.effectiveMinDwellSeconds,
            pinnedModels: autopilotPinnedModels.sorted(), maxModelSlots: autopilotPlanningMaxModelSlots,
            residentModels: modelSlots.keys.sorted().map { id in
                ModelAutopilotResident(modelId: id,
                    residentSeconds: Self.autopilotSeconds(now - (autopilotResidentSince[id] ?? now)),
                    idleSeconds: Self.autopilotSeconds(now - (modelSlots[id]?.lastInferenceAt ?? now)),
                    weightsGb: advertisedModels[id]?.estimatedMemoryGb
                        ?? Double(modelSlots[id]?.sizing.weightsBytes ?? 0) / 1_073_741_824,
                    residentGb: modelSlots[id].map { Double(max(0, $0.sizing.weightsBytes)) / 1_073_741_824 })
            },
            freeForLoadNoEvictGb: autopilotCommand == nil ? autopilotFreeNoEvictGb : nil,
            activeCommandId: autopilotCommand?.commandId,
            lastCommandId: autopilotLastCommandId, lastCommandStatus: autopilotLastCommandStatus)
        snapshot.active = modelAutopilotEnabled
        snapshot.observeOnly = autopilotControlIsValid && autopilotControl?.observeOnly == true
        snapshot.paused = autopilotSettings.paused
        snapshot.sessionId = autopilotControl?.sessionId
        snapshot.revision = autopilotSettings.revision
        snapshot.selectedModels = autopilotModelSet
        snapshot.minIdleSeconds = autopilotSettings.effectiveMinIdleSeconds
        snapshot.loadHistory = autopilotTimingHistory.loads
        snapshot.lastElapsedMs = autopilotLastElapsedMs
        snapshot.lastReleaseMs = autopilotLastReleaseMs
        snapshot.lastLoadMs = autopilotLastLoadMs
        if autopilotConsented {
            attachAutopilotProviderReport(to: &snapshot, now: now)
        } else {
            // Busy reasons go unobserved without consent; restart their
            // continuity so `busy_since_ms` never spans that gap.
            autopilotBusyClock = ContinuityClock()
        }
        state.publishModelAutopilot(snapshot, inventory: autopilotInventoryModels.values.sorted { $0.id < $1.id })
    }

    /// Fields beyond protocol 3, attached only with saved consent so that a
    /// provider without it publishes an unchanged protocol-3 snapshot.
    private func attachAutopilotProviderReport(to snapshot: inout ModelAutopilotSnapshot,
                                               now: ContinuousClock.Instant) {
        let reasons = reportedAutopilotBusyReasons()
        autopilotBusyClock.observe(reasons, at: Self.autopilotNowMs)
        let placements = autopilotPlacementReport(now: now)
        snapshot.capabilities = ModelAutopilotCapability.allCases
            .filter { $0 != .inventoryDownloads || autopilotDownloadsEnabled }.map(\.rawValue)
        snapshot.adoptedModels = placements.adopted
        snapshot.heldModels = placements.held
        let exclusions = reportedAutopilotExclusions
        snapshot.excludedModels = exclusions.isEmpty ? nil : exclusions
        snapshot.busyReasons = reasons.isEmpty ? nil : reasons.map(\.rawValue)
        snapshot.busyReason = reasons.first?.rawValue
        snapshot.busySinceMs = reasons.first.flatMap { autopilotBusyClock.since($0) }
        snapshot.transitionStalls = transitionWatchdog.report
        if autopilotDownloadsEnabled, autopilotDownloadStorage == nil { refreshAutopilotDownloadStorage() }
        snapshot.downloadStorage = autopilotDownloadsEnabled ? autopilotDownloadStorage : nil
        // Only `false` is ever sent: absent is plannable, as from a provider that predates the field.
        if !autopilotPlannable {
            snapshot.plannable = false
            snapshot.unplannableReason = ModelAutopilotUnplannableReason.shippingProfile.rawValue
        }
    }

    private static func autopilotSeconds(_ duration: Duration) -> Int {
        Int(max(0, min(31_536_000, duration.components.seconds)))
    }

    func checkAutopilotLoadOwnership(_ commandId: String?) throws {
        if let command = autopilotCommand {
            guard !isShuttingDown, !isDraining else {
                throw InferenceError.modelLoadFailed("provider_draining")
            }
            guard commandId == command.commandId else {
                throw InferenceError.modelLoadFailed("model autopilot placement in progress")
            }
            guard autopilotMutationStarted || Self.autopilotNowMs < command.expiresAtMs else {
                throw InferenceError.modelLoadFailed("expired_command")
            }
        } else if commandId != nil {
            throw InferenceError.modelLoadFailed("model autopilot command ownership lost")
        }
    }

    static var autopilotNowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }

    /// The `error` a failed `model_autopilot_status` or `load_model_status` reports for `error`: its closed code.
    /// The coordinator keeps only an exact code it knows and reads anything else as a provider error. A code the
    /// load path throws as `InferenceError.modelLoadFailed` (`provider_draining`, `model_not_cached`,
    /// `autopilot_activation_reserve`, …) is reported as it is, since `InferenceError` has no description of its
    /// own; any other error reports its description, which for an `InferenceError` carries no text.
    static func statusErrorCode(for error: any Error) -> String {
        if case .modelLoadFailed(let message)? = error as? InferenceError, isClosedCode(message) { return message }
        return error.localizedDescription
    }

    /// The shape of a closed code: lowercase ASCII letters, digits and underscores, starting with a letter, at
    /// most 64 bytes. Free-form load messages all contain a space.
    private static func isClosedCode(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard let first = bytes.first, bytes.count <= 64, (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(first)
        else { return false }
        return bytes.allSatisfy {
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
                || $0 == UInt8(ascii: "_")
        }
    }

    func handleModelAutopilot(_ command: ModelAutopilotCommand, send: SendHandle) {
        refreshAutopilotSettings()
        publishModelAutopilotSnapshot()
        if let previous = autopilotHistory[command.commandId] {
            if previous.command == command {
                emitModelAutopilotStatus(command, status: previous.status, error: previous.error,
                    detail: previous.detail, send: send)
            } else {
                emitModelAutopilotStatus(command, status: .failed, error: "command_id_reused", send: send)
            }
            return
        }
        if let active = autopilotCommand {
            if active == command {
                emitModelAutopilotStatus(command, status: .started, send: send)
            } else {
                emitModelAutopilotStatus(command, status: .failed, error: "provider_busy",
                    detail: ModelAutopilotBusyReason.autopilotOperation.rawValue, send: send)
            }
            return
        }
        if let rejection = autopilotRejection(command) {
            autopilotLastElapsedMs = 0; autopilotLastReleaseMs = 0; autopilotLastLoadMs = 0
            finishModelAutopilot(command, status: .failed, error: rejection.message,
                detail: rejection.detail, send: send)
            return
        }
        // No suspension between the all-idle validation and this reservation.
        // Admission, load, idle and MTP paths all consult this same owner.
        logger.info("Model autopilot starting command=\(command.commandId) load=\(command.loadModelId ?? "none") victims=\(command.unloadModelIds.count)")
        autopilotGeneration &+= 1
        autopilotCommand = command
        autopilotMutationStarted = false
        state.refusingNewWork = true
        publishModelAutopilotSnapshot()
        emitModelAutopilotStatus(command, status: .started, send: send)
        autopilotTask = Task { [weak self] in
            guard let self else { return }
            await self.runModelAutopilot(command, send: send)
        }
    }

    /// A `provider_busy` rejection carries its first busy reason as `detail`.
    private func autopilotRejection(_ command: ModelAutopilotCommand) -> AutopilotFailure? {
        if let target = command.loadModelId, FlashNextLoadRefusal.blocks(target, type: autopilotModelInfo(target)?.modelType) {
            return AutopilotFailure(FlashNextLoadRefusal.code)
        }
        refreshAutopilotSettings()
        publishModelAutopilotSnapshot()
        guard let snapshot = state.modelAutopilot else { return AutopilotFailure("not_opted_in") }
        let busyReasons = autopilotBusyReasons()
        if let code = ModelAutopilotPolicy.rejection(command: command, snapshot: snapshot,
            busy: !busyReasons.isEmpty, nowMs: Self.autopilotNowMs) {
            return AutopilotFailure(code, detail: code == "provider_busy" ? busyReasons.first?.rawValue : nil)
        }
        // A process that applied a shipping profile at start loads no other model: a command whose target it
        // would refuse is refused here, before it reserves residency or unloads anything, never after its
        // victims left. The load guard (`ensureModelLoaded`) stays behind this.
        if let target = command.loadModelId, shippingProfileRefusal(loading: [target]) != nil {
            return AutopilotFailure(ShippingProfileLoadRefusal.code)
        }
        if command.unloadModelIds.contains(where: {
            autopilotLeaseUntil[$0].map { ContinuousClock.now < $0 } ?? false
        }) { return AutopilotFailure("active_lease") }
        if let target = command.loadModelId {
            if advertisedModels[target] == nil, autopilotTargetUnavailable(target) {
                return AutopilotFailure("model_not_cached")
            }
            guard autopilotModelInfo(target) != nil,
                  ModelScanner.resolveLocalPath(modelID: target) != nil
            else { return AutopilotFailure("model_not_cached") }
            guard ModelRuntimeRequirements.isNetworkEligible(
                modelID: target,
                modelType: autopilotModelInfo(target)?.modelType,
                localOnlyModelIDs: loopConfig.localOnlyModelIDs,
                available: loopConfig.runtimeCapabilities)
            else {
                let code = ModelRuntimeRequirements.isLocalOnly(
                    modelID: target,
                    modelType: autopilotModelInfo(target)?.modelType,
                    localOnlyModelIDs: loopConfig.localOnlyModelIDs)
                    ? "model_local_only" : "hardware_ineligible"
                return AutopilotFailure(code)
            }
        }
        return nil
    }

    private func runModelAutopilot(_ command: ModelAutopilotCommand, send: SendHandle) async {
        let operationStart = ContinuousClock.now
        autopilotLastReleaseMs = 0; autopilotLastLoadMs = 0
        var withdrewOnFinish = false
        await syncIdleResidencyHeartbeatSuppression()
        do {
            await updateAggregateCapacity()
            await coordinatorClient?.sendEventHeartbeat()
            // The loader handles optional cached MTP with target-only fallback;
            // preflight proves the independently serveable target fits first.
            let available = await availableMemoryGb()
            if let rejection = autopilotRejection(command) { throw rejection }
            // Validate TOTAL victim feasibility before removing even one model.
            // Use actual resident weights here, never the padded load estimate
            // as reclaim credit. The subsequent load re-samples OS memory.
            if let target = command.loadModelId, modelSlots[target] == nil {
                guard let info = autopilotModelInfo(target), info.estimatedMemoryGb.isFinite,
                      info.estimatedMemoryGb > 0 else { throw AutopilotFailure("unknown_model_size") }
                let reclaimable = command.unloadModelIds.reduce(0.0) {
                    $0 + Double(max(0, modelSlots[$1]?.sizing.weightsBytes ?? 0)) / 1_073_741_824
                }
                guard ModelLoadAdmission.evictionCanReach(availableGb: available,
                    reclaimableGb: reclaimable,
                    requiredGb: ModelLoadAdmission.requiredToLoadGb(
                        weightsGb: info.estimatedMemoryGb,
                        headroomGb: Double(UnifiedMemoryCap.loadHeadroomBytes(
                            activationReserveBytes: autopilotTargetReserve(target))) / 1_073_741_824))
                else { throw AutopilotFailure("insufficient_memory_without_other_victims") }
            }
            try await preflightAutopilotTarget(command)
            // expires_at_ms bounds acceptance / first mutation, not completion.
            // Never abandon ownership halfway through a multi-victim change.
            try checkAutopilotLoadOwnership(command.commandId)
            autopilotMutationStarted = true
            do {
                let releaseStart = ContinuousClock.now
                defer { autopilotLastReleaseMs = (ContinuousClock.now - releaseStart).autopilotMilliseconds }
                for victim in command.unloadModelIds {
                    if let target = command.loadModelId, advertisedModels[target] == nil,
                       autopilotTargetUnavailable(target) { throw AutopilotFailure("model_not_cached") }
                    try Task.checkCancellation()
                    try checkAutopilotLoadOwnership(command.commandId)
                    guard !isShuttingDown, !isDraining,
                          await unloadModel(victim, forEviction: true, autopilotCommandId: command.commandId) else {
                        throw AutopilotFailure("victim_became_busy")
                    }
                    recordAutopilotExclusion(victim, by: command)
                    noteSelectedModelUnloaded(victim, by: command)
                    noteResidencyUnload(victim, cause: .autopilot)
                }
            }
            // Cancellation is cooperative: an unload or a load past its slot
            // install completes even after the watchdog cancelled the
            // operation. Recheck before reporting success or recording a
            // lease or placement, so a cancelled operation never succeeds.
            try Task.checkCancellation()
            if let target = command.loadModelId {
                let loadStart = ContinuousClock.now
                defer { autopilotLastLoadMs = (ContinuousClock.now - loadStart).autopilotMilliseconds }
                // The newest explicit command wins: an operation that loads a model clears its exclusion.
                clearAutopilotExclusionForExplicitLoad(target)
                try await prepareAutopilotTarget(command)
                try await ensureModelLoaded(modelId: target, allowEviction: false,
                    autopilotCommandId: command.commandId)
                try Task.checkCancellation()
                guard modelSlots[target] != nil, !modelsUnloading.contains(target),
                      advertisedModels[target] != nil else { throw AutopilotFailure("load_did_not_settle") }
                autopilotLeaseUntil[target] = .now.advanced(by: .seconds(command.leaseSeconds))
                recordAutopilotPlacement(command)
            }
            autopilotLastElapsedMs = (ContinuousClock.now - operationStart).autopilotMilliseconds
            withdrewOnFinish = finishModelAutopilot(command, status: .succeeded, send: send)
        } catch {
            autopilotLastElapsedMs = (ContinuousClock.now - operationStart).autopilotMilliseconds
            let stalled = autopilotStalledCommandId == command.commandId && error is CancellationError
            withdrewOnFinish = finishModelAutopilot(command, status: .failed,
                error: stalled ? Self.transitionStalledError : Self.statusErrorCode(for: error),
                detail: (error as? AutopilotFailure)?.detail, send: send)
        }
        await syncIdleResidencyHeartbeatSuppression()
        if withdrewOnFinish {
            await relaxAutopilotReserveAfterWithdrawal()
        }
        // Terminal snapshot is rebuilt WITH backend capacity before the forced
        // heartbeat; coordinator must reconcile the pair, not trust status alone.
        await updateAggregateCapacity()
        await coordinatorClient?.sendEventHeartbeat()
        await resumeAutopilotDeferredModelChanges(send: send)
        await retryReserveDeferredPrefetches()
    }

    @discardableResult
    private func finishModelAutopilot(_ command: ModelAutopilotCommand,
        status: ModelAutopilotStatus.State, error: String? = nil, detail: String? = nil, send: SendHandle) -> Bool {
        var withdrewAny = false
        if autopilotCommand?.commandId == command.commandId {
            autopilotCommand = nil
            withdrewAny = withdrawInactiveAutopilotModels()
            autopilotMutationStarted = false
            autopilotTask = nil
            state.refusingNewWork = isShuttingDown || isDraining || isReconnectingAfterRetirement
            if !autopilotManagesResidency { startIdleMonitor() }
        }
        if autopilotStalledCommandId == command.commandId { autopilotStalledCommandId = nil }
        autopilotHistory[command.commandId] = (command, status, error, detail)
        autopilotHistoryOrder.append(command.commandId)
        if autopilotHistoryOrder.count > 64 {
            autopilotHistory.removeValue(forKey: autopilotHistoryOrder.removeFirst())
        }
        logger.info("Model autopilot command=\(command.commandId) status=\(status.rawValue) error=\(error ?? "none") detail=\(detail ?? "none")")
        autopilotGeneration &+= 1
        autopilotLastCommandId = command.commandId
        autopilotLastCommandStatus = status
        publishModelAutopilotSnapshot()
        emitModelAutopilotStatus(command, status: status, error: error, detail: detail, send: send)
        return withdrewAny
    }

    /// `detail` is consented detail: an operation that outlived revoked
    /// consent, or a replayed result, answers exactly as before it.
    private func emitModelAutopilotStatus(_ command: ModelAutopilotCommand,
        status: ModelAutopilotStatus.State, error: String? = nil, detail: String? = nil, send: SendHandle) {
        guard let snapshot = state.modelAutopilot else { return }
        send.send(.modelAutopilotStatus(ModelAutopilotStatus(commandId: command.commandId,
            status: status, error: error, detail: autopilotConsented ? detail : nil, modelAutopilot: snapshot)))
    }
}

private struct AutopilotFailure: LocalizedError {
    let message: String
    let detail: String?
    init(_ message: String, detail: String? = nil) {
        self.message = message
        self.detail = detail
    }
    var errorDescription: String? { message }
}
