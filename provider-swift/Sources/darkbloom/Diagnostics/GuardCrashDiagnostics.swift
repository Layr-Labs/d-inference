import Foundation
import ProviderCore

/// `darkbloom doctor`'s row and `darkbloom status`'s line for recent
/// `EXC_GUARD` crash reports of this install's executables
/// (`GuardCrashReports`). Counts and executable names only.
enum GuardCrashDiagnostics {
    static let checkName = "mach ipc guard crashes"

    static func liveDoctorCheck(now: Date = Date()) -> DoctorCheck {
        let live = liveScan(now: now)
        return doctorCheck(live.scan, executables: live.executables)
    }

    static func liveStatusLine(now: Date = Date()) -> String? {
        let live = liveScan(now: now)
        return statusLine(live.scan, executables: live.executables)
    }

    /// The scan and the executables it covered, so the tallies are over the same list.
    private static func liveScan(now: Date) -> (scan: GuardCrashReports.Scan, executables: [String]) {
        let executables = GuardCrashReports.executables()
        let scan = GuardCrashReports.scan(
            executables: executables, since: now.addingTimeInterval(-GuardCrashReports.window))
        return (scan, executables)
    }

    /// Warns when any executable has a report; a warning, not a failure, since
    /// a crash already ended (or did not end) that process and serving resumes
    /// on restart.
    static func doctorCheck(_ scan: GuardCrashReports.Scan, executables: [String]) -> DoctorCheck {
        let tallies = scan.tallies(executables: executables)
        let unread = unreadNote(scan)
        guard !tallies.isEmpty else {
            return DoctorCheck(name: checkName, status: .pass,
                               detail: "no EXC_GUARD crash reports from Darkbloom executables in the last 7 days" + unread)
        }
        return DoctorCheck(name: checkName, status: .warn,
                           detail: summary(tallies) + " in the last 7 days" + unread + ". " + remedy)
    }

    /// Shown only when there is a report.
    static func statusLine(_ scan: GuardCrashReports.Scan, executables: [String]) -> String? {
        let tallies = scan.tallies(executables: executables)
        guard !tallies.isEmpty else { return nil }
        return "Mach IPC guard crashes (7 days): \(summary(tallies))\n  → \(remedy)"
    }

    static var remedy: String {
        let cli = BuildEnvironment.current.cliName
        return "Update with `\(cli) update`; if it happens again, run `\(cli) report` so support gets the crash summary"
    }

    /// "darkbloom: 2 EXC_GUARD crashes (2 Mach port); darkbloom-cluster-worker: 1 non-fatal EXC_GUARD report".
    static func summary(_ tallies: [GuardCrashReports.Tally]) -> String {
        tallies.map { tally in
            var parts: [String] = []
            if tally.crashes > 0 {
                let machPort = tally.machPortCrashes > 0 ? " (\(tally.machPortCrashes) Mach port)" : ""
                parts.append("\(tally.crashes) EXC_GUARD crash\(tally.crashes == 1 ? "" : "es")\(machPort)")
            }
            if tally.nonFatal > 0 {
                parts.append("\(tally.nonFatal) non-fatal EXC_GUARD report\(tally.nonFatal == 1 ? "" : "s")")
            }
            return "\(tally.executable): \(parts.joined(separator: ", "))"
        }.joined(separator: "; ")
    }

    private static func unreadNote(_ scan: GuardCrashReports.Scan) -> String {
        scan.unreadableDirectories.isEmpty ? ""
            : " (not readable: \(scan.unreadableDirectories.joined(separator: ", ")))"
    }
}
