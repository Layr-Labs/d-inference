import Foundation
import Testing
@testable import ProviderCore

/// A synthetic `.ips` in the shape macOS writes for a Swift `fatalError` raised
/// by an unhandled MLX error on the engine queue. Every value is invented; the
/// message carries a path and a shape so the tests can prove neither survives.
private func trapReport(
    procName: String = "darkbloom",
    queue: String = "com.eigen.cbv2.engine",
    exception: String = #"{"type":"EXC_BREAKPOINT","signal":"SIGTRAP","codes":"0x0000000000000001, 0x0000000100000000"}"#,
    asi: String = #"{"libswiftCore.dylib":["MLX/ErrorHandler.swift:345: Fatal error: [Event::Event] Failed to create Metal shared event. at /tmp/build/src/transforms.cpp:15 shape=(1,20548)"]}"#
) -> String {
    """
    {"app_name":"\(procName)","app_version":"0.0.0-test","bug_type":"309","name":"\(procName)","timestamp":"2026-01-01 00:00:00.00 +0000"}
    {"procName":"\(procName)","exception":\(exception),"termination":{"namespace":"SIGNAL","indicator":"Trace/BPT trap: 5","byProc":"exc handler"},"asi":\(asi),"faultingThread":1,"usedImages":[{"name":"\(procName)"},{"name":"libswiftCore.dylib"}],"threads":[{"id":1,"queue":"com.apple.main-thread","frames":[{"imageIndex":0,"symbol":"main"}]},{"id":2,"triggered":true,"queue":"\(queue)","frames":[{"imageIndex":1,"symbol":"_assertionFailure(_:_:file:line:flags:)"},{"imageIndex":0,"symbol":"ErrorHandler.dispatch(_:)"},{"imageIndex":0,"symbol":"_mlx_error"},{"imageIndex":0,"symbol":"mlx_async_eval"},{"imageIndex":0,"symbol":"EngineLoopV2.mtpBuildVerifyGraph(_:driver:cacheInnerState:)"},{"imageIndex":0,"symbol":"EngineLoopV2.engineStep()"}]}]}
    """
}

@Suite("Fatal crash report")
struct FatalCrashReportTests {

