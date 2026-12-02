import Foundation

/// The provider's own fatal crashes, surfaced on the next launch.
///
/// A Swift `fatalError` (for example an MLX error with no scoped handler)
/// ends the process with EXC_BREAKPOINT / SIGTRAP; a bad access ends it with
/// EXC_BAD_ACCESS. macOS writes an `.ips` report, but the launch scan in
/// `OOMDetector` recognises memory kills only, and client telemetry is
/// disabled, so such a crash otherwise leaves no provider-side trace beyond the
/// runtime's stderr line. This scan reduces each of this install's crash
/// reports to a closed set of fields. At launch the provider logs one fixed
/// public line when it finds any (`ProviderOperationalMessage.previousRunCrashed`);
/// the summaries themselves reach the operator only through the user-initiated
/// `darkbloom report`, as closed-field NDJSON lines (`ReportCrashSummaries`).
///
/// Redaction: the summary keeps only the exception type and signal (closed
/// character sets), the faulting thread's dispatch-queue label when it is one
/// of this provider's own (`com.eigen.` / `io.darkbloom.`), up to
/// `maxFrames` symbol names from this executable's image, the bracketed
/// MLX error tag (for example `[Event::Event]`) from the crash message, the
/// app version and the report's file name (each by a closed pattern). It
/// never keeps the rest of a message (MLX messages can carry shapes and
/// paths), other threads, registers, paths, or anything request-derived.
/// Reading: like `OOMDetector`'s scan, it reads each `.ips` in the scanned
/// directories (any process's) and keeps nothing from a report that is not
/// this install's own crash; contents stay in memory and are never retained.
public enum FatalCrashReport {

    public struct Summary: Equatable, Sendable {
        public var exceptionType: String
        public var signal: String?
        public var thread: String?
        public var frames: [String]
        public var mlxTag: String?
        public var appVersion: String?
        public var reportName: String?

        public init(exceptionType: String, signal: String? = nil, thread: String? = nil,
                    frames: [String] = [], mlxTag: String? = nil, appVersion: String? = nil,
                    reportName: String? = nil) {
            self.exceptionType = exceptionType
            self.signal = signal
            self.thread = thread
            self.frames = frames
            self.mlxTag = mlxTag
            self.appVersion = appVersion
            self.reportName = reportName
        }

        /// The one log line, fixed format.
        public var logLine: String {
            var parts = ["previous provider run crashed: exception=\(exceptionType)"]
            if let signal { parts.append("signal=\(signal)") }
            if let mlxTag { parts.append("mlx_error=\(mlxTag)") }
            if let thread { parts.append("thread=\(thread)") }
            if !frames.isEmpty { parts.append("frames=\(frames.joined(separator: " < "))") }
            if let appVersion { parts.append("version=\(appVersion)") }
            if let reportName { parts.append("report=\(reportName)") }
            return parts.joined(separator: " ")
        }
    }

    /// Frames kept from this executable's image, innermost first.
    static let maxFrames = 8
    static let maxSymbolLength = 96

