import CryptoKit
import Darwin
import Foundation
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

struct PinnedScanTree {
    static let identity = CBv2CompleteCheckpointIdentity(
        modelAggregateHash: "w2-53-weights", promptContractID: "w2-53-template",
        buildID: "w2-53-build", numericsFingerprint: "w2-53-numerics")
    static let layoutEpoch = SSDHybridCheckpointEnvelope.layoutEpoch(
        identity: identity, backendLayout: CBv2CompleteCheckpointManifest.layout)

    let dedicatedRoot: URL
    let modelRoot: URL
    let key = SymmetricKey(size: .bits256)

    init(parent: URL) throws {
        dedicatedRoot = parent.appendingPathComponent("kv3-\(UUID().uuidString)", isDirectory: true)
        modelRoot = dedicatedRoot.appendingPathComponent("0123456789ab", isDirectory: true)
        try SSDBlockStore.prepareModelRoot(dedicatedRoot: dedicatedRoot, modelRoot: modelRoot)
    }

    static func tag(seed: Int) -> (tag16Hex: String, fullTagHex: String, tag: Data) {
        let digest = SHA256.hash(data: Data("w2-53-tag-\(seed)".utf8))
        let tag = Data(digest.prefix(16))
        let hex = tag.map { String(format: "%02x", $0) }.joined()
        return (hex, hex + String(repeating: "0", count: 32), tag)
    }

