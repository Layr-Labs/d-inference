import Foundation
enum ChatTemplateLoopRewrites {
  static let environmentKey = "DUMMY"
  static let unscopedKey = "DUMMY"
}
enum ClusterJournalAutoRecover {
  static let environmentKey = "DUMMY"
}
enum ClusterLocalPairUpdate {
  static let environmentKey = "DUMMY"
}
enum ClusterMemoryRefusalReplan {
  static let environmentKey = "DUMMY"
}
enum ClusterUpdateReplanGuard {
  static let environmentKey = "DUMMY"
}
enum CompactChunkFraming {
  static let providerEnvironmentKey = "DUMMY"
}
enum ContendedPrefillAdmission {
  static let environmentKey = "DUMMY"
}
enum ContextRefusalAsPair {
  static let environmentKey = "DUMMY"
}
enum DeadlineAdmissionFixes {
  static let environmentKey = "DUMMY"
}
enum DeadlineRateFloor {
  static let environmentKey = "DUMMY"
}
enum DeadlineRefusalProbe {
  static let environmentKey = "DUMMY"
}
enum DecodeRateIdleAge {
  static let environmentKey = "DUMMY"
}
enum EngineV2Bridge {
  static let subFloorRefusalKey = "DUMMY"
}
enum EngineV2Factory {
  static let qwen4A3BStripeKey = "DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE"
  static let reviewedPrefillStripes: Set<String> = ["0","2048","4096","8192"]
  static let gemma4DecodeStepsKey = "DUMMY"
  static let glm5NextDecodeStepsKey = "DUMMY"
  static let gptossDecodeStepsKey = "DUMMY"
  static let maxPartialPrefillsKey = "DUMMY"
  static let prefillChunkKey = "DUMMY"
  static let qwen35MoEDemandedLatestCheckpointKey = "DUMMY"
  static let qwen35MoEDemandedShortCheckpointKey = "DUMMY"
  static let qwen38PrefillChunkKey = "DUMMY"
  static let qwen4DecodeStepsKey = "DUMMY"
  static let qwen4NearEndCheckpointKey = "DUMMY"
  static let segmentHostZerosEnvironmentKey = "DUMMY"
  static let segmentRetentionEnvironmentKey = "DUMMY"
  static let stepTokenBudgetKey = "DUMMY"
}
enum EngineV2KVQuantizationPolicy {
  static let gemmaNativeRowsBeforeAssistantEnvironmentKey = "DUMMY"
}
enum EngineV2MediaPrefixCacheKeys {
  static let environmentKey = "DUMMY"
}
enum EngineV2SamplingDefaults {
  static let qwen35NineBPenaltyEnvironmentKey = "DUMMY"
}
enum EngineV2SlotFactory {
  static let mimoRectangularVerifyEnvironmentKey = "DUMMY"
}
enum EngineV2VisionPrefill {
  static let gemmaMediaPrepStreamEnvironmentKey = "DUMMY"
  static let mediaPrepStreamEnvironmentKey = "DUMMY"
}
enum ExceedsNodeReason {
  static let environmentKey = "DUMMY"
}
enum FailedStreamedCallPolicy {
  static let environmentKey = "DUMMY"
}
enum FlintJSONSurrogatePairs {
  static let environmentKey = "DUMMY"
}
enum FollowUpCheckpointAdmission {
  static let environmentKey = "DUMMY"
}
enum ForcedToolWiden {
  static let environmentKey = "DUMMY"
}
enum GLM5NextPromptPolicy {
  static let referenceToolHistoryEnvironmentKey = "DUMMY"
}
enum GLM5NextProtectedModel {
  static let rectangularVerifyEnvironmentKey = "DUMMY"
}
enum GLM5NextSchemaMiss {
  static let environmentKey = "DUMMY"
}
enum GLM5NextVisionBudget {
  static let geometryEnvironmentKey = "DUMMY"
  static let longVideoFitEnvironmentKey = "DUMMY"
  static let longVideoSamplingEnvironmentKey = "DUMMY"
}
enum GLM5NextWiredResidency {
  static let environmentFlag = "DUMMY"
}
enum GLM5ToolSuffix {
  static let environmentKey = "DUMMY"
}
enum GPTOSSAutoToolGrammar {
  static let environmentKey = "DUMMY"
  static let widenEnvironmentKey = "DUMMY"
}
enum GPTOSSForcedToolCalls {
  static let environmentKey = "DUMMY"
}
enum GPTOSSJSONAnswers {
  static let environmentKey = "DUMMY"
}
enum GPTOSSToolCallRecovery {
  static let environmentKey = "DUMMY"
}
enum Gemma4MTPCoupledPolicy {
  static let coupledKey = "DUMMY"
}
enum Gemma4NativeChatEncoding {
  static let fastRenderEnvironmentKey = "DUMMY"
  static let verifyEnvironmentKey = "DUMMY"
}
enum GemmaAutoCallCheck {
  static let environmentKey = "DUMMY"
  static let frameAtLimitKey = "DUMMY"
}
enum GemmaAutoCallRetry {
  static let environmentKey = "DUMMY"
}
enum GemmaAutoToolGrammar {
  static let environmentKey = "DUMMY"
}
enum GemmaJSONAnswerPolicy {
  static let environmentKey = "DUMMY"
}
enum GemmaLayerSubmission {
  static let environmentKey = "DUMMY"
}
enum GemmaOptimizationEnvironment {
  static let safeR1Key = "MLX_GATHER_QMM_EXPERT_SLICES"; static let drainedSafeR1Value = "1"
  static func daemonDrainPassthrough(from environment: [String:String]) -> [String:String] {
    var out: [String:String] = [:]
    if environment["DARKBLOOM_GEMMA_SAFE_R1"] == "1" { out[safeR1Key] = drainedSafeR1Value }
    return out
  }
}
enum GemmaPromptContract {
  static let environmentKey = "DARKBLOOM_GEMMA_PROMPT_CONTRACT"
}
enum GemmaToolArgumentChecks {
  static let environmentKey = "DUMMY"
}
enum GenerationLoopExitThinkingPolicy {
  static let environmentKey = "DUMMY"
  static let finalExitEnvironmentKey = "DUMMY"
}
enum GenerationLoopGuardPolicy {
  static let environmentKey = "DUMMY"
}
enum GlobalKVCacheBudget {
  static let idleCacheSweepEnvironmentKey = "DUMMY"
}
enum HarmonyFinalHeaderFilter {
  static let commentaryEnvironmentKey = "DUMMY"
}
enum Inkling2AnswerPrefill {
  static let declinedReasoningEnvironmentKey = "DUMMY"
  static let environmentKey = "DUMMY"
  static let forcedCallEnvironmentKey = "DUMMY"
  static let toolsEnvironmentKey = "DUMMY"
}
enum Inkling2DSparkDrafter {
  static let rowBlocksFromEnvironment = "DUMMY"
}
enum Inkling2MTPProfilePolicy {
  static let coupledKey = "DUMMY"
  static let fixedDraftKey = "DUMMY"
  static let maxDraftKey = "DUMMY"
}
enum Inkling2Model {
  static let mtpCommandBufferOperations = "DUMMY"
}
enum Inkling2OutputChannels {
  static let undeclaredCallTextEnvironmentKey = "DUMMY"
}
enum Inkling2PromptContract {
  static let laterSystemEnvironmentKey = "DUMMY"
}
enum InklingAutoCallCheck {
  static let environmentKey = "DUMMY"
  static let everyCallKey = "DUMMY"
}
enum InklingAutoCallRetry {
  static let environmentKey = "DUMMY"
}
enum InklingAutoToolGrammar {
  static let environmentKey = "DUMMY"
}
enum InklingForcedToolCalls {
  static let environmentKey = "DUMMY"
}
enum InklingMaxTokensCap {
  static let environmentKey = "DUMMY"
}
enum InklingRepeatCallGuard {
  static let environmentKey = "DUMMY"
}
enum InklingThoughtBudget {
  static let environmentKey = "DUMMY"
}
enum InklingToolHeartbeatHold {
  static let environmentKey = "DUMMY"
}
enum InklingToolReasoningHold {
  static let Mode = "DUMMY"
  static let environmentKey = "DUMMY"
  static let gemmaEnvironmentKey = "DUMMY"
  static let qwen4EnvironmentKey = "DUMMY"
}
enum JSONAnswerPolicy {
  static let bonsai9BEnvironmentKey = "DUMMY"
  static let familiesEnvironmentKey = "DUMMY"
  static let glmEnvironmentKey = "DUMMY"
  static let qwen4EnvironmentKey = "DUMMY"
  static let qwenAnswerReserveEnvironmentKey = "DUMMY"
  static let qwenToolFreeChoicesEnvironmentKey = "DUMMY"
  static let qwenWhitespaceCapEnvironmentKey = "DUMMY"
}
enum JSPatternRegex {
  static let environmentKey = "DUMMY"
}
enum KVBackendGuardStore {
  static let pathEnvKey = "DUMMY"
}
enum LengthFinishWithCallsPolicy {
  static let environmentKey = "DUMMY"
  static let gemmaEnvironmentKey = "DUMMY"
}
enum LifecycleStateWriteGate {
  static let environmentKey = "DUMMY"
}
enum LocalCacheScope {
  static let environmentKey = "DUMMY"
}
enum LocalHeadHoldWake {
  static let environmentKey = "DUMMY"
}
enum LocalNoncomplianceRefusal {
  static let environmentKey = "DUMMY"
}
enum LocalTTFTTrace {
  static let environmentKey = "DUMMY"
}
enum LogprobFiniteClamp {
  static let environmentKey = "DUMMY"
}
enum LogprobRawBytes {
  static let byteFallbackEnvironmentKey = "DUMMY"
  static let environmentKey = "DUMMY"
}
enum MTPAutomaticVerificationPolicy {
  static let gemmaLoneRowEnvironmentKey = "DUMMY"
  static let gemmaM5UltraLoneRowEnvironmentKey = "DUMMY"
  static let gemmaMaxDraftPromptTokensEnvironmentKey = "DUMMY"
  static let gemmaTwoDraftsEnvironmentKey = "DUMMY"
}
enum MTPLogitBiasRows {
  static let environmentKey = "DUMMY"
}
enum MTPLogprobRows {
  static let environmentKey = "DUMMY"
}
enum MTPPenaltyRows {
  static let environmentKey = "DUMMY"
}
enum MTPRepetitionPenaltyRows {
  static let environmentKey = "DUMMY"
}
enum MTPStopStringRows {
  static let environmentKey = "DUMMY"
}
enum MaxCompletionTokens {
  static let environmentKey = "DUMMY"
}
enum MediaIngest {
  static let everyRoleEnvironmentKey = "DUMMY"
  static let maxImagesEnvironmentKey = "DUMMY"
  static let qwen4ImageMaxTokens = "DUMMY"
  static let qwen4ImageMaxTokensKey = "DUMMY"
  static let qwen4MoEVideoBudgetEnvironmentKey = "DUMMY"
  static let qwenVideoFramesEnvironmentKey = "DUMMY"
  static let qwenVideoTokensEnvironmentKey = "DUMMY"
}
enum MediaJSONAnswers {
  static let environmentKey = "DUMMY"
}
enum MemoryOnlyPrefixCachePolicy {
  static let maximumMegabytesEnvironmentKey = "DUMMY"
  static let modeEnvironmentKey = "DUMMY"
}
enum MiMoV26WiredResidency {
  static let environmentFlag = "DUMMY"
}
enum MixedPrefillPolicy { static let modelKey = "DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL"; static let globalKey = "DARKBLOOM_CBV2_MIXED_PREFILL_CAP" }
enum ModelCalibrationPolicy {
  static let fastRetry = "DUMMY"
  static let fastRetryEnvironmentKey = "DUMMY"
  static let shapeWarmupEnvironmentKey = "DUMMY"
}
enum NativeBlockStopScope {
  static let environmentKey = "DUMMY"
}
enum NativePrefillEvidence {
  static let environmentKey = "DUMMY"
}
enum NativeReasoningBudget {
  static let environmentKey = "DUMMY"
}
enum NemotronSuperLocalBridgeBuilder {
  static let concurrentImagesKey = "DUMMY"
  static let concurrentVideoKey = "DUMMY"
  static let firstContentRefusalKey = "DUMMY"
}
enum NemotronSuperLocalPrefill {
  static let decodeStepsKey = "DUMMY"
}
enum NemotronSuperToolGrammar {
  static let environmentKey = "DUMMY"
}
enum OwnerMemoryWait {
  static let environmentName = "DUMMY"
  static let firstTokenWaitEnvironmentName = "DUMMY"
  static let sharedGrantWaitEnvironmentName = "DUMMY"
}
enum PrefillDeadlineMode {
  static let environmentKey = "DUMMY"
}
enum PrefixCacheAdvertisementCoalescer {
  static let environmentFlag = "DUMMY"
}
enum PrefixCachePolicy {
  static let mimoCompletePrefixEnvironmentFlag = "DARKBLOOM_PREFIX_CACHE_MIMO_COMPLETE_PREFIX"
  static let statsIntervalEnvironmentFlag = "DARKBLOOM_PREFIX_CACHE_STATS_INTERVAL_SECS"
}
enum PromptContractIdentity {
  static let gemma4NativeEncoderEnvironmentKey = "DUMMY"
}
enum PromptTokenCachePolicy {
  static let capacityEnvironmentKey = "DUMMY"
  static let environmentKey = "DUMMY"
  static let ttlEnvironmentKey = "DUMMY"
  static let verifyEnvironmentKey = "DUMMY"
}
enum ProviderPressureSignals {
  static let alternateEnvironmentKey = "DUMMY"
  static let environmentKey = "DUMMY"
}
enum ProviderPromptContractPipeline {
  static let declinedReasoningEnvironmentKey = "DUMMY"
}
enum ProviderScalarMarkers {
  static let environmentKey = "DUMMY"
}
enum Qwen35TemplateFix {
  static let forcedThinkingEnvironmentKey = "DUMMY"
}
enum Qwen4ExpPLEResidency {
  static let resolvedMode = "DUMMY"
  static let useMmap = "DUMMY"
}
enum Qwen4ImageReservation {
  static let environmentKey = "DUMMY"
}
enum Qwen4LogprobsThinkingDefault {
  static let environmentKey = "DUMMY"
}
enum Qwen4NativeChatEncoding {
  static let environmentKey = "DUMMY"
}
enum Qwen4NetworkPolicy {
  static let tiersKey = "DARKBLOOM_QWEN4_CHIP_TIERS"; static let concurrencyKey = "DARKBLOOM_QWEN4_TIER_CONCURRENCY"
  static func passthrough(from environment: [String:String]) -> [String:String] { [:] }
}
enum Qwen4NgramResidency {
  static let environmentKey = "DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD"; static let residencyEnvironmentKey = "DARKBLOOM_QWEN4_PLE_RESIDENCY"
  static var projectedHere: Bool { false }
  static func isInjected(in environment: [String:String], projectedHere: Bool = false) -> Bool { false }
}
enum Qwen4SegmentTokenCache {
  static let environmentKey = "DUMMY"
}
enum Qwen4TruthfulListing {
  static let environmentKey = "DUMMY"
}
enum Qwen4WiredResidency {
  static let environmentKey = "DUMMY"
  static let heartbeatEnvironmentKey = "DUMMY"
}
enum QwenCallEndGuard {
  static let environmentKey = "DUMMY"
}
enum QwenJSONSchemaRewrite {
  static let environmentKey = "DUMMY"
  static let validateWidenedEnvironmentKey = "DUMMY"
}
enum QwenStrayThinkClose {
  static let environmentKey = "DUMMY"
}
enum QwenStrictToolGrammar {
  static let allToolsEnvironmentKey = "DUMMY"
  static let environmentKey = "DUMMY"
  static let nemotronEnvironmentKey = "DUMMY"
  static let nullableChoiceEnvironmentKey = "DUMMY"
}
enum QwenToolWhitespaceCap {
  static let environmentKey = "DUMMY"
}
enum QwenValueCloseFastMask {
  static let environmentKey = "DUMMY"
}
enum QwenValueCloseGrammar {
  static let environmentKey = "DUMMY"
}
enum ReasoningPromptProbe {
  static let plainTailContentSeedEnvironmentKey = "DUMMY"
}
enum ReasoningTokensFromIDs {
  static let environmentKey = "DUMMY"
}
enum RequestCachePolicy {
  static let localServingEnvironmentKey = "DUMMY"
}
enum RequestValidation {
  static let environmentKey = "DUMMY"
}
enum ReturnedThoughtLogprobs {
  static let environmentKey = "DUMMY"
}
enum SDKFeatureDefaults {
  static func installedShippingProfile(arguments: [String], environment: [String:String]) -> [String:String] { [:] }
  static let qwen4GrammarMTPKey = "DARKBLOOM_QWEN4_MTP_GRAMMAR"
  static let qwen4StopStringMTPKey = "DARKBLOOM_QWEN4_MTP_STOP_STRINGS"
  static let injectedMarkerKey = "DARKBLOOM_SDK_FEATURE_DEFAULTS_INJECTED"
  static var injectedKeys: Set<String> { [] }
  static func isInjected(_ key: String, in environment: [String:String], injected: Set<String> = []) -> Bool { false }
  static let qwen36ConstraintSpansKey = "DUMMY"
  static let qwen36GrammarMTPKey = "DUMMY"
  static let qwen36StopStringMTPKey = "DUMMY"
}
enum SSDPrefixCachePolicy {
  static let duplicateIdentityCacheFlag = "DUMMY"
  static let elevatedStageFlag = "DUMMY"
  static let exactBudgetAdmissionFlag = "DUMMY"
  static let fastCheckpointCodecFlag = "DUMMY"
  static let incrementalCheckpointsFlag = "DUMMY"
  static let parallelStageFlag = "DUMMY"
  static let pinnedRecoveryScanFlag = "DUMMY"
  static let readyFullAnchorsFlag = "DUMMY"
  static let sharedWriteBudgetFlag = "DUMMY"
  static let ssdHitStageFloorFlag = "DUMMY"
  static let terminalBeforePublicationFlag = "DUMMY"
  static let ttlModeEnvironmentFlag = "DUMMY"
}
enum SeedAnyInteger {
  static let environmentKey = "DUMMY"
}
enum ServingVolumeCheck {
  static let environmentKey = "DUMMY"
}
enum StreamingGemma4ReasoningParser {
  static let reopenedThoughtsEnabled = "DUMMY"
}
enum StrictToolCallPolicy {
  static let environmentKey = "DUMMY"
}
enum SuperStopScope {
  static let environmentKey = "DUMMY"
}
enum SystemMemory {
  enum AvailabilityPolicy: String, Sendable { case reclaimable; case freeOnly = "free-only"; static func resolve(_ value: String?) -> Self { (value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "free-only") ? .freeOnly : .reclaimable } }
  static let availabilityEnvironmentKey = "DARKBLOOM_MEMORY_AVAILABILITY"
}
enum TokenLimitCutPolicy {
  static let cutFramesEnvironmentKey = "DUMMY"
  static let environmentKey = "DUMMY"
}
enum ToolArgumentGrammar {
  static let environmentKey = "DUMMY"
}
enum ToolArgumentNulls {
  static let environmentKey = "DUMMY"
}
enum ToolConstraintMasks {
  static let environmentKey = "DUMMY"
}
enum ToolConstraintValidation {
  static let formatsEnvironmentKey = "DUMMY"
  static let schemaTriState = "DUMMY"
  static let triStateEnvironmentKey = "DUMMY"
}
enum ToolOrderRestore {
  static let environmentKey = "DUMMY"
}
enum ToolSchemaNormalization {
  static let passthroughEnvironmentKey = "DUMMY"
}
enum ToolSchemaRefPolicy {
  static let environmentKey = "DUMMY"
}
enum ToolStreamPreparation {
  static let streamForcedGPTOSSToolCallsEnvironmentKey = "DUMMY"
  static let streamForcedQwenToolCallsEnvironmentKey = "DUMMY"
  static let streamForcedToolCallsEnvironmentKey = "DUMMY"
  static let streamGLMToolCallsEnvironmentKey = "DUMMY"
  static let streamNativeToolCallsEnvironmentKey = "DUMMY"
  static let streamToolCallsEnvironmentKey = "DUMMY"
}
enum TruthfulAuxBudget {
  static let environmentKey = "DUMMY"
  static let inklingEnvironmentKey = "DUMMY"
}
enum TypelessNullToolSchemas {
  static let environmentKey = "DUMMY"
}
enum UnauthorizedConnectionRecovery {
  static let environmentKey = "DUMMY"
}
enum WorkFIFOPolicy {
  static let coldLoadReleaseEnvironmentKey = "DUMMY"
}

