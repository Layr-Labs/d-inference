import Foundation
import ProviderCore
import Testing

@testable import darkbloom

/// The bytes `darkbloom report` uploads for crash reports: hostile `.ips` files
/// go through the real path, `ReportCrashSummaries.lines(FatalCrashReport.scan(...))`,
/// and the assertions are on those bytes. Every value is invented.
@Suite("Report crash summaries: uploaded bytes")
struct ReportCrashSummariesTests {

    /// A Swift `fatalError` trap report whose message, symbols and queue label
    /// try to carry a path, a newline and non-ASCII text into the summary.
    private func hostileReport(queue: String) -> String {
        """
        {"app_name":"darkbloom","app_version":"0.0.0-test","bug_type":"309","name":"darkbloom","timestamp":"2026-01-01 00:00:00.00 +0000"}
        {"procName":"darkbloom","exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"asi":{"libswiftCore.dylib":["MLX/ErrorHandler.swift:345: Fatal error: [/Users/x] Failed to create Metal shared event. at /Users/someone/src/transforms.cpp:15"]},"faultingThread":0,"usedImages":[{"name":"darkbloom"}],"threads":[{"id":1,"triggered":true,"queue":"\(queue)","frames":[{"imageIndex":0,"symbol":"/Users/someone/Secret/Thing.swift"},{"imageIndex":0,"symbol":"~someone/notes"},{"imageIndex":0,"symbol":"Caf\\u00e9.run()"},{"imageIndex":0,"symbol":"EngineLoopV2.engineStep()"}]}]}
        """
    }

    @Test("a path in a symbol, a path as the MLX tag, a newline or non-ASCII in the queue label, and an old report name never reach the bytes")
    func hostileReportsUploadClosedFieldsOnly() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("crash-summaries-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        // A queue label with a trailing newline, under macOS's current report name.
        try hostileReport(queue: #"com.eigen.cbv2.engine\n"#)
            .write(to: dir.appendingPathComponent("darkbloom-2026-01-01-000000.ips"), atomically: true, encoding: .utf8)
        // A non-ASCII queue label, under the older name form that carries the Mac's name.
        try hostileReport(queue: #"com.eigen.cbv2.\u00e9ngine"#)
            .write(to: dir.appendingPathComponent("darkbloom_2026-01-02-000000_Someones-MacBook-Pro.ips"),
                   atomically: true, encoding: .utf8)

        let bytes = ReportCrashSummaries.lines(
            FatalCrashReport.scan(dirs: [dir], processName: "darkbloom", since: .distantPast))
        let text = String(decoding: bytes, as: UTF8.self)

        #expect(bytes.allSatisfy { $0 < 0x80 }, "ASCII only")
        for leak in ["/", "~", "\\n", "Users", "someone", "Someones", "MacBook", "Secret", "Failed", "transforms"] {
            #expect(!text.contains(leak))
        }
        let lines = text.split(separator: "\n")
        #expect(lines.count == 2)
        let rows = try lines.map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        for row in rows {
            #expect(row["source"] as? String == "darkbloom.crash_summary")
            #expect(row["exception_type"] as? String == "EXC_BREAKPOINT")
            #expect(row["signal"] as? String == "SIGTRAP")
            #expect(row["frames"] as? [String] == ["EngineLoopV2.engineStep()"])
            #expect(row["thread"] == nil)
            #expect(row["mlx_error"] == nil)
        }
        #expect(rows.compactMap { $0["report"] as? String } == ["darkbloom-2026-01-01-000000.ips"])
    }
}
