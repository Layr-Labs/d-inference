import MLX
import MLXNN
import Testing
@testable import DarkbloomClusterRuntime

/// A loaded rank's token tables against the vocabulary its admission bounds
/// ids by. Shapes only: no tensor is evaluated.
@Suite("Layer stage token tables")
struct LayerStageTokenTablesTests {
    private final class Stage: Module {
        @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
        @ModuleInfo(key: "lm_head") var head: Linear
        @ModuleInfo(key: "position_embedding") var positions: Embedding
        init(embedding: Embedding, headRows: Int) {
            _embedTokens.wrappedValue = embedding
            _head.wrappedValue = Linear(4, headRows, bias: false)
            _positions.wrappedValue = Embedding(embeddingCount: 2, dimensions: 4)
        }
    }

    private final class Wrapper: Module {
        @ModuleInfo(key: "language_model") var languageModel: Stage
        init(_ stage: Stage) { _languageModel.wrappedValue = stage }
    }

    private static func stage(rows: Int, headRows: Int) -> Wrapper {
        Wrapper(Stage(embedding: Embedding(embeddingCount: rows, dimensions: 4), headRows: headRows))
    }

    @Test func tablesThatCoverTheVocabularyPass() throws {
        // A table with padding rows and a tensor-parallel head slice both fit.
        try LayerStageTokenTables.require(model: Self.stage(rows: 40, headRows: 32), vocabularySize: 32, rank: 0)
        try LayerStageTokenTables.require(model: Self.stage(rows: 32, headRows: 16), vocabularySize: 32, rank: 1)
    }

    @Test func anEmbeddingShortOfTheVocabularyIsRefused() {
        #expect(throws: ProbeError.self) {
            try LayerStageTokenTables.require(model: Self.stage(rows: 31, headRows: 32), vocabularySize: 32, rank: 0)
        }
        #expect(throws: ProbeError.self) {
            try LayerStageTokenTables.require(embeddings: [Embedding(embeddingCount: 31, dimensions: 4)], heads: [],
                                              vocabularySize: 32, rank: 1)
        }
    }

    @Test func aHeadWiderThanTheVocabularyIsRefused() {
        #expect(throws: ProbeError.self) {
            try LayerStageTokenTables.require(model: Self.stage(rows: 32, headRows: 33), vocabularySize: 32, rank: 1)
        }
    }

    @Test func nemotronsEmbeddingIsCheckedToo() {
        final class Backbone: Module {
            @ModuleInfo(key: "embeddings") var embeddings: Embedding
            init(rows: Int) { _embeddings.wrappedValue = Embedding(embeddingCount: rows, dimensions: 4) }
        }
        final class Nemotron: Module {
            @ModuleInfo(key: "backbone") var backbone: Backbone
            init(rows: Int) { _backbone.wrappedValue = Backbone(rows: rows) }
        }
        #expect(throws: Never.self) {
            try LayerStageTokenTables.require(model: Nemotron(rows: 32), vocabularySize: 32, rank: 0)
        }
        #expect(throws: ProbeError.self) {
            try LayerStageTokenTables.require(model: Nemotron(rows: 31), vocabularySize: 32, rank: 0)
        }
    }

    @Test func aStageWithNoTokenEmbeddingIsRefused() {
        #expect(throws: ProbeError.self) {
            try LayerStageTokenTables.require(model: Linear(4, 4), vocabularySize: 32, rank: 0)
        }
    }

    @Test func aPlaceholderAnotherRankHoldsTheTableForIsSkipped() throws {
        let stage = Wrapper(Stage(embedding: QwenStageResidualEmbedding(hiddenSize: 4, dtype: .float32), headRows: 32))
        try LayerStageTokenTables.require(model: stage, vocabularySize: 32, rank: 1)
    }
}
