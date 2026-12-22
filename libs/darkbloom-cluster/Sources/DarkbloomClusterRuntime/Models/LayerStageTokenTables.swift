import Foundation
import MLXNN

/// A placeholder a stage holds for a table another rank owns: no token id reaches it.
protocol LayerStageAbsentTokenTable {}

/// A loaded rank's token embeddings have a row for every id its admission accepts
/// (`profile.vocabularySize`) and no output head is wider, so every sampled id can be
/// embedded at the next step. A tensor-parallel head holds only its slice.
enum LayerStageTokenTables {
    static func require(embeddings: [Embedding], heads: [Linear], vocabularySize: Int, rank: Int) throws {
        for table in embeddings where !(table is LayerStageAbsentTokenTable) && table.weight.dim(0) < vocabularySize {
            throw ProbeError("Rank \(rank) holds a token embedding of \(table.weight.dim(0)) rows"
                + " for a vocabulary of \(vocabularySize)")
        }
        for head in heads where !(head is LayerStageAbsentTokenTable) && head.weight.dim(0) > vocabularySize {
            throw ProbeError("Rank \(rank) holds an output head of \(head.weight.dim(0)) rows"
                + " for a vocabulary of \(vocabularySize)")
        }
    }

    /// The `model` modules named `embed_tokens` (`embeddings` for Nemotron) and `lm_head`, at any
    /// depth. Every stage holds a token embedding, a placeholder at least, so none found refuses.
    static func require(model: Module, vocabularySize: Int, rank: Int) throws {
        let modules = model.namedModules()
        func named(_ names: String...) -> [Module] {
            modules.filter { key, _ in names.contains { key == $0 || key.hasSuffix("." + $0) } }.map(\.1)
        }
        let embeddings = named("embed_tokens", "embeddings").compactMap { $0 as? Embedding }
        guard !embeddings.isEmpty else { throw ProbeError("Rank \(rank) holds no token embedding to check") }
        try require(embeddings: embeddings, heads: named("lm_head").compactMap { $0 as? Linear },
                    vocabularySize: vocabularySize, rank: rank)
    }
}
