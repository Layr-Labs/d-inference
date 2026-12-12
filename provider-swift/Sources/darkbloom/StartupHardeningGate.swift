import DarkbloomProcessHardening
import Foundation
import ProviderCore

/// `main` applies start-up hardening before anything else
/// (`ProcessStartupHardening`). If it could not be applied, the process runs
/// only the read-only diagnostics that explain it: no serving, worker, key,
/// account or model command starts.
enum StartupHardeningGate {
    static let diagnostics: Set<String> = ["doctor", "verify", "status", "logs", "--version", "--help", "-h", "help"]

    static func allowsSecretReads(_ outcome: ProcessStartupHardening.Outcome? = ProcessStartupHardening.outcome) -> Bool {
        outcome?.isClean == true
    }

    static func admits(_ arguments: [String], outcome: ProcessStartupHardening.Outcome) -> Bool {
        guard !outcome.isClean else { return true }
        // A bare invocation prints the root help.
        guard let command = arguments.first else { return true }
        return diagnostics.contains(command)
    }

    static var refusal: String {
        let cli = BuildEnvironment.current.cliName
        return "\(cli): \(ProcessStartupHardening.Refusal.handlersRemain). Run `\(cli) doctor` for details."
    }

    /// Exits with the refusal unless `admits`; returns otherwise.
    static func enforce(_ arguments: [String], outcome: ProcessStartupHardening.Outcome) {
        guard !admits(arguments, outcome: outcome) else { return }
        FileHandle.standardError.write(Data((refusal + "\n").utf8))
        exit(EXIT_FAILURE)
    }

    /// The doctor line: this command's own process went through the same
    /// removal as a serving one.
    static func doctorCheck(_ outcome: ProcessStartupHardening.Outcome?) -> DoctorCheck {
        guard let outcome, outcome.isClean else {
            return .init(name: "startup hardening", status: .fail,
                         detail: "could not be applied; this Mac will not serve")
        }
        // Apple's platform restrictions need the signature (a release build has
        // it, a local or test build does not) AND a kernel that reads it (macOS
        // 26.4 or later); the task-port rule also needs SIP on. Say what the
        // kernel reported, not why; neither state refuses here.
        return .init(name: "startup hardening", status: .pass,
                     detail: "applied; \(platformRestrictionsDetail(outcome.ipcPolicy))")
    }

    static func platformRestrictionsDetail(_ policy: UInt32?) -> String {
        guard let policy else {
            return "platform restrictions not reported by this macOS (needs macOS 26.4 or later)"
        }
        let raw = "0x" + String(policy, radix: 16)
        if MachIPCPolicy.isRelaxed(policy) {
            return "platform restrictions relaxed by the kernel (policy \(raw))"
        }
        if MachIPCPolicy.isPlatformRestricted(policy) {
            let level = MachIPCPolicy.enhancedVersion(policy).map { "V\($0)" } ?? "platform"
            return "platform restrictions on (kernel level \(level), policy \(raw)); "
                + "the task-port exception rule is enforced only while SIP is on"
        }
        let level = MachIPCPolicy.enhancedVersion(policy).map { "V\($0)" } ?? "none"
        return "platform restrictions off (kernel level \(level), policy \(raw): this executable is not "
            + "signed with them, or this macOS does not read them)"
    }
}
