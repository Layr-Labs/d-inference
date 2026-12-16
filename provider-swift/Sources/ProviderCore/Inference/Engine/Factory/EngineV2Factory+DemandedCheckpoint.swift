// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLLM
import MLXLMCommon

extension EngineV2Factory {
  /// Verified aggregate of the canonical Lightning artifact qualified with
  /// active MTP. A replacement build requires its own numerical/cost evidence.
  static let qualifiedNemotron35ShortCheckpointAggregateHash =
    "be622ff6ae88533eb31ce984ddc95e5edc3bc52de1767536f2058151383d891a"

  /// Opt-in gates (default OFF pending M5 GPU numerical/cost qualification on
  /// `Qwen35MoEModel`, whose `SwitchGLU` grouped-expert prefill depends on
  /// chunk width):
  /// - `qwen35MoEDemandedShortCheckpointKey`: enables `demandedShortCheckpointMinimumTokens`
  ///   so solo 1,025–2,047 token prompts with coordinator repeat demand capture
  ///   an exact 256-aligned interior checkpoint instead of running in one
  ///   terminal 2,048-token stripe.
  /// - `qwen35MoEDemandedLatestCheckpointKey`: enables `demandedLatestCheckpointMinimumTokens`
  ///   so solo prompts also capture at the deepest 256-aligned boundary at least
  ///   64 tokens below prompt end, eliminating up to 2,047 tokens of tail loss.
  static let qwen35MoEDemandedShortCheckpointKey = "DARKBLOOM_QWEN36_DEMANDED_SHORT_CHECKPOINT"
  static let qwen35MoEDemandedLatestCheckpointKey = "DARKBLOOM_QWEN36_DEMANDED_LATEST_CHECKPOINT"

  private static let demandedCheckpointOnWords: Set<String> = ["1", "true", "yes", "on"]

  /// Safety bounds for `Qwen35MoEModel` demanded checkpoints (caller already
  /// required `.paged` backend and `pagedLayout` / `nativeQuantizedPagedLayout`):
  /// explicit opt-in, unchanged ≥1,024-token floor aligned to `PrefixCachePolicy.blockSize`
  /// (256 tokens, matching SDK `CBv2SchedulerConfig.demandedBoundaryAlignment`),
  /// and non-empty recurrent state.
  static func qualifiedQwen35MoEDemandedCheckpointMinimumTokens(
    model: any LanguageModel, store: SSDHybridCheckpointStore,
    environmentKey: String, environment: [String: String]
  ) -> Int? {
    guard let moe = model as? Qwen35MoEModel,
      let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased(),
      demandedCheckpointOnWords.contains(raw),
      store.config.minEffectiveTokens >= 1_024,
      store.config.minEffectiveTokens.isMultiple(of: PrefixCachePolicy.blockSize),
      !moe.cbv2RecurrentStateSpec.layers.isEmpty
    else { return nil }
    return store.config.minEffectiveTokens
  }

