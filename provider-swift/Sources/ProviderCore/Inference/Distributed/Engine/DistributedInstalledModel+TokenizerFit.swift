import Foundation
import MLXLMCommon

// Kept out of `Installed/`, which the focused cluster runners compile without the engine.
extension DistributedInstalledModel {
    /// Refuses a pinned tokenizer, or a config file beside it, that assigns an id at or past
    /// `vocabularySize`: the bound each rank's worker admits ids by and holds its token tables
    /// to (`LayerStageTokenTables`). The ids are those `tokenizer` was built from.
    static func requireTokenizerFits(_ tokenizer: any MLXLMCommon.Tokenizer, vocabularySize: Int) throws {
        guard let stated = (tokenizer as? any EngineV2AssignedTokenIDs)?.assignedTokenIDs else {
            throw ClusterConfigurationError.invalid("Pinned tokenizer does not state its token ids")
        }
        do {
            _ = try EngineV2TokenIDBounds.validate(
                tokenizerIDs: stated.get(),
                tables: CBv2TokenTables(directRowCounts: [vocabularySize], logitsWidth: vocabularySize))
        } catch let refusal as EngineV2TokenIDBounds.Refusal {
            throw ClusterConfigurationError.invalid("Pinned tokenizer does not fit the vocabulary: \(refusal)")
        }
    }
}
