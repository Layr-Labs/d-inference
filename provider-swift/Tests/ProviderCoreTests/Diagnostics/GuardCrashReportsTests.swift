import Foundation
import Testing
@testable import ProviderCore

/// Synthetic `.ips` reports in the shape macOS writes: a one-line JSON header,
/// then a pretty-printed body whose top-level `exception` comes before
/// `threads`. Every value is invented.
private func guardReport(
    name: String = "darkbloom",
    exception: String = #"{"codes":"0x2000000500000a03, 0x0000000000000000","message":"port 0xa03 guarded","subtype":"GUARD_TYPE_MACH_PORT","type":"EXC_GUARD"}"#,
    beforeException: String = #""procPath":"/Applications/Darkbloom.app/Contents/MacOS/darkbloom","#,
    afterException: String = #","threads":[{"triggered":true,"threadState":{"x":[{"value":1}]}}],"vmSummary":"…"}"#
) -> String {
    """
    {"app_name":"\(name)","timestamp":"2026-12-01 10:10:10.00 +0000","app_version":"0.0.0-test","bug_type":"309","name":"\(name)"}
    {
      "uptime" : 100,
      \(beforeException)
      "exception" : \(exception)\(afterException)
    """
}

private func parse(_ contents: String, executable: String = "darkbloom", fatal: Bool = true) -> GuardCrashReports.Report? {
    GuardCrashReports.parse(Data(contents.utf8), executable: executable, fatal: fatal)
}

@Suite("Guard crash reports")
struct GuardCrashReportsTests {

    @Test("a Mach-port EXC_GUARD report of an install executable is counted with its guard type")
    func machPortGuard() throws {
        let report = try #require(parse(guardReport()))
        #expect(report == .init(executable: "darkbloom", guardType: .machPort, fatal: true))
    }

