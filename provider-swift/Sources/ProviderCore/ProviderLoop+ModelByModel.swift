import Foundation

/// A start that loads each model as soon as it is read (`StartupModelReads`).
extension ProviderLoop {
    /// Refuses as `requireRegistrationNumbers()` does, but lets a model pass
    /// whose own numbers are entered while others are still being read.
    func requireRegistrationNumbers(for modelID: String) throws {
        if startupModelReads?.hasNumbers(of: modelID) == true { return }
        try requireRegistrationNumbers()
    }

    /// The reads of a start that loads model by model; nil where it has nothing
    /// to gain or a load has a check of its own, and every model is then read
    /// before the first one loads.
    func modelReads(of registrationRead: RegistrationRead) -> StartupModelReads? {
        let models = loopConfig.models
        guard registrationRead.loadsModelByModel, loopConfig.config.backend.startupPreload,
            !servingDrain.refusing, !isClusterMember, models.count > 1,
            models.allSatisfy(\.mayTakeRegistrationRead)
        else { return nil }
        let plan = startupPreloadPlan().map(\.modelId)
        let planned = plan.compactMap { id in models.first { $0.id == id } }
        guard let first = plan.first, planned.first?.id == first else { return nil }

        let keepsWeights = modelKeepingWeights
        let once = MadeReadOnce {
            let readOnce = registrationRead.makeReadOnce()
            if let keepsWeights { readOnce?.keepWeights(of: keepsWeights) }
            return readOnce
        }
        return StartupModelReads(
            models: planned + models.filter { !plan.contains($0.id) },
            read: { model in
                let readOnce = once.value
                let numbers = registrationRead.read(model, readOnce)
                // As when all were read before the first load.
                readOnce?.keepOnly(plan)
                return numbers
            },
            enter: { [weak self] modelID, numbers in
                guard let self else {
                    once.value?.end()
                    return
                }
                await self.enter(numbers, of: modelID, readOnce: once.value)
            })
    }

    /// Makes the first read, the kernel list of that model beside it. False
    /// when the start stops meanwhile.
    func readFirstModel(_ reads: StartupModelReads) async -> Bool {
        startupModelReads = reads
        reads.begin()
        beginKernelListBesideRead()
        let first = Task { await reads.waitUntilFirstRead() }
        guard await outlasts(first), !reads.isStopped else {
            reads.stop()
            earlyKernelList.end()
            return false
        }
        return true
    }

    /// The four places of one model's numbers, filled in one step with its
    /// permission to load.
    private func enter(_ numbers: RegistrationRead.Numbers, of modelID: String, readOnce: StartupReadOnce?) {
        guard let reads = startupModelReads, !reads.isStopped, !stopsStartupSecureBootReads() else {
            startupModelReads?.stop()
            readOnce?.end()
            return
        }
        startupReadOnce = readOnce
        modelHashes[modelID] = numbers.hashes[modelID]
        liveModelHashes[modelID] = numbers.hashes[modelID]
        modelHashFingerprints[modelID] = numbers.fingerprints[modelID]
        advertisedModels[modelID]?.weightHash = numbers.hashes[modelID]
        guard let all = reads.entered(modelID, numbers) else { return }
        registrationNumbers = all
        guard opensLocalAPIOnceRead, let localEndpoint = loopConfig.localEndpoint else { return }
        startLocalEndpoint(localEndpoint)
        startupReading.localAPIHasOpened()
    }

    /// Whether the local API may open at its place in the start; if not, it
    /// opens with the last model's numbers.
    func mayOpenLocalAPI() -> Bool {
        opensLocalAPIOnceRead = !hasRegistrationNumbers
        return hasRegistrationNumbers
    }

    /// Behind the preload gate, however it ended: a start registers with every
    /// number or not at all.
    func finishRegistrationReads() async {
        guard let reads = startupModelReads, !hasRegistrationNumbers else { return }
        reads.goOnBesideTiming()
        _ = await outlasts(Task { await reads.waitUntilRead(nil) })
        startupReading.localAPIHasOpened()
    }

    /// Waits for `work`; false when the start stops first. Whatever wakes a
    /// waiting preload wakes this too: a stop, and an add-on hold, which keeps
    /// the start going.
    private func outlasts(_ work: Task<Void, Never>) async -> Bool {
        while !stopsStartupSecureBootReads() {
            let waiter = OneShotBoolContinuation()
            startupPreloadGateWaiter = waiter
            let hasEnded = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    waiter.install(continuation)
                    Task {
                        await work.value
                        waiter.resume(returning: true)
                    }
                }
            } onCancel: {
                waiter.cancel()
            }
            startupPreloadGateWaiter = nil
            if hasEnded { return !stopsStartupSecureBootReads() }
        }
        return false
    }
}

/// `StartupReadOnce` for all reads of one start, made with the first of them:
/// it tries files on the disk, which the service doesn't wait for.
private final class MadeReadOnce: @unchecked Sendable {
    private let make: @Sendable () -> StartupReadOnce?
    private let lock = NSLock()
    private var made: StartupReadOnce??

    init(make: @escaping @Sendable () -> StartupReadOnce?) { self.make = make }

    var value: StartupReadOnce? {
        lock.withLock {
            if let made { return made }
            let value = make()
            made = .some(value)
            return value
        }
    }
}
