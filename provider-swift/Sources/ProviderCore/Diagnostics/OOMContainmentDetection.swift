import Foundation

/// Versioned pre-death marker written while the containment state machine is
/// in shedding/containing/recovering. It is a superset of the parent
/// `OOMDetector.Marker` JSON shape so older readers still decode it; new fields
/// are optional for tolerant decode.
public struct OOMContainmentMarker: Codable, Equatable, Sendable {
    public var pid: Int32
    public var epochSeconds: Double
    public var peakMemoryBytes: UInt64
    public var availableBytesAtEvent: UInt64
    public var modelId: String?
    public var schemaVersion: Int?
    public var state: String?
    public var minAvailableBytes: UInt64?
    public var peakFootprintBytes: UInt64?
    public var sequence: UInt64?
    public var event: String?

    public init(
        pid: Int32,
        epochSeconds: Double,
        peakMemoryBytes: UInt64,
        availableBytesAtEvent: UInt64,
        modelId: String? = nil,
        schemaVersion: Int? = OOMContainment.markerSchemaVersion,
        state: String? = nil,
        minAvailableBytes: UInt64? = nil,
        peakFootprintBytes: UInt64? = nil,
        sequence: UInt64? = nil,
        event: String? = nil
    ) {
        self.pid = pid
        self.epochSeconds = epochSeconds
        self.peakMemoryBytes = peakMemoryBytes
        self.availableBytesAtEvent = availableBytesAtEvent
        self.modelId = modelId
        self.schemaVersion = schemaVersion
        self.state = state
        self.minAvailableBytes = minAvailableBytes
        self.peakFootprintBytes = peakFootprintBytes
        self.sequence = sequence
        self.event = event
    }

    public static func write(_ marker: OOMContainmentMarker, to url: URL) {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(marker).write(to: url, options: .atomic)
        } catch {
            // Best-effort, like the parent marker: a failed write only loses
            // this launch's attribution hint.
        }
    }

    @discardableResult
    public static func readAndClear(at url: URL) -> OOMContainmentMarker? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }
        return try? JSONDecoder().decode(OOMContainmentMarker.self, from: data)
    }

    public static func clear(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

/// One closed-vocabulary finding from launch-time OOM detection.
public struct OOMContainmentFinding: Equatable, Sendable {
    public var source: String
    public var message: String
    public var reason: String?
    public var peakMemoryBytes: UInt64?
    public var reportName: String?
    public var epochSeconds: Double?
    public var markerState: String?
    public var minAvailableBytes: UInt64?

    public init(
        source: String,
        message: String,
        reason: String? = nil,
        peakMemoryBytes: UInt64? = nil,
        reportName: String? = nil,
        epochSeconds: Double? = nil,
        markerState: String? = nil,
        minAvailableBytes: UInt64? = nil
    ) {
        self.source = source
        self.message = message
        self.reason = reason
        self.peakMemoryBytes = peakMemoryBytes
        self.reportName = reportName
        self.epochSeconds = epochSeconds
        self.markerState = markerState
        self.minAvailableBytes = minAvailableBytes
    }
}

/// Bounded cross-launch journal: detected OOM facts and containment episodes,
/// used to detect a crash loop and compute startup admission backoff. Only
/// bounded, non-private fields are stored (no provider, account, prompt, or
/// request identifiers).
public struct OOMContainmentJournal: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case oomDetected = "oom_detected"
            case containment
        }

        public var kind: Kind
        public var epochSeconds: Double
        public var source: String
        public var reportName: String?
        public var pressure: String?
        public var peakMemoryBytes: UInt64?
        public var detectSource: String?

        public init(
            kind: Kind,
            epochSeconds: Double,
            source: String,
            reportName: String? = nil,
            pressure: String? = nil,
            peakMemoryBytes: UInt64? = nil,
            detectSource: String? = nil
        ) {
            self.kind = kind
            self.epochSeconds = epochSeconds
            self.source = source
            self.reportName = reportName
            self.pressure = pressure
            self.peakMemoryBytes = peakMemoryBytes
            self.detectSource = detectSource
        }
    }

    public var schemaVersion: Int
    public var entries: [Entry]

    public init(schemaVersion: Int = OOMContainment.journalSchemaVersion, entries: [Entry] = []) {
        self.schemaVersion = schemaVersion
        self.entries = entries
    }
}

