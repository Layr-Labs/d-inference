/// ProviderLoop -- verification of the weights a serving load installs.
///
/// Every serving load reads its model's integrity files in full once, before
/// any weight is loaded (`VerifiedWeightFiles`). A model with accepted digests
/// must read as one of them. The read stays registered for the model until it
/// unloads: the load, and every later load of its parts (a lazily built
/// vision tower, an MTP head), reads those files only through chunk digests of
/// the bytes that were hashed, so the slot's digest is the digest of what the
/// model holds. Its files must also carry the names the catalog manifest of
/// that digest gives them, since the digest combines file digests without
/// names. The slot carries the digest (`ModelSlot.modelArtifactSHA256`), and
/// the signed challenge answer reports slot digests only.

import Foundation

extension ProviderLoop {
    // MARK: - Verified read

    /// Read every integrity file at `modelPath` off-actor, so heartbeats and
    /// challenges stay responsive, check the digest against the accepted
    /// digests (`requireAcceptedWeightDigest`) and register the files for
    /// `modelId`. File metadata never stands in for the read: equal names,
    /// sizes and modification times do not prove equal bytes. Returns the
    /// digest; nil for a model with no accepted digest whose files could not
    /// be read or whose names could not be checked against its catalog
    /// manifest (`catalogNamedWeightDigest`): it serves with no digest.
    func readVerifiedWeights(modelId: String, modelPath: URL) async throws -> String? {
        let reader = weightReaderFromDisk
        let priority = VerifiedReadMode.priority(anotherModelIsLoaded: !modelSlots.isEmpty)
        let early = await startupReading.take(modelId, directory: modelPath)
        let kept = startupReading.holdsWeights(of: modelId)
            ? HeldWeightNames.taken(byLoadOf: modelId, in: modelPath) : nil
        let files: VerifiedWeightFiles? = if let early { early } else {
            await Task.detached(priority: priority) {
                VerifiedReadMode.$kept.withValue(kept) { reader(modelPath, modelId) }
            }.value
        }
        try Task.checkCancellation()
        if isShuttingDown { throw CancellationError() }
        let digest = SSDPrefixCacheFactory.verifiedWeightHash(files?.digest)
        try await requireAcceptedWeightDigest(modelId: modelId, preLoadHash: digest)
        let (named, isListed) = try await catalogNamedWeightDigest(modelId: modelId, files: files)
        try requireFromDisk(files, modelId: modelId, isListed: isListed)
        verifiedWeightFiles[modelId] = files.map { VerifiedWeightRegistry.shared.register($0) }
        if let named { logger.info("Weights of \(modelId) read and verified: \(named.prefix(16))") }
        // The digest is an accepted one and the names are the catalog's: from
        // here on, and not before, the weights may come from this read.
        if let named { files?.openHeldWeights(accepted: named) }
        return named
    }

    /// The read's digest once each file has the name, size and digest the
    /// catalog manifest of that digest lists, and no other file was read. A
    /// mismatch is refused as an ordinary load failure. A model the catalog
    /// keeps no manifest for (one registered by digest alone) keeps its digest.
    /// When the manifest cannot be fetched, or is another revision's, a model
    /// with accepted digests is refused: the coordinator keeps routing to it
    /// by its registered digest, which a load with unchecked names must not
    /// answer for. A model with none serves with no digest, as one whose files
    /// could not be read does. `isListed`: a manifest of the catalog names the
    /// digest and every file.
    func catalogNamedWeightDigest(
        modelId: String, files: VerifiedWeightFiles?
    ) async throws -> (digest: String?, isListed: Bool) {
        guard let files, let digest = SSDPrefixCacheFactory.verifiedWeightHash(files.digest) else { return (nil, false) }
        let manifest: ModelManifest
        switch await specDecFunnel.catalogManifest(
            modelId: modelId, aggregateSHA256: digest, timeout: Self.catalogManifestTimeout)
        {
        case .absent:
            return (digest, false)
        case .unavailable:
            return (try await uncheckedCatalogNames(
                modelId: modelId, reason: "its catalog manifest could not be fetched"), false)
        case .manifest(let fetched):
            manifest = fetched
        }
        guard manifest.modelID == modelId, manifest.aggregateSHA256.lowercased() == digest.lowercased() else {
            return (try await uncheckedCatalogNames(
                modelId: modelId, reason: "its catalog manifest is another revision's"), false)
        }
        if let name = Self.catalogNameMismatch(files.entries, manifest: manifest) {
            let message = "Model '\(modelId)' file \(name) does not match its catalog manifest — not loaded"
            recordModelLoadError(model: modelId, message: message)
            throw InferenceError.modelLoadFailed(message)
        }
        return (digest, true)
    }

