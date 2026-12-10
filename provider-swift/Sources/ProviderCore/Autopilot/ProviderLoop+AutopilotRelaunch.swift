// Copyright © 2026 Eigen Labs.

import Foundation

/// ProviderLoop -- Autopilot's placements survive a relaunch.
///
/// The persisted loaded set (`loaded-models.json`) holds an Autopilot
/// placement too, but the relaunch plan used to drop it: it is neither
/// ordinary nor advertised at start. A start now keeps such a model when ALL
/// hold (`autopilotRelaunchMayKeep`): saved consent, not paused, no operator
/// `preload_models` list, in the Autopilot set and not ordinary, not excluded,
/// eligible, with a build verified at this start whose files have not changed
/// since. Which ones (`prepareAutopilotRelaunch`):
///   * the placement record (`AutopilotPlacementRecord`) exists: only a model
///     a succeeded operation placed (`placed`);
///   * no record at all (the first start of a release that writes one): each
///     model meeting the rule, once, recorded as `bridge`. A bridge entry that
///     no operation confirms within 24 h ends (`expireAutopilotBridgePlacements`).
/// Kept models load LAST, into whatever room the operator's own models leave
/// (the preloader never evicts). Each is listed only in the Autopilot
/// inventory, never as ordinary; once resident with its live hash equal to the
/// start hash it is adopted, so `adopted_models` reports it and the network
/// routes to it (`settleAutopilotRelaunch`). Otherwise it is withdrawn, and
/// unloaded if it loaded.
extension ProviderLoop {
    /// Beside the loaded-models file this loop uses, so a loop given a test
    /// location for that file never touches the operator's real record.
    func autopilotPlacementsFileURL() -> URL {
        autopilotPlacementsFileOverride
            ?? loadedModelsFileOverride?.deletingLastPathComponent().appendingPathComponent("autopilot-placements.json")
            ?? AutopilotPlacementStore.path()
    }

    /// The rule every kept model meets, in both modes.
    func autopilotRelaunchMayKeep(_ id: String) -> Bool {
        let backend = loopConfig.config.backend
        guard autopilotConsented, !autopilotSettings.paused, backend.preloadModels.isEmpty,
              !ordinaryServingModelIDs.contains(id), autopilotSetAllows(id), !autopilotExcludes(id),
              let model = autopilotInventoryModels[id], model.weightHash?.isEmpty == false,
              failedSelfTestHashes[id] == nil,
              ModelRuntimeRequirements.isEligible(modelID: id, available: loopConfig.runtimeCapabilities)
        else { return false }
        return autopilotRelaunchBuildUnchanged(id)
    }

    /// The start hash is fresh: the files' fingerprint, taken with that hash at
    /// this start, is still theirs. A missing fingerprint keeps nothing.
    func autopilotRelaunchBuildUnchanged(_ id: String) -> Bool {
        guard let start = modelHashFingerprints[id] else { return false }
        let now: String?
        if let override = autopilotRelaunchFingerprintOverride {
            now = override(id)
        } else {
            now = ModelScanner.resolveLocalPath(modelID: id).flatMap { WeightHasher.snapshotFingerprint(snapshotDir: $0) }
        }
        return now == start
    }

    /// Before the startup preload plan: decides what is kept, writes the
    /// record (always, so it exists from now on) and advertises each kept
    /// model from its inventory entry so the plan can load it.
    func prepareAutopilotRelaunch() {
        autopilotRelaunchKept = []
        guard loadedModelsPersistenceEnabled else { return }
        let url = autopilotPlacementsFileURL()
        let read = AutopilotPlacementStore.read(from: url)
        if read.unreadable { logger.warning("Autopilot placement record unreadable; no placement is kept at this start") }
        let nowMs = Self.autopilotNowMs
        var kept: [String] = []
        for id in Set(LoadedModelsStore.read(from: loadedModelsFileURL())).sorted() where autopilotRelaunchMayKeep(id) {
            if read.absent || read.record.placements[id]?.origin == .placed { kept.append(id) }
        }
        let keptSet = Set(kept)
        autopilotPlacementRecord = AutopilotPlacementStore.update(at: url) { record in
            record.placements = record.placements.filter { keptSet.contains($0.key) }
            for id in kept where record.placements[id] == nil {
                record.placements[id] = AutopilotPlacementRecord.Entry(origin: .bridge, atMs: nowMs)
            }
        }
        kept = kept.filter { autopilotPlacementRecord.placements[$0] != nil }
        for id in kept where advertisedModels[id] == nil {
            if let model = autopilotInventoryModels[id] { advertisedModels[id] = model }
        }
        autopilotRelaunchKept = kept.sorted {
            (autopilotInventoryModels[$0]?.estimatedMemoryGb ?? 0) > (autopilotInventoryModels[$1]?.estimatedMemoryGb ?? 0)
        }
        if !kept.isEmpty {
            let mode = read.absent ? " (first start with a placement record: kept once, for 24 h unless confirmed)" : ""
            logger.info("Autopilot: keeping \(kept.count) placement(s) from the last run\(mode), loaded last")
        }
    }

