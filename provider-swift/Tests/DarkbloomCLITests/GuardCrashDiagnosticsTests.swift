import Foundation
import ProviderCore
import Testing

@testable import darkbloom

/// `darkbloom doctor`'s row and `darkbloom status`'s line from fixed scans.
@Suite("Guard crash diagnostics")
struct GuardCrashDiagnosticsTests {
    private let executables = ["darkbloom", "darkbloom-enclave", "darkbloom-cluster-worker"]

    @Test("no reports: doctor passes, status says nothing")
    func none() {
        let check = GuardCrashDiagnostics.doctorCheck(.init(), executables: executables)
        #expect(check.name == "mach ipc guard crashes")
        #expect(check.status == .pass)
        #expect(check.detail == "no EXC_GUARD crash reports from Darkbloom executables in the last 7 days")
        #expect(GuardCrashDiagnostics.statusLine(.init(), executables: executables) == nil)
    }

    @Test("reports: doctor warns with each executable, its count and a remedy; status says the same")
    func some() throws {
        let scan = GuardCrashReports.Scan(reports: [
            .init(executable: "darkbloom", guardType: .machPort, fatal: true),
            .init(executable: "darkbloom", guardType: .machPort, fatal: true),
            .init(executable: "darkbloom", guardType: .user, fatal: true),
            .init(executable: "darkbloom-cluster-worker", guardType: nil, fatal: true),
            .init(executable: "darkbloom-cluster-worker", guardType: .machPort, fatal: false),
        ])
        let check = GuardCrashDiagnostics.doctorCheck(scan, executables: executables)
        #expect(check.status == .warn)
        let cli = BuildEnvironment.current.cliName
        #expect(check.detail == "darkbloom: 3 EXC_GUARD crashes (2 Mach port); "
            + "darkbloom-cluster-worker: 1 EXC_GUARD crash, 1 non-fatal EXC_GUARD report in the last 7 days. "
            + "Update with `\(cli) update`; if it happens again, run `\(cli) report` so support gets the crash summary")
        let line = try #require(GuardCrashDiagnostics.statusLine(scan, executables: executables))
        #expect(line.hasPrefix("Mach IPC guard crashes (7 days): darkbloom: 3 EXC_GUARD crashes (2 Mach port); "))
        #expect(line.hasSuffix("\n  → \(GuardCrashDiagnostics.remedy)"))
    }

    @Test("an unreadable reports directory is named, so a clean row does not overclaim")
    func unreadable() {
        let check = GuardCrashDiagnostics.doctorCheck(
            .init(unreadableDirectories: ["/Library/Logs/DiagnosticReports"]), executables: executables)
        #expect(check.status == .pass)
        #expect(check.detail.hasSuffix("(not readable: /Library/Logs/DiagnosticReports)"))
    }
}