    /// A load whose file names cannot be checked: refused, and recorded, for a
    /// model with accepted digests; otherwise nil, so it serves with no digest.
    private func uncheckedCatalogNames(modelId: String, reason: String) async throws -> String? {
        guard await acceptedWeightDigests(modelId: modelId).isEmpty else {
            let message = "Model '\(modelId)' file names could not be checked: \(reason) — not loaded"
            recordModelLoadError(model: modelId, message: message)
            throw InferenceError.modelLoadFailed(message)
        }
        logger.warning("File names of \(modelId) are unchecked (\(reason)): it serves with no digest")
        return nil
    }

    static let catalogManifestTimeout: Duration = .seconds(10)

    /// The first name, in path order, that the verified files and the
    /// manifest disagree on: a file with other bytes or size, or a file only
    /// one of them has. Nil when they list the same files.
    static func catalogNameMismatch(
        _ entries: [String: VerifiedWeightFiles.Entry], manifest: ModelManifest
    ) -> String? {
        var listed: [String: VerifiedWeightFiles.Entry] = [:]
        for file in manifest.files {
            guard listed[file.path] == nil else { return file.path }
            listed[file.path] = .init(sha256: file.sha256.lowercased(), byteCount: Int(file.sizeBytes))
        }
        return Set(entries.keys).union(listed.keys).sorted().first { entries[$0] != listed[$0] }
    }

    /// Drop `modelId`'s verified weight files: on unload, and after a load
    /// that installed no slot.
    func dropVerifiedWeights(_ modelId: String) {
        verifiedWeightFiles.removeValue(forKey: modelId)
        startupReadsInUse.removeValue(forKey: modelId)
    }

    /// The ordinary load failure, recorded, for a load whose verified files
    /// refused a read; nil when they refused none.
    func verifiedWeightReadFailure(_ modelId: String) -> InferenceError? {
        guard let failure = verifiedWeightFiles[modelId]?.files.readFailure else { return nil }
        logger.error("Weights of \(modelId) refused a read: \(failure)")
        let message = "Model '\(modelId)' weights no longer match the bytes verified for its load — not loaded"
        recordModelLoadError(model: modelId, message: message)
        return .modelLoadFailed(message)
    }

    // MARK: - Accepted digests

    /// The digests a serving load of `modelId` may install: the digest
    /// registered for the resolved revision (the advertised inventory, which a
    /// revision activation sets to the catalog manifest's aggregate before it
    /// loads, and the live registration value) and the cached catalog entry's
    /// digests. Empty when none is known.
    func acceptedWeightDigests(modelId: String) async -> Set<String> {
        let registered = [advertisedModels[modelId]?.weightHash, liveModelHashes[modelId]]
        let catalog = await specDecFunnel.cachedCatalogModel(id: modelId)
        let candidates = registered + [catalog?.weightHash, catalog?.aggregateSHA256]
        return Set(candidates.compactMap { SSDPrefixCacheFactory.verifiedWeightHash($0)?.lowercased() })
    }

    /// Check the pre-load read before any weight is loaded. A model with
    /// accepted digests must read as one of them; a mismatch refreshes the
    /// catalog once, since a newer catalog revision may have been installed
    /// while this process ran. A refusal is recorded and thrown as an ordinary
    /// load failure. A model with no accepted digest passes.
    func requireAcceptedWeightDigest(modelId: String, preLoadHash: String?) async throws {
        try requireRegistrationNumbers(for: modelId)
        let accepted = await acceptedWeightDigests(modelId: modelId)
        if accepted.isEmpty { return }
        if let preLoadHash {
            if accepted.contains(preLoadHash) { return }
            if await specDecFunnel.prewarmCatalog(
                modelId: modelId, timeout: Self.specDecCatalogPrewarmTimeout, forceRefresh: true),
                await acceptedWeightDigests(modelId: modelId).contains(preLoadHash)
            {
                return
            }
        }
        try Task.checkCancellation()
        if isShuttingDown { throw CancellationError() }
        let message = preLoadHash.map {
            "Model '\(modelId)' weights (\($0.prefix(16))) match no accepted digest for its revision — not loaded"
        } ?? "Model '\(modelId)' weights could not be read to verify them — not loaded"
        recordModelLoadError(model: modelId, message: message)
        throw InferenceError.modelLoadFailed(message)
    }

