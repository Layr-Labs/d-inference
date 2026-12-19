import Foundation
import Testing

@testable import ProviderCore

private func oomTempDirectory(_ label: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("oom-containment-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private let oomContainmentJetsamReport = """
{"timestamp":"2026-06-12 05:00:00.00 +0000","bug_type":"298","os_version":"macOS 26.4"}
{"pageSize":16384,"largestProcess":"darkbloom","processes":[{"name":"WindowServer","pid":111,"rpages":1000,"reason":"vm-pageshortage"},{"name":"darkbloom","pid":456,"rpages":1572864,"reason":"per-process-limit"}]}
"""

private func oomDetectPolicy() -> OOMContainmentPolicy {
    OOMContainmentPolicy(
        warningAvailableBytes: 1_000, criticalAvailableBytes: 500,
        reclaimIntervalMs: 100, recoveryHoldMs: 1_000, guardedHoldMs: 2_000,
        containAfterMs: 500, shedRetryAfterMs: 300, sampleIntervalMs: 100,
        crashloopWindowMs: 600_000, crashloopThreshold: 2,
        baseBackoffMs: 5_000, maxBackoffMs: 20_000)
}

@Suite("Provider OOM containment detection and journal")
struct OOMContainmentDetectionTests {

    @Test func markerRoundTripIsLegacyReadableAndConsumeOnce() throws {
        let dir = try oomTempDirectory("marker")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("oom_marker.json")
        let marker = OOMContainmentMarker(
            pid: 42, epochSeconds: 1_780_000_000, peakMemoryBytes: 100,
            availableBytesAtEvent: 50, modelId: nil, schemaVersion: 2,
            state: "shedding", minAvailableBytes: 40, peakFootprintBytes: 99,
            sequence: 3, event: "entered_shedding")
        OOMContainmentMarker.write(marker, to: url)
        let data = try Data(contentsOf: url)
        let legacy = try JSONDecoder().decode(OOMDetector.Marker.self, from: data)
        #expect(legacy.pid == 42)
        #expect(legacy.peakMemoryBytes == 100)
        #expect(OOMContainmentMarker.readAndClear(at: url) == marker)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(OOMContainmentMarker.readAndClear(at: url) == nil)
        OOMContainmentMarker.clear(at: url)

        let legacyURL = dir.appendingPathComponent("legacy.json")
        let oldData = try JSONEncoder().encode(OOMDetector.Marker(
            pid: 7, epochSeconds: 1, peakMemoryBytes: 2, availableBytesAtEvent: 3))
        try oldData.write(to: legacyURL)
        let decoded = try #require(OOMContainmentMarker.readAndClear(at: legacyURL))
        #expect(decoded.pid == 7)
        #expect(decoded.state == nil)
        #expect(decoded.schemaVersion == nil)
    }

    @Test func journalStoreBoundsDedupesAndCountsWindow() throws {
        let dir = try oomTempDirectory("journal")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("journal.json")
        #expect(OOMContainmentJournalStore.load(at: url).entries.isEmpty)
        for index in 0..<40 {
            OOMContainmentJournalStore.append(
                OOMContainmentJournal.Entry(kind: .containment, epochSeconds: Double(index), source: "containment"),
                to: url)
        }
        let bounded = OOMContainmentJournalStore.load(at: url)
        #expect(bounded.entries.count == OOMContainmentJournalStore.maxEntries)
        #expect(bounded.entries.first?.epochSeconds == 8)
        #expect(bounded.entries.last?.epochSeconds == 39)

        let oomURL = dir.appendingPathComponent("oom-journal.json")
        let entry = OOMContainmentJournal.Entry(
            kind: .oomDetected, epochSeconds: 100, source: "jetsam_report",
            reportName: "JetsamEvent-a.ips")
        OOMContainmentJournalStore.append(entry, to: oomURL)
        OOMContainmentJournalStore.append(entry, to: oomURL)
        OOMContainmentJournalStore.append(
            OOMContainmentJournal.Entry(
                kind: .oomDetected, epochSeconds: 200, source: "jetsam_report",
                reportName: "JetsamEvent-b.ips"),
            to: oomURL)
        let loaded = OOMContainmentJournalStore.load(at: oomURL)
        #expect(loaded.entries.count == 2)
        #expect(OOMContainmentJournalStore.recentOOMCount(
            in: loaded, windowMs: 600_000, now: Date(timeIntervalSince1970: 500)) == 2)
        #expect(OOMContainmentJournalStore.recentOOMCount(
            in: loaded, windowMs: 50_000, now: Date(timeIntervalSince1970: 500)) == 0)

        let corruptURL = dir.appendingPathComponent("corrupt.json")
        try Data("not json".utf8).write(to: corruptURL)
        #expect(OOMContainmentJournalStore.load(at: corruptURL).entries.isEmpty)
    }

    @Test func detectorConsumesMarkerUpdatesJournalAndBacksOffOnRepeatedOOMs() throws {
        let dir = try oomTempDirectory("detect-marker")
        defer { try? FileManager.default.removeItem(at: dir) }
        let markerURL = dir.appendingPathComponent("oom_marker.json")
        let journalURL = dir.appendingPathComponent("journal.json")
        let reports = dir.appendingPathComponent("reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let policy = oomDetectPolicy()

        let firstEpoch = 1_780_000_000.0
        OOMContainmentMarker.write(OOMContainmentMarker(
            pid: 9, epochSeconds: firstEpoch, peakMemoryBytes: 100,
            availableBytesAtEvent: 50, state: "shedding", minAvailableBytes: 40,
            peakFootprintBytes: 100, sequence: 1), to: markerURL)
        let first = OOMContainmentDetector.detectOnLaunch(
            markerURL: markerURL, diagnosticReportsDirs: [reports],
            journalURL: journalURL, processName: "darkbloom",
            since: Date(timeIntervalSince1970: firstEpoch - 60),
            now: Date(timeIntervalSince1970: firstEpoch + 10), policy: policy)
        #expect(first.findings.count == 1)
        #expect(first.findings.first?.source == "memory_pressure_marker")
        #expect(first.findings.first?.markerState == "shedding")
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
        #expect(first.recentOOMCount == 1)
        #expect(first.startupBackoffMs == 0)

        let secondEpoch = firstEpoch + 100
        OOMContainmentMarker.write(OOMContainmentMarker(
            pid: 9, epochSeconds: secondEpoch, peakMemoryBytes: 100,
            availableBytesAtEvent: 50, state: "containing", sequence: 2), to: markerURL)
        let second = OOMContainmentDetector.detectOnLaunch(
            markerURL: markerURL, diagnosticReportsDirs: [reports],
            journalURL: journalURL, processName: "darkbloom",
            since: Date(timeIntervalSince1970: firstEpoch),
            now: Date(timeIntervalSince1970: secondEpoch + 10), policy: policy)
        #expect(second.findings.count == 1)
        #expect(second.recentOOMCount == 2)
        #expect(second.startupBackoffMs == 5_000)
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))

        OOMContainmentMarker.write(OOMContainmentMarker(
            pid: 9, epochSeconds: secondEpoch + 200, peakMemoryBytes: 1,
            availableBytesAtEvent: 1, state: "recovered"), to: markerURL)
        let recovered = OOMContainmentDetector.detectOnLaunch(
            markerURL: markerURL, diagnosticReportsDirs: [reports],
            journalURL: journalURL, processName: "darkbloom",
            since: Date(timeIntervalSince1970: secondEpoch),
            now: Date(timeIntervalSince1970: secondEpoch + 250), policy: policy)
        #expect(recovered.findings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
        #expect(recovered.recentOOMCount == 2)
    }

    @Test func detectorPrefersCrashReportOverMarkerAndDedupesByReportName() throws {
        let dir = try oomTempDirectory("detect-crash")
        defer { try? FileManager.default.removeItem(at: dir) }
        let markerURL = dir.appendingPathComponent("oom_marker.json")
        let journalURL = dir.appendingPathComponent("journal.json")
        let reports = dir.appendingPathComponent("reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let reportURL = reports.appendingPathComponent("JetsamEvent-2026-12-16-000000.ips")
        try oomContainmentJetsamReport.write(
            to: reportURL,
            atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_780_000_000)],
            ofItemAtPath: reportURL.path)
        OOMContainmentMarker.write(OOMContainmentMarker(
            pid: 9, epochSeconds: 1_780_000_000, peakMemoryBytes: 100,
            availableBytesAtEvent: 50, state: "shedding"), to: markerURL)
        let detection = OOMContainmentDetector.detectOnLaunch(
            markerURL: markerURL, diagnosticReportsDirs: [reports],
            journalURL: journalURL, processName: "darkbloom",
            since: Date(timeIntervalSince1970: 0),
            now: Date(timeIntervalSince1970: 1_780_000_010), policy: oomDetectPolicy())
        #expect(detection.findings.count == 1)
        #expect(detection.findings.first?.source == "jetsam_report")
        #expect(detection.findings.first?.peakMemoryBytes == UInt64(1_572_864) * 16_384)
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
        let again = OOMContainmentDetector.detectOnLaunch(
            markerURL: markerURL, diagnosticReportsDirs: [reports],
            journalURL: journalURL, processName: "darkbloom",
            since: Date(timeIntervalSince1970: 0),
            now: Date(timeIntervalSince1970: 1_780_000_010), policy: oomDetectPolicy())
        #expect(again.recentOOMCount == 1)
    }

    @Test func detectorSuppressesMarkerWhenNonMemoryFatalCrashFollows() throws {
        let dir = try oomTempDirectory("detect-fatal")
        defer { try? FileManager.default.removeItem(at: dir) }
        let markerURL = dir.appendingPathComponent("oom_marker.json")
        let journalURL = dir.appendingPathComponent("journal.json")
        let reports = dir.appendingPathComponent("reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let crash = """
        {"app_name":"darkbloom","timestamp":"2026-12-16 00:00:00.00 +0000","bug_type":"309"}
        {"exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"}}
        """
        try crash.write(
            to: reports.appendingPathComponent("darkbloom-2026-12-16-000000.ips"),
            atomically: true, encoding: .utf8)
        let markerEpoch = Date().timeIntervalSince1970 - 10
        OOMContainmentMarker.write(OOMContainmentMarker(
            pid: 9, epochSeconds: markerEpoch, peakMemoryBytes: 100,
            availableBytesAtEvent: 50, state: "shedding"), to: markerURL)
        let detection = OOMContainmentDetector.detectOnLaunch(
            markerURL: markerURL, diagnosticReportsDirs: [reports],
            journalURL: journalURL, processName: "darkbloom",
            since: Date(timeIntervalSince1970: 0),
            now: Date(), policy: oomDetectPolicy())
        #expect(detection.findings.isEmpty)
        #expect(detection.hadNonMemoryCrashReport)
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
        #expect(detection.recentOOMCount == 0)
    }

    @Test func detectorBoundsFindingsPerLaunch() throws {
        let dir = try oomTempDirectory("detect-bound")
        defer { try? FileManager.default.removeItem(at: dir) }
        let markerURL = dir.appendingPathComponent("oom_marker.json")
        let journalURL = dir.appendingPathComponent("journal.json")
        let reports = dir.appendingPathComponent("reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        for index in 0..<10 {
            let name = String(format: "JetsamEvent-2026-12-16-0000%02d.ips", index)
            try oomContainmentJetsamReport.write(
                to: reports.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let detection = OOMContainmentDetector.detectOnLaunch(
            markerURL: markerURL, diagnosticReportsDirs: [reports],
            journalURL: journalURL, processName: "darkbloom",
            since: Date(timeIntervalSince1970: 0),
            now: Date(), policy: oomDetectPolicy())
        #expect(detection.findings.count == OOMContainmentDetector.maxFindingsPerLaunch)
        #expect(detection.journalEntries == OOMContainmentDetector.maxFindingsPerLaunch)
    }
}
