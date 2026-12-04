/// What a release build requires of a process that holds other people's
/// prompts, answers or the activations derived from them, from the kernel's
/// own facts about it:
///
/// - before it holds any (`startRefusal`): no exception handler from whoever
///   started it that could be sent its task port or rewrite its registers
///   (`InheritedExceptionPorts.Handlers.exposesProcess`), and no
///   `ProcessIntegrity` problem;
/// - before each request or batch (`tripwire`): the two of those facts that can
///   change after start, another process's modification (`TASK_EXTMOD_INFO`,
///   counted by the kernel in `task_for_pid`, `thread_create` and
///   `thread_set_state`, `osfmk/kern/task.c`) and a tracing debugger (`P_TRACED`).
///
/// Unread facts fail. The serving CLI adds Apple's platform restrictions
/// (`ServingHardening` in ProviderCore); the cluster worker applies these two
/// checks as they are. Local and test builds only report the facts (the
/// startup record, `darkbloom doctor`).
public enum ProcessServingGate {
    /// One clause per fact the process cannot vouch for, each to follow
    /// "this process is"; empty when it can vouch for all of them.
    public static func refusalClauses(inheritedExposingHandler: Bool?, integrity: ProcessIntegrity.Reading) -> [String] {
        var clauses: [String] = []
        switch inheritedExposingHandler {
        case false?: break
        case true?: clauses.append("started with an exception handler that could be sent its task port or rewrite its registers")
        case nil: clauses.append("unable to say which exception handlers it was started with")
        }
        return clauses + integrity.problems.map(\.phrase)
    }

    /// The sentence a refusing process gives, or nil when it may hold prompts
    /// (always nil when not `enforced`).
    public static func startRefusal(enforced: Bool, inheritedExposingHandler: Bool?,
                                    integrity: ProcessIntegrity.Reading) -> String? {
        guard enforced else { return nil }
        let clauses = refusalClauses(inheritedExposingHandler: inheritedExposingHandler, integrity: integrity)
        return clauses.isEmpty ? nil : "this process is " + clauses.joined(separator: "; ")
    }

    /// Before each request or batch: nil while nothing is wrong (always nil
    /// when not `enforced`); otherwise what is.
    public static func tripwire(enforced: Bool,
                                externalModifications: () -> Int64? = ProcessIntegrity.externalModifications,
                                traced: () -> Bool? = ProcessIntegrity.traced) -> ProcessIntegrity.Problem? {
        guard enforced else { return nil }
        if externalModifications() != 0 { return .externallyModified }
        if traced() != false { return .traced }
        return nil
    }

    /// The Developer ID team the release and DevNet signing lanes sign every
    /// shipped executable with (`SignedReleaseIdentity.teamID` in ProviderCore).
    public static let releaseTeam = "SLDQ2GJ6TL"

    /// Whether an executable that is not built with the provider's release
    /// configuration enforces: when the kernel holds it to a signature of
    /// `releaseTeam` (`ProcessIntegrity.teamIdentifier()`). A signed provider
    /// launches a cluster worker only if it carries its own leaf certificate,
    /// so every worker that a release provider serves through enforces; a
    /// local (ad hoc) build reports only.
    public static func enforced(teamIdentifier: String?) -> Bool {
        teamIdentifier == releaseTeam
    }
}