enum CapacityHeartbeatThrottle {
  static let environmentKey = "DARKBLOOM_CAPACITY_HEARTBEAT_MS"
  static func overrideMillis(_ raw: String?) -> Int? {
    guard let raw, let value = Int(raw), String(value) == raw, (150...2000).contains(value) else { return nil }
    return value
  }
}
enum CoResidencyMemoryPolicy {
  static let environmentKey = "DUMMY"
  static let mmapWeightsEnvironmentKey = "DARKBLOOM_MMAP_WEIGHTS"
}
enum IdleResidencyHeartbeat {
  static let environmentKey = "DUMMY"
}
enum IncrementalDetokenizerPolicy {
  static let environmentKey = "DUMMY"
}
enum ModelHotSwapSwitch {
  static let environmentKey = "DUMMY"
}
enum OOMContainment {
  static let environmentKey = "DUMMY"
}
enum PromptTokenCarryPolicy {
  static let environmentKey = "DUMMY"
}
enum ProviderAdmissionControlPolicy {
  static let environmentKey = "DUMMY"
}
enum ProviderLoop {
  static let coalesceAdmitCapacityKey = "DUMMY"
  static let coalesceTerminalCapacityKey = "DUMMY"
}
enum ProviderNetworkingTuning {
  static let environmentKey = "DUMMY"
}
enum ProviderSchedulingFairness {
  static let longPromptTokensKey = "DUMMY"
  static let maxLongPrefillsKey = "DUMMY"
  static let shortPromptTokensKey = "DUMMY"
  static let switchKey = "DUMMY"
}
enum ProviderStreamErrorArchitecture {
  static let environmentKey = "DUMMY"
}
enum ProviderTelemetryBatch {
  static let environmentKey = "DUMMY"
}
enum ProviderWireFastPath {
  static let environmentKey = "DUMMY"
}
enum ShortColdPrefillFilter {
  static let environmentKey = "DUMMY"
}
enum ToolConstraintFactory {
  static let cacheEnvironmentKey = "DUMMY"
}
enum WireV2 {
  static let providerEnvironmentKey = "DUMMY"
}

enum ProviderLogFile {
  static func prepare(at url: URL) {
    let fm = FileManager.default
    try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600]) }
  }
}
func isSingleMacStartJob(_ arguments: [String]) -> Bool {
  arguments.count >= 2 && arguments[1] == "start" && !arguments.dropFirst().contains("--cluster-member") && !arguments.contains("--distributed")
}
final class ProcessExitObserver {
  private var process: Process?
  func run(_ process: Process) throws { self.process = process; try process.run() }
  func wait() { process?.waitUntilExit() }
}