    // MARK: - Completed load

    /// The digest a completed load installs with its slot, published to the
    /// registration inventory. A load with no digest clears every stale value
    /// instead: it serves cold, with no digest and no reusable SSD cache. The
    /// files stay registered but release their descriptors and verified chunk
    /// copies until a later read (a lazily built part) needs them.
    func publishLoadedWeights(modelId: String, digest: String?) async -> String? {
        verifiedWeightFiles[modelId]?.files.releaseUntilNextRead()
        guard let digest else {
            await markWeightHashUnavailable(modelId: modelId)
            return nil
        }
        await publishWeightHash(modelId: modelId, hash: digest)
        return digest
    }

    // MARK: - Bracketing reads

    enum LoadWeightHashDecision: Equatable {
        case matched(String)
        case unavailable
        case changed
    }

    /// Compare full reads taken before and after one container load: how the
    /// standalone server, which registers no verified files, checks its loads.
    static func loadWeightHashDecision(
        preLoadHash: String?, postLoadHash: String?
    ) -> LoadWeightHashDecision {
        guard let preLoadHash = SSDPrefixCacheFactory.verifiedWeightHash(preLoadHash),
            let postLoadHash = SSDPrefixCacheFactory.verifiedWeightHash(postLoadHash)
        else { return .unavailable }
        return preLoadHash == postLoadHash ? .matched(preLoadHash) : .changed
    }

    // MARK: - Registration inventory

    /// Publish a verified digest to the registration inventory. Unload keeps
    /// it: the coordinator routes cold requests by the registered value.
    func publishWeightHash(modelId: String, hash: String) async {
        guard liveModelHashes[modelId] != hash else { return }
        let previous = liveModelHashes[modelId]?.prefix(16) ?? "unset"
        logger.info("Weight hash refreshed for \(modelId): \(hash.prefix(16))... (was \(previous))")
        liveModelHashes[modelId] = hash
        // Push into the client so a later reconnect re-registers with
        // current models[].weight_hash (the coordinator's per-model
        // catalog filter uses the register-time value).
        if let client = coordinatorClient {
            await client.updateModelWeightHashes(liveModelHashes)
        }
    }

    /// Remove an unverifiable hash from every live attestation/registration
    /// view. Cold serving remains available, but neither cache identity nor a
    /// future reconnect may reuse the daemon-start hash.
    func markWeightHashUnavailable(modelId: String) async {
        modelHashFingerprints.removeValue(forKey: modelId)
        let previous = liveModelHashes.removeValue(forKey: modelId)
        modelHashes.removeValue(forKey: modelId)
        if var model = advertisedModels[modelId] {
            model.weightHash = nil
            advertisedModels[modelId] = model
            if autopilotInventoryModels[modelId] != nil { autopilotInventoryModels[modelId] = model }
        }
        if let previous {
            logger.warning(
                "Weight hash unavailable for \(modelId) — removed stale value \(previous.prefix(16))... and disabled reusable SSD cache")
        } else {
            logger.warning(
                "Weight hash unavailable for \(modelId) — reusable SSD cache disabled")
        }
        if let client = coordinatorClient {
            await client.updateModelWeightHashes(liveModelHashes)
        }
    }

    // MARK: - Signed challenge

    /// Both model-hash fields of a signed challenge answer, read from
    /// installed slots only. `active` is the current model's slot digest.
    /// `perModel` holds every slot that is not unloading; a slot with no
    /// digest reports an explicit empty value. Only a model with no accepted
    /// digest installs such a slot (`catalogNamedWeightDigest`): the
    /// coordinator skips an empty value and keeps the hash it registered.
    /// Unload drops a slot and its digest together.
    internal func challengeModelHashes() -> (active: String?, perModel: [String: String]) {
        let active = state.currentModel.flatMap { modelId in
            modelsUnloading.contains(modelId) ? nil : modelSlots[modelId]?.modelArtifactSHA256
        }
        return (active, loadedModelHashesSnapshot())
    }

    internal func loadedModelHashesSnapshot() -> [String: String] {
        var result: [String: String] = [:]
        for (modelId, slot) in modelSlots where !modelsUnloading.contains(modelId) {
            result[modelId] = slot.modelArtifactSHA256 ?? ""
        }
        return result
    }
}
