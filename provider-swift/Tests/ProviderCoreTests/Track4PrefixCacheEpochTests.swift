import Darwin
import Foundation
import Testing

@testable import ProviderCore

/// Track 4 durable SSD epoch sequencing: a record whose nextSequence is outside
/// the valid range rebuilds with a fresh epoch and wipes blocks, while a
/// malformed record refutes ownership so the capability withdraws instead of
/// silently dropping every receipt.
@Suite("Track 4 prefix cache epoch sequence bounds")
struct Track4PrefixCacheEpochTests {
    private func binding() -> SSDCacheEpochStore.Binding {
        SSDCacheEpochStore.Binding(
            modelId: "track4-model",
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractId: String(repeating: "b", count: 64),
            blockHashVersion: "dbk3",
            blockSize: 256,
            layoutEpoch: "layout",
            keyFingerprint: "key")
    }

    private func temporaryRoot() -> URL {
        let root = (try? SSDTestDirectory.parent())?
            .appendingPathComponent("track4-epoch-\(UUID().uuidString)", isDirectory: true)
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("track4-epoch-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("out-of-range persisted sequence rebuilds the epoch and wipes blocks",
          arguments: ["0", String(UInt64.max)])
    func invalidSequenceRebuilds(nextSequence: String) throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let binding = binding()
        let first = try SSDCacheEpochStore(root: root, binding: binding)
        let originalEpoch = try #require(first.current)
        let block = SSDBlockStore.fileURL(
            root: root, tag16Hex: String(repeating: "c", count: 32))
        try FileManager.default.createDirectory(
            at: block.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: block)

        let recordURL = root.appendingPathComponent("cache-epoch.json")
        let record = try String(contentsOf: recordURL, encoding: .utf8)
        #expect(record.contains(#""nextSequence":1"#))
        try record.replacingOccurrences(
            of: #""nextSequence":1"#, with: #""nextSequence":\#(nextSequence)"#)
            .write(to: recordURL, atomically: true, encoding: .utf8)

        let rebuilt = try SSDCacheEpochStore(root: root, binding: binding)
        let newEpoch = try #require(rebuilt.current)
        #expect(newEpoch != originalEpoch)
        #expect(first.current == nil)
        #expect(!FileManager.default.fileExists(atPath: block.path))
        #expect(rebuilt.takeNextSequence(expectedEpoch: newEpoch) == 1)
    }

    @Test("a malformed epoch record refutes ownership instead of dropping receipts under it")
    func malformedRecordRefutesOwnership() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SSDCacheEpochStore(root: root, binding: binding())
        let epoch = try #require(store.current)
        #expect(store.takeNextSequence(expectedEpoch: epoch) == 1)

        try Data("not-a-cache-epoch-record".utf8)
            .write(to: root.appendingPathComponent("cache-epoch.json"))

        #expect(store.takeNextSequence(expectedEpoch: epoch) == nil)
        #expect(store.current == nil)
        #expect(store.takeNextSequence(expectedEpoch: epoch) == nil)
    }

    @Test("a transient record read failure refuses one sequence and keeps ownership")
    func transientReadFailureKeepsOwnership() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SSDCacheEpochStore(root: root, binding: binding())
        let epoch = try #require(store.current)
        #expect(store.takeNextSequence(expectedEpoch: epoch) == 1)
        let record = root.appendingPathComponent("cache-epoch.json")
        #expect(chmod(record.path, 0) == 0)
        defer { _ = chmod(record.path, 0o644) }
        #expect(store.takeNextSequence(expectedEpoch: epoch) == nil)
        #expect(store.current == epoch)
        #expect(chmod(record.path, 0o644) == 0)
        #expect(store.takeNextSequence(expectedEpoch: epoch) == 2)
        #expect(store.current == epoch)
    }
}
