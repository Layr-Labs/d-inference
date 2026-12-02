import Foundation
import ProviderCore

/// This install's crash reports from the last week that are not memory kills,
/// reduced to `FatalCrashReport.Summary`'s closed fields and appended to the
/// user-initiated `darkbloom report`. Nothing here is sent unless the operator
/// runs the report, and `--dry-run` prints these exact lines first.
enum ReportCrashSummaries {
    struct Line: Encodable {
        let source = "darkbloom.crash_summary"
        let exceptionType: String
        let signal: String?
        let thread: String?
        let frames: [String]
        let mlxError: String?
        let appVersion: String?
        let report: String?
    }

    static let window: TimeInterval = 7 * 24 * 3600
    static let maxReports = 10

    /// At most `maxReports` summaries from `home`'s and the system's
    /// DiagnosticReports (and their `Retired` dirs): the last ones in the scan's
    /// order (by directory, then by file name, which starts with the crash time).
    static func collect(home: URL, now: Date = Date()) -> [FatalCrashReport.Summary] {
        Array(FatalCrashReport.scan(
            dirs: OOMDetector.defaultDiagnosticReportsDirs(home: home),
            since: now.addingTimeInterval(-window)
        ).suffix(maxReports))
    }

    /// One NDJSON line per summary, snake_case keys, sorted.
    static func lines(_ summaries: [FatalCrashReport.Summary]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var out = Data()
        for summary in summaries.suffix(maxReports) {
            let line = Line(
                exceptionType: summary.exceptionType, signal: summary.signal, thread: summary.thread,
                frames: summary.frames, mlxError: summary.mlxTag, appVersion: summary.appVersion,
                report: summary.reportName)
            guard var data = try? encoder.encode(line) else { continue }
            data.append(UInt8(ascii: "\n"))
            out.append(data)
        }
        return out
    }
}
