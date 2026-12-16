import CryptoKit
import Foundation
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

/// Opt-in CPU-only recovery I/O measurement. No model, Metal or GPU work is
/// constructed; the workload writes header-only DBK3 files and compares the
/// parent Foundation scan with the pinned descriptor scan on the same root.
@Suite("Pinned SSD recovery scan benchmark", .serialized)
struct SSDPinnedRecoveryScanBenchmarkTests {
    private struct Sample: Codable {
        let arm: String
        let milliseconds: Double
        let indexed: Int
        let pinnedStats: SSDRecoveryPinnedScanStats?
    }

    private struct Report: Codable {
        let schemaVersion: Int
        let startedUTC: String
        let endedUTC: String
        let fileCount: Int
        let fanoutCount: Int
        let order: [String]
        let samples: [Sample]
        let medianParentMilliseconds: Double
        let medianPinnedMilliseconds: Double
        let medianPinnedReductionPercent: Double
        let scope: String
        let limitations: [String]
    }

    private static let fileCount = 2048
    private static let order = ["parent", "pinned", "pinned", "parent", "parent", "pinned"]

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1000
            + Double(components.attoseconds) / 1e15
    }

    private static func runScan(
        _ tree: PinnedScanTree, pinned: Bool, now: Int64, fanoutCount: Int
    ) async -> Sample {
        let store = tree.makeStoreWithoutScan(pinned: pinned, now: now)
        defer { store.close() }
        let started = ContinuousClock.now
        store.scanOnDisk()
        let elapsed = started.duration(to: .now)
        #expect(store.scanReady)
        #expect(!store.scanFailed)
        #expect(store.index.count == Self.fileCount)
        let stats = store.lastPinnedRecoveryScanStats()
        #expect((stats != nil) == pinned)
        if let stats {
            #expect(stats.filesIndexed == Self.fileCount)
            #expect(stats.fanoutsEnumerated == fanoutCount)
            #expect(stats.filesInspected == Self.fileCount)
        }
        await store.closeAndWait()
        return Sample(
            arm: pinned ? "pinned" : "parent", milliseconds: Self.milliseconds(elapsed),
            indexed: store.index.count, pinnedStats: stats)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_PINNED_RECOVERY_SCAN_BENCHMARK"] == "1"))
    func pinnedRecoveryScanBenchmark() async throws {
        let environment = ProcessInfo.processInfo.environment
        let output = environment["DARKBLOOM_PINNED_RECOVERY_SCAN_BENCHMARK_OUTPUT"]
        if let output {
            guard output.hasPrefix("/"), !FileManager.default.fileExists(atPath: output) else {
                Issue.record("invalid benchmark output path")
                return
            }
        }
        let parentDirectory = try SSDTestDirectory.parent()
            .appendingPathComponent("w2-53-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: parentDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parentDirectory) }
        let tree = try PinnedScanTree(parent: parentDirectory)
        let baseNow = Int64(Date().timeIntervalSince1970) + 60
        let freshDate = Date(timeIntervalSince1970: TimeInterval(baseNow - 60))
        var fanouts = Set<String>()
        for seed in 0..<Self.fileCount {
            let tags = PinnedScanTree.tag(seed: seed)
            fanouts.insert(String(tags.tag16Hex.prefix(2)))
            let url = SSDBlockStore.fileURL(root: tree.modelRoot, tag16Hex: tags.tag16Hex)
            try SSDBlockStore.write(
                to: url, metadata: tree.metadata(fullTagHex: tags.fullTagHex),
                chunks: [], kekKey: tree.key)
            try FileManager.default.setAttributes(
                [.modificationDate: freshDate], ofItemAtPath: url.path)
        }
        let startedUTC = Date().ISO8601Format()
        _ = await Self.runScan(tree, pinned: false, now: baseNow, fanoutCount: fanouts.count)
        _ = await Self.runScan(tree, pinned: true, now: baseNow, fanoutCount: fanouts.count)
        var samples: [Sample] = []
        for arm in Self.order {
            samples.append(await Self.runScan(
                tree, pinned: arm == "pinned", now: baseNow, fanoutCount: fanouts.count))
        }
        let parentSamples = samples.filter { $0.arm == "parent" }.map(\.milliseconds)
        let pinnedSamples = samples.filter { $0.arm == "pinned" }.map(\.milliseconds)
        let medianParent = Self.median(parentSamples)
        let medianPinned = Self.median(pinnedSamples)
        let report = Report(
            schemaVersion: 1, startedUTC: startedUTC, endedUTC: Date().ISO8601Format(),
            fileCount: Self.fileCount, fanoutCount: fanouts.count,
            order: Self.order, samples: samples,
            medianParentMilliseconds: medianParent,
            medianPinnedMilliseconds: medianPinned,
            medianPinnedReductionPercent: medianParent > 0
                ? (medianParent - medianPinned) / medianParent * 100 : 0,
            scope: "synthetic-header-only-ssd-recovery-scan",
            limitations: [
                "CPU-only synthetic DBK3 headers, same host and process; no model, GPU, production cache or real checkpoint payload.",
                "Includes only scanOnDisk wall time on an empty in-RAM index; store construction and close are outside the timed section.",
            ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        if let output {
            try data.write(to: URL(fileURLWithPath: output), options: [.withoutOverwriting])
        }
    }
}

extension PinnedScanTree {
    func makeStoreWithoutScan(pinned: Bool, now: Int64) -> SSDHybridCheckpointStore {
        SSDHybridCheckpointStore(
            config: .init(
                modelId: "w2-53-bench", identity: Self.identity,
                backendLayout: CBv2CompleteCheckpointManifest.layout,
                root: modelRoot, dedicatedRoot: dedicatedRoot, epochStore: nil,
                maxReadBytes: 16 << 20, maxStageMillis: 1000, minEffectiveTokens: 256,
                ttlSeconds: 3600, ttlMode: .sliding, strictFsync: false,
                nowSeconds: { now }, diskBudgetBytes: { 1 << 30 }, maintainWholeRoot: {},
                incrementalCheckpoints: false, parallelStage: false, memoryOnlyTier: nil,
                pinnedRecoveryScan: pinned),
            kekKey: key, kvBudget: nil, diskBudget: SSDDiskBudget(),
            maxWriteBytesPerDay: 1 << 30)
    }
}
