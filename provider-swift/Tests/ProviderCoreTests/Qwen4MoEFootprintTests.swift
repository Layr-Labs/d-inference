// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLLM
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B's memory quote in both n-gram residencies, on a sparse
/// stand-in with the published layout (mlx-community/Qwen4-35B-A3B-oQ4e-mtp
/// @ 1818a053): seven shards of the published sizes (35,215,477,491 bytes)
/// whose first three hold the 128-part n-gram table (12,800,286,720 bytes:
/// 160,003,584 rows of 64 packed bytes, 8 scale and 8 bias bytes). Memory
/// mode (the default) quotes every weight with the ordinary allowance and no
/// offload credit; SSD mode quotes the 22,415,190,771 resident bytes plus the
/// native loader's transient (largest shard + 1 GiB).
@Suite("Qwen4-35B-A3B memory quote")
struct Qwen4MoEFootprintTests {
    static let shardSizes: [UInt64] = [
        5_000_135_784, 5_000_135_846, 5_014_005_763, 5_101_663_561, 5_133_842_457, 5_133_842_480, 4_831_851_600,
    ]
    static let totalBytes: UInt64 = 35_215_477_491
    static let ngramBytes: UInt64 = 12_800_286_720
    static let rowsPerPart = 1_250_028

    @Test func publishedLayoutArithmetic() {
        #expect(Self.shardSizes.reduce(0, +) == Self.totalBytes)
        #expect(UInt64(Self.rowsPerPart) * 128 * (64 + 8 + 8) == Self.ngramBytes)
        #expect(Self.totalBytes - Self.ngramBytes == 22_415_190_771)
    }

    @Test func ssdModeExcludesTheTableAndQuotesTheNativeLoad() throws {
        try withCheckpoint { root in
            let excluded = Qwen4ExpMmapFootprint.excludedBytes(
                snapshotDir: root, modelType: "qwen4_moe", offloadEnabled: true)
            #expect(excluded == Self.ngramBytes)
            let estimate = try #require(Qwen4ExpLoadFootprint.estimate(
                snapshotDir: root, modelType: "qwen4_moe", sizeBytes: Self.totalBytes,
                offloadedBytes: excluded, offloadEnabled: true))
            #expect(estimate.residentBytes == 22_415_190_771)
            #expect(estimate.transientBytes == 5_133_842_480 + (1 << 30))
            let gib = Double(estimate.totalBytes) / 1_073_741_824
            #expect(gib > 26.6 && gib < 26.7, "\(gib)")
        }
    }

    @Test func memoryModeQuotesEveryWeightWithoutOffloadCredit() throws {
        try withCheckpoint { root in
            #expect(Qwen4ExpMmapFootprint.excludedBytes(
                snapshotDir: root, modelType: "qwen4_moe", offloadEnabled: false) == 0)
            #expect(Qwen4ExpLoadFootprint.estimate(
                snapshotDir: root, modelType: "qwen4_moe", sizeBytes: Self.totalBytes,
                offloadedBytes: 0, offloadEnabled: false) == nil)
        }
    }

    /// With the switch unset the scanner quotes the SDK's per-type default:
    /// `qwen4_moe` resident (no `ssd_offloaded_weight_bytes`, no native
    /// transient, disk x 1.2), `qwen4_exp` on SSD.
    @Test(.enabled(if: ProcessInfo.processInfo.environment[Qwen4NgramResidency.environmentKey] == nil))
    func scannerQuotesTheDefaultResidency() throws {
        #expect(!Qwen4ExpPLEResidency.useMmap(forModelType: "qwen4_moe"))
        #expect(Qwen4ExpPLEResidency.useMmap(forModelType: "qwen4_exp"))
        try withCheckpoint { root in
            #expect(Qwen4ExpMmapFootprint.excludedBytes(snapshotDir: root, modelType: "qwen4_moe") == 0)
            let info = try #require(ModelScanner.parseModelInfo(
                snapshotDir: root, modelName: Qwen4ModelIdentity.qwen4MoEArtifactModelID))
            #expect(info.modelType == "qwen4_moe")
            #expect(info.sizeBytes == Self.totalBytes)
            #expect(info.ssdOffloadedWeightBytes == nil)
            #expect(info.nativeLoadTransientBytes == nil)
            let expected = Double(Self.totalBytes) / 1_073_741_824 * 1.2
            #expect(abs(info.estimatedMemoryGb - expected) < 0.000_001)
            #expect(info.isVision == true)
        }
    }

    /// A snapshot without the compat tokenizer and template is not offered.
    @Test func scannerSkipsASnapshotWithoutCompatFiles() throws {
        for missing in Qwen4CompatTokenizer.requiredFiles {
            try withCheckpoint { root in
                try FileManager.default.removeItem(at: root.appendingPathComponent(missing))
                #expect(ModelScanner.parseModelInfo(
                    snapshotDir: root, modelName: Qwen4ModelIdentity.qwen4MoEArtifactModelID) == nil, "\(missing)")
            }
        }
    }

    /// Sparse shards of the published sizes: n-gram parts 0-42, 43-85 and
    /// 86-127 in the first three, one small compute tensor in each.
    private func withCheckpoint(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwen4-moe-footprint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var weightMap: [String: String] = [:]
        let parts: [Range<Int>] = [0 ..< 43, 43 ..< 86, 86 ..< 128]
        for (index, size) in Self.shardSizes.enumerated() {
            let name = String(format: "model-%05d-of-00007.safetensors", index + 1)
            var tensors: [String: Any] = [:]
            var offset = 0
            func add(_ key: String, _ dtype: String, _ shape: [Int], _ width: Int) {
                let bytes = shape.reduce(width, *)
                tensors[key] = ["dtype": dtype, "shape": shape, "data_offsets": [offset, offset + bytes]]
                weightMap[key] = name
                offset += bytes
            }
            if index < parts.count {
                for part in parts[index] {
                    let prefix = "language_model.model.layers.1.ple.ple_embedding.ngram_embedding.shards.\(part)"
                    add("\(prefix).weight", "U32", [Self.rowsPerPart, 16], 4)
                    add("\(prefix).scales", "BF16", [Self.rowsPerPart, 4], 2)
                    add("\(prefix).biases", "BF16", [Self.rowsPerPart, 4], 2)
                }
            }
            add("language_model.model.layers.\(index).input_layernorm.weight", "BF16", [2048], 2)
            let header = try JSONSerialization.data(withJSONObject: tensors)
            var length = UInt64(header.count).littleEndian
            var prefix = withUnsafeBytes(of: &length) { Data($0) }
            prefix.append(header)
            let url = root.appendingPathComponent(name)
            try prefix.write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: size)
            try handle.close()
        }
        try JSONSerialization.data(withJSONObject: [
            "metadata": ["total_size": Self.totalBytes], "weight_map": weightMap,
        ]).write(to: root.appendingPathComponent("model.safetensors.index.json"))
        try JSONSerialization.data(withJSONObject: Qwen4MoETemplateParityTests.mediaConfiguration())
            .write(to: root.appendingPathComponent("config.json"))
        try Data(#"{"version":"1.0","model":{"type":"BPE"}}"#.utf8)
            .write(to: root.appendingPathComponent("tokenizer.json"))
        try Data("{{ messages }}".utf8).write(to: root.appendingPathComponent("chat_template.jinja"))
        try body(root)
    }
}
