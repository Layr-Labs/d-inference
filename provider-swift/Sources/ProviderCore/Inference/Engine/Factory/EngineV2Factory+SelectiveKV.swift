import Foundation
import MLXLLM
import MLXLMCommon
import MLXVLM

extension EngineV2Factory {
    static let selectiveKVEnvKey = "DARKBLOOM_CBV2_SELECTIVE_KV"

    /// SDK #295 cannot prove that discarded keys stay irrelevant. Only
    /// exercise its full-retention path in a cache-free benchmark.
    static func selectiveKVPolicy(
        model: any LanguageModel, purpose: ConstructionPurpose,
        backend: EngineV2KVBackendSelection, environment: [String: String]
    ) throws -> CBv2SelectiveKVPolicy? {
        guard let raw = environment[selectiveKVEnvKey], raw != "0" else { return nil }
        guard raw == "full", purpose == .benchmark, backend == .contiguous,
            isGemma4(model) || isGPTOSS(model), environment["DARKBLOOM_PREFIX_CACHE"] == "0",
            environment["DARKBLOOM_PREFIX_CACHE_MEMORY"] == "0" else {
            throw CBv2KVError.backendIneligible(reason: "Selective KV requires a full-retention, cache-off contiguous Gemma 4 or GPT-OSS benchmark")
        }
        return .init(olderHistoryFraction: 1)
    }
}