    /// Writes an empty record if there is no file yet, so a later start is strict.
    func ensureAutopilotPlacementRecordExists() {
        guard loadedModelsPersistenceEnabled else { return }
        let url = autopilotPlacementsFileURL()
        guard AutopilotPlacementStore.read(from: url).absent else { return }
        autopilotPlacementRecord = AutopilotPlacementStore.update(at: url) { _ in }
    }

    /// After the startup preload: a kept model that is resident with its live
    /// hash equal to the start hash is adopted; any other is withdrawn, and
    /// unloaded if it loaded, unless an Autopilot operation is loading it
    /// (the preload can end after registration, once operations may run).
    func settleAutopilotRelaunch() async {
        let kept = autopilotRelaunchKept
        autopilotRelaunchKept = []
        guard !kept.isEmpty else { return }
        var dropped: [String] = []
        for id in kept {
            let startHash = autopilotInventoryModels[id]?.weightHash
            if modelSlots[id] != nil, !ordinaryServingModelIDs.contains(id), autopilotConsented,
               !autopilotSettings.paused, startHash?.isEmpty == false, liveModelHashes[id] == startHash {
                autopilotAdoptedModelIDs.insert(id)
            } else {
                dropped.append(id)
            }
        }
        if !dropped.isEmpty {
            logger.info("Autopilot: \(dropped.count) kept placement(s) did not settle; withdrawn")
            dropAutopilotPlacementEntries(dropped)
            withdrawInactiveAutopilotModels()
            for id in dropped where modelSlots[id] != nil && !ordinaryServingModelIDs.contains(id)
                && autopilotCommand?.loadModelId != id {
                await unloadModel(id)
            }
        }
        publishModelAutopilotSnapshot()
    }

    /// A succeeded operation placed `target`: `placed`, which also confirms a
    /// bridge entry.
    func recordAutopilotPlacementOrigin(_ target: String) {
        guard loadedModelsPersistenceEnabled else { return }
        let nowMs = Self.autopilotNowMs
        autopilotPlacementRecord = AutopilotPlacementStore.update(at: autopilotPlacementsFileURL()) {
            $0.placements[target] = AutopilotPlacementRecord.Entry(origin: .placed, atMs: nowMs)
        }
    }

    /// Never while shutting down: the teardown unloads every slot and ends
    /// every adoption, and the next start must still find what was placed.
    func dropAutopilotPlacementEntries(_ ids: some Sequence<String>) {
        let ids = Set(ids)
        guard loadedModelsPersistenceEnabled, !isShuttingDown,
              !ids.isDisjoint(with: autopilotPlacementRecord.placements.keys) else { return }
        autopilotPlacementRecord = AutopilotPlacementStore.update(at: autopilotPlacementsFileURL()) { record in
            for id in ids { record.placements.removeValue(forKey: id) }
        }
    }

    /// With the loaded set: an entry vouches only for a resident model (or
    /// one the startup preload is still loading).
    func pruneAutopilotPlacementEntries(resident: Set<String>) {
        let stale = autopilotPlacementRecord.placements.keys.filter {
            !resident.contains($0) && !autopilotRelaunchKept.contains($0)
        }
        dropAutopilotPlacementEntries(stale)
    }

    /// On the capacity tick: a bridge entry no operation confirmed within 24 h
    /// ends. The model is un-adopted and withdrawn, and unloaded unless it has
    /// since become ordinary. Waits while an operation owns the Mac.
    func expireAutopilotBridgePlacements() async {
        guard loadedModelsPersistenceEnabled, !isShuttingDown, autopilotCommand == nil,
              !autopilotPlacementRecord.placements.isEmpty else { return }
        let nowMs = Self.autopilotNowMs
        let expired = autopilotPlacementRecord.placements.filter {
            $0.value.origin == .bridge && AutopilotPlacementRecord.bridgeExpired(atMs: $0.value.atMs, nowMs: nowMs)
        }.keys.sorted()
        guard !expired.isEmpty else { return }
        logger.info("Autopilot: \(expired.count) placement(s) kept at the update were never confirmed; released")
        dropAutopilotPlacementEntries(expired)
        autopilotAdoptedModelIDs.subtract(expired)
        withdrawInactiveAutopilotModels()
        for id in expired where modelSlots[id] != nil && !ordinaryServingModelIDs.contains(id) {
            await unloadModel(id)
        }
        publishModelAutopilotSnapshot()
    }

    // MARK: Test seams

    /// Tests only: the start fingerprints and the files' current one.
    func setAutopilotRelaunchFingerprintsForTesting(start: [String: String],
                                                    current: @escaping @Sendable (String) -> String?) {
        modelHashFingerprints.merge(start) { _, new in new }
        autopilotRelaunchFingerprintOverride = current
    }

    /// Tests only: the hash a load observed.
    func setAutopilotLiveHashForTesting(_ id: String, _ hash: String?) {
        liveModelHashes[id] = hash
    }

    /// Tests only: moves a stored entry's start, as if it were kept then.
    func setAutopilotPlacementStartForTesting(_ id: String, atMs: Int64) {
        autopilotPlacementRecord = AutopilotPlacementStore.update(at: autopilotPlacementsFileURL()) {
            $0.placements[id]?.atMs = atMs
        }
    }

    var autopilotRelaunchKeptForTesting: [String] { autopilotRelaunchKept }
    var autopilotPlacementRecordForTesting: AutopilotPlacementRecord { autopilotPlacementRecord }
}
