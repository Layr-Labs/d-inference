import DarkbloomProcessHardening
import Foundation

/// The serving process's own protection from other processes on this Mac, as
/// the kernel reports it: Apple's platform restrictions (macOS 26.4 or later,
/// enforced while SIP is on, which `BootSecuritySnapshot` requires
/// separately), no exception handler from whoever started it that could be sent
/// its task port or rewrite its registers, and the facts in `ProcessIntegrity`.
///
/// A release build serves the network only when `issues` is empty
/// (`BootSecuritySnapshot.servingRefusals`); a local or test build reports the
/// same issues as advisory and makes no claim of equal protection.
public struct ServingHardening: Sendable, Equatable {
    /// `MachIPCPolicy.current()` of this process; nil when this macOS does not report it.
    public var ipcPolicy: UInt32?
    /// Whether startup hardening found a handler that was not identity-protected
    /// (`InheritedExceptionPorts.Handlers.exposesProcess`); nil when it did not
    /// run or could not read the handlers.
    public var inheritedExposingHandler: Bool?
    public var integrity: ProcessIntegrity.Reading

    public init(ipcPolicy: UInt32?, inheritedExposingHandler: Bool?, integrity: ProcessIntegrity.Reading) {
        self.ipcPolicy = ipcPolicy
        self.inheritedExposingHandler = inheritedExposingHandler
        self.integrity = integrity
    }

    /// This process now.
    public static func live(startup: ProcessStartupHardening.Outcome? = ProcessStartupHardening.outcome) -> ServingHardening {
        ServingHardening(ipcPolicy: startup?.ipcPolicy ?? MachIPCPolicy.current(),
                         inheritedExposingHandler: startup?.inherited?.exposesProcess,
                         integrity: ProcessIntegrity.current())
    }

    public var platformRestricted: Bool { MachIPCPolicy.isPlatformRestricted(ipcPolicy) }

    /// Every fact that this process cannot vouch for: what refuses serving in a
    /// release build. Unread facts count as failures.
    public var issues: [BootSecurityIssue] {
        var result: [BootSecurityIssue] = []
        if !platformRestricted {
            result.append(BootSecurityIssue(kind: .platformRestrictions, detail: platformRestrictionsSummary,
                                            fix: BootSecurityIssue.Kind.platformRestrictions.fix))
        }
        var clauses: [String] = []
        switch inheritedExposingHandler {
        case false?: break
        case true?: clauses.append("started with an exception handler that could be sent its task port or rewrite its registers")
        case nil: clauses.append("unable to say which exception handlers it was started with")
        }
        clauses += integrity.problems.map(\.phrase)
        if !clauses.isEmpty {
            result.append(BootSecurityIssue(kind: .processIntegrity, detail: "this process is " + clauses.joined(separator: "; "),
                                            fix: BootSecurityIssue.Kind.processIntegrity.fix))
        }
        return result
    }

    /// Whether the process meets every condition `issues` checks.
    public var isHardened: Bool { issues.isEmpty }

    public var platformRestrictionsSummary: String {
        guard let ipcPolicy else {
            return "not reported by this macOS; Darkbloom serves only on macOS 26.4 or later"
        }
        let raw = "0x" + String(ipcPolicy, radix: 16)
        if MachIPCPolicy.isRelaxed(ipcPolicy) { return "relaxed by the kernel for this process (policy \(raw))" }
        if platformRestricted {
            let level = MachIPCPolicy.enhancedVersion(ipcPolicy).map { "V\($0)" } ?? "platform"
            return "on (kernel level \(level), policy \(raw))"
        }
        return "off (policy \(raw)): this copy is not signed with them, or this macOS does not apply them"
    }
}

/// While serving: refuses to open a request once another process has modified
/// this one since it started (`ProcessIntegrity.externalModifications`), or a
/// debugger traces it. Release builds only; a local or test build is expected
/// to be debugged.
public enum ServingTripwire {
    /// nil while nothing is wrong; otherwise what is.
    public static func check(enforced: Bool = ServiceLaunchCheck.enforcedInThisBuild,
                             externalModifications: () -> Int64? = ProcessIntegrity.externalModifications,
                             traced: () -> Bool? = ProcessIntegrity.traced) -> ProcessIntegrity.Problem? {
        guard enforced else { return nil }
        if externalModifications() != 0 { return .externallyModified }
        if traced() != false { return .traced }
        return nil
    }

    /// Ends this process: one that another process may control must not open
    /// another request. The service job does not restart itself (`KeepAlive`
    /// false); a fresh one, such as the watchdog's restart (`WatchdogDecision`),
    /// is checked again by `ServingHardening` before it serves.
    public static func stopServing(_ problem: ProcessIntegrity.Problem) -> Never {
        let line = "\(BuildEnvironment.current.cliName): stopped serving: this process is \(problem.phrase)\n"
        FileHandle.standardError.write(Data(line.utf8))
        exit(EXIT_FAILURE)
    }
}
