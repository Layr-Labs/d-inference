// Copyright © 2026 Eigen Labs.
//
// SDK-L1 (`CollectedLogprobs`, `DARKBLOOM_COLLECTED_LOGPROBS_AS_STREAMED`): a
// collected chat completion keeps only the logprob entries a stream of the
// same output carries, so it drops the final end token's entry and those of
// reasoning that ends the output. The SDK applies it to every model, process
// wide; the local API scopes it to Qwen4-35B-A3B.

import Foundation

/// The models whose collected chat completions on the local API (single Mac
/// and cluster) take SDK-L1: Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`),
/// the types F-b's `request_exceeds_node` covers. Flash-Next (`qwen4_exp`)
/// and every other model keep every captured entry, the end token's included,
/// as before SDK-L1. The switch still turns it off for Qwen4-35B-A3B.
enum CollectedLogprobsScope {
    static let modelTypes = EngineV2Factory.qwen4DecodeStepsDefaultModelTypes

    static func applies(toModelType modelType: String?) -> Bool {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return modelTypes.contains(type)
    }
}
