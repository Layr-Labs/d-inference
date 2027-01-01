import Foundation

/// A load that takes the read made for the registration (`StartupReadOnce`).
extension ProviderLoop {
    /// The verified digest an ordinary load goes on with: from the read made
    /// for the registration, or from a full read of its own.
    func readWeightsForLoad(modelId: String, modelPath: URL) async throws -> String? {
        if let taken = try await takeStartupRead(modelId: modelId, modelPath: modelPath) { return taken }
        return try await readVerifiedWeights(modelId: modelId, modelPath: modelPath)
    }

    /// `loadWeightReader`, for a load's own full read and for one made early
    /// for it. Either is there to agree with the read made for the
    /// registration, so it must come from the disk and not from what that one
    /// left in the file cache. When that can't be cleared, the read itself says
    /// so (`requireFromDisk`).
    var weightReaderFromDisk: StartupWeightReading.Read {
        let reader = loadWeightReader
        guard let readOnce = startupReadOnce else { return reader }
        return { directory, modelID in
            let isCleared = readOnce.clearBeforeOwnRead(modelID)
            let files = reader(directory, modelID)
            if !isCleared { files?.noteMayBeFromMemory() }
            return files
        }
    }

    /// Refuses a full read that may have come from memory, unless a manifest of
    /// the catalog named its digest and every file: right bytes are right
    /// wherever they came from, but without a manifest only a second read from
    /// the disk can say that they are.
    func requireFromDisk(_ files: VerifiedWeightFiles?, modelId: String, isListed: Bool) throws {
        guard let files, files.mayBeFromMemory, !isListed else { return }
        let message = "Model '\(modelId)' could not be read again from the disk: macOS still holds its files in memory "
            + "— not loaded. Close other programs that use this model, or set \(StartupReadOnce.environmentKey)=0."
        recordModelLoadError(model: modelId, message: message)
        throw InferenceError.modelLoadFailed(message)
    }

    /// The digest of the read made for the registration, with its files
    /// registered for this load; nil when this load may take none.
    ///
    /// The digest was registered before, so both checks of an ordinary load see
    /// what they see today: it must be an accepted one, and the catalog must
    /// answer for it. One read is enough only for a digest the catalog's own
    /// manifest names. For a model without a manifest two full reads must agree.
    private func takeStartupRead(modelId: String, modelPath: URL) async throws -> String? {
        guard let readOnce = startupReadOnce, readOnce.holds(modelId) else { return nil }
        let read = await Task.detached { readOnce.take(modelId, directory: modelPath) }.value
        try Task.checkCancellation()
        if isShuttingDown { throw CancellationError() }
        guard let read, let digest = SSDPrefixCacheFactory.verifiedWeightHash(read.files.digest) else { return nil }
        try await requireAcceptedWeightDigest(modelId: modelId, preLoadHash: digest)
        guard try await catalogNamedWeightDigest(modelId: modelId, files: read.files).isListed else {
            readOnce.throwAway(read, of: modelId)
            StartupReadOnce.say("\(modelId) has no manifest in the catalog: its load reads in full")
            return nil
        }
        readOnce.goesOn(with: modelId)
        verifiedWeightFiles[modelId] = VerifiedWeightRegistry.shared.register(read.files)
        startupReadsInUse[modelId] = read
        // As behind a read of the load's own (`readVerifiedWeights`): the digest
        // is an accepted one and the names are the catalog's, so from here on,
        // and not before, the weights may come from this read.
        if startupReading.holdsWeights(of: modelId) {
            read.files.openHeldWeights(accepted: digest)
        } else {
            read.files.dropHeldWeights()
        }
        StartupReadOnce.say("\(modelId) loads with the digests of that read")
        return digest
    }

    /// Weights kept from the read made for the registration lie in memory
    /// already, and every gate of a load counts them as used, beside the room it
    /// asks for the same weights. Where the load, its draft model included,
    /// doesn't fit beside them they go before the first gate looks, so that none
    /// refuses the model or leaves something out because of them.
    func dropKeptWeightsWithoutRoom(
        for modelId: String, targetWeightsGb: Double, preparation: SpecDecPreparation
    ) async {
        guard let readOnce = startupReadOnce, readOnce.keepsWeights(of: modelId) else { return }
        do {
            try await evictUntilAvailable(weightsGb: targetWeightsGb, allowEviction: false, targetModelId: modelId)
            let artifact = preparation.artifact.flatMap { $0.additionalWeightBytes > 0 ? $0 : nil }
            guard Self.assistantMemoryFits(
                availableGb: await availableMemoryGb(),
                targetRequiredGb: ModelLoadAdmission.requiredToLoadGb(
                    weightsGb: targetWeightsGb, headroomGb: loadHeadroomGb),
                assistantBytes: artifact?.residentBytes ?? 0)
            else {
                readOnce.dropKeptWeights(.noRoom)
                return
            }
        } catch {
            readOnce.dropKeptWeights(.noRoom)
        }
    }

    /// Once the weights are loaded: the snapshot is still the one that was
    /// read. If a file is another one, or was only touched, one more full read
    /// decides, and only another digest refuses the load. The registered digest
    /// stays as it is, since the next load is compared with it.
    func confirmStartupRead(modelId: String) async throws {
        guard let read = startupReadsInUse.removeValue(forKey: modelId) else { return }
        let agrees = await Task.detached { () -> Bool in
            read.isUnchanged
                || VerifiedWeightFiles.read(snapshotDir: read.directory, mode: .plain)?.digest == read.files.digest
        }.value
        guard !agrees else { return }
        let message = "Model '\(modelId)' files changed while it was loading — not loaded"
        recordModelLoadError(model: modelId, message: message)
        throw InferenceError.modelLoadFailed(message)
    }

    /// The model of the start whose files are read while the one before it
    /// checks itself (`StartupWeightReading`); nil for one read already.
    func startupEarlyRead(of modelID: String) -> StartupWeightReading.Model? {
        guard !GLM5NextCoordinatorServing.isManagedModelID(modelID), startupReadOnce?.holds(modelID) != true
        else { return nil }
        return ModelScanner.resolveLocalPath(modelID: modelID).map { .init(id: modelID, directory: $0) }
    }
}
