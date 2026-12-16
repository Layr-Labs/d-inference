// Copyright © 2026 Eigen Labs.

import MLXLLM
import MLXLMCommon

extension EngineV2Factory {
  /// Verified aggregate of the canonical Lightning artifact qualified with
  /// active MTP. A replacement build requires its own numerical/cost evidence.
  static let qualifiedNemotron35ShortCheckpointAggregateHash =
    "be622ff6ae88533eb31ce984ddc95e5edc3bc52de1767536f2058151383d891a"

  /// Serving qualifies dense Qwen and measured canonical Lightning/Bonsai
  /// artifacts on their paged store. The benchmark SPI can measure another
  /// recurrent candidate. Historical/native layouts retain their frontier.
  static func demandedShortCheckpointMinimumTokens(
    model: any LanguageModel, backend: EngineV2KVBackendKind,
    store: (any CBv2CompletePrefixCache)?,
    constructionPurpose: ConstructionPurpose = .serving,
    checkpointPartition: EngineV2BenchmarkCheckpointPartition = .production
  ) -> Int? {
    guard backend == .paged, let store = store as? SSDHybridCheckpointStore,
            store.config.backendLayout == CBv2CompleteCheckpointManifest.pagedLayout
                || store.config.backendLayout == CBv2CompleteCheckpointManifest.nativeQuantizedPagedLayout
    else { return nil }
    if model is Qwen35Model, !(model is Qwen35MoEModel) {
      return store.config.minEffectiveTokens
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
    return ["1", "true", "yes", "on"].contains(
      raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
  }

  /// Dense Qwen's deepest boundary is otherwise the last full stripe or chunk
  /// end, up to 4,095 tokens below the prompt end that the next turn of a
  /// growing conversation extends. Its restore is exact under any prefill
  /// partition, so with its paged complete store a range also ends just below
  /// the prompt end (SDK `CBv2SchedulerConfig.demandedLatestCheckpointMinimumTokens`).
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
    if isDenseQwen35(model) { return store.config.minEffectiveTokens }
    if isQwen4MoE(model), qwen4NearEndCheckpointEnabled(environment: environment) {
      return store.config.minEffectiveTokens
    }
    return nil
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