public enum OOMContainmentJournalStore {
    public static let maxEntries = 32
    public static let fileName = "oom_containment_journal.json"

    public static func defaultURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        BuildEnvironment.current.installDirectory(home: home).appendingPathComponent(fileName)
    }

    public static func load(at url: URL) -> OOMContainmentJournal {
        guard let data = try? Data(contentsOf: url),
            let journal = try? JSONDecoder().decode(OOMContainmentJournal.self, from: data)
        else { return OOMContainmentJournal() }
        return OOMContainmentJournal(
            schemaVersion: OOMContainment.journalSchemaVersion,
            entries: Array(normalize(journal.entries).suffix(maxEntries)))
    }

    public static func save(_ journal: OOMContainmentJournal, at url: URL) {
        var bounded = OOMContainmentJournal(
            schemaVersion: OOMContainment.journalSchemaVersion,
            entries: Array(normalize(journal.entries).suffix(maxEntries)))
        if bounded.entries.count > maxEntries {
            bounded.entries = Array(bounded.entries.suffix(maxEntries))
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(bounded).write(to: url, options: .atomic)
        } catch {
            // Best-effort journal: detection still reports findings this launch.
        }
    }

    @discardableResult
    public static func append(_ entry: OOMContainmentJournal.Entry, to url: URL) -> OOMContainmentJournal {
        var journal = load(at: url)
        if entry.kind == .oomDetected {
            let duplicate = journal.entries.contains { existing in
                guard existing.kind == .oomDetected, existing.source == entry.source else { return false }
                if let name = entry.reportName, let other = existing.reportName {
                    return name == other
                }
                if entry.reportName == nil, existing.reportName == nil {
                    return abs(existing.epochSeconds - entry.epochSeconds) < 1.0
                }
                return false
            }
            guard !duplicate else { return journal }
        }
        journal.entries = Array(normalize(journal.entries + [entry]).suffix(maxEntries))
        save(journal, at: url)
        return journal
    }

    public static func recentOOMCount(
        in journal: OOMContainmentJournal,
        windowMs: Int64,
        now: Date
    ) -> Int {
        let nowSeconds = now.timeIntervalSince1970
        let windowSeconds = Double(max(0, windowMs)) / 1000.0
        return journal.entries.reduce(into: 0) { count, entry in
            guard entry.kind == .oomDetected else { return }
            let age = nowSeconds - entry.epochSeconds
            if age >= -60 && age <= windowSeconds { count += 1 }
        }
    }

    private static func normalize(_ entries: [OOMContainmentJournal.Entry]) -> [OOMContainmentJournal.Entry] {
        entries.sorted { $0.epochSeconds < $1.epochSeconds }
    }
}

public struct OOMContainmentDetection: Sendable, Equatable {
    public var findings: [OOMContainmentFinding]
    public var hadNonMemoryCrashReport: Bool
    public var recentOOMCount: Int
    public var startupBackoffMs: Int64
    public var journalEntries: Int

    public init(
        findings: [OOMContainmentFinding] = [],
        hadNonMemoryCrashReport: Bool = false,
        recentOOMCount: Int = 0,
        startupBackoffMs: Int64 = 0,
        journalEntries: Int = 0
    ) {
        self.findings = findings
        self.hadNonMemoryCrashReport = hadNonMemoryCrashReport
        self.recentOOMCount = recentOOMCount
        self.startupBackoffMs = startupBackoffMs
        self.journalEntries = journalEntries
    }
}

/// Redesigned launch-time detection: consumes the versioned marker once,
/// treats memory-kill crash reports as authoritative, suppresses marker
/// attribution when a non-memory fatal crash report exists at or after the
/// marker, dedupes and bounds findings, and updates the bounded OOM journal.
public enum OOMContainmentDetector {
    public static let maxFindingsPerLaunch = 8

