import Foundation
import MLXLMCommon

// Kept out of `Installed/`, which the focused cluster runners compile without the engine.
extension DistributedInstalledModel {
    /// Refuses a pinned tokenizer that assigns an id, added tokens included, at or past `vocabularySize`:
    /// the bound each rank's worker admits ids by and holds its token tables to (`LayerStageTokenTables`).
    static func requireTokenizerFits(modelDirectory: URL, vocabularySize: Int) throws {
        do {
            _ = try EngineV2TokenIDBounds.validate(
                tokenizerIDs: EngineV2TokenIDBounds.tokenizerIDs(modelDirectory: modelDirectory),
                tables: CBv2TokenTables(directRowCounts: [vocabularySize], logitsWidth: vocabularySize))
        } catch let refusal as EngineV2TokenIDBounds.Refusal {
            throw ClusterConfigurationError.invalid("Pinned tokenizer does not fit the vocabulary: \(refusal)")
        }
    }
}
