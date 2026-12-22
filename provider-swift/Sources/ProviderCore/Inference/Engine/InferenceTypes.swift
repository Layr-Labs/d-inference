// Copyright © 2026 Eigen Labs.
//
// Shared inference value types (extracted from the deleted
// `BatchSchedulerTypes.swift` when the legacy engine was removed —
// v0.7.5 one-engine).
//
// `GenerationEvent` is the stream vocabulary between the v2 bridge and
// everything downstream (tool-call parsing, SSE framing, error→status
// mapping, billing extraction). `TokenizerHandle` is the type-erased
// tokenizer reference every slot carries. `ModelArchitecture` is the
// config.json parse consumed by `KVEstimation` (the pre-load estimate)
// and `SlotSizingSnapshot` (context window / fallback rate).

import Foundation
import ProviderCoreFoundation
import MLXLMCommon

/// Events emitted for a single inference request.
public enum GenerationEvent: Sendable {
    case chunk(String)
    case logprobs([SSETokenLogprob])
    /// Terminal usage. `finishReason` is the OpenAI wire value ("stop",
    /// "length") when the engine reported one; nil maps to "stop"
    /// downstream. Threaded end-to-end (`CBv2FinishReason.length`) so a
    /// max_tokens truncation reaches clients as `finish_reason: "length"`
    /// instead of being flattened to "stop".
    case info(
        promptTokens: Int, completionTokens: Int, tokensPerSecond: Double,
        finishReason: String?)
    /// Legacy string-only error terminal (engine faults, teardown sentinel,
    /// capacity markers). Carries no machine-readable cause or usage.
    case error(String)
    /// Typed platform/engine terminal (a CBv2 monotonic deadline lease or the
    /// step watchdog), carrying the machine-readable cause AND the
    /// engine-reconciled usage generated before it fired — so a policy
    /// deadline is no longer flattened into an indistinguishable string error
    /// with zero usage. `cause` is already the wire vocabulary; the bridge
    /// only ever produces the six engine lease/watchdog causes (any other
    /// CBv2 cause, e.g. the legacy-timeout kill-switch, stays a `.error`).
    /// Reasoning tokens are always 0 here (the engine does not classify
    /// reasoning); the provider fills that in on the success path only.
    case terminal(
        cause: InferenceTerminalCause, message: String,
        promptTokens: Int, completionTokens: Int)
}

/// Model-architecture fields read from `config.json`, used by
/// `KVEstimation.computeKVBytesPerToken` to size the pre-load estimate.
/// All values are post-clamp; see `KVEstimation.parseModelArchitecture`.
public struct ModelArchitecture: Sendable {
    let numLayers: Int?
    let kvHeads: Int?
    let headDim: Int?
    let numKvSharedLayers: Int
    let globalHeadDim: Int?
    let numGlobalKvHeads: Int?
    let slidingWindowPattern: Int?
    let layerTypes: [String]?
    let maxContextLength: Int?
    /// MoE: total routed experts (`num_local_experts`). nil ⇒ dense model.
    let numLocalExperts: Int?
    /// MoE: experts activated per token (`num_experts_per_tok`). nil ⇒ dense.
    let numExpertsPerTok: Int?
    /// Transformer residual width (`hidden_size`).
    let hiddenSize: Int?
    /// MLP / per-expert inner width (`intermediate_size`).
    let intermediateSize: Int?

    init(
        numLayers: Int?,
        kvHeads: Int?,
        headDim: Int?,
        numKvSharedLayers: Int,
        globalHeadDim: Int?,
        numGlobalKvHeads: Int?,
        slidingWindowPattern: Int?,
        layerTypes: [String]?,
        maxContextLength: Int?,
        numLocalExperts: Int? = nil,
        numExpertsPerTok: Int? = nil,
        hiddenSize: Int? = nil,
        intermediateSize: Int? = nil
    ) {
        self.numLayers = numLayers
        self.kvHeads = kvHeads
        self.headDim = headDim
        self.numKvSharedLayers = numKvSharedLayers
        self.globalHeadDim = globalHeadDim
        self.numGlobalKvHeads = numGlobalKvHeads
        self.slidingWindowPattern = slidingWindowPattern
        self.layerTypes = layerTypes
        self.maxContextLength = maxContextLength
        self.numLocalExperts = numLocalExperts
        self.numExpertsPerTok = numExpertsPerTok
        self.hiddenSize = hiddenSize
        self.intermediateSize = intermediateSize
    }

