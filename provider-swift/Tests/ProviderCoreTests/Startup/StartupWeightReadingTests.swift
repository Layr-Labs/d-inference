import Foundation
import MLX
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

// What a start may do sooner while nobody is served (`StartupWeightReading`):
// the read that verifies the next model's files runs beside the model before
// it, and MLX reads more arrays at a time. Neither may let a byte through that
// an ordinary load refuses.

private final class Calls<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    func add(_ value: Value) { lock.withLock { values.append(value) } }
    var all: [Value] { lock.withLock { values } }
}

private struct ModelFolder {
    let url: URL
    static let shard = "model-00001-of-00002.safetensors"

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("startup-read-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: self["config.json"])
        try Data(repeating: 7, count: 3 << 20).write(to: self[Self.shard])
        try Data(repeating: 9, count: 1 << 10).write(to: self["model-00002-of-00002.safetensors"])
    }

    subscript(name: String) -> URL { url.appendingPathComponent(name) }

    func change(_ name: String, _ edit: (FileHandle) throws -> Void) throws {
        let handle = try FileHandle(forUpdating: self[name])
        defer { try? handle.close() }
        try edit(handle)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

@Suite(.serialized) struct StartupWeightReadingTests {
    private static let both = [
        StartupWeightReading.earlyReadKey: "1", StartupWeightReading.manyReadersKey: "1",
    ]
    private let readFolder: StartupWeightReading.Read = { directory, _ in
        VerifiedWeightFiles.read(snapshotDir: directory)
    }

    private func shardByte(at offset: Int) throws -> (URL) throws -> UInt8 {
        { url in
            let source = try #require(try WeightFileSources.source(for: url))
            var byte = [UInt8](repeating: 0, count: 1)
            try byte.withUnsafeMutableBytes { try source.read(into: $0, at: offset) }
            return byte[0]
        }
    }

    @Test(arguments: [[], ["0"], ["true"], ["yes"], ["2"]] as [[String]])
    func bothPartsAreOffUnlessExactlyOne(value: [String]) async throws {
        let folder = try ModelFolder()
        defer { folder.remove() }
        let environment = value.first.map {
            [StartupWeightReading.earlyReadKey: $0, StartupWeightReading.manyReadersKey: $0]
        } ?? [:]
        let readers = Calls<Bool>()
        let reading = StartupWeightReading(environment: environment) { readers.add($0) }
        reading.willLoad("a", next: .init(id: "b", directory: folder.url), nobodyIsServed: true)
        reading.weightsAreInPlace { _, _ in Issue.record("read early"); return nil }
        reading.willLoad("b", next: nil, nobodyIsServed: true)
        #expect(await reading.take("b", directory: folder.url) == nil)
        reading.end()
        #expect(readers.all.isEmpty)
    }

    /// The first model of a start while nobody is served, with the switch at
    /// exactly `1`; not the ones after it, and again at the next start.
    @Test func onlyTheFirstModelOfAStartKeepsItsWeights() {
        let key = StartupWeightReading.weightsInPlaceKey
        for value in [nil, "0", "true", "yes", "2"] as [String?] {
            let reading = StartupWeightReading(environment: value.map { [key: $0] } ?? [:]) { _ in }
            reading.willLoad("a", next: nil, nobodyIsServed: true)
            #expect(!reading.holdsWeights(of: "a"), "\(value ?? "unset")")
        }
        let reading = StartupWeightReading(environment: [key: "1"]) { _ in }
        #expect(!reading.holdsWeights(of: "a"), "before the start says so")
        for _ in 0 ..< 2 {
            reading.willLoad("a", next: nil, nobodyIsServed: true)
            #expect(reading.holdsWeights(of: "a") && !reading.holdsWeights(of: "b"))
            reading.weightsAreInPlace { _, _ in nil }
            #expect(!reading.holdsWeights(of: "a"), "once")
            reading.willLoad("b", next: nil, nobodyIsServed: true)
            #expect(!reading.holdsWeights(of: "b"))
            reading.end()
        }
        reading.willLoad("a", next: nil, nobodyIsServed: false)
        #expect(!reading.holdsWeights(of: "a"))
        reading.willLoad("b", next: nil, nobodyIsServed: true)
        #expect(!reading.holdsWeights(of: "b"), "not the first of the start")
    }

    /// A digest the caller didn't accept opens nothing, and what no load took
    /// is freed.
    @Test func keptWeightsOpenOnlyForTheAcceptedDigest() throws {
        let folder = try ModelFolder()
        defer { folder.remove() }
        var mode = VerifiedReadMode.fast
        mode.holds = true
        for (name, count) in [(ModelFolder.shard, 40_000), ("model-00002-of-00002.safetensors", 7)] {
            let header = Data(#"{"w":{"dtype":"U8","shape":[\#(count)],"data_offsets":[0,\#(count)]}}"#.utf8)
            var length = UInt64(header.count).littleEndian
            let file = withUnsafeBytes(of: &length) { Data($0) } + header + Data(repeating: 5, count: count)
            try file.write(to: folder[name])
        }
        let kept: HeldWeightNames.Filter = { file, _ in file == ModelFolder.shard }
        let files = try #require(VerifiedReadMode.$kept.withValue(kept) {
            VerifiedWeightFiles.read(snapshotDir: folder.url, mode: mode)
        })
        #expect(files.digest == WeightHasher.computeHash(snapshotDir: folder.url))
        files.openHeldWeights(accepted: String(repeating: "0", count: 64))
        #expect(files.dropHeldWeights(), "nothing was kept")
        #expect(!files.dropHeldWeights())
        let plain = try #require(VerifiedWeightFiles.read(snapshotDir: folder.url, mode: .fast))
        #expect(plain.digest == files.digest && !plain.dropHeldWeights())
    }

    @Test func theNextModelTakesTheEarlyReadOnce() async throws {
        let folder = try ModelFolder()
        defer { folder.remove() }
        let reads = Calls<String>()
        let reading = StartupWeightReading(environment: Self.both) { _ in }
        reading.willLoad("a", next: .init(id: "b", directory: folder.url), nobodyIsServed: true)
        #expect(reads.all.isEmpty, "nothing is read before the first model's weights are in place")
        for _ in 0 ..< 2 {
            reading.weightsAreInPlace { directory, id in
                reads.add(id)
                return VerifiedWeightFiles.read(snapshotDir: directory)
            }
        }
        reading.willLoad("b", next: nil, nobodyIsServed: true)
        let early = try #require(await reading.take("b", directory: folder.url))
        #expect(reads.all == ["b"])
        #expect(early.digest == WeightHasher.computeHash(snapshotDir: folder.url))
        #expect(await reading.take("b", directory: folder.url) == nil)
    }

    @Test func onlyExactlyTheAnnouncedModelTakesIt() async throws {
        let folder = try ModelFolder()
        defer { folder.remove() }
        for (id, directory) in [("c", folder.url), ("b", folder.url.deletingLastPathComponent())] {
            let reading = StartupWeightReading(environment: Self.both) { _ in }
            reading.willLoad("a", next: .init(id: "b", directory: folder.url), nobodyIsServed: true)
            reading.weightsAreInPlace(read: readFolder)
            #expect(await reading.take(id, directory: directory) == nil)
            #expect(await reading.take("b", directory: folder.url) == nil, "dropped, not kept for later")
        }
        // A start that leaves "b" out loads "c" next.
        let reading = StartupWeightReading(environment: Self.both) { _ in }
        reading.willLoad("a", next: .init(id: "b", directory: folder.url), nobodyIsServed: true)
        reading.weightsAreInPlace(read: readFolder)
        reading.willLoad("c", next: nil, nobodyIsServed: true)
        #expect(await reading.take("b", directory: folder.url) == nil)
    }

    @Test func nothingHappensSoonerOnceSomebodyMayBeServed() async throws {
        let folder = try ModelFolder()
        defer { folder.remove() }
        let readers = Calls<Bool>()
        let reading = StartupWeightReading(environment: Self.both) { readers.add($0) }
        reading.willLoad("a", next: .init(id: "b", directory: folder.url), nobodyIsServed: true)
        reading.willLoad("a", next: .init(id: "b", directory: folder.url), nobodyIsServed: false)
        reading.weightsAreInPlace { _, _ in Issue.record("read early"); return nil }
        #expect(await reading.take("b", directory: folder.url) == nil)
        reading.end()
        #expect(readers.all == [true, false, false])
    }

    @Test func aModelThatTimesItsKernelsWaitsForTheRead() async throws {
        let folder = try ModelFolder()
        defer { folder.remove() }
        let reading = StartupWeightReading(environment: Self.both) { _ in }
        reading.waitUntilRead()
        let finished = Calls<Bool>()
        reading.willLoad("a", next: .init(id: "b", directory: folder.url), nobodyIsServed: true)
        reading.weightsAreInPlace { _, _ in
            Thread.sleep(forTimeInterval: 0.2)
            finished.add(true)
            return nil
        }
        await Task.detached { reading.waitUntilRead() }.value
        #expect(finished.all == [true])
    }

    /// Up to ten seconds lie between the early check and the use. A byte
    /// changed in that time, or a file cut short, is refused in the buffer it
    /// is read into; a file swapped for another or removed cannot reach the
    /// model, whose load reads the file that was checked.
    @Test func whatChangesAfterTheEarlyReadNeverReachesTheModel() async throws {
        for change in ["byte", "cut", "swapped", "removed", "config"] {
            let folder = try ModelFolder()
            defer { folder.remove() }
            let shard = folder[ModelFolder.shard]
            let reading = StartupWeightReading(environment: Self.both) { _ in }
            reading.willLoad("a", next: .init(id: "b", directory: folder.url), nobodyIsServed: true)
            reading.weightsAreInPlace(read: readFolder)
            await Task.detached { reading.waitUntilRead() }.value
            switch change {
            case "byte":
                try folder.change(ModelFolder.shard) {
                    try $0.seek(toOffset: (2 << 20) + 5)
                    try $0.write(contentsOf: Data([8]))
                }
            case "cut": try folder.change(ModelFolder.shard) { try $0.truncate(atOffset: 2 << 20) }
            case "swapped": try Data(repeating: 8, count: 3 << 20).write(to: shard, options: .atomic)
            case "removed": try FileManager.default.removeItem(at: shard)
            default: try Data("[]".utf8).write(to: folder["config.json"])
            }
            let early = try #require(await reading.take("b", directory: folder.url))
            let load = try #require(await VerifiedLocalLoad.read(directory: folder.url, early: early))
            let last = try shardByte(at: (3 << 20) - 1)
            switch change {
            case "byte", "cut": #expect(throws: (any Error).self, "\(change)") { try last(shard) }
            default: #expect(try last(shard) == 7, "\(change)")
            }
            if change == "config" {
                load.didLoad([shard])
                #expect(await load.hashAfterLoad(modelID: "b") != load.digest)
            }
        }
    }

    // MARK: - MLX's readers

    /// Counts the reads that run at once; the array that holds byte `fails` fails.
    private final class CountingSource: WeightFileSource, @unchecked Sendable {
        struct Refused: Error {}
        let bytes: Data
        let fails: Int?
        private let lock = NSLock()
        private var running = 0
        private(set) var most = 0

        init(_ bytes: Data, fails: Int? = nil) { (self.bytes, self.fails) = (bytes, fails) }
        var byteCount: Int { bytes.count }

        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int) throws {
            lock.withLock { running += 1; most = max(most, running) }
            defer { lock.withLock { running -= 1 } }
            if buffer.count == 1024 { Thread.sleep(forTimeInterval: 0.02) }
            if let fails, offset <= fails, fails < offset + buffer.count { throw Refused() }
            bytes.copyBytes(to: buffer, from: offset ..< offset + buffer.count)
        }
    }

