import ArgumentParser
import ProviderCore

extension Start {
    /// In the Darkbloom serving modes (`coordinatorEnforced`) a boot security
    /// refusal is printed as one; every other issue, and every issue of Only
    /// me, is a warning the start continues past. `refusals` narrows what
    /// counts as one (a service install: `serviceInstallRefusals`).
    func warnBootSecurity(
        snapshot: BootSecuritySnapshot = .live(),
        coordinatorEnforced: Bool,
        refusals narrowed: [BootSecurityIssue]? = nil,
        emit: (String) -> Void = { printError($0) }
    ) {
        let refusals = coordinatorEnforced ? (narrowed ?? snapshot.servingRefusals) : []
        if !refusals.isEmpty {
            emit(Self.servingOffBanner(refusals))
            emitBootSecurityIssues(refusals, emit: emit)
            emit("  Only me (`\(BuildEnvironment.current.cliName) start --local`) still serves your own requests.")
        }
        let warnings = snapshot.issues.filter { !refusals.contains($0) }
        guard !warnings.isEmpty else { return }
        if !refusals.isEmpty {
            emit("WARNING: local boot security also needs attention.")
        } else {
            let enforcement = coordinatorEnforced
                ? " Coordinator trust policy still controls public routing."
                : ""
            emit("WARNING: local boot security needs attention; continuing.\(enforcement)")
        }
        emitBootSecurityIssues(warnings, emit: emit)
    }

    /// `start`'s preflight before it installs the Darkbloom service: refuse
    /// before any prompt or download when the service could not serve. This
    /// command's own process integrity only warns: the service is a different
    /// process and checks its own before it serves.
    func refuseUnservableBootSecurity(
        snapshot: BootSecuritySnapshot = .live(),
        emit: (String) -> Void = { printError($0) }
    ) throws {
        let refusals = snapshot.serviceInstallRefusals
        warnBootSecurity(snapshot: snapshot, coordinatorEnforced: true, refusals: refusals, emit: emit)
        guard refusals.isEmpty else { throw ExitCode.failure }
    }

    private func emitBootSecurityIssues(_ issues: [BootSecurityIssue], emit: (String) -> Void) {
        for issue in issues {
            emit("  - \(issue.name): \(issue.detail)")
            emit("    Fix: \(issue.fix)")
        }
    }

    /// Whether a start stops before its setup (the schedule wizard, saved
    /// settings, the runtime): only one that installs the Darkbloom service on
    /// a Mac that can't serve. A service's child holds instead (the serve
    /// loop), and Only me only warns.
    static func refusesBeforeSetup(_ path: SingleMacServing, bootSecurity: BootSecuritySnapshot) -> Bool {
        path == .service && !bootSecurity.serviceInstallRefusals.isEmpty
    }

    /// A sandbox Darkbloom didn't set up, or a setting that couldn't be read,
    /// says nothing about the Mac's boot settings, only that Darkbloom can't
    /// verify them (`BootSecurityIssue.Kind.isUnverified`).
    static func servingOffBanner(_ refusals: [BootSecurityIssue]) -> String {
        let unverified = refusals.contains { $0.kind.isUnverified }
        if !unverified { return "Darkbloom serving stays off on this Mac until its boot security is at Apple's default." }
        return refusals.allSatisfy { $0.kind.isUnverified }
            ? "Darkbloom serving stays off while Darkbloom can't verify this Mac's boot security."
            : "Darkbloom serving stays off on this Mac until the issues below are resolved."
    }

    func bootSecurityTelemetryFields(_ snapshot: BootSecuritySnapshot) -> [String: AnyCodableValue] {
        [
            "boot_macos_major": .int(snapshot.macOSMajorVersion),
            "boot_sip_status": .string(snapshot.sip.telemetryValue),
            "boot_process_sandbox": .string(snapshot.processSandbox.telemetryValue),
        ]
    }
}