    @Test("the walk stops at the top-level exception: a body cut off or malformed after it still counts")
    func stopsAtException() throws {
        // Everything after `exception` is unparseable; a full JSON decode would fail.
        let cut = guardReport(afterException: #","threads":[{"threadState":{"x":[{"val"#)
        #expect(try #require(parse(cut)).guardType == .machPort)
        let garbage = guardReport(afterException: #", this is not JSON ]]]}}}"#)
        #expect(try #require(parse(garbage)).guardType == .machPort)
    }

    @Test("a nested exception member is not the report's, and strings with braces and quotes don't confuse the walk")
    func onlyTopLevelException() {
        let nested = guardReport(
            exception: #"{"type":"EXC_BAD_ACCESS","codes":"0x0000000000000001, 0x0"}"#,
            beforeException: #""asi":{"lib":["text with { and \"exception\" : {\"type\":\"EXC_GUARD\"} inside"]},"extra":{"exception":{"type":"EXC_GUARD","codes":"0x2000000000000001"}},"#)
        #expect(parse(nested) == nil)
        let tricky = guardReport(beforeException: #""procPath":"/x/\"}{\\","ok":[1,{"a":"]"}],"#)
        #expect(parse(tricky)?.guardType == .machPort)
    }

    @Test("other exception types, other executables, a missing exception and garbage are not counted")
    func notCounted() {
        #expect(parse(guardReport(exception: #"{"type":"EXC_BREAKPOINT","codes":"0x1, 0x0"}"#)) == nil)
        #expect(parse(guardReport(name: "darkbloomx")) == nil)
        #expect(parse(guardReport(name: "darkbloom-cluster-worker")) == nil)
        #expect(parse(guardReport(), executable: "darkbloom-dev") == nil)
        #expect(parse(guardReport(exception: #""EXC_GUARD""#)) == nil)
        // The read limit cut the exception object itself off.
        #expect(parse(guardReport(exception: #"{"type":"EXC_GUARD","codes":"0x2000"#, afterException: "")) == nil)
        #expect(parse(#"{"name":"darkbloom"}"#) == nil)
        #expect(parse("{\"name\":\"darkbloom\"}\n{\"uptime\":1}") == nil)
        #expect(parse("not json\n{}") == nil)
    }

    @Test("the guard type is bits 63:61 of the first code (XNU exc_guard.h)")
    func guardTypeDecoding() {
        #expect(GuardCrashReports.guardType(codes: "0x2000000500000a03, 0x0000000000000000") == .machPort)
        #expect(GuardCrashReports.guardType(codes: "0x4000000100000003, 0x0") == .fileDescriptor)
        #expect(GuardCrashReports.guardType(codes: "0x600000000000001f, 0x0000000000000000") == .user)
        #expect(GuardCrashReports.guardType(codes: "0xc000000000000000") == .rejectedSyscall)
        #expect(GuardCrashReports.guardType(codes: "0xe000000000000000") == nil)
        #expect(GuardCrashReports.guardType(codes: "nonsense") == nil)
        #expect(GuardCrashReports.guardType(codes: nil) == nil)
        // An EXC_GUARD with undecodable codes still counts, without a type.
        #expect(parse(guardReport(exception: #"{"type":"EXC_GUARD"}"#)) == .init(
            executable: "darkbloom", guardType: nil, fatal: true))
    }

    @Test("report file names: macOS's names for install executables only, ExcUserFault_ as non-fatal")
    func candidateNames() {
        let executables = ["darkbloom", "darkbloom-enclave", "darkbloom-fan-helper", "darkbloom-cluster-worker"]
        func candidate(_ name: String) -> String? {
            GuardCrashReports.candidate(fileName: name, executables: executables)
                .map { "\($0.executable) \($0.fatal ? "fatal" : "non-fatal")" }
        }
        #expect(candidate("darkbloom-2026-12-01-101010.ips") == "darkbloom fatal")
        #expect(candidate("darkbloom-2026-12-01-101010-2.ips") == "darkbloom fatal")
        #expect(candidate("darkbloom-cluster-worker-2026-12-01-101010.ips") == "darkbloom-cluster-worker fatal")
        #expect(candidate("ExcUserFault_darkbloom-enclave-2026-12-01-101010.ips") == "darkbloom-enclave non-fatal")
        #expect(candidate("Safari-2026-12-01-101010.ips") == nil)
        #expect(candidate("darkbloom-dev-2026-12-01-101010.ips") == nil)
        #expect(candidate("darkbloom_2026-12-01-101010_Someones-Mac.ips") == nil)
        #expect(candidate("darkbloom-2026-12-01-101010.ips.txt") == nil)
        #expect(candidate("JetsamEvent-2026-12-01-101010.ips") == nil)
    }

    @Test("scan: window, de-duplication across dirs, the read limit, tallies and an unreadable dir")
    func scanDirectories() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("guard-crash-\(UUID().uuidString)")
        let user = root.appendingPathComponent("user"), system = root.appendingPathComponent("system")
        let locked = root.appendingPathComponent("locked")
        for dir in [user, system, locked] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? fm.removeItem(at: root)
        }
        func write(_ dir: URL, _ name: String, _ contents: String, age: TimeInterval = 60) throws {
            let url = dir.appendingPathComponent(name)
            try contents.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        try write(user, "darkbloom-2026-12-01-101010.ips", guardReport())
        try write(system, "darkbloom-2026-12-01-101010.ips", guardReport()) // the same report, moved
        try write(user, "darkbloom-2026-12-02-101010.ips",
                  guardReport(exception: #"{"type":"EXC_GUARD","codes":"0x600000000000001f, 0x0"}"#))
        try write(user, "ExcUserFault_darkbloom-cluster-worker-2026-12-02-101010.ips",
                  guardReport(name: "darkbloom-cluster-worker"))
        try write(user, "darkbloom-2026-11-01-101010.ips", guardReport(), age: 30 * 24 * 3600) // too old
        try write(user, "darkbloom-2026-12-03-101010.ips",
                  guardReport(beforeException: "\"pad\":\"\(String(repeating: "x", count: 70 * 1024))\","))
        try write(user, "darkbloom-2026-12-03-111111.ips",
                  guardReport(exception: #"{"type":"EXC_BAD_ACCESS","codes":"0x1, 0x0"}"#))
        try write(user, "Safari-2026-12-01-101010.ips", guardReport(name: "Safari"))
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        let executables = ["darkbloom", "darkbloom-cluster-worker"]
        let scan = GuardCrashReports.scan(
            dirs: [user, system, locked, root.appendingPathComponent("missing")],
            executables: executables, since: Date().addingTimeInterval(-GuardCrashReports.window))
        #expect(scan.reports.count == 3)
        #expect(scan.tallies(executables: executables) == [
            .init(executable: "darkbloom", crashes: 2, machPortCrashes: 1),
            .init(executable: "darkbloom-cluster-worker", nonFatal: 1),
        ])
        #expect(scan.unreadableDirectories == [locked.path])
        #expect(scan.unreadableReports == 0)
        #expect(!scan.isComplete)
    }

    @Test("a system reports folder this account can't list: nothing counted, and the scan says it is incomplete")
    func unreadableSystemFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("guard-crash-\(UUID().uuidString)")
        let user = root.appendingPathComponent("user"), system = root.appendingPathComponent("system")
        for dir in [user, system] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: system.path)
            try? fm.removeItem(at: root)
        }
        // The provider's guard crash sits only in the system folder, which (like
        // /Library/Logs/DiagnosticReports, rwxrwx--- root:_analyticsusers) this
        // account can't list: group-only access, and the owner's bits are empty.
        try guardReport().write(to: system.appendingPathComponent("darkbloom-2026-12-01-101010.ips"),
                                atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o070], ofItemAtPath: system.path)
        try #require((try? fm.contentsOfDirectory(atPath: system.path)) == nil, "running as root: the folder stays readable")