  /// Serving qualifies dense Qwen and measured canonical Lightning/Bonsai
  /// artifacts on their paged store, plus opt-in `Qwen35MoEModel`
  /// (`qwen35MoEDemandedShortCheckpointKey`). The benchmark SPI can measure
  /// another recurrent candidate. Historical/native layouts retain their frontier.
  static func demandedShortCheckpointMinimumTokens(
    model: any LanguageModel, backend: EngineV2KVBackendKind,
    store: (any CBv2CompletePrefixCache)?,
    constructionPurpose: ConstructionPurpose = .serving,
    checkpointPartition: EngineV2BenchmarkCheckpointPartition = .production,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> Int? {
    guard backend == .paged, let store = store as? SSDHybridCheckpointStore,
            store.config.backendLayout == CBv2CompleteCheckpointManifest.pagedLayout
                || store.config.backendLayout == CBv2CompleteCheckpointManifest.nativeQuantizedPagedLayout
    else { return nil }
    if model is Qwen35Model, !(model is Qwen35MoEModel) {
      return store.config.minEffectiveTokens
    }
    if let minimum = qualifiedQwen35MoEDemandedCheckpointMinimumTokens(
      model: model, store: store,
      environmentKey: qwen35MoEDemandedShortCheckpointKey, environment: environment)
    {
      return minimum
    }
    if let lightning = model as? NemotronH35Model,
      store.config.modelId == EngineV2SupportedModels.nemotron35LightningRegistryModelID,
      store.identity.modelAggregateHash == qualifiedNemotron35ShortCheckpointAggregateHash,
      store.config.minEffectiveTokens >= 1_024,
      !lightning.cbv2RecurrentStateSpec.layers.isEmpty
    {
      return store.config.minEffectiveTokens
    }
    if let minimum = qualifiedBonsaiShortCheckpointMinimumTokens(model: model, store: store) {
      return minimum
    }
    let recurrent = model as? any CBv2RecurrentLanguageModelForwardable
    return benchmarkRecurrentShortCheckpointMinimumTokens(
      constructionPurpose: constructionPurpose, checkpointPartition: checkpointPartition,
      backend: backend, backendLayout: store.config.backendLayout,
      minimumTokens: store.config.minEffectiveTokens,
      hasRecurrentState: recurrent?.cbv2RecurrentStateSpec.layers.isEmpty == false)
  }

  /// GLM captures at aligned prefill range ends, but its prefill chunk and
  /// decode rows share one step budget, so beside other requests no range end
  /// lands on the grid. Its protected engine with the GLM complete store ends
  /// demanded ranges on the store's boundaries instead (SDK
  /// `CBv2SchedulerConfig.demandedCaptureBoundaryMinimumTokens`).
  static func demandedCaptureBoundaryMinimumTokens(
    model: any LanguageModel, store: (any CBv2CompletePrefixCache)?
  ) -> Int? {
    guard model is GLM5NextProtectedModel, let store = store as? SSDHybridCheckpointStore,
      CBv2CompleteCheckpointManifest.isGLM5NextLayout(store.config.backendLayout)
    else { return nil }
    return store.config.minEffectiveTokens
  }

  /// Opt-in `1`, `true`, `yes` or `on` (trimmed, any case) turns the
  /// near-prompt-end demanded cut on for Qwen4-35B-A3B (`qwen4_moe`,
  /// `qwen4_moe_text`). Off unless set: the cut changes the prompt's first/final
  /// prefill partition from the fixed 4,096 grid, and Qwen4 MoE output depends on
  /// its partition, so serving it requires cold-vs-warm token parity
  /// qualification with and without MTP first.
  static let qwen4NearEndCheckpointKey = "DARKBLOOM_QWEN4_NEAR_END_CHECKPOINT"

  static func qwen4NearEndCheckpointEnabled(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> Bool {
    guard let raw = environment[qwen4NearEndCheckpointKey] else { return false }
    return demandedCheckpointOnWords.contains(
      raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
  }

  /// Dense Qwen's deepest boundary is otherwise the last full stripe or chunk
  /// end, up to 4,095 tokens below the prompt end that the next turn of a
  /// growing conversation extends. Its restore is exact under any prefill
  /// partition, so with its paged complete store a range also ends just below
  /// the prompt end (SDK `CBv2SchedulerConfig.demandedLatestCheckpointMinimumTokens`).
  /// `Qwen35MoEModel` opts in through `qwen35MoEDemandedLatestCheckpointKey`
  /// (default OFF until M5 GPU qualification verifies MoE partition parity/cost),
  /// eliminating up to 2,047 tokens of tail loss on its 2,048-token solo stripe.
  /// GLM's capture-boundary partition is not reused: its cut at the fork
  /// hint would replace the retained stripe end below it, which a shorter
  /// fork restores.
  ///
  /// Qwen4-35B-A3B (`qwen4_moe`/`qwen4_moe_text`, never Flash-Next `qwen4_exp`)
  /// takes the same near-prompt-end cut under its fixed prefill chunk grid only
  /// behind `DARKBLOOM_QWEN4_NEAR_END_CHECKPOINT`: the cut changes the chunk
  /// partition, so it stays off until partition parity is qualified. The lossy
  /// MTP layout (`nativeQuantizedPagedMTPLayout`) is excluded like the other
  /// unqualified layouts. Dense Qwen and the other callers keep their previous
  /// behavior with the switch unset.
  static func demandedLatestCheckpointMinimumTokens(
    model: any LanguageModel, backend: EngineV2KVBackendKind,
    store: (any CBv2CompletePrefixCache)?,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> Int? {
    guard backend == .paged, let store = store as? SSDHybridCheckpointStore,
      store.config.backendLayout == CBv2CompleteCheckpointManifest.pagedLayout
        || store.config.backendLayout == CBv2CompleteCheckpointManifest.nativeQuantizedPagedLayout
    else { return nil }
    if isDenseQwen35(model) || (isQwen4MoE(model) && qwen4NearEndCheckpointEnabled(environment: environment)) {
      return store.config.minEffectiveTokens
    }
    return qualifiedQwen35MoEDemandedCheckpointMinimumTokens(
      model: model, store: store,
      environmentKey: qwen35MoEDemandedLatestCheckpointKey, environment: environment)
  }

  /// Host-only policy shared by the actual assembly and qualification tests.
  /// A benchmark request cannot qualify another backend or lower a floor.
  static func benchmarkRecurrentShortCheckpointMinimumTokens(
    constructionPurpose: ConstructionPurpose,
    checkpointPartition: EngineV2BenchmarkCheckpointPartition,
    backend: EngineV2KVBackendKind, backendLayout: String,
    minimumTokens: Int, hasRecurrentState: Bool
  ) -> Int? {
    guard constructionPurpose == .benchmark,
      checkpointPartition == .demandedRecurrentQualification,
      backend == .paged,
      backendLayout == CBv2CompleteCheckpointManifest.pagedLayout
        || backendLayout == CBv2CompleteCheckpointManifest.nativeQuantizedPagedLayout,
      minimumTokens >= 1_024, hasRecurrentState
    else { return nil }
    return minimumTokens
  }

  /// The longer-prompt extension is available only to this typed benchmark
  /// construction. Serving keeps its qualified short-only partition policy.
  static func benchmarkDemandedCheckpointPartitionIncludesLongPrompts(
    model: any LanguageModel, backend: EngineV2KVBackendKind,
    store: (any CBv2CompletePrefixCache)?,
    constructionPurpose: ConstructionPurpose,
    checkpointPartition: EngineV2BenchmarkCheckpointPartition
  ) -> Bool {
    guard constructionPurpose == .benchmark,
      checkpointPartition == .demandedRecurrentQualification,
      let store = store as? SSDHybridCheckpointStore,
      let recurrent = model as? any CBv2RecurrentLanguageModelForwardable
    else { return false }
    return benchmarkRecurrentShortCheckpointMinimumTokens(
      constructionPurpose: constructionPurpose, checkpointPartition: checkpointPartition,
      backend: backend, backendLayout: store.config.backendLayout,
      minimumTokens: store.config.minEffectiveTokens,
      hasRecurrentState: !recurrent.cbv2RecurrentStateSpec.layers.isEmpty) != nil
  }
}