    static let empty = ModelArchitecture(
        numLayers: nil,
        kvHeads: nil,
        headDim: nil,
        numKvSharedLayers: 0,
        globalHeadDim: nil,
        numGlobalKvHeads: nil,
        slidingWindowPattern: nil,
        layerTypes: nil,
        maxContextLength: nil
    )
}

/// Type-erased wrapper around the loaded model's tokenizer.
///
/// Wraps the tokenizer in a class so holders can keep an `Optional`
/// reference without copying the underlying tokenizer state every load.
public final class TokenizerHandle: @unchecked Sendable {
    public let inner: any MLXLMCommon.Tokenizer
    let toolConstraintContractVerified: Bool
    /// SHA-256 (lowercase hex) of each model artifact this tokenizer was
    /// built from, by file name (`VerifiedModelArtifacts.fileDigests`): the
    /// tokenizer, its configuration, the chat template and the model
    /// configuration that the load captured. Empty for a tokenizer built
    /// without captured artifacts. The attestation challenge reports them as
    /// the loaded model's `model_artifact_hashes` (`ModelArtifactProtocol`).
    public let artifactHashes: [String: String]
    private let toolConstraintLock = NSLock()
    private var gemmaVocabularies: [[Int]: GemmaTokenVocabulary] = [:]
    private var qwen4FramingVocabularies: [[Int]: Qwen4ToolFramingVocabulary] = [:]

    public init(
        _ inner: any MLXLMCommon.Tokenizer,
        toolConstraintContractVerified: Bool = false,
        artifactHashes: [String: String] = [:]
    ) {
        self.inner = inner
        self.toolConstraintContractVerified = toolConstraintContractVerified
        self.artifactHashes = artifactHashes
    }

    /// The handle a served model's requests use: its tokenizer, and whether
    /// the artifact's chat template is the pinned Gemma tool-constraint
    /// contract. Single-Mac slots (`ProviderModelContainer`) and cluster
    /// pairs (local API and coordinator path) build it the same way, so
    /// `tool_choice` takes the same path on both.
    static func serving(
        _ inner: any MLXLMCommon.Tokenizer, modelType: String?, modelDirectory: URL,
        verifiedArtifacts: VerifiedModelArtifacts? = nil
    ) -> TokenizerHandle {
        let verified = if let verifiedArtifacts {
            Gemma4ToolConstraintContract.isVerified(
                modelType: modelType, chatTemplateBytes: try? verifiedArtifacts.bytes(for: "chat_template.jinja"))
        } else {
            Gemma4ToolConstraintContract.isVerified(modelType: modelType, modelDirectory: modelDirectory)
        }
        return TokenizerHandle(inner, toolConstraintContractVerified: verified,
                               artifactHashes: verifiedArtifacts?.fileDigests ?? [:])
    }

    /// A cluster pair's handle: `serving`, over the tokenizer a single-Mac
    /// slot of the model renders with. For GLM-5.3-Flash that is the
    /// thinking-off tokenizer the single-Mac load installs
    /// (`GLM5NextManagedLoad`), so `reasoning.enabled: false` and effort
    /// `none` close the think block on the pair as they do on one Mac.
    static func pairServing(
        _ inner: any MLXLMCommon.Tokenizer, modelType: String?, modelDirectory: URL,
        verifiedArtifacts: VerifiedModelArtifacts? = nil
    ) throws -> TokenizerHandle {
        let rendering: any MLXLMCommon.Tokenizer = GLM5NextPromptPolicy.applies(modelType: modelType)
            ? try GLM5NextThinkingTokenizer(base: inner) : inner
        return serving(rendering, modelType: modelType, modelDirectory: modelDirectory,
                       verifiedArtifacts: verifiedArtifacts)
    }

    func gemmaVocabulary(
        stopTokenIDs: Set<Int>
    ) throws -> GemmaTokenVocabulary {
        let key = stopTokenIDs.sorted()
        toolConstraintLock.lock()
        defer { toolConstraintLock.unlock() }
        if let cached = gemmaVocabularies[key] {
            return cached
        }

        let built = try GemmaTokenVocabulary(
            tokenizer: inner, stopTokenIDs: stopTokenIDs)
        gemmaVocabularies[key] = built
        return built
    }

    func qwen4FramingVocabulary(stopTokenIDs: Set<Int>) throws -> Qwen4ToolFramingVocabulary {
        toolConstraintLock.lock(); defer { toolConstraintLock.unlock() }
        let key = stopTokenIDs.sorted()
        if let cached = qwen4FramingVocabularies[key] { return cached }
        let built = try Qwen4ToolFramingVocabulary(tokenizer: inner, stopTokenIDs: stopTokenIDs)
        qwen4FramingVocabularies[key] = built
        return built
    }
}
