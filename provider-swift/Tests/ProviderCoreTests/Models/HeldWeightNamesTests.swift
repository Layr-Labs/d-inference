// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLLM
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// What a read may keep for the load that follows is what the load's own filter lets through.
@Suite struct HeldWeightNamesTests {
    private static let table = "language_model.model.layers.3.ple.ple_embedding.ngram_embedding.shards.0.weight"
    private static let tower = "vision_tower.blocks.0.attn.qkv.weight"
    private static let text = "language_model.model.layers.3.mlp.switch_mlp.up_proj.weight"
    private static let never = [
        "mtp.layers.0.mlp.weight", "language_model.model.layers.3.ple.ple_embedding.layer_multipliers",
    ]

    private struct Folder {
        let url: URL
        init(_ config: [String: Any], index: Bool = true) throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("held-names-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: config).write(to: url.appendingPathComponent("config.json"))
            guard index else { return }
            try JSONSerialization.data(withJSONObject: ["weight_map": ["a": "model-1.safetensors"]])
                .write(to: url.appendingPathComponent("model.safetensors.index.json"))
        }
        func remove() { try? FileManager.default.removeItem(at: url) }
    }

    private static var moe: [String: Any] {
        ["model_type": "qwen4_moe", "text_config": ["model_type": "qwen4_moe_text"]]
    }

    @Test(arguments: [Qwen4ExpPLEResidencyMode.memory, .ssd])
    func tablesThatStayOnDiskAreNotKept(mode: Qwen4ExpPLEResidencyMode) throws {
        let folder = try Folder(Self.moe)
        defer { folder.remove() }
        let taken = try #require(Qwen4ExpPLEResidency.$requestedMode.withValue(mode) {
            HeldWeightNames.taken(byLoadOf: nil, in: folder.url)
        })
        let load = Qwen4ExpCheckpointLoad.filter(mmapPLE: mode == .ssd, keepVisionTower: false)
        for name in [Self.table, Self.tower, Self.text] + Self.never {
            #expect(taken("model-1.safetensors", name) == load(name), "\(name)")
        }
        #expect(taken("model-1.safetensors", Self.table) == (mode == .memory))
        #expect(taken("model-1.safetensors", Self.text))
        #expect(!Self.never.contains { taken("model-1.safetensors", $0) })
        #expect(!taken("mtp.safetensors", Self.text), "a file this load doesn't read")
    }

    /// Inkling 2's vision tower lies in the file its load reads, and its
    /// drafter in a file of its own beside it.
    @Test func inklingsTowerAndDrafterAreNotKept() throws {
        let folder = try Folder(["model_type": Inkling2ModelIdentity.modelType])
        defer { folder.remove() }
        let taken = try #require(HeldWeightNames.taken(byLoadOf: nil, in: folder.url))
        for name in ["model.llm.layers.0.attn.q_proj.weight", "model.visuals.weight", "lm_head.weight"] {
            #expect(taken("model-1.safetensors", name), "\(name)")
            #expect(!taken("mtp.safetensors", name), "a file this load doesn't read")
        }
        #expect(!taken("model-1.safetensors", "model.visual.blocks.0.attn.qkv.weight"))
    }

    @Test func nothingIsKeptForALoadNobodyKnowsBeforehand() throws {
        let folders = [try Folder(["model_type": "gemma4"]), try Folder([:]), try Folder(Self.moe, index: false)]
        defer { folders.forEach { $0.remove() } }
        for folder in folders { #expect(HeldWeightNames.taken(byLoadOf: "m", in: folder.url) == nil) }
        folders[0].remove()
        #expect(HeldWeightNames.taken(byLoadOf: "m", in: folders[0].url) == nil, "no folder")
    }
}