    /// 48 arrays of 1,024 bytes, array n filled with n.
    private func safetensors() throws -> Data {
        var header: [String: Any] = [:]
        for n in 0 ..< 48 {
            header["a\(n)"] = ["dtype": "U8", "shape": [1024], "data_offsets": [n * 1024, (n + 1) * 1024]]
        }
        var json = try JSONSerialization.data(withJSONObject: header)
        json.append(Data(repeating: 0x20, count: (8 - json.count % 8) % 8))
        var file = withUnsafeBytes(of: UInt64(json.count).littleEndian) { Data($0) }
        file.append(json)
        for n in 0 ..< 48 { file.append(Data(repeating: UInt8(n), count: 1024)) }
        return file
    }

    @Test func manyReadersReadTheSameBytesAndEndALoadAtOneError() throws {
        defer { ArrayReaders.setMany(false) }
        let bytes = try safetensors()
        let name = URL(fileURLWithPath: "/startup-read/model.safetensors")
        for many in [false, true, false] {
            ArrayReaders.setMany(many)
            let source = CountingSource(bytes)
            let arrays = try loadArraysAndMetadata(source: source, url: name).0
            try withError { eval(Array(arrays.values)) }
            #expect(arrays.count == 48)
            for n in 0 ..< 48 { #expect(arrays["a\(n)"]?.asArray(UInt8.self) == Array(repeating: UInt8(n), count: 1024)) }
            #expect(many ? (5 ... 16).contains(source.most) : source.most <= 4, "\(source.most)")

            let failing = CountingSource(bytes, fails: bytes.count - 1024 * 20)
            let refused = try loadArraysAndMetadata(source: failing, url: name).0
            #expect(throws: (any Error).self) { try withError { eval(Array(refused.values)) } }
        }
    }
}
