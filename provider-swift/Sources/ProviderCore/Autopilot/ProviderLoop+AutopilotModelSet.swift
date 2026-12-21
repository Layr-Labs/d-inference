import Foundation

/// The Autopilot model set at runtime (`AutopilotModelSet`): the persisted
/// selection plus the cached builds of `autopilotInventoryModels`. The start
/// path fills the inventory with the persisted selection and the verified
/// ordinary builds; the other cached catalog builds are verified in the
/// background after registration. A verified Autopilot download or prefetched
/// build joins it, and a superseded or deleted build leaves it. No change
/// touches the consent revision, so an accepted operation or lease stays valid.
extension ProviderLoop {
    /// Reported as `selected_models`. Without saved consent: the persisted
    /// selection exactly as before.
    var autopilotModelSet: [String] {
        guard autopilotConsented else { return autopilotSettings.selectedModels }
        return AutopilotModelSet.effective(selected: autopilotSettings.selectedModels,
            cached: autopilotInventoryModels.keys)
    }

    /// Set membership under saved consent; replaces the persisted-selection
    /// check (`ModelAutopilotSettings.allows`) in every runtime gate.
    func autopilotSetAllows(_ id: String) -> Bool {
        if autopilotSettings.allows(id) { return true }
        guard autopilotConsented, autopilotInventoryModels[id] != nil,
              AutopilotModelSet.isReportableID(id) else { return false }
        // Below the cap every reportable cached build is a member.
        if autopilotSettings.selectedModels.count + autopilotInventoryModels.count <= AutopilotModelSet.maximumCount {
            return true
        }
        return autopilotModelSet.contains(id)
    }

    /// A build may join only as a member already or while the set has room:
    /// a newcomer whose ID sorts first must never push a member out.
    func autopilotSetHasRoom(for id: String) -> Bool {
        autopilotSetAllows(id) || autopilotModelSet.count < AutopilotModelSet.maximumCount
    }

    /// A verified catalog build joins the set. Its hash joins the live hashes
    /// a registration filters inventory by, unless a resident or loading slot
    /// owns that hash; the caller pushes them to the client. `register` is the
    /// only carrier of inventory metadata, so a build the coordinator has not
    /// seen waits for a re-registration unless it is advertised (`models_update`).
    func addAutopilotCachedBuild(_ model: ModelInfo) {
        guard !FlashNextLoadRefusal.blocks(model.id, type: model.modelType) else { return }
        guard autopilotConsented, let hash = model.weightHash, !hash.isEmpty,
              AutopilotModelSet.isReportableID(model.id), autopilotSetHasRoom(for: model.id) else { return }
        let isNew = autopilotInventoryModels[model.id]?.weightHash != hash
        autopilotInventoryModels[model.id] = model
        if modelSlots[model.id] == nil && !modelsLoading.contains(model.id) {
            modelHashes[model.id] = hash
            liveModelHashes[model.id] = hash
        }
        if isNew && !ordinaryServingModelIDs.contains(model.id) {
            autopilotInventoryAwaitingRegistration.insert(model.id)
        }
        publishModelAutopilotSnapshot()
    }

    /// A build the ordinary prefetch verified against the catalog joins the
    /// set when it fits this machine's load budget and the set has room.
    func joinsAutopilotSetWhenVerified(_ model: ModelInfo) -> Bool {
        autopilotConsented && AutopilotModelSet.isReportableID(model.id)
            && AutopilotBuildEligibility.fitsLoadBudget(sizeGb: model.estimatedMemoryGb,
                memoryGb: Double(loopConfig.hardware.memoryGb))
            && autopilotSetHasRoom(for: model.id)
    }

    /// After registration: hashes the cached candidates the start path left
    /// unhashed, one at a time off the actor, so start never pays for them.
    /// Each verified one joins the set, then waits for an idle re-registration.
    func startAutopilotCandidateVerification() {
        guard autopilotCandidateVerification == nil, let pending = loopConfig.autopilotPendingCandidates,
              !pending.models.isEmpty else { return }
        autopilotCandidateVerification = Task { [weak self] in
            await self?.verifyAutopilotCandidates(pending)
            await self?.finishAutopilotCandidateVerification()
        }
    }

    private func finishAutopilotCandidateVerification() { autopilotCandidateVerificationDone = true }

