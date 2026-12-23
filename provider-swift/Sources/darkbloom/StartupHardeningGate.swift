import DarkbloomProcessHardening
import Foundation
import ProviderCore

/// `main` applies start-up hardening before anything else
/// (`ProcessStartupHardening`, then `CoreImageDiagnostics`). If either could
/// not be applied, or a Core Image or ImageIO setting that cannot be held off
/// is stored as a preference, the process runs only the read-only diagnostics
/// that explain it: no serving, worker, key, account or model command starts.
enum StartupHardeningGate {
    static let diagnostics: Set<String> = ["doctor", "verify", "status", "logs", "--version", "--help", "-h", "help"]

    static func allowsSecretReads(_ outcome: ProcessStartupHardening.Outcome? = ProcessStartupHardening.outcome) -> Bool {
        outcome?.isClean == true
    }

    /// Every command when start-up hardening and the Core Image override both
    /// held and no Core Image or ImageIO setting is stored
    /// (`CoreImageDiagnostics.storedSettings`); otherwise only `diagnostics`.
    static func admits(_ arguments: [String], outcome: ProcessStartupHardening.Outcome,
                       coreImageDiagnosticsOff: Bool, storedCoreImageSettings: [String] = []) -> Bool {
        if outcome.isClean && coreImageDiagnosticsOff && storedCoreImageSettings.isEmpty { return true }
        // A bare invocation prints the root help.
        guard let command = arguments.first else { return true }
        return diagnostics.contains(command)
    }

    /// What failed first, and where to read more.
    static func refusal(outcome: ProcessStartupHardening.Outcome, coreImageDiagnosticsOff: Bool = false,
                        storedCoreImageSettings: [String] = []) -> String {
        let cli = BuildEnvironment.current.cliName
        let reason = if !outcome.isClean {
            ProcessStartupHardening.Refusal.handlersRemain.description
        } else if coreImageDiagnosticsOff, !storedCoreImageSettings.isEmpty {
            CoreImageDiagnostics.storedRefusal(storedCoreImageSettings)
        } else {
            CoreImageDiagnostics.refusal
        }
        return "\(cli): \(reason). Run `\(cli) doctor` for details."
    }

    /// Whether `arguments` (shortcuts expanded) start a process that serves:
    /// `start` or the native serving qualification. `main` scrubs their
    /// environment at launch (`ServingProcessEnvironment.scrubAtLaunch`).
    static func scrubsServingEnvironment(_ arguments: [String]) -> Bool {
        ["start", NativeServeQualificationCommand.argument].contains(arguments.first)
    }

    /// Scrubs the environment of a process that serves (`scrubsServingEnvironment`)
    /// and leaves any other command's alone. `main` calls it before the SDK
    /// defaults read an operator's value, so a value the scrub removes is never
    /// one the defaults deferred to.
    static func scrubServingEnvironmentAtLaunch(_ arguments: [String]) {
        guard scrubsServingEnvironment(arguments) else { return }
        ServingProcessEnvironment.scrubAtLaunch()
        if let ignored = ServingProcessEnvironment.ignoredAtLaunchLine {
            FileHandle.standardError.write(Data((ignored + "\n").utf8))
        }
    }

    /// Exits with the refusal unless `admits`; returns otherwise.
    static func enforce(_ arguments: [String], outcome: ProcessStartupHardening.Outcome, coreImageDiagnosticsOff: Bool,
                        storedCoreImageSettings: [String]) {
        guard !admits(arguments, outcome: outcome, coreImageDiagnosticsOff: coreImageDiagnosticsOff,
                      storedCoreImageSettings: storedCoreImageSettings) else { return }
        let message = refusal(outcome: outcome, coreImageDiagnosticsOff: coreImageDiagnosticsOff,
                              storedCoreImageSettings: storedCoreImageSettings)
        FileHandle.standardError.write(Data((message + "\n").utf8))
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

    /// The doctor line for `CoreImageDiagnostics`: whether this command's own
    /// process turned Core Image's and ImageIO's settings off as a serving one
    /// does, whether one that cannot be held off is stored as a preference,
    /// and whether this user's stored `CI_PRINT_TREE` (which the override
    /// takes precedence over) would turn it on elsewhere.
    static func coreImageDiagnosticsCheck(
        _ off: Bool? = CoreImageDiagnostics.disabledAtLaunch,
        storedPreference: String? = CoreImageDiagnostics.storedPreference(CoreImageDiagnostics.printTreeKey),
        storedSettings: [String] = CoreImageDiagnostics.storedSettings()
    ) -> DoctorCheck {
        let name = "Core Image diagnostics"
        guard off == true else {
            return .init(name: name, status: .fail, detail: "could not be turned off; this Mac will not serve")
        }
        guard storedSettings.isEmpty else {
            return .init(name: name, status: .fail, detail: "stored as preferences: "
                + "\(storedSettings.joined(separator: ", ")); this Mac will not serve until they are removed")
        }
        let key = CoreImageDiagnostics.printTreeKey
        var detail = "off in Darkbloom's processes (\(key)=\(CoreImageDiagnostics.offValue))"
        if let storedPreference, storedPreference != CoreImageDiagnostics.offValue {
            detail += "; the \(CoreImageDiagnostics.preferencesDomain) \(key) preference is set and does not apply to them"
        }
        return .init(name: name, status: .pass, detail: detail)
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