    static func decodeHex(_ hex: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return [] }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    func ensureFanout(for tag16Hex: String) throws {
        let fanout = modelRoot.appendingPathComponent(String(tag16Hex.prefix(2)), isDirectory: true)
        if !FileManager.default.fileExists(atPath: fanout.path) {
            try FileManager.default.createDirectory(
                at: fanout, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
    }

    func metadata(
        fullTagHex: String, weightHash: String? = nil, layoutEpoch: String? = nil,
        parentCommitment: String? = nil
    ) -> SSDBlockMetadata {
        SSDBlockMetadata(
            lookupTag: fullTagHex, weightHash: weightHash ?? Self.identity.modelAggregateHash,
            layoutEpoch: layoutEpoch ?? Self.layoutEpoch, blockSize: PrefixCachePolicy.blockSize,
            layerCount: 1, chunks: [], chunkPlaintextSizes: [], createdAt: 0,
            parentCommitment: parentCommitment)
    }

    @discardableResult
    func writeCheckpoint(
        seed: Int, modifiedAt: Date, weightHash: String? = nil, layoutEpoch: String? = nil,
        parentCommitment: String? = nil
    ) throws -> (tag16Hex: String, fullTagHex: String, tag: Data, url: URL, fileIV: Data) {
        let tags = Self.tag(seed: seed)
        let url = SSDBlockStore.fileURL(root: modelRoot, tag16Hex: tags.tag16Hex)
        try SSDBlockStore.write(
            to: url,
            metadata: metadata(
                fullTagHex: tags.fullTagHex, weightHash: weightHash, layoutEpoch: layoutEpoch,
                parentCommitment: parentCommitment),
            chunks: [], kekKey: key)
        try FileManager.default.setAttributes(
            [.modificationDate: modifiedAt], ofItemAtPath: url.path)
        let header = try SSDBlockStore.readHeaderOnly(from: url)
        return (tags.tag16Hex, tags.fullTagHex, tags.tag, url, header.fileIV)
    }

    func makeStore(pinned: Bool, now: Int64, ttlSeconds: Int64 = 3600) -> SSDHybridCheckpointStore {
        let store = SSDHybridCheckpointStore(
            config: .init(
                modelId: "w2-53-model", identity: Self.identity,
                backendLayout: CBv2CompleteCheckpointManifest.layout,
                root: modelRoot, dedicatedRoot: dedicatedRoot, epochStore: nil,
                maxReadBytes: 16 << 20, maxStageMillis: 1000, minEffectiveTokens: 256,
                ttlSeconds: ttlSeconds, ttlMode: .sliding, strictFsync: false,
                nowSeconds: { now }, diskBudgetBytes: { 1 << 30 }, maintainWholeRoot: {},
                incrementalCheckpoints: false, parallelStage: false, memoryOnlyTier: nil,
                pinnedRecoveryScan: pinned),
            kekKey: key, kvBudget: nil, diskBudget: SSDDiskBudget(),
            maxWriteBytesPerDay: 1 << 30)
        store.scanOnDisk()
        return store
    }
}

private final class CloseBox: @unchecked Sendable {
    var calls = 0
    func isClosed() -> Bool {
        calls += 1
        return calls > 2
    }
}

private struct PopulatedTreeSummary {
    let parentTagHex: String
    let childTagHex: String
    let childTag: Data
    let corruptJunkURL: URL
    let corruptMetadataURL: URL
    let staleTempURL: URL
    let youngTempURL: URL
    let hiddenURL: URL
    let nonHexStaleTempURL: URL
    let hiddenFanoutURL: URL
    let fanoutCount: Int
    let filesInspected: Int
    let indexedCount: Int
    let corruptRemoved: Int
    let expiredRemoved: Int
}

private func populateParityTree(
    _ tree: PinnedScanTree, baseNow: Int64
) throws -> PopulatedTreeSummary {
    let freshDate = Date(timeIntervalSince1970: TimeInterval(baseNow - 60))
    let expiredDate = Date(timeIntervalSince1970: TimeInterval(baseNow - 4000))
    let lookupKeys = SSDLookupKeys(kek: tree.key)
    var fanouts = Set<String>()
    var inspected = 0

    func record(seed: Int) -> (tag16Hex: String, fullTagHex: String, tag: Data) {
        let tags = PinnedScanTree.tag(seed: seed)
        fanouts.insert(String(tags.tag16Hex.prefix(2)))
        return tags
    }

    let parent = try tree.writeCheckpoint(seed: 0, modifiedAt: freshDate)
    fanouts.insert(String(parent.tag16Hex.prefix(2)))
    inspected += 1
    let parentTagBytes = Data(PinnedScanTree.decodeHex(parent.fullTagHex))
    let commitment = lookupKeys.checkpointParentCommitmentHex(
        parentTag: parentTagBytes, parentFileIV: parent.fileIV)

    for seed in [1, 2, 3, 4, 5] {
        _ = record(seed: seed)
        try tree.writeCheckpoint(seed: seed, modifiedAt: freshDate)
        inspected += 1
    }

    let childTags = record(seed: 6)
    try tree.writeCheckpoint(seed: 6, modifiedAt: freshDate, parentCommitment: commitment)
    inspected += 1

    let expiredTags = record(seed: 7)
    try tree.writeCheckpoint(seed: 7, modifiedAt: expiredDate)
    inspected += 1

    let corruptJunkTags = record(seed: 8)
    let corruptJunkURL = SSDBlockStore.fileURL(
        root: tree.modelRoot, tag16Hex: corruptJunkTags.tag16Hex)
    try tree.ensureFanout(for: corruptJunkTags.tag16Hex)
    try Data([0x44, 0x42, 0x4B, 0x01]).write(to: corruptJunkURL)
    inspected += 1

    let corruptMetadataTags = record(seed: 9)
    let corruptMetadata = try tree.writeCheckpoint(
        seed: 9, modifiedAt: freshDate, weightHash: "other-weights")
    inspected += 1

    let staleTempTags = record(seed: 12)
    try tree.ensureFanout(for: staleTempTags.tag16Hex)
    let staleTempURL = tree.modelRoot
        .appendingPathComponent(String(staleTempTags.tag16Hex.prefix(2)), isDirectory: true)
        .appendingPathComponent(
            "\(staleTempTags.tag16Hex).dbk3.darkbloom-tmp.\(UUID().uuidString)")
    try Data([0x01, 0x02]).write(to: staleTempURL)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: staleTempURL.path)

    let youngTempTags = record(seed: 13)
    try tree.ensureFanout(for: youngTempTags.tag16Hex)
    let youngTempURL = tree.modelRoot
        .appendingPathComponent(String(youngTempTags.tag16Hex.prefix(2)), isDirectory: true)
        .appendingPathComponent(
            "\(youngTempTags.tag16Hex).dbk3.darkbloom-tmp.\(UUID().uuidString)")
    try Data([0x03, 0x04]).write(to: youngTempURL)

    let hiddenTags = record(seed: 14)
    try tree.ensureFanout(for: hiddenTags.tag16Hex)
    let hiddenURL = tree.modelRoot
        .appendingPathComponent(String(hiddenTags.tag16Hex.prefix(2)), isDirectory: true)
        .appendingPathComponent(".hidden.dbk3")
    try Data([0x05, 0x06]).write(to: hiddenURL)

    let nonHexFanout = tree.modelRoot.appendingPathComponent("zz", isDirectory: true)
    try FileManager.default.createDirectory(
        at: nonHexFanout, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let nonHexTempURL = nonHexFanout.appendingPathComponent(
        "\(staleTempTags.tag16Hex).dbk3.darkbloom-tmp.\(UUID().uuidString)")
    try Data([0x07, 0x08]).write(to: nonHexTempURL)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1000)],
        ofItemAtPath: nonHexTempURL.path)

    let hiddenFanout = tree.modelRoot.appendingPathComponent(".ab", isDirectory: true)
    try FileManager.default.createDirectory(
        at: hiddenFanout, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let hiddenFanoutURL = hiddenFanout.appendingPathComponent(
        "\(staleTempTags.tag16Hex).dbk3.darkbloom-tmp.\(UUID().uuidString)")
    try Data([0x09, 0x0A]).write(to: hiddenFanoutURL)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1000)],
        ofItemAtPath: hiddenFanoutURL.path)

    return PopulatedTreeSummary(
        parentTagHex: parent.tag16Hex, childTagHex: childTags.tag16Hex, childTag: childTags.tag,
        corruptJunkURL: corruptJunkURL, corruptMetadataURL: corruptMetadata.url,
        staleTempURL: staleTempURL, youngTempURL: youngTempURL, hiddenURL: hiddenURL,
        nonHexStaleTempURL: nonHexTempURL, hiddenFanoutURL: hiddenFanoutURL,
        fanoutCount: fanouts.count, filesInspected: inspected, indexedCount: 7,
        corruptRemoved: 2, expiredRemoved: 1)
}