    func verifyAutopilotCandidates(_ pending: AutopilotStartInventory.Pending, source: String? = nil) async {
        var joined = false
        for candidate in pending.models {
            if FlashNextLoadRefusal.blocks(candidate.id, type: candidate.modelType) { continue }
            guard !Task.isCancelled, !isShuttingDown, autopilotConsented else { break }
            guard autopilotInventoryModels[candidate.id] == nil else { continue }
            let hashed = await Task.detached(priority: .utility) { () -> ModelInfo? in
                guard let snapshot = ModelScanner.resolveLocalPath(modelID: candidate.id) else { return nil }
                var model = candidate
                model.weightHash = WeightHasher.computeHash(snapshotDir: snapshot, modelID: candidate.id)
                return model
            }.value
            // Consent, the inventory and the slots may have changed meanwhile.
            guard !Task.isCancelled, !isShuttingDown, autopilotConsented else { break }
            guard let hashed, !pending.rule.inventory(from: [hashed]).isEmpty,
                  autopilotInventoryModels[hashed.id] == nil, failedSelfTestHashes[hashed.id] == nil,
                  autopilotSetHasRoom(for: hashed.id) else { continue }
            addAutopilotCachedBuild(hashed)
            let added = autopilotInventoryModels[hashed.id] != nil
            if added, let source { logger.info("Autopilot set: \(hashed.id) joined (source: \(source))") }
            joined = joined || added
        }
        guard joined, !isShuttingDown else { return }
        if source == nil {
            logger.info("Autopilot set: verified cached builds joined (\(autopilotModelSet.count) models)")
        }
        await coordinatorClient?.updateModelWeightHashes(liveModelHashes)
        await updateAggregateCapacity()
        await coordinatorClient?.sendEventHeartbeat()
    }

    /// The longest a build waits for an idle capacity tick. After it, in-flight
    /// work and a live lease no longer defer the re-registration.
    static let autopilotInventoryRegistrationMaxWait: Duration = .seconds(600)

    /// Re-registers once, on a capacity tick, when the set gained a build the
    /// last registration did not carry. Each build is tried once.
    /// - First the provider waits for a tick with nothing busy and no live
    ///   lease, so the planned reconnect interrupts no request.
    /// - A provider that is never idle at a tick stops waiting after
    ///   `autopilotInventoryRegistrationMaxWait`. The planned reconnect then
    ///   makes the idle gap itself: it closes admission and lets accepted work
    ///   finish before it reconnects. It never cancels accepted work.
    func refreshAutopilotInventoryRegistration(now: ContinuousClock.Instant = .now) async {
        let registered = state.registeredAutopilotInventoryIDs ?? []
        autopilotInventoryAwaitingRegistration = autopilotInventoryAwaitingRegistration.filter {
            !registered.contains($0) && autopilotInventoryModels[$0] != nil && autopilotSetAllows($0)
        }
        guard !autopilotInventoryAwaitingRegistration.isEmpty else {
            autopilotInventoryAwaitingSince = nil
            return
        }
        let since = autopilotInventoryAwaitingSince ?? now
        autopilotInventoryAwaitingSince = since
        let overdue = now - since >= Self.autopilotInventoryRegistrationMaxWait
        guard inventoryRegistrationAllowed(overdue: overdue), await autopilotDownloadsAreIdle(),
              await autopilotRegistrationIsLive(), inventoryRegistrationAllowed(overdue: overdue) else { return }
        let builds = autopilotInventoryAwaitingRegistration.sorted()
        // Tried once; a refused request keeps waiting for the next tick.
        guard requestAutopilotInventoryRegistration() else { return }
        let wait = overdue ? " (no idle tick in time; draining first)" : ""
        logger.info("Re-registering to report Autopilot inventory\(wait): \(builds.joined(separator: ", "))")
        autopilotInventoryAwaitingRegistration.removeAll()
        autopilotInventoryAwaitingSince = nil
    }

    /// Rechecked after every hop: consent, a reported set, no operation, no
    /// busy reason and the background verification finished. Once the wait
    /// is overdue, a live lease and in-flight work no longer count.
    private func inventoryRegistrationAllowed(overdue: Bool) -> Bool {
        !autopilotInventoryAwaitingRegistration.isEmpty && autopilotConsented && !autopilotNeedsInventoryRefresh
            && (overdue || !modelAutopilotEnabled) && autopilotCommand == nil
            && autopilotBusyReasons().allSatisfy { overdue && $0 == .inflightWork }
            && autopilotCandidateVerificationIsIdle
    }

    /// Batches re-registration after every running and queued download, so
    /// their statuses stay on one session.
    private func autopilotDownloadsAreIdle() async -> Bool {
        guard let downloads = autopilotDownloadCoordinator else { return true }
        let (running, queued) = (await downloads.inFlightCount(), await downloads.queuedCount())
        return running == 0 && queued == 0
    }

    private var autopilotCandidateVerificationIsIdle: Bool {
        autopilotCandidateVerificationDone || autopilotCandidateVerification == nil
    }

    private func autopilotRegistrationIsLive() async -> Bool {
        if let seam = autopilotRegistrationSeamForTesting { return await seam.registered() }
        guard let client = coordinatorClient else { return false }
        return await client.hasRegisteredConnection()
    }

    /// True when the planned reconnect was issued.
    private func requestAutopilotInventoryRegistration() -> Bool {
        if let seam = autopilotRegistrationSeamForTesting { return seam.reconnect() }
        let revision = plannedReconnectRevision
        requestPlannedReconnect()
        return plannedReconnectRevision != revision
    }

    /// How often the capacity tick looks for builds the operator downloaded.
    static let autopilotOperatorRescanInterval: Duration = .seconds(60)

