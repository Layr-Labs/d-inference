import Foundation

/// Pure `.ips` crash-report parsing for OOM detection. Split from OOMDetector
/// (which owns marker I/O + directory scanning) so the parsing logic — the
/// bulk of the test surface — stands alone. All functions are pure + tolerant:
/// malformed input returns nil, never throws.
extension OOMDetector {

    /// Parse a kernel `JetsamEvent-*.ips` (header line + JSON body with a
    /// `processes` array); finding iff OUR process was the one jetsam killed.
    ///
    /// A JetsamEvent lists the whole process table at the pressure event, not
    /// just the victim — so merely matching the name would flag a provider OOM
    /// any time darkbloom was resident during someone else's jetsam. Require a
    /// kill signal on our entry: a `reason` (carried by jetsammed processes) or
    /// being named the report's `largestProcess`.
    public static func parseJetsamReport(contents: String, processName: String) -> Finding? {
        guard let body = jsonBody(from: contents) else { return nil }
        let pageSize = (body["pageSize"] as? Int)
            ?? ((body["memoryStatus"] as? [String: Any])?["pageSize"] as? Int)
            ?? 16384
        guard let processes = body["processes"] as? [[String: Any]] else { return nil }
        let needle = processName.lowercased()
        let largest = (body["largestProcess"] as? String)?.lowercased()
        for proc in processes {
            // Exact name: `darkbloom` must not match the `darkbloom-dev` install.
            guard let name = proc["name"] as? String, name.lowercased() == needle else { continue }
            let reason = (proc["reason"] as? String) ?? (proc["killDelta"] as? String)
            let wasKilled = !(reason ?? "").isEmpty || largest == needle
            guard wasKilled else { continue }   // present in the table but not the victim
            let rpages = (proc["rpages"] as? Int) ?? (proc["pages"] as? Int) ?? 0
            let bytes = UInt64(max(0, rpages)) &* UInt64(max(0, pageSize))
            return Finding(
                source: .jetsamReport,
                message: "jetsam killed \(name) (\(reason ?? "memory pressure"))",
                reason: reason,
                peakMemoryBytes: bytes > 0 ? bytes : nil)
        }
        return nil
    }

    /// Parse a process crash `.ips` for a memory kill: `EXC_RESOURCE` with a
    /// MEMORY subtype, or a JETSAM termination namespace.
    public static func parseMemoryCrashReport(contents: String, processName: String) -> Finding? {
        guard let header = jsonHeader(from: contents) else { return nil }
        let body = jsonBody(from: contents)
        // `app_name` can hold the bundle display name (`appDisplayName`) rather than
        // the executable, so any of the report's name fields may match, but
        // each must equal this build's process name exactly.
        let names = [header["app_name"], header["name"], header["procName"], body?["procName"]]
            .compactMap { $0 as? String }
        guard let appName = names.first(where: { $0.lowercased() == processName.lowercased() }),
              let body
        else { return nil }

        if let exception = body["exception"] as? [String: Any] {
            let type = (exception["type"] as? String) ?? ""
            let subtype = (exception["subtype"] as? String) ?? ""
            if type.contains("EXC_RESOURCE") && subtype.uppercased().contains("MEMORY") {
                return Finding(
                    source: .memoryCrashReport,
                    message: "\(appName) hit memory resource limit (\(subtype))",
                    reason: subtype)
            }
        }
        if let termination = body["termination"] as? [String: Any] {
            let namespace = (termination["namespace"] as? String) ?? ""
            if namespace.uppercased().contains("JETSAM") {
                let reason = (termination["indicator"] as? String) ?? namespace
                return Finding(
                    source: .memoryCrashReport,
                    message: "\(appName) terminated by jetsam (\(reason))",
                    reason: reason)
            }
        }
        return nil
    }

    /// True when `dirs` holds a non-memory `.ips` crash report for this
    /// process modified at or after `since`. A memory kill is excluded:
    /// `parseMemoryCrashReport` already reports those as the authoritative OOM.
    static func hasNonMemoryCrashReport(
        dirs: [URL], processName: String, since: Date, fileManager: FileManager = .default
    ) -> Bool {
        for dir in dirs {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
            else { continue }
            for url in entries where url.pathExtension.lowercased() == "ips" {
                let name = url.lastPathComponent
                guard !name.hasPrefix("JetsamEvent") else { continue }
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                if let mtime, mtime < since { continue }
                guard let contents = try? String(contentsOf: url, encoding: .utf8) else { continue }
                if FatalCrashReport.parse(contents: contents, processName: processName, reportName: name) != nil {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - JSON helpers

    /// The first JSON object in an `.ips` document (the one-line header).
    static func jsonHeader(from contents: String) -> [String: Any]? {
        guard let firstLine = contents.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first,
              let data = firstLine.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }

    /// The JSON body of an `.ips`: whole-file if it parses, else after line 1.
    static func jsonBody(from contents: String) -> [String: Any]? {
        if let data = contents.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        let parts = contents.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2,
              let data = parts[1].data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }
}
