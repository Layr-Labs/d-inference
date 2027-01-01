import Foundation

/// The read for the registration in the service (`RegistrationRead`).
extension ProviderLoop {
    /// False from the moment the service is made until that read is through. A
    /// model that was read and has no digest is another case: it is there, and
    /// treated as before.
    var hasRegistrationNumbers: Bool { loopConfig.registrationRead == nil || registrationNumbers != nil }

    /// Refuses, and never waits: without a registered digest a load would pass
    /// `requireAcceptedWeightDigest`, and a registration would lose the model.
    func requireRegistrationNumbers() throws {
        guard !hasRegistrationNumbers else { return }
        throw InferenceError.modelLoadFailed("this start is still checking its model files")
    }

    /// The configuration this service registers.
    var registeredConfig: ProviderLoopConfig { registrationNumbers.map(loopConfig.registering) ?? loopConfig }

    /// Makes the read, with the first planned model's kernel list beside it.
    /// Call behind the boot-security decision, before anything loads, listens
    /// or connects. False when the start stops meanwhile: nothing waits for the
    /// read then, and it ends behind the model it is at.
    func readForRegistration() async -> Bool {
        guard let registrationRead = loopConfig.registrationRead, registrationNumbers == nil else { return true }
        awaitsLocalAPI = loopConfig.localEndpoint != nil
        // As before a preload: the watchdog takes a long silence for a hung start.
        writeDaemonState()
        let liveness = startPreloadLivenessRefresh()
        defer { liveness.cancel() }
        if let reads = modelReads(of: registrationRead) { return await readFirstModel(reads) }

        let models = loopConfig.models
        let result = RegistrationReadResult()
        // Behind several reads the first model would wait with its weights.
        let keepsWeights = models.count == 1 ? modelKeepingWeights : nil
        // At the priority of a load's own check: beside the list it decides how
        // long the read takes.
        let reading = Task.detached(priority: .userInitiated) {
            let readOnce = registrationRead.makeReadOnce()
            if let keepsWeights { readOnce?.keepWeights(of: keepsWeights) }
            var numbers = RegistrationRead.Numbers()
            for model in models where !Task.isCancelled {
                let one = registrationRead.read(model, readOnce)
                numbers.hashes.merge(one.hashes) { _, new in new }
                numbers.fingerprints.merge(one.fingerprints) { _, new in new }
            }
            guard !Task.isCancelled else {
                readOnce?.end()
                return
            }
            result.set(numbers, readOnce)
        }
        // Behind the read's beginning: a list is unpacked first, on this thread.
        beginKernelListBesideRead()
        while !stopsStartupSecureBootReads() {
            // Whatever wakes a waiting preload wakes this too: a stop, and an
            // add-on hold, which keeps the start going.
            let waiter = OneShotBoolContinuation()
            startupPreloadGateWaiter = waiter
            await withTaskCancellationHandler {
                _ = await withCheckedContinuation { continuation in
                    waiter.install(continuation)
                    Task {
                        await reading.value
                        waiter.resume(returning: true)
                    }
                }
            } onCancel: {
                waiter.cancel()
            }
            startupPreloadGateWaiter = nil
            guard !stopsStartupSecureBootReads(), let (numbers, readOnce) = result.value else { continue }
            enter(numbers)
            startupReadOnce = readOnce
            return true
        }
        reading.cancel()
        result.value?.readOnce?.end()
        earlyKernelList.end()
        return false
    }

    /// The four places the start command's numbers go to when the service is
    /// made, filled in one step.
    private func enter(_ numbers: RegistrationRead.Numbers) {
        registrationNumbers = numbers
        modelHashes = numbers.hashes
        liveModelHashes = numbers.hashes
        modelHashFingerprints = numbers.fingerprints
        for id in advertisedModels.keys { advertisedModels[id]?.weightHash = numbers.hashes[id] }
    }

    /// Only where this start goes on to load that model: the load takes the
    /// list over (`EarlyKernelList`), and every way out without one ends it.
    func beginKernelListBesideRead() {
        if let first = modelLoadedBehindRead { earlyKernelList.begin(first) }
    }

    /// The model this start goes on to load first; nil where it loads none.
    private var modelLoadedBehindRead: ModelInfo? {
        guard loopConfig.config.backend.startupPreload, !servingDrain.refusing, !isClusterMember else { return nil }
        return startupPreloadPlan().first.flatMap { advertisedModels[$0.modelId] }
    }

    /// The model whose read keeps the weights for its load
    /// (`StartupReadOnce.keepWeights`): the one loaded first, while nothing is
    /// loaded and nobody is served; nil without
    /// `DARKBLOOM_STARTUP_WEIGHTS_IN_PLACE`.
    var modelKeepingWeights: String? {
        guard startupReading.putsWeightsInPlace, modelSlots.isEmpty, localServerTask == nil else { return nil }
        return modelLoadedBehindRead?.id
    }
}

private final class RegistrationReadResult: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (numbers: RegistrationRead.Numbers, readOnce: StartupReadOnce?)?
    var value: (numbers: RegistrationRead.Numbers, readOnce: StartupReadOnce?)? { lock.withLock { stored } }
    func set(_ numbers: RegistrationRead.Numbers, _ readOnce: StartupReadOnce?) {
        lock.withLock { stored = (numbers, readOnce) }
    }
}