    /// A build the operator's own `darkbloom models download` completed while
    /// the provider runs joins the set as a restart would, without one.
    /// - Only under the start rule this process started with (saved consent at
    ///   start, not private), after the start path's background verification,
    ///   with no Autopilot command, at most once a minute.
    /// - Candidates: `operatorDownloadCandidates`, the start rule's own
    ///   `isCandidate`, on the start path's own scan (`ModelScanner.scanModels`).
    ///   A build this process published or activated
    ///   (`ModelRevisionsPublishedInProcess`) is never one, so every
    ///   coordinator-initiated download keeps its own path. A build without a
    ///   revision receipt (partial, stalled or failed) is never one.
    /// - Joining: `verifyAutopilotCandidates`, the start path's background
    ///   verification, unchanged: the same hash, the same `inventory(from:)`,
    ///   the same room check and the same idle re-registration.
    /// Off with `[backend.autopilot_downloads] join_operator_downloads = false`.
    func rescanAutopilotOperatorDownloads(now: ContinuousClock.Instant = .now) {
        guard autopilotConsented, autopilotDownloadSettings.joinOperatorDownloads, autopilotCommand == nil,
              !isShuttingDown, autopilotCandidateVerificationIsIdle, autopilotOperatorRescan == nil,
              let rule = loopConfig.autopilotPendingCandidates?.rule else { return }
        if let last = autopilotOperatorRescanAt, now - last < Self.autopilotOperatorRescanInterval { return }
        autopilotOperatorRescanAt = now
        let hardware = loopConfig.hardware
        let inSet = Set(autopilotInventoryModels.keys).union(autopilotSettings.selectedModels)
        let ordinary = ordinaryServingModelIDs
        let tried = autopilotOperatorRescanTried
        autopilotOperatorRescan = Task { [weak self] in
            let found = await Task.detached(priority: .utility) {
                rule.operatorDownloadCandidates(
                    local: ModelScanner.scanModels(hardwareInfo: hardware), inSet: inSet, ordinary: ordinary,
                    tried: tried, publishedHere: { ModelRevisionsPublishedInProcess.shared.contains($0) },
                    completedSnapshot: { id in
                        guard let snapshot = ModelScanner.resolveLocalPath(modelID: id),
                              ModelDownloader.revisionReceipt(at: snapshot) != nil else { return nil }
                        return snapshot.path
                    })
            }.value
            await self?.verifyAutopilotOperatorDownloads(found.pending, keys: found.keys)
        }
    }

    private func verifyAutopilotOperatorDownloads(_ pending: AutopilotStartInventory.Pending,
                                                  keys: [String: String]) async {
        defer { autopilotOperatorRescan = nil }
        guard !pending.models.isEmpty, !isShuttingDown else { return }
        autopilotOperatorRescanTried.merge(keys) { _, new in new }
        await verifyAutopilotCandidates(pending, source: "operator_download")
    }

    /// Drops cached builds whose files are gone, at most once a minute. The
    /// persisted selection, resident, loading and ordinary models stay.
    func sweepAutopilotCachedBuilds(now: ContinuousClock.Instant = .now) {
        guard autopilotConsented, autopilotCommand == nil else { return }
        if let last = autopilotCacheSweepAt, now - last < .seconds(60) { return }
        autopilotCacheSweepAt = now
        let persisted = Set(autopilotSettings.selectedModels)
        let gone = autopilotInventoryModels.keys.filter {
            !persisted.contains($0) && !ordinaryServingModelIDs.contains($0) && modelSlots[$0] == nil
                && !modelsLoading.contains($0) && ModelScanner.resolveLocalPath(modelID: $0) == nil
        }
        guard !gone.isEmpty else { return }
        for id in gone {
            autopilotInventoryModels.removeValue(forKey: id)
            autopilotInventoryAwaitingRegistration.remove(id)
        }
        logger.info("Autopilot set: removed builds no longer on disk: \(gone.sorted().joined(separator: ", "))")
        publishModelAutopilotSnapshot()
    }

    /// Without consent the inventory holds only what an enrolled start would
    /// have registered: the persisted selection. Cached builds that are not
    /// resident or ordinary leave, so ordinary prefetch and loading treat them
    /// exactly as before the set existed.
    func dropAutopilotCachedBuildsWithoutConsent() {
        guard !autopilotConsented else { return }
        let persisted = Set(autopilotSettings.selectedModels)
        for id in Array(autopilotInventoryModels.keys) where !persisted.contains(id)
            && !ordinaryServingModelIDs.contains(id) && modelSlots[id] == nil && !modelsLoading.contains(id)
            && advertisedModels[id] == nil {
            autopilotInventoryModels.removeValue(forKey: id)
        }
        autopilotInventoryAwaitingRegistration.removeAll()
    }

    /// Verified cached builds and their hashes, carried into the next
    /// scheduled window.
    public var autopilotCachedBuildHashes: [String: String] {
        guard autopilotConsented else { return [:] }
        let persisted = Set(autopilotSettings.selectedModels)
        var hashes: [String: String] = [:]
        for (id, model) in autopilotInventoryModels where !persisted.contains(id) {
            if let hash = model.weightHash, !hash.isEmpty { hashes[id] = hash }
        }
        return hashes
    }
}