    /// Reduce one `.ips` to a `Summary` if it is a crash of `processName` that
    /// is NOT a memory kill (`OOMDetector.parseMemoryCrashReport` owns those).
    /// Pure and tolerant: anything malformed returns nil.
    public static func parse(contents: String, processName: String, reportName: String? = nil) -> Summary? {
        guard let header = OOMDetector.jsonHeader(from: contents),
              let body = OOMDetector.jsonBody(from: contents)
        else { return nil }
        let wanted = processName.lowercased()
        let names = [header["app_name"], header["name"], header["procName"], body["procName"]]
            .compactMap { $0 as? String }
        guard names.contains(where: { $0.lowercased() == wanted }) else { return nil }
        guard OOMDetector.parseMemoryCrashReport(contents: contents, processName: processName) == nil
        else { return nil }
        // macOS can append a reason, e.g. `"signal":"SIGKILL (Code Signature Invalid)"`:
        // keep only the leading closed token.
        guard let exception = body["exception"] as? [String: Any],
              let type = leading(exception["type"] as? String, pattern: #"^EXC_[A-Z_]{2,30}"#)
        else { return nil }
        let signal = leading(exception["signal"] as? String, pattern: #"^SIG[A-Z]{2,8}"#)

        var thread: String?
        var frames: [String] = []
        if let threads = body["threads"] as? [[String: Any]] {
            let faulting = (body["faultingThread"] as? Int).flatMap { threads.indices.contains($0) ? threads[$0] : nil }
                ?? threads.first(where: { ($0["triggered"] as? Bool) == true })
            if let faulting {
                thread = ownQueueLabel(faulting["queue"] as? String) ?? ownQueueLabel(faulting["name"] as? String)
                let mainImages = mainImageIndices(body: body, processName: processName)
                for frame in (faulting["frames"] as? [[String: Any]]) ?? [] {
                    guard frames.count < maxFrames else { break }
                    guard let image = frame["imageIndex"] as? Int, mainImages.contains(image),
                          let symbol = symbolName(frame["symbol"] as? String)
                    else { continue }
                    frames.append(symbol)
                }
            }
        }
        return Summary(
            exceptionType: type, signal: signal, thread: thread, frames: frames,
            mlxTag: mlxTag(body: body),
            appVersion: closed(header["app_version"] as? String, pattern: #"^[0-9][0-9A-Za-z.+-]{0,31}$"#),
            reportName: closed(reportName, pattern: #"^[A-Za-z0-9._-]{1,96}\.ips$"#))
    }

    /// Scan DiagnosticReports dirs for this install's crash reports modified at
    /// or after `since`, deduplicated by file name across dirs. Best effort.
    public static func scan(
        dirs: [URL] = OOMDetector.defaultDiagnosticReportsDirs(),
        processName: String = BuildEnvironment.current.cliName,
        since: Date,
        fileManager: FileManager = .default
    ) -> [Summary] {
        var seen = Set<String>()
        var out: [Summary] = []
        for dir in dirs {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
            else { continue }
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = url.lastPathComponent
                guard url.pathExtension.lowercased() == "ips", !name.hasPrefix("JetsamEvent") else { continue }
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let mtime, mtime < since { continue }
                guard !seen.contains(name),
                      let contents = try? String(contentsOf: url, encoding: .utf8),
                      let summary = parse(contents: contents, processName: processName, reportName: name)
                else { continue }
                seen.insert(name)
                out.append(summary)
            }
        }
        return out
    }

    // MARK: - Redaction helpers

    /// The match of an anchored `pattern` at the start of `value`, or nil.
    static func leading(_ value: String?, pattern: String) -> String? {
        guard let value, let range = value.range(of: pattern, options: .regularExpression) else { return nil }
        return String(value[range])
    }

    static func closed(_ value: String?, pattern: String) -> String? {
        guard let value, value.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return value
    }

    /// Only this provider's own queue / thread labels; everything else is dropped.
    static func ownQueueLabel(_ label: String?) -> String? {
        closed(label, pattern: #"^(com\.eigen\.|io\.darkbloom\.)[A-Za-z0-9._-]{1,64}$"#)
    }

    /// Indices in `usedImages` that are this executable (by image name).
    static func mainImageIndices(body: [String: Any], processName: String) -> Set<Int> {
        let wanted = processName.lowercased()
        var out = Set<Int>()
        for (index, image) in ((body["usedImages"] as? [[String: Any]]) ?? []).enumerated()
        where (image["name"] as? String)?.lowercased() == wanted {
            out.insert(index)
        }
        return out
    }

    /// A code symbol name: printable ASCII without quotes or backslashes, capped.
    static func symbolName(_ symbol: String?) -> String? {
        guard let symbol, !symbol.isEmpty else { return nil }
        let kept = symbol.unicodeScalars.filter {
            $0.value >= 0x20 && $0.value < 0x7F && $0 != "\"" && $0 != "\\" && $0 != "`"
        }
        var text = ""
        text.unicodeScalars.append(contentsOf: kept)
        guard !text.isEmpty else { return nil }
        return text.count > maxSymbolLength ? String(text.prefix(maxSymbolLength)) + "…" : text
    }

    /// The bracketed tag of a Swift "Fatal error: [Tag] …" crash message in the
    /// report's application-specific information (`asi`), or nil.
    static func mlxTag(body: [String: Any]) -> String? {
        guard let asi = body["asi"] as? [String: Any] else { return nil }
        for case let lines as [String] in asi.values {
            for line in lines {
                guard let fatal = line.range(of: "Fatal error: ") else { continue }
                let rest = line[fatal.upperBound...]
                if let tag = rest.range(of: #"^\[[A-Za-z0-9_:]{1,48}\]"#, options: .regularExpression) {
                    return String(rest[tag])
                }
            }
        }
        return nil
    }
}
