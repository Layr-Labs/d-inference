// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLLM
import MLXLMCommon
import MLXVLM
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

    /// Inkling 2's picture tower lies in the file its load reads, and the load
    /// reads it when it builds the model with the tower: as published, and not
    /// for a text-only configuration. Its drafter has a file of its own.
    @Test(arguments: ["as published", "text only", "no tower"])
    func inklingsTowerIsKeptWhenItsLoadReadsIt(which: String) throws {
        var config = try Inkling2PromptContractTests.configuration()
        if which == "text only" { config["language_model_only"] = true }
        if which == "no tower" { config["vision_config"] = nil }
        let folder = try Folder(config)
        defer { folder.remove() }
        let id = Inkling2ModelIdentity.upstreamModelID
        try Data(count: 40).write(to: folder.url.appendingPathComponent("model-1.safetensors"))
        let taken = try #require(
            HeldWeightNames.taken(byLoadOf: id, in: folder.url, known: Self.known, environment: Self.byParts))
        for name in ["model.llm.layers.0.attn.q_proj.weight", "model.visuals.weight", "lm_head.weight"] {
            #expect(taken("model-1.safetensors", name), "\(name)")
            #expect(!taken("mtp.safetensors", name), "a file this load doesn't read")
        }
        // The model that load builds says itself what it leaves out. Nothing
        // evaluates its parameters here.
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let built = try JSONDecoder().decode(
            Inkling2VLMConfiguration.self, from: JSONSerialization.data(withJSONObject: config))
        let buildsVLM = ModelContainerLoading.factorySelection(for: config, modelID: id) == .vision
        let model: any BaseLanguageModel = buildsVLM ? Inkling2VLM(built) : Inkling2Model(built.model)
        let tower = "model.visual.blocks.0.attn.qkv.weight"
        #expect(taken("model-1.safetensors", tower) == !model.excludedCheckpointNamespaces.contains("model.visual"))
        #expect(taken("model-1.safetensors", tower) == (which == "as published"))
    }

    private static let byParts = [KnownWeightFiles.environmentKey: "1"]
    /// A file of 40 bytes; which ones doesn't matter here.
    private static let known = KnownWeightFiles([
        .init(sha256: String(repeating: "a", count: 64), byteCount: 40, chunkSize: 8,
              partSum: String(repeating: "b", count: 64)),
    ])

    /// Its weights are kept only where its file is checked by its parts.
    @Test(arguments: [
        ("by its parts", "1", 40, true), ("switched off", "0", 40, false), ("not set", nil, 40, false),
        ("another file", "1", 41, false), ("no file", "1", nil, false),
    ] as [(String, String?, Int?, Bool)])
    func inklingsWeightsAreKeptOnlyWithTheCheckByParts(what: String, value: String?, bytes: Int?, isKept: Bool) throws {
        let folder = try Folder(try Inkling2PromptContractTests.configuration())
        defer { folder.remove() }
        if let bytes { try Data(count: bytes).write(to: folder.url.appendingPathComponent("model-1.safetensors")) }
        let taken = HeldWeightNames.taken(
            byLoadOf: Inkling2ModelIdentity.upstreamModelID, in: folder.url, known: Self.known,
            environment: value.map { [KnownWeightFiles.environmentKey: $0] } ?? [:])
        #expect((taken != nil) == isKept, "\(what)")
    }

    /// Qwen4's don't need that check: its files are many and none is listed.
    @Test func qwen4sWeightsAreKeptWithoutIt() throws {
        let folder = try Folder(Self.moe)
        defer { folder.remove() }
        #expect(HeldWeightNames.taken(byLoadOf: nil, in: folder.url, environment: [:]) != nil)
    }

    @Test func nothingIsKeptForALoadNobodyKnowsBeforehand() throws {
        let folders = [try Folder(["model_type": "gemma4"]), try Folder([:]), try Folder(Self.moe, index: false)]
        defer { folders.forEach { $0.remove() } }
        for folder in folders { #expect(HeldWeightNames.taken(byLoadOf: "m", in: folder.url) == nil) }
        folders[0].remove()
        #expect(HeldWeightNames.taken(byLoadOf: "m", in: folders[0].url) == nil, "no folder")
    }
}