    public static func detectOnLaunch(
        markerURL: URL,
        diagnosticReportsDirs: [URL] = OOMDetector.defaultDiagnosticReportsDirs(),
        journalURL: URL = OOMContainmentJournalStore.defaultURL(),
        processName: String = BuildEnvironment.current.cliName,
        since: Date,
        now: Date = Date(),
        policy: OOMContainmentPolicy = OOMContainmentPolicy(),
        fileManager: FileManager = .default
    ) -> OOMContainmentDetection {
        var seenReports = Set<String>()
        var crashFindings: [OOMDetector.Finding] = []
        for dir in diagnosticReportsDirs {
            for finding in OOMDetector.scanDiagnosticReports(
                dir: dir, processName: processName, since: since, fileManager: fileManager)
            {
                if let name = finding.reportName, !seenReports.insert(name).inserted { continue }
                crashFindings.append(finding)
            }
        }
        crashFindings.sort { ($0.epochSeconds ?? 0) < ($1.epochSeconds ?? 0) }
        if crashFindings.count > maxFindingsPerLaunch {
            crashFindings = Array(crashFindings.suffix(maxFindingsPerLaunch))
        }

        let marker = OOMContainmentMarker.readAndClear(at: markerURL)
        let nonMemoryCrashSinceScan = !FatalCrashReport.scan(
            dirs: diagnosticReportsDirs, processName: processName, since: since,
            fileManager: fileManager).isEmpty

        var findings: [OOMContainmentFinding] = crashFindings.map { finding in
            OOMContainmentFinding(
                source: finding.source.rawValue,
                message: finding.message,
                reason: finding.reason,
                peakMemoryBytes: finding.peakMemoryBytes,
                reportName: finding.reportName,
                epochSeconds: finding.epochSeconds)
        }

        var suppressedMarkerByFatalCrash = false
        if let marker {
            let markerState = marker.state
            let nonMemoryCrashAfterMarker = !FatalCrashReport.scan(
                dirs: diagnosticReportsDirs,
                processName: processName,
                since: Date(timeIntervalSince1970: marker.epochSeconds),
                fileManager: fileManager).isEmpty
            if markerState == "recovered" {
                // A recovery marker is never an OOM; controller clears the file
                // on recovery, this guards a stale/failed delete.
            } else if !crashFindings.isEmpty {
                // Crash reports are authoritative; marker consumed once.
            } else if nonMemoryCrashAfterMarker {
                suppressedMarkerByFatalCrash = true
            } else {
                findings.append(OOMContainmentFinding(
                    source: "memory_pressure_marker",
                    message: "provider left a critical memory-pressure marker"
                        + (markerState.map { " (state \($0))" } ?? ""),
                    reason: markerState,
                    peakMemoryBytes: marker.peakFootprintBytes ?? marker.peakMemoryBytes,
                    reportName: nil,
                    epochSeconds: marker.epochSeconds,
                    markerState: markerState,
                    minAvailableBytes: marker.minAvailableBytes))
            }
        }
        if findings.count > maxFindingsPerLaunch {
            findings = Array(findings.suffix(maxFindingsPerLaunch))
        }

        let journal = OOMContainmentJournalStore.load(at: journalURL)
        for finding in findings {
            let entry = OOMContainmentJournal.Entry(
                kind: .oomDetected,
                epochSeconds: finding.epochSeconds ?? now.timeIntervalSince1970,
                source: finding.source,
                reportName: finding.reportName,
                pressure: nil,
                peakMemoryBytes: finding.peakMemoryBytes,
                detectSource: finding.source)
            let duplicate = journal.entries.contains { existing in
                guard existing.kind == .oomDetected, existing.source == entry.source else { return false }
                if let name = entry.reportName, let other = existing.reportName {
                    return name == other
                }
                if entry.reportName == nil, existing.reportName == nil {
                    return abs(existing.epochSeconds - entry.epochSeconds) < 1.0
                }
                return false
            }
            guard !duplicate else { continue }
            _ = OOMContainmentJournalStore.append(entry, to: journalURL)
        }
        let updated = findings.isEmpty ? journal : OOMContainmentJournalStore.load(at: journalURL)
        let recentCount = OOMContainmentJournalStore.recentOOMCount(
            in: updated, windowMs: policy.crashloopWindowMs, now: now)
        let backoff = policy.startupBackoffMs(recentOOMCount: recentCount)
        return OOMContainmentDetection(
            findings: findings,
            hadNonMemoryCrashReport: nonMemoryCrashSinceScan || suppressedMarkerByFatalCrash,
            recentOOMCount: recentCount,
            startupBackoffMs: backoff,
            journalEntries: updated.entries.count)
    }
}
