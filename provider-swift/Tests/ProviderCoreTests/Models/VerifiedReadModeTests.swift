// Copyright © 2026 Eigen Labs.

import Foundation
import MLX
import MLXLMCommon
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// How a load reads its files to verify them, and what that leaves in memory.
@Suite struct VerifiedReadModeTests {
    private static let gib: UInt64 = 1 << 30

    private func mode(
        files: UInt64?, available: UInt64?, ram: UInt64 = 128, _ environment: [String: String] = [:]
    ) -> VerifiedReadMode {
        VerifiedReadMode.resolve(
            fileBytes: files.map { $0 * Self.gib }, availableBytes: available.map { $0 * Self.gib },
            physicalMemory: ram * Self.gib, environment: environment)
    }

    /// 2.5 times the files and an eighth of the memory: 32 GiB of files need
    /// 96 GiB on a Mac with 128.
    @Test func filesAreCachedOnlyWithMemoryToSpare() {
        #expect(mode(files: 32, available: 96).cached)
        #expect(!mode(files: 32, available: 95).cached)
        #expect(!mode(files: 32, available: 96, ram: 192).cached)
        #expect(!mode(files: 170, available: 480, ram: 512).cached)
        // Memory or a size that cannot be read caches nothing.
        #expect(!mode(files: 32, available: nil).cached)
        #expect(!mode(files: nil, available: 500).cached)
        #expect(!VerifiedReadMode.resolve(
            fileBytes: .max, availableBytes: .max, physicalMemory: .max, environment: [:]).cached)
        // The rest needs no such memory.
        #expect(mode(files: 32, available: 0)
            == VerifiedReadMode(workers: 8, readsAhead: true, cached: false))
    }

    /// Only for a load that may take them, where the files are cached as well,
    /// and on a Mac with more than 96 GB.
    @Test func weightsAreHeldOnlyWithMemoryToSpare() {
        func holds(_ mayHold: Bool, files: UInt64 = 32, available: UInt64 = 200, ram: UInt64 = 256,
                   _ environment: [String: String] = [:]) -> Bool {
            VerifiedReadMode.resolve(
                fileBytes: files * Self.gib, availableBytes: available * Self.gib,
                physicalMemory: ram * Self.gib, environment: environment, mayHold: mayHold).holds
        }
        #expect(holds(true) && !holds(false))
        #expect(holds(true, available: 96, ram: 128) && !holds(true, available: 95, ram: 128))
        #expect(!holds(true, files: 8, available: 90, ram: 96) && holds(true, files: 8, available: 90, ram: 97))
        #expect(!holds(true, ["DARKBLOOM_FAST_WEIGHT_READ": "0"]))
        #expect(!VerifiedReadMode.plain.holds && !VerifiedReadMode.fast.holds && VerifiedReadMode.kept == nil)
    }

    @Test func onlyZeroRestoresTheOldRead() {
        let key = "DARKBLOOM_FAST_WEIGHT_READ"
        #expect(mode(files: 1, available: 100, [key: "0"]) == .plain)
        for value in ["1", "", "off"] { #expect(mode(files: 1, available: 100, [key: value]).cached) }
        #expect(VerifiedReadMode.plain == VerifiedReadMode(workers: 4, readsAhead: false, cached: false))
    }

    @Test func theReadYieldsToAnotherLoadedModel() {
        #expect(VerifiedReadMode.priority(anotherModelIsLoaded: false, environment: [:]) == .userInitiated)
        #expect(VerifiedReadMode.priority(anotherModelIsLoaded: true, environment: [:]) == .utility)
        let off = ["DARKBLOOM_FAST_WEIGHT_READ": "0"]
        #expect(VerifiedReadMode.priority(anotherModelIsLoaded: false, environment: off) == .utility)
    }

    private struct Folder {
        let url: URL
        let weights: URL
        let bytes = Data(repeating: 7, count: 32 << 20)
        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("verified-read-mode-\(UUID().uuidString)", isDirectory: true)
            weights = url.appendingPathComponent("model.safetensors")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: url.appendingPathComponent("config.json"))
            try bytes.write(to: weights)
            PageCache.drop(fileAt: weights)
        }
        var cached: UInt64 { PageCache.residentBytes(fileAt: weights) ?? .max }
        func remove() { try? FileManager.default.removeItem(at: url) }
        /// The drop runs in the background.
        func waitUntilDropped() async throws -> Bool {
            for _ in 0..<200 {
                if cached == 0 { return true }
                try await Task.sleep(for: .milliseconds(25))
            }
            return false
        }
    }

    @Test func cachedFilesLeaveTheCacheWhenTheLoadIsDoneWithThem() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let load = try #require(await VerifiedLocalLoad.read(directory: folder.url, mode: .fast))
        #expect(folder.cached >= 32 << 20)
        let source = try #require(try WeightFileSources.source(for: folder.weights))
        var read = Data(count: folder.bytes.count)
        try read.withUnsafeMutableBytes { try source.read(into: $0, at: 0) }
        #expect(read == folder.bytes)
        load.didLoad([folder.weights])
        #expect(await load.hashAfterLoad(modelID: "m") == load.digest)
        #expect(try await folder.waitUntilDropped())
    }

    /// A read around the file cache fills it all the same when its memory is
    /// not page aligned, as most tensors are not.
    @Test func aLoadThatReadsAroundTheCacheLeavesNothingInItEither() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let mode = VerifiedReadMode(workers: 8, readsAhead: true, cached: false)
        let load = try #require(await VerifiedLocalLoad.read(directory: folder.url, mode: mode))
        #expect(folder.cached == 0)
        let source = try #require(try WeightFileSources.source(for: folder.weights))
        let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: folder.bytes.count + 16, alignment: 16384)
        defer { memory.deallocate() }
        try source.read(into: UnsafeMutableRawBufferPointer(rebasing: memory[16...]), at: 0)
        #expect(folder.cached > 0)
        load.didLoad([folder.weights])
        #expect(await load.hashAfterLoad(modelID: "m") == load.digest)
        #expect(try await folder.waitUntilDropped())
    }

    /// A load that failed, or never began, keeps no files in memory.
    @Test func cachedFilesLeaveTheCacheWithAFailedLoad() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        var load = await VerifiedLocalLoad.read(directory: folder.url, mode: .fast)
        #expect(load != nil && folder.cached >= 32 << 20)
        load = nil
        #expect(try await folder.waitUntilDropped())
    }

    @Test func theOldReadLeavesNothingInTheCache() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let load = try #require(await VerifiedLocalLoad.read(directory: folder.url, mode: .plain))
        #expect(folder.cached == 0)
        _ = load
    }
}