private func indexSnapshot(_ store: SSDHybridCheckpointStore) -> [String] {
    store.index.oldestFirstSnapshot()
        .map { "\($0.tag16.hexString):\($0.fileBytes):\($0.lastAccess)" }
        .sorted()
}

@Suite("Pinned SSD recovery scan", .serialized)
struct SSDPinnedRecoveryScanTests {
    @Test("pinned recovery scan matches parent index, removals and delta chains")
    func pinnedMatchesParent() async throws {
        let parentDirectory = try SSDTestDirectory.parent()
            .appendingPathComponent("w2-53-pinned-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: parentDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parentDirectory) }
        let baseNow = Int64(Date().timeIntervalSince1970) + 60
        let parentTree = try PinnedScanTree(
            parent: parentDirectory.appendingPathComponent("parent"))
        let pinnedTree = try PinnedScanTree(
            parent: parentDirectory.appendingPathComponent("pinned"))
        let parentSummary = try populateParityTree(parentTree, baseNow: baseNow)
        let pinnedSummary = try populateParityTree(pinnedTree, baseNow: baseNow)

        let parentStore = parentTree.makeStore(pinned: false, now: baseNow)
        let pinnedStore = pinnedTree.makeStore(pinned: true, now: baseNow)
        defer {
            parentStore.close()
            pinnedStore.close()
        }

        #expect(parentStore.scanReady)
        #expect(!parentStore.scanFailed)
        #expect(pinnedStore.scanReady)
        #expect(!pinnedStore.scanFailed)
        #expect(parentStore.lastPinnedRecoveryScanStats() == nil)
        let stats = try #require(pinnedStore.lastPinnedRecoveryScanStats())
        #expect(stats.fanoutsEnumerated == pinnedSummary.fanoutCount)
        #expect(stats.filesInspected == pinnedSummary.filesInspected)
        #expect(stats.filesIndexed == pinnedSummary.indexedCount)
        #expect(stats.corruptFilesRemoved == pinnedSummary.corruptRemoved)
        #expect(stats.expiredFilesRemoved == pinnedSummary.expiredRemoved)
        #expect(stats.staleTempsSwept == 1)

        #expect(indexSnapshot(parentStore) == indexSnapshot(pinnedStore))
        #expect(parentStore.index.count == pinnedSummary.indexedCount)
        #expect(pinnedStore.index.count == pinnedSummary.indexedCount)
        let parentChain = parentStore.index.chain(
            tag16: parentSummary.childTag, now: 0, ttlSeconds: 0)?.tags.map { $0.hexString }
        let pinnedChain = pinnedStore.index.chain(
            tag16: pinnedSummary.childTag, now: 0, ttlSeconds: 0)?.tags.map { $0.hexString }
        #expect(parentChain == [parentSummary.parentTagHex, parentSummary.childTagHex])
        #expect(pinnedChain == parentChain)

        #expect(parentStore.stats().corruptDropped == parentSummary.corruptRemoved)
        #expect(pinnedStore.stats().corruptDropped == pinnedSummary.corruptRemoved)
        for summary in [parentSummary, pinnedSummary] {
            #expect(!FileManager.default.fileExists(atPath: summary.corruptJunkURL.path))
            #expect(!FileManager.default.fileExists(atPath: summary.corruptMetadataURL.path))
            #expect(!FileManager.default.fileExists(atPath: summary.staleTempURL.path))
            #expect(FileManager.default.fileExists(atPath: summary.youngTempURL.path))
            #expect(FileManager.default.fileExists(atPath: summary.hiddenURL.path))
            #expect(FileManager.default.fileExists(atPath: summary.nonHexStaleTempURL.path))
            #expect(FileManager.default.fileExists(atPath: summary.hiddenFanoutURL.path))
        }
        await parentStore.closeAndWait()
        await pinnedStore.closeAndWait()
    }

    @Test("default-off config never runs the pinned scanner")
    func defaultOffKeepsParentPath() async throws {
        let parentDirectory = try SSDTestDirectory.parent()
            .appendingPathComponent("w2-53-off-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: parentDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parentDirectory) }
        let tree = try PinnedScanTree(parent: parentDirectory)
        let baseNow = Int64(Date().timeIntervalSince1970) + 60
        try tree.writeCheckpoint(
            seed: 20, modifiedAt: Date(timeIntervalSince1970: TimeInterval(baseNow - 60)))
        let store = tree.makeStore(pinned: false, now: baseNow)
        defer { store.close() }
        #expect(store.scanReady)
        #expect(store.index.count == 1)
        #expect(store.lastPinnedRecoveryScanStats() == nil)
        await store.closeAndWait()
    }

    @Test("pinned recovery scan fails closed on symlink entry like the parent")
    func symlinkEntryFailsScan() async throws {
        let parentDirectory = try SSDTestDirectory.parent()
            .appendingPathComponent("w2-53-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: parentDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parentDirectory) }
        let baseNow = Int64(Date().timeIntervalSince1970) + 60
        let freshDate = Date(timeIntervalSince1970: TimeInterval(baseNow - 60))
        let tree = try PinnedScanTree(parent: parentDirectory)
        let target = try tree.writeCheckpoint(seed: 30, modifiedAt: freshDate)
        let linkTags = PinnedScanTree.tag(seed: 31)
        try tree.ensureFanout(for: linkTags.tag16Hex)
        let linkURL = SSDBlockStore.fileURL(root: tree.modelRoot, tag16Hex: linkTags.tag16Hex)
        try FileManager.default.createSymbolicLink(
            atPath: linkURL.path, withDestinationPath: target.url.path)

        let parentStore = tree.makeStore(pinned: false, now: baseNow)
        defer { parentStore.close() }
        #expect(parentStore.scanFailed)
        #expect(!parentStore.scanReady)
        #expect(parentStore.index.count == 0)
        #expect(parentStore.lastPinnedRecoveryScanStats() == nil)
        await parentStore.closeAndWait()

        let pinnedStore = tree.makeStore(pinned: true, now: baseNow)
        defer { pinnedStore.close() }
        #expect(pinnedStore.scanFailed)
        #expect(!pinnedStore.scanReady)
        #expect(pinnedStore.index.count == 0)
        #expect(pinnedStore.lastPinnedRecoveryScanStats() != nil)
        await pinnedStore.closeAndWait()
    }

    @Test("pinned recovery scan fails closed on malformed block filename like the parent")
    func malformedNameFailsScan() async throws {
        let parentDirectory = try SSDTestDirectory.parent()
            .appendingPathComponent("w2-53-name-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: parentDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parentDirectory) }
        let baseNow = Int64(Date().timeIntervalSince1970) + 60
        let tree = try PinnedScanTree(parent: parentDirectory)
        let tags = PinnedScanTree.tag(seed: 40)
        let shortTag = String(tags.tag16Hex.dropLast())
        try tree.ensureFanout(for: tags.tag16Hex)
        let url = SSDBlockStore.fileURL(root: tree.modelRoot, tag16Hex: shortTag)
        try Data([0x44]).write(to: url)

        let parentStore = tree.makeStore(pinned: false, now: baseNow)
        defer { parentStore.close() }
        #expect(parentStore.scanFailed)
        #expect(parentStore.index.count == 0)
        await parentStore.closeAndWait()
        let pinnedStore = tree.makeStore(pinned: true, now: baseNow)
        defer { pinnedStore.close() }
        #expect(pinnedStore.scanFailed)
        #expect(pinnedStore.index.count == 0)
        await pinnedStore.closeAndWait()
    }

    @Test("pinned recovery scan treats a FIFO block entry as corrupt without blocking")
    func fifoEntryDoesNotBlock() async throws {
        let parentDirectory = try SSDTestDirectory.parent()
            .appendingPathComponent("w2-53-fifo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: parentDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parentDirectory) }
        let baseNow = Int64(Date().timeIntervalSince1970) + 60
        let tree = try PinnedScanTree(parent: parentDirectory)
        let tags = PinnedScanTree.tag(seed: 50)
        try tree.ensureFanout(for: tags.tag16Hex)
        let url = SSDBlockStore.fileURL(root: tree.modelRoot, tag16Hex: tags.tag16Hex)
        let made = url.path.withCString { Darwin.mkfifo($0, 0o600) }
        #expect(made == 0)

        let store = tree.makeStore(pinned: true, now: baseNow)
        defer { store.close() }
        #expect(store.scanReady)
        #expect(!store.scanFailed)
        #expect(store.index.count == 0)
        #expect(store.stats().corruptDropped == 1)
        let stats = try #require(store.lastPinnedRecoveryScanStats())
        #expect(stats.corruptFilesRemoved == 1)
        #expect(FileManager.default.fileExists(atPath: url.path))
        await store.closeAndWait()
    }

    @Test("pinned scanner stops at closed and reports the partial scan")
    func closedStopsScan() async throws {
        let parentDirectory = try SSDTestDirectory.parent()
            .appendingPathComponent("w2-53-closed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: parentDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parentDirectory) }
        let baseNow = Int64(Date().timeIntervalSince1970) + 60
        let freshDate = Date(timeIntervalSince1970: TimeInterval(baseNow - 60))
        let tree = try PinnedScanTree(parent: parentDirectory)
        for seed in [60, 61, 62] {
            try tree.writeCheckpoint(seed: seed, modifiedAt: freshDate)
        }
        let box = CloseBox()
        let index = SSDBlockIndex()
        let scanner = SSDRecoveryPinnedScanner(
            root: tree.modelRoot, modelAggregateHash: PinnedScanTree.identity.modelAggregateHash,
            layoutEpoch: PinnedScanTree.layoutEpoch, blockSize: PrefixCachePolicy.blockSize,
            ttlSeconds: 3600, nowSeconds: baseNow,
            sweepNowSeconds: Int64(Date().timeIntervalSince1970),
            lookupKeys: SSDLookupKeys(kek: tree.key), index: index,
            fileCoordinator: .shared, isClosed: { box.isClosed() },
            removeCorrupt: { _ in }, removeExpired: { _ in })
        let completion = scanner.scan()
        guard case .closed(let stats) = completion else {
            Issue.record("expected closed completion, got \(completion)")
            return
        }
        #expect(stats.filesIndexed == 1)
        #expect(stats.filesInspected == 1)
        #expect(index.count == 1)
    }

    @Test("both hybrid scans fail closed once the cumulative header budget is spent")
    func headerBudgetFailsScan() async throws {
        let parentDirectory = try SSDTestDirectory.parent()
            .appendingPathComponent("w2-53-budget-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: parentDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parentDirectory) }
        let baseNow = Int64(Date().timeIntervalSince1970) + 60
        let tree = try PinnedScanTree(parent: parentDirectory)
        let checkpoint = try tree.writeCheckpoint(
            seed: 70, modifiedAt: Date(timeIntervalSince1970: TimeInterval(baseNow - 60)))
        for pinned in [false, true] {
            let store = tree.makeStore(pinned: pinned, now: baseNow)
            #expect(store.index.count == 1, "pinned: \(pinned)")
            // The 24-byte prefix fits; the wrapped key that follows does not.
            store.scanOnDisk(maximumScanHeaderBytes: 24)
            #expect(store.scanFailed, "pinned: \(pinned)")
            #expect(!store.scanReady, "pinned: \(pinned)")
            #expect(store.index.count == 0, "pinned: \(pinned)")
            #expect(store.stats().corruptDropped == 0, "pinned: \(pinned)")
            #expect(FileManager.default.fileExists(atPath: checkpoint.url.path), "pinned: \(pinned)")
            await store.closeAndWait()
        }
    }

    @Test("pinned recovery scan is default ON with off-word rollback")
    func policyParser() {
        let key = SSDPrefixCachePolicy.pinnedRecoveryScanFlag
        #expect(SSDPrefixCachePolicy.pinnedRecoveryScan(environment: [:]))
        for accepted in ["", "1", "true", "TRUE", "yes", "Yes", "on", " on ", "\ttrue\t", "enabled", "2"] {
            #expect(SSDPrefixCachePolicy.pinnedRecoveryScan(environment: [key: accepted]), "\(accepted)")
        }
        for refused in ["0", "false", "FALSE", "no", "NO", "off", " off ", "\t0\t"] {
            #expect(!SSDPrefixCachePolicy.pinnedRecoveryScan(environment: [key: refused]), "\(refused)")
        }
    }

    @Test("pinned recovery scan flag is forwarded to the launchd provider job only")
    func launchAgentForwarding() {
        let key = SSDPrefixCachePolicy.pinnedRecoveryScanFlag
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value: String? in [nil, "", "1", " ON ", "true", "yes", "0", "off", "typo"] {
            var foreground = ["UNRELATED_SECRET": "excluded"]
            foreground[key] = value
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label,
                programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: foreground)
            let launchd = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(launchd["UNRELATED_SECRET"] == nil)
            #expect(SSDPrefixCachePolicy.pinnedRecoveryScan(environment: launchd)
                == SSDPrefixCachePolicy.pinnedRecoveryScan(environment: foreground))
        }
        let rollback = LaunchAgent.passthroughEnvironment(from: [key: "0"])
        #expect(rollback == [key: "0"])
        #expect(!SSDPrefixCachePolicy.pinnedRecoveryScan(environment: rollback))
        #expect(SSDPrefixCachePolicy.pinnedRecoveryScan(
            environment: LaunchAgent.passthroughEnvironment(from: [:])))
    }
}