    @Test("an MLX fatalError trap reduces to closed fields only")
    func trapSummary() throws {
        let summary = try #require(FatalCrashReport.parse(contents: trapReport(), processName: "darkbloom"))
        #expect(summary.exceptionType == "EXC_BREAKPOINT")
        #expect(summary.signal == "SIGTRAP")
        #expect(summary.thread == "com.eigen.cbv2.engine")
        #expect(summary.mlxTag == "[Event::Event]")
        #expect(summary.appVersion == "0.0.0-test")
        // This executable's frames only, innermost first; the libswiftCore frame is dropped.
        #expect(summary.frames == [
            "ErrorHandler.dispatch(_:)", "_mlx_error", "mlx_async_eval",
            "EngineLoopV2.mtpBuildVerifyGraph(_:driver:cacheInnerState:)", "EngineLoopV2.engineStep()",
        ])
        // The uploaded bytes (`ReportCrashSummaries.lines`) are checked against
        // hostile reports in DarkbloomCLITests/ReportCrashSummariesTests.
    }

    @Test("another app's crash, a memory kill and garbage are not ours")
    func notOurs() {
        #expect(FatalCrashReport.parse(contents: trapReport(procName: "Safari"), processName: "darkbloom") == nil)
        let memoryKill = trapReport(exception: #"{"type":"EXC_RESOURCE","subtype":"MEMORY (fatal)"}"#)
        #expect(OOMDetector.parseMemoryCrashReport(contents: memoryKill, processName: "darkbloom") != nil)
        #expect(FatalCrashReport.parse(contents: memoryKill, processName: "darkbloom") == nil)
        #expect(FatalCrashReport.parse(contents: "not json", processName: "darkbloom") == nil)
        #expect(FatalCrashReport.parse(contents: "", processName: "darkbloom") == nil)
    }

    @Test("a foreign queue label and an untagged message are dropped")
    func redaction() throws {
        let foreign = try #require(FatalCrashReport.parse(
            contents: trapReport(
                queue: "com.example.customer-queue",
                asi: #"{"libswiftCore.dylib":["Fatal error: Index out of range"]}"#),
            processName: "darkbloom"))
        #expect(foreign.thread == nil)
        #expect(foreign.mlxTag == nil)
        #expect(FatalCrashReport.symbolName("a\"b\\c`d") == "abcd")
        #expect(FatalCrashReport.symbolName("closure #1 in EngineLoopV2.engineStep()") == "closure #1 in EngineLoopV2.engineStep()")
        // A path, a home marker or a non-ASCII character drops the whole symbol.
        #expect(FatalCrashReport.symbolName("/Users/someone/Secret/Thing.swift") == nil)
        #expect(FatalCrashReport.symbolName("~someone/x") == nil)
        #expect(FatalCrashReport.symbolName("Caf\u{E9}.run()") == nil)
        #expect(FatalCrashReport.ownQueueLabel("io.darkbloom.provider.worker") == "io.darkbloom.provider.worker")
        #expect(FatalCrashReport.ownQueueLabel("com.eigen.") == nil)
        // The whole label must match: no trailing newline, no non-ASCII.
        #expect(FatalCrashReport.ownQueueLabel("com.eigen.cbv2.engine\n") == nil)
        #expect(FatalCrashReport.ownQueueLabel("com.eigen.cbv2.\u{E9}ngine") == nil)
    }

    @Test("a bad access is reported too")
    func badAccess() throws {
        let summary = try #require(FatalCrashReport.parse(
            contents: trapReport(
                exception: #"{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV","subtype":"KERN_INVALID_ADDRESS"}"#,
                asi: "{}"),
            processName: "darkbloom"))
        #expect(summary.exceptionType == "EXC_BAD_ACCESS")
        #expect(summary.signal == "SIGSEGV")
        #expect(summary.mlxTag == nil)
    }

    @Test("a report file name outside the closed pattern is dropped")
    func reportNamePattern() throws {
        let kept = try #require(FatalCrashReport.parse(
            contents: trapReport(), processName: "darkbloom", reportName: "darkbloom-2026-01-01-000000.ips"))
        #expect(kept.reportName == "darkbloom-2026-01-01-000000.ips")
        let dropped = try #require(FatalCrashReport.parse(
            contents: trapReport(), processName: "darkbloom", reportName: "darkbloom crash/../x.ips"))
        #expect(dropped.reportName == nil)
        // The older form carries the Mac's name: dropped. A second report in the same second keeps its `-N`.
        let olderForm = try #require(FatalCrashReport.parse(
            contents: trapReport(), processName: "darkbloom",
            reportName: "darkbloom_2026-01-01-000000_Someones-MacBook-Pro.ips"))
        #expect(olderForm.reportName == nil)
        let sameSecond = try #require(FatalCrashReport.parse(
            contents: trapReport(), processName: "darkbloom", reportName: "darkbloom-2026-01-01-000000-1.ips"))
        #expect(sameSecond.reportName == "darkbloom-2026-01-01-000000-1.ips")
    }

    @Test("a signal with an appended reason keeps only the signal")
    func signalWithReason() throws {
        let summary = try #require(FatalCrashReport.parse(
            contents: trapReport(
                exception: #"{"type":"EXC_CRASH","signal":"SIGKILL (Code Signature Invalid)"}"#, asi: "{}"),
            processName: "darkbloom"))
        #expect(summary.exceptionType == "EXC_CRASH")
        #expect(summary.signal == "SIGKILL")
    }

    @Test("the scan keeps this install's reports since the watermark, once each")
    func scan() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("fatal-crash-\(UUID().uuidString)")
        let user = root.appendingPathComponent("user"), retired = root.appendingPathComponent("user/Retired")
        try fm.createDirectory(at: retired, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        func write(_ name: String, _ contents: String, in dir: URL, at date: Date) throws {
            let url = dir.appendingPathComponent(name)
            try contents.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        try write("darkbloom-2026-01-01-000000.ips", trapReport(), in: user, at: since.addingTimeInterval(60))
        // The same report moved to Retired counts once.
        try write("darkbloom-2026-01-01-000000.ips", trapReport(), in: retired, at: since.addingTimeInterval(60))
        // Older than the watermark: already surfaced.
        try write("darkbloom-2025-12-31-000000.ips", trapReport(), in: user, at: since.addingTimeInterval(-60))
        // Not ours, and a jetsam event (OOMDetector's).
        try write("Safari-2026-01-01-000000.ips", trapReport(procName: "Safari"), in: user, at: since.addingTimeInterval(60))
        try write("JetsamEvent-2026-01-01-000000.ips", trapReport(), in: user, at: since.addingTimeInterval(60))

        let found = FatalCrashReport.scan(dirs: [user, retired], processName: "darkbloom", since: since)
        #expect(found.map(\.reportName) == ["darkbloom-2026-01-01-000000.ips"])
        #expect(FatalCrashReport.scan(
            dirs: [root.appendingPathComponent("missing")], processName: "darkbloom", since: since).isEmpty)
    }
}