        let scan = GuardCrashReports.scan(
            dirs: [user, system, system.appendingPathComponent("Retired")], executables: ["darkbloom"],
            since: Date().addingTimeInterval(-GuardCrashReports.window))
        #expect(scan.reports.isEmpty)
        #expect(scan.unreadableDirectories == [system.path])
        #expect(!scan.isComplete)
    }

    @Test("a report named for an install executable that can't be opened is not counted as absent")
    func unreadableReport() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("guard-crash-\(UUID().uuidString)")
        let user = root.appendingPathComponent("user"), system = root.appendingPathComponent("system")
        for dir in [user, system] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let closed = system.appendingPathComponent("darkbloom-2026-12-02-101010.ips")
        let moved = system.appendingPathComponent("darkbloom-2026-12-01-101010.ips")
        defer {
            for file in [closed, moved] { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
            try? fm.removeItem(at: root)
        }
        try guardReport().write(to: closed, atomically: true, encoding: .utf8)
        try guardReport().write(to: moved, atomically: true, encoding: .utf8)
        // The same report, readable in the user's folder: it counts once.
        try guardReport().write(to: user.appendingPathComponent(moved.lastPathComponent), atomically: true, encoding: .utf8)
        // A closed file of another app is never opened, so it is not reported.
        let other = system.appendingPathComponent("Safari-2026-12-01-101010.ips")
        try guardReport(name: "Safari").write(to: other, atomically: true, encoding: .utf8)
        for file in [closed, moved, other] { try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path) }
        try #require(FileHandle(forReadingAtPath: closed.path) == nil, "running as root: the file stays readable")

        let scan = GuardCrashReports.scan(
            dirs: [system, user], executables: ["darkbloom"], since: Date().addingTimeInterval(-GuardCrashReports.window))
        #expect(scan.reports == [.init(executable: "darkbloom", guardType: .machPort, fatal: true)])
        #expect(scan.unreadableDirectories.isEmpty)
        #expect(scan.unreadableReports == 1)
        #expect(!scan.isComplete)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: other.path)
    }

    @Test("the scanned folders: the user's and the system's DiagnosticReports, or the override alone")
    func reportDirectories() {
        #expect(GuardCrashReports.reportDirectories(override: nil) == OOMDetector.defaultDiagnosticReportsDirs())
        #expect(GuardCrashReports.reportDirectories(override: "/tmp/reports").map(\.path) == ["/tmp/reports"])
    }

    @Test("the install's executables follow the build's names")
    func installExecutables() {
        #expect(GuardCrashReports.executables(.prod) == [
            "darkbloom", "darkbloom-enclave", "darkbloom-fan-helper",
            "darkbloom-cluster-worker", "darkbloom-cluster-plan",
        ])
        #expect(GuardCrashReports.executables(.dev).prefix(2) == ["darkbloom-dev", "darkbloom-enclave-dev"])
    }
}
