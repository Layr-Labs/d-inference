// Copyright © 2026 Eigen Labs.

import CryptoKit
import Foundation
import MLXLMCommon
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// Files this build knows by their parts: what the short check gives is what
/// the full read gives, and a wrong table never makes a load accept a file.
@Suite struct KnownWeightFilesTests {
    private static let modelID = "test/known-weight-files"
    private static let mib = 1 << 20

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The line `scripts/weight-file-parts.py` prints for `bytes`.
    private static func line(_ bytes: Data) -> KnownWeightFiles.Line {
        var digests = Data()
        for start in stride(from: 0, to: bytes.count, by: mib) {
            digests.append(contentsOf: SHA256.hash(data: bytes[start..<min(start + mib, bytes.count)]))
        }
        return .init(
            sha256: hex(SHA256.hash(data: bytes)), byteCount: bytes.count, chunkSize: mib,
            partSum: hex(KnownWeightFile.partSum(byteCount: bytes.count, chunkSize: mib, chunkDigests: digests)))
    }

    private struct Folder {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("known-weight-files-\(UUID().uuidString)", isDirectory: true)
        var weights: URL { url.appendingPathComponent("model.safetensors") }
        /// Several reads of the short check, and a short last part.
        let bytes = Data((0..<(5 << 20) + 77).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 9) })
        init() throws {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(#"{"model_type":"gpt_oss"}"#.utf8).write(to: url.appendingPathComponent("config.json"))
            try bytes.write(to: weights)
        }
        func remove() { try? FileManager.default.removeItem(at: url) }
    }

    private static func mode(_ knownParts: Bool, cached: Bool = false) -> VerifiedReadMode {
        VerifiedReadMode(workers: 8, readsAhead: true, cached: cached, knownParts: knownParts)
    }

    private static func read(_ folder: Folder, _ lines: [KnownWeightFiles.Line], on: Bool = true) throws
        -> VerifiedWeightFiles
    {
        try #require(VerifiedWeightFiles.read(
            snapshotDir: folder.url, mode: mode(on), known: KnownWeightFiles(lines)))
    }

    // MARK: - The table

    @Test func theShippedTableIsUsable() throws {
        let files = try #require(KnownWeightFiles.parse(KnownWeightFiles.shippedLines))
        #expect(files.count == KnownWeightFiles.shippedLines.count)
        #expect(files.allSatisfy { $0.chunkSize == WeightFileChunkDigests.defaultChunkSize })
    }

    /// One unusable line empties the whole table.
    @Test func aTableWithAWrongLineIsNotUsed() throws {
        let good = Self.line(Data(repeating: 1, count: 100))
        let other = Self.line(Data(repeating: 2, count: 200))
        #expect(KnownWeightFiles([good, other]).files.count == 2)
        var wrong: [KnownWeightFiles.Line] = Array(repeating: other, count: 7)
        wrong[0].sha256 = good.sha256
        wrong[1].partSum = good.partSum
        wrong[2].sha256 = other.sha256.uppercased()
        wrong[3].partSum.removeLast()
        wrong[4].partSum = "é" + other.partSum.dropFirst(2)
        wrong[5].byteCount = 0
        wrong[6].chunkSize = 0
        for line in wrong {
            #expect(KnownWeightFiles.parse([good, line]) == nil)
            #expect(KnownWeightFiles([good, line]).files.isEmpty)
        }
        #expect(KnownWeightFiles.parse([good, good]) == nil)
    }

    @Test func onlyOneTurnsItOnAndTheOldReadStaysPlain() {
        func mode(_ environment: [String: String]) -> VerifiedReadMode {
            .resolve(fileBytes: 1, availableBytes: 1 << 40, physicalMemory: 1 << 37, environment: environment)
        }
        let key = "DARKBLOOM_KNOWN_WEIGHT_FILES"
        #expect(KnownWeightFiles.environmentKey == key)
        #expect(mode([key: "1"]).knownParts)
        for value in ["0", "", "on", " 1"] { #expect(!mode([key: value]).knownParts) }
        #expect(!mode([:]).knownParts)
        #expect(mode([key: "1", "DARKBLOOM_FAST_WEIGHT_READ": "0"]) == .plain)
        #expect(!VerifiedReadMode.plain.knownParts && !VerifiedReadMode.fast.knownParts)
    }

    // MARK: - The read

    @Test(arguments: [false, true])
    func aKnownFileGivesTheDigestOfTheFullRead(cached: Bool) async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let full = try #require(VerifiedWeightFiles.read(snapshotDir: folder.url, mode: Self.mode(false)))
        let short = try #require(VerifiedWeightFiles.read(
            snapshotDir: folder.url, mode: Self.mode(true, cached: cached),
            known: KnownWeightFiles([Self.line(folder.bytes)])))
        #expect(short.digest == full.digest && short.entries == full.entries)
        #expect(short.digest == WeightHasher.computeHash(snapshotDir: folder.url))

        // The hash a local load takes after its weights are in place.
        let load = try #require(await VerifiedLocalLoad.read(directory: folder.url, early: short))
        load.didLoad([folder.weights])
        #expect(await load.hashAfterLoad(modelID: Self.modelID) == full.digest)
    }

    /// Files that are not the known one are read in full, whatever the table says.
    @Test func anyOtherFileIsReadInFull() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let known = Self.line(folder.bytes)
        var wrongSum = known
        wrongSum.partSum = String(known.partSum.reversed())
        // The right file and a wrong part sum: the full read accepts it.
        #expect(try Self.read(folder, [wrongSum]).digest == WeightHasher.computeHash(snapshotDir: folder.url))

        var flipped = folder.bytes
        flipped[3 << 20] ^= 1
        var swapped = folder.bytes
        swapped.replaceSubrange(0..<Self.mib, with: folder.bytes[Self.mib..<2 * Self.mib])
        swapped.replaceSubrange(Self.mib..<2 * Self.mib, with: folder.bytes[0..<Self.mib])
        for bytes in [flipped, swapped, folder.bytes.dropLast(), folder.bytes + [0]] {
            try Data(bytes).write(to: folder.weights)
            let files = try Self.read(folder, [known])
            #expect(files.digest == WeightHasher.computeHash(snapshotDir: folder.url))
            #expect(files.entries["model.safetensors"]?.sha256 == Self.hex(SHA256.hash(data: Data(bytes))))
        }
    }

    /// The SHA-256 comes from the table, so a wrong one (or another model's
    /// beside the right parts) gives a digest no catalog lists, and the load is
    /// refused. With the switch off the table is not looked at.
    @Test func aWrongChecksumInTheTableIsRefused() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        var wrong = Self.line(folder.bytes)
        wrong.sha256 = Self.hex(SHA256.hash(data: Data("another model".utf8)))
        let digest = try #require(WeightHasher.computeHash(snapshotDir: folder.url))
        #expect(try Self.read(folder, [wrong], on: false).digest == digest)
        let files = try Self.read(folder, [wrong])
        #expect(files.digest != digest)

        let manifest = try ModelLoadingFixtures.catalogManifest(modelID: Self.modelID, snapshot: folder.url)
        #expect(ProviderLoop.catalogNameMismatch(files.entries, manifest: manifest) == "model.safetensors")
        let right = try Self.read(folder, [Self.line(folder.bytes)])
        #expect(ProviderLoop.catalogNameMismatch(right.entries, manifest: manifest) == nil)
    }

    /// Changed after the check: the read that loads the weights refuses it.
    @Test func aFileChangedAfterTheCheckIsRefusedByTheLoad() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let files = try Self.read(folder, [Self.line(folder.bytes)])
        let registration = VerifiedWeightRegistry.shared.register(files)
        defer { withExtendedLifetime(registration) {} }
        let handle = try FileHandle(forUpdating: folder.weights)
        try handle.seek(toOffset: 9)
        try handle.write(contentsOf: [folder.bytes[9] ^ 1])
        try handle.close()
        let source = try #require(try WeightFileSources.source(for: folder.weights))
        var read = Data(count: folder.bytes.count)
        #expect(throws: WeightFileReadError.self) {
            try read.withUnsafeMutableBytes { try source.read(into: $0, at: 0) }
        }
        #expect(files.readFailure != nil)
    }
}
