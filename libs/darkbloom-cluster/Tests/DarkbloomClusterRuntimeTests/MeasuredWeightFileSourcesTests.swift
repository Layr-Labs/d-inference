import Foundation
import MLX
import Testing
@testable import DarkbloomClusterRuntime

// A loader that opens weight files by path (the Qwen speculative head) reads only files measured against the
// verified manifest, and only the bytes that measurement saw. CPU fixture, no model.

@Suite("By-path weight loads read the measured files (CPU fixture)", .serialized)
struct MeasuredWeightFileSourcesTests {
    private static func withFixture(_ body: (URL, URL, CheckpointManifest.Entry) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("measured-weight-files-" + UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        // Three chunks of tensor bytes, so the middle one is read and checked directly.
        let url = root.appendingPathComponent("head.safetensors")
        try MLX.save(arrays: ["w": MLXArray(Int32(0) ..< Int32(786_432))], url: url)
        let other = root.appendingPathComponent("other.safetensors")
        try MLX.save(arrays: ["v": MLXArray(Int32(0) ..< 8)], url: other)
        let data = try Data(contentsOf: url)
        try body(url, other, .init(path: "head.safetensors", sha256: sha256(data), size_bytes: data.count))
    }

    private static func load(_ url: URL) throws -> MLXArray {
        try withError {
            let array = try #require(try loadArrays(url: url)["w"])
            eval(array)
            return array
        }
    }

    @Test func loadsReadOnlyMeasuredBytes() throws {
        try Device.withDefaultDevice(.cpu) {
            try Self.withFixture { url, other, entry in
                let expected = MLXArray(Int32(0) ..< Int32(786_432))
                let directory = url.deletingLastPathComponent()
                try MeasuredWeightFileSources.serving(directory: directory, entries: [entry]) {
                    let loaded = try Self.load(url)
                    #expect(loaded.arrayEqual(expected).item(Bool.self))
                    // A file the manifest entries do not name is not read.
                    #expect(throws: ProbeError.self) { _ = try loadArrays(url: other) }
                }

                // Changed in place after it was measured: the load refuses the changed chunk.
                try MeasuredWeightFileSources.serving(directory: directory, entries: [entry]) {
                    let handle = try FileHandle(forUpdating: url)
                    try handle.seek(toOffset: UInt64(entry.size_bytes / 2))
                    try handle.write(contentsOf: Data([0x5a]))
                    try handle.close()
                    #expect(throws: (any Error).self) { _ = try Self.load(url) }
                }

                // A file that is no longer its manifest entry is refused before anything loads.
                var ran = false
                do {
                    try MeasuredWeightFileSources.serving(directory: directory, entries: [entry]) { ran = true }
                    Issue.record("a file that is not its manifest entry was served")
                } catch is ProbeError {}
                #expect(!ran)
                // Outside a load the file is read as it is.
                let changed = try Self.load(url)
                #expect(!changed.arrayEqual(expected).item(Bool.self))
            }
        }
    }
}
