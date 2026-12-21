import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN
import Testing
@testable import ProviderCore

private struct DSparkRangeTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { [0] }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [0] }
}

private struct DSparkRangeProcessor: UserInputProcessor {
    func prepare(input: UserInput) async throws -> LMInput { throw CancellationError() }
}

/// The Inkling 2 DSpark drafter looks up its own `markov_w1` table with the
/// target's sampled token and then with its own drafts. A drafter is served
/// only when that table has a row for every id the target samples and its
/// vocabulary fits inside the target's output; otherwise the target serves
/// alone. The target embeds 64 rows and samples 60 ids.
@Suite("Inkling 2 DSpark token ranges", .serialized)
struct Inkling2DSparkTokenRangeTests {
    static let visits = [1, 5, 8, 10]

    static func textConfiguration(vocabulary: Int, unpadded: Int) -> [String: Any] {
        [
            "model_type": "inkling2_loop_text",
            "hidden_size": 128, "num_hidden_layers": 6, "vocab_size": vocabulary,
            "unpadded_vocab_size": unpadded, "num_attention_heads": 2, "num_key_value_heads": 1,
            "head_dim": 64, "d_rel": 4, "rel_extent": 24, "log_scaling_n_floor": 8,
            "log_scaling_alpha": 0.5, "qk_l2_clip_threshold": 8.0,
            "rel_l2_clip_threshold": 2.0, "local_layer_ids": [0, 2, 4],
            "sconv_kernel_size": 4, "final_logit_softcapping": 30.0,
            "sliding_window_size": 24, "n_layers_per_attn_res_block": 2,
            "n_routed_experts": 8, "num_experts_per_tok": 2, "intermediate_size": 32,
            "loop_config": ["core_start": 2, "core_end": 4, "num_passes": 3, "gate_rank": 8],
        ]
    }

    static func rootConfiguration(vocabulary: Int, unpadded: Int) -> [String: Any] {
        [
            "model_type": "inkling2_loop",
            "text_config": textConfiguration(vocabulary: vocabulary, unpadded: unpadded),
            "mtp_config": [
                "hidden_size": 128, "num_hidden_layers": 3, "num_attention_heads": 2,
                "num_key_value_heads": 1, "head_dim": 64, "intermediate_size": 64,
                "rms_norm_eps": 1e-6, "rope_theta": 1_000_000.0, "local_layer_ids": [0, 2],
                "sliding_window_size": 16, "block_size": 8, "markov_rank": 16,
                "markov_head_type": "rnn_hidden", "target_layer_ids": visits,
            ] as [String: Any],
        ]
    }

    static func target() throws -> Inkling2Model {
        let data = try JSONSerialization.data(
            withJSONObject: rootConfiguration(vocabulary: 64, unpadded: 60))
        let model = Inkling2Model(try JSONDecoder().decode(Inkling2Configuration.self, from: data))
        eval(model)
        return model
    }

    static func drafterModel(rows: Int, vocabulary: Int) throws -> Inkling2DSparkModel {
        let data = try JSONSerialization.data(
            withJSONObject: rootConfiguration(vocabulary: rows, unpadded: vocabulary))
        let model = Inkling2DSparkModel(try Inkling2DSparkConfiguration.parse(rootConfig: data))
        eval(model)
        model.prepareDerivedWeights()
        return model
    }

    /// A checkpoint directory declaring the drafter, with its `mtp.safetensors`.
    static func checkpoint(rows: Int, vocabulary: Int) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("inkling2-dspark-range-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(
            withJSONObject: rootConfiguration(vocabulary: rows, unpadded: vocabulary)
        ).write(to: directory.appendingPathComponent("config.json"))
        try Data(#"{"metadata":{"total_size":2},"weight_map":{"model.llm.embed.weight":"model-00001-of-00001.safetensors"}}"#.utf8)
            .write(to: directory.appendingPathComponent("model.safetensors.index.json"))
        let model = try drafterModel(rows: rows, vocabulary: vocabulary)
        let weights = Dictionary(
            uniqueKeysWithValues: model.parameters().flattened().map { ($0.0, $0.1.asType(.bfloat16)) })
        try save(arrays: weights, url: directory.appendingPathComponent("mtp.safetensors"))
        return directory
    }

    static func prepare(rows: Int, vocabulary: Int, target: Inkling2Model) async throws
        -> EngineV2PreparedModel
    {
        let directory = try checkpoint(rows: rows, vocabulary: vocabulary)
        defer { try? FileManager.default.removeItem(at: directory) }
        let artifact = try SpecDecStore.inspectInlineArtifact(directory: directory).get()
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "test/inkling2-dspark-range"),
            model: target, processor: DSparkRangeProcessor(), tokenizer: DSparkRangeTokenizer()))
        return try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "test/inkling2-dspark-range", isVLM: false, container: container,
            specDecPreparation: SpecDecPreparation(artifact: artifact, status: .candidate(artifact)))
    }

    @Test(
        "an incompatible drafter falls back to the target alone",
        arguments: [(32, 32), (32, 30), (96, 90), (59, 59), (64, 61)])
    func incompatibleDrafterFallsBack(rows: Int, vocabulary: Int) async throws {
        let target = try Self.target()
        let prepared = try await Self.prepare(rows: rows, vocabulary: vocabulary, target: target)
        #expect(prepared.assistant == nil)
        #expect(!prepared.mtpStatus.active)
        #expect(prepared.mtpStatus.reason == .assistantTargetIncompatible)
        #expect(prepared.mtpArtifact == nil)
        #expect(prepared.servingModel as AnyObject === target)
    }

    @Test(
        "a drafter covering the target's ids is served",
        arguments: [(60, 60), (64, 60), (96, 60), (64, 48)])
    func compatibleDrafterIsServed(rows: Int, vocabulary: Int) async throws {
        let target = try Self.target()
        let prepared = try await Self.prepare(rows: rows, vocabulary: vocabulary, target: target)
        let assistant = try #require(prepared.assistant)
        #expect(assistant.drafter is Inkling2DSparkDrafter)
        #expect(prepared.mtpStatus.active)
        #expect(prepared.mtpStatus.reason == nil)
        assistant.release()
    }

    /// The provider's own table check, for a drafter built without the SDK
    /// loader's check.
    @Test("the bound assistant's own tables are checked against the target")
    func boundDrafterTablesAreChecked() throws {
        let target = try Self.target()
        func check(rows: Int, vocabulary: Int) throws {
            let model = try Self.drafterModel(rows: rows, vocabulary: vocabulary)
            let drafter = Inkling2DSparkDrafter(model: model, target: target)
            try ProviderMTPAssistantHandle(owner: drafter, drafter: drafter)
                .requireTokenTables(fitting: target)
        }
        for (rows, vocabulary) in [(60, 60), (64, 60), (96, 60), (64, 48)] {
            do {
                try check(rows: rows, vocabulary: vocabulary)
            } catch {
                Issue.record("rows \(rows), vocabulary \(vocabulary): \(error)")
            }
        }
        for (rows, vocabulary) in [(32, 32), (32, 30), (96, 90), (59, 59), (64, 61)] {
            #expect(throws: ProviderMTPAssistantLoadError.self, "rows \(rows), vocabulary \(vocabulary)") {
                try check(rows: rows, vocabulary: vocabulary)
            }
        }
    }
}
