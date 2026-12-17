import DarkbloomProcessHardening

/// The release serving gate of a rank (`ProcessServingGate`): before the
/// data-plane credential, the prefix-SSD key or any request reaches it, and
/// again before each request or batch it runs. Release builds always enforce.
/// Debug builds enforce when signed by the release team.
struct WorkerServingGate: Sendable {
    let enforced: Bool

    static var isReleaseBuild: Bool {
        #if DEBUG
        return false
        #else
        return true
        #endif
    }

    static func live(
        teamIdentifier: () -> String? = ProcessIntegrity.teamIdentifier, releaseBuild: Bool = isReleaseBuild
    ) -> WorkerServingGate {
        WorkerServingGate(enforced: ProcessServingGate.enforced(teamIdentifier: teamIdentifier(), releaseBuild: releaseBuild))
    }

    /// Throws unless this process may hold a rank's keys and requests.
    func requireAtStart(inheritedExposingHandler: Bool? = ProcessStartupHardening.outcome?.inherited?.exposesProcess,
                        integrity: @autoclosure () -> ProcessIntegrity.Reading = ProcessIntegrity.current()) throws {
        guard enforced else { return }
        if let refusal = ProcessServingGate.startRefusal(inheritedExposingHandler: inheritedExposingHandler,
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
