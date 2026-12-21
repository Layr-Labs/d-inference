// Copyright © 2026 Eigen Labs.

import MLXLMCommon

extension EngineV2Bridge {
    /// Announces a prompt that is being rendered and tokenized for this
    /// bridge's engine (`EngineV2.beginPromptPreparation()`), so an idle engine
    /// holds a lone first prompt step until it is queued
    /// (`DARKBLOOM_CBV2_PREP_HOLD_MAX_MS`). Nil for a distributed pair or a
    /// non-`EngineV2` engine.
    func beginPromptPreparation() -> CBv2PromptPreparation? {
        guard !servesDistributedPair else { return nil }
        return (ownedEngine as? EngineV2)?.beginPromptPreparation()
    }
}
