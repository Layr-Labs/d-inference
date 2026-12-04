import DarkbloomProcessHardening

/// The release serving gate of a rank (`ProcessServingGate`): before the
/// data-plane credential, the prefix-SSD key or any request reaches it, and
/// again before each request or batch it runs. The worker is always compiled
/// with the release configuration (`build-native-worker.sh`), so it enforces
/// when the kernel holds it to the release team's signature instead; a local
/// build is ad hoc and only reports the facts in its startup record.
struct WorkerServingGate: Sendable {
    let enforced: Bool

    static func live() -> WorkerServingGate {
        WorkerServingGate(enforced: ProcessServingGate.enforced(teamIdentifier: ProcessIntegrity.teamIdentifier()))
    }

    /// Throws unless this process may hold a rank's keys and requests.
    func requireAtStart(inheritedExposingHandler: Bool? = ProcessStartupHardening.outcome?.inherited?.exposesProcess,
                        integrity: @autoclosure () -> ProcessIntegrity.Reading = ProcessIntegrity.current()) throws {
        guard enforced else { return }
        if let refusal = ProcessServingGate.startRefusal(enforced: true, inheritedExposingHandler: inheritedExposingHandler,
                                                         integrity: integrity()) {
            throw WorkerFailure.invalid("will not serve: \(refusal)")
        }
    }

    /// Throws once another process has modified this one or a debugger traces
    /// it. The coordinator's failure path then fails the active requests and
    /// the worker ends.
    func requireBeforeBatch(externalModifications: () -> Int64? = ProcessIntegrity.externalModifications,
                            traced: () -> Bool? = ProcessIntegrity.traced) throws {
        if let problem = ProcessServingGate.tripwire(enforced: enforced, externalModifications: externalModifications,
                                                     traced: traced) {
            throw WorkerFailure.invalid("stopped serving: this process is \(problem.phrase)")
        }
    }
}
