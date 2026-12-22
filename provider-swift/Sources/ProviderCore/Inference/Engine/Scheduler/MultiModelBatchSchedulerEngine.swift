// Copyright © 2026 Eigen Labs.
//
// Bridge between `MLXLMServer.MLXServerEngine` (a single-engine contract)
// and Darkbloom's multi-model EngineV2 slot registry. The provider loads N
// models concurrently, one `EngineV2Bridge` per model, and dispatches each
// incoming OpenAI request by `request.model` to the matching bridge.
//
// The upstream library ships with `MLXBatchedEngineServerEngine`, but
// that type owns exactly one `BatchedEngine` and is intended for the
// single-model `mlx-server` executable. Our provider needs the LRU /
// idle / reservation policy that lives in `StandaloneServer` and
// `ProviderLoop`, so we keep the registry on this side and only expose
// the `MLXServerEngine` shape upstream wants.
//
// Concurrency model: the engine is a value-type `struct` that holds an
// immutable closure (`registryProvider`). Mutable inference state lives in
// actor-isolated EngineV2 bridges, so `Sendable` is trivially satisfied.
//
// Companion files:
//   - `MultiModelBatchSchedulerEngine+Registry.swift`
//     defines the nested `ModelRegistryEntry` / `AcquiredModel` types
//     and the top-level `OneShotRelease` actor.
//   - `MultiModelBatchSchedulerEngine+Translation.swift`
//     houses `translate(openAIRequest:)` and the `templateMessageDict`
//     helper used by `applyTemplate`.
//   - `MultiModelBatchSchedulerEngineError.swift`
//     owns the typed error surface and the scheduler-message parser.

import Foundation
import Logging
import ProviderCoreFoundation
import MLXLMCommon
import MLXLMServer
import MLXVLM

/// Bridges `MLXServerEngine` to Darkbloom's multi-model EngineV2 registry.
/// Dispatches each request to the bridge that owns the requested model.
///
/// The constructor takes a `registryProvider` closure rather than a
/// snapshot dictionary because the LRU may load/evict models between
/// requests. The closure is invoked at every routing decision.
public struct MultiModelBatchSchedulerEngine: MLXServerEngine, Sendable {
    /// Atomic acquire closure. When set, `streamChatCompletion` calls
    /// this single closure instead of the three-closure
    /// (`ensureLoaded`/`registryProvider`/`reserveModel`) dance. The
    /// closure must guarantee that, on return, the model is loaded and
    /// pinned by a non-zero reservation count.
    private let acquire: (@Sendable (String) async throws -> AcquiredModel)?
    /// Tokenizer lookup for `/tokenize`, `/detokenize`,
    /// `/apply-template`. When `acquire` is in use, this is the only
    /// way to find a tokenizer for the utility endpoints (since
    /// `registryProvider` is nil in that mode).
    private let tokenizerProvider: (@Sendable (String?) async throws -> TokenizerResolution)?
    /// Read-only provider catalog/resident metadata; never loads a model or
    /// infers architecture from the caller's requested name. The acquired
    /// model and its actual native audio binding are revalidated afterward.
    private let modelTypeProvider: (@Sendable (String) async -> String?)?
    /// The local API's engine: a streamed think-tag request whose prompt tail opens no think block starts in content
    /// mode (a model that writes `<think>` itself still switches to reasoning), instead of the parser's undecided state,
    /// which holds the whole answer until a marker or the end. The coordinator path keeps its own rule.
    private var seedsContentForUnknownPromptTail = false
    /// Listing closure used by `availableModels()` when the engine was
    /// constructed via the atomic-`acquire` init. Returns the set of
    /// model IDs that should appear in `/v1/models`.
    ///
    /// P2 #3: this closure is expected to return the ADVERTISED model
    /// catalog (the set the operator configured the provider to serve),
    /// not the currently-loaded subset. `/v1/models` is a discovery
    /// endpoint — clients call it before their first request to pick
    /// valid model IDs, so an empty list at startup (when nothing is
    /// resident yet) would confuse them. Capacity / "which models are
    /// warm right now" is reported separately via the backend
    /// capacity payload.
    private let availableModelsOverride: (@Sendable () async -> [String])?

    private let registryProvider: (@Sendable () async -> Registry)?
    private let ensureLoaded: @Sendable (String) async throws -> Void
    private let reserveModel: @Sendable (String) async -> Void
    private let releaseModel: @Sendable (String) async -> Void
    /// Opt-in per-acquisition host-task ownership. The owner validates the
    /// resolved container/bridge and stores the SAME lease before returning.
    /// Nil preserves the existing non-native path; request spelling is not
    /// authority to choose a native transaction.
    /// Validation may throw BEFORE publication. Create/store/return must be a
    /// nonthrowing, nonsuspending actor segment; an error cannot hide a stored
    /// lease from Scheduler's existing no-work reservation unwind. A missing
    /// known-native owner must throw, never return nil into the legacy path.
    private let nativeConsumerLeaseProvider: (@Sendable (String, ModelRegistryEntry) async throws -> NativeLocalConsumerLease?)?
    private let defaultMaxTokens: Int
    private let measurementPurpose: EngineMeasurementPurpose

    /// OpenAI `reasoning_effort` and Qwen template controls for this request
    /// (`low`/`medium`/`high` for gpt-oss; model-specific otherwise).
    /// GPT-OSS currently maps `high` to `medium` before Harmony rendering to
    /// keep generation inside the upstream request deadline.
    /// Controls are injected into the chat template's render context so
    /// templates that read it (gpt-oss / Harmony) emit the matching
    /// `Reasoning: <effort>` system directive. `nil` leaves the template
    /// at its built-in default. We do not validate the value here — the
    /// allowed set is model-specific and lives in each model's Jinja
    /// template, so passing through is the format-agnostic choice.
    private let templateControls: ChatTemplateControls
    /// Authenticated remote or configured local prefix-cache scope. Maps to
    /// `CBv2Request.cacheSalt` for both cache tiers.
    private let cacheScope: String
    /// Authenticated scope for bounded image-feature reuse; nil disables it.
    private let visionCacheScope: String?
    /// Trusted single-key local-application namespace: every request of the
    /// local API's engine without its own `cacheScope` uses it, so local prefix
    /// reuse (KV, SSD checkpoints, prompt tokens) never shares the empty scope.
    /// Only the local API sets it; remote requests never fall back to it.
    private let nativeLocalCacheScope: String?
    /// The same for diffusion slots, whose saved checkpoints last one start;
    /// nil uses `nativeLocalCacheScope`.
    private let nativeDiffusionCacheScope: String?
    /// False only for remote requests from a legacy/malformed coordinator
    /// that did not provide an authenticated outer cache scope.
    private let cacheEnabled: Bool
    /// Coordinator repeat-demand hint for the complete-checkpoint write gate
    /// (`cache_repeated_prefix_tokens`). Nil for local HTTP, tests and older
    /// coordinators: the store then writes every captured checkpoint.
    private let donationDemand: SSDCheckpointDonationDemand?
    /// The sealed cache policy, or the local API's (`localServing`).
    /// `memoryOnly` runs the request with its prefix cache off
    /// (`EngineV2Bridge.submitTokenized`) and skips the prompt-token piece cache.
    private let cachePolicy: RequestCachePolicy
    /// Per-request usage-detail signal: the bridge
    /// records the engine's terminal matched/saved token detail here so the
    /// caller's frames loop can splice OpenAI-standard
    /// `prompt_tokens_details.cached_tokens` into the trailing SSE usage
    /// chunk. Same out-of-band pattern as `engineV2Logprobs`.
    private let engineV2Usage: EngineV2RequestUsageSignal?
    /// Which families get a loop guard (`GenerationLoopGuardPolicy`): the
    /// process's `DARKBLOOM_LOOP_GUARD` unless a test sets it.
    var loopGuardSetting = GenerationLoopGuardPolicy.current
    /// Which families may end a repeating thought (`GenerationLoopExitThinkingPolicy`):
    /// the process's `DARKBLOOM_LOOP_EXIT_THINKING` unless a test sets it.
    var exitThinkingSetting = GenerationLoopExitThinkingPolicy.current
    /// Whether a GPT-OSS request without tools gets its exit into the final
    /// channel: the process's `DARKBLOOM_GPTOSS_FINAL_EXIT` unless a test sets it.
    var gptossFinalExit = GenerationLoopExitThinkingPolicy.finalExitCurrent
    /// How Muse Glimmer's invokes are read (`MuseGlimmerToolCallReading`): the
    /// process's `DARKBLOOM_MUSE_GLIMMER_REFERENCE_TOOL_CALLS` unless a test sets it.
    var museGlimmerReferenceToolCalls = MuseGlimmerToolCallReading.current
    /// Whether Muse Glimmer renders its reference servers' prompt
    /// (`MuseGlimmerReferencePrompt`): the process's
    /// `DARKBLOOM_MUSE_GLIMMER_REFERENCE_PROMPT` unless a test sets it.
    var museGlimmerReferencePrompt = MuseGlimmerReferencePrompt.current
    /// Per-request logprobs plumbing. Non-nil means the sealed request asked for
    /// logprobs: the v2 translation flips `logprobs`/`top_logprobs` on so
    /// the engine captures them, and the bridge yields OpenAI-shaped entries
    /// in stream order. This engine forwards them to the SDK's encoder, or
    /// appends them to `engineV2Logprobs.relay` for the coordinator's frame
    /// splicer (see `EngineV2Logprobs.swift`).
    private let engineV2Logprobs: EngineV2LogprobsPlumbing?
    /// OpenAI `logit_bias`/`seed` decoded out-of-band from the sealed body
    /// (the upstream `OpenAIChatCompletionRequest` models neither — same
    /// pattern as `engineV2Logprobs`/`reasoningEffort`/`cacheScope`).
    /// Overlaid onto the EngineV2 translation so
    /// `EngineV2Translation.samplingParams` sees the real values.
    private let engineV2Sampling: EngineV2SamplingOverrides?
    /// v0.7.5 media-through-v2 seam: the preparer that turns an image/video
    /// request into a `CBv2MultimodalInput` submission plus the sink for the
    /// fallback WARN. nil ⇒ `.production` (the real `EngineV2VisionPrefill`
    /// + `TelemetryClient.shared`); unit tests inject a scripted preparer so
    /// the routing is exercisable without model weights.
    private let engineV2Vision: EngineV2VisionPlumbing?
    /// Coordinator-bound requests may carry schema metadata inserted only
    /// after the coordinator rejects client-forged copies. Direct local HTTP
    /// requests have no such trusted boundary and must reject that metadata.
    private let allowInternalToolSchemaMetadata: Bool
    /// Absolute provider-local deadline derived once when the coordinator frame
    /// was received. Nil for local HTTP and legacy coordinator requests.
    private let firstContentDeadline: FirstContentDeadline?
    private let promptWork: PromptWork?
    /// Exact prompt token carry sealed by the coordinator, consumed only when
    /// its switch is on and it verifies the rendered prompt.
    private let promptTokenCarry: SealedPromptTokenCarry?
    /// Coordinator reservation identity; unrelated to generated engine IDs.
    /// Local requests have no coordinator reservation to acknowledge.
    private let serviceReservationID: String?
    private let serviceReservation: ServiceReservationLifetime?
    /// Profiler accumulator for the coordinator request this engine view
    /// serves (prompt-prep / tool-constraint / vision-prep stamps; handed on
    /// to the bridge). Nil for local HTTP and tests.
    private let coordinatorProfile: RequestProfileBuilder?
    /// The profile this request's stamps go to: the coordinator's, or a local
    /// request's TTFT trace while `DARKBLOOM_TTFT_TRACE` is on
    /// (`LocalTTFTTrace.current`); nil otherwise. Stamps only.
    private var profile: RequestProfileBuilder? { coordinatorProfile ?? LocalTTFTTrace.current?.profile }
    /// The local API's owner requests: how long one may wait for the memory
    /// requests already running hold (`OwnerMemoryWait`); the local API sets it.
    /// Nil for coordinator requests, which are refused at once so routing
    /// moves on.
    var ownerMemoryWait: OwnerMemoryWait?

    #if DEBUG
    enum NativeForwardingTestPoint: Sendable {
        case beforeForward
        case receivedEvent(GenerationEvent)
    }
    /// Host hold only, inside the actual owned forwarder. Never supplies an
    /// event/result or native completion. Nil adds no suspension point.
    var _testNativeForwardingHold: (@Sendable (NativeForwardingTestPoint) async -> Void)? = nil
    #endif

    public init(
        registryProvider: @escaping @Sendable () async -> Registry,
        ensureLoaded: @escaping @Sendable (String) async throws -> Void = { _ in },
        reserveModel: @escaping @Sendable (String) async -> Void = { _ in },
        releaseModel: @escaping @Sendable (String) async -> Void = { _ in },
        defaultMaxTokens: Int = 4096,
        templateControls: ChatTemplateControls = .init(),
        cacheScope: String = "",
        visionCacheScope: String? = nil,
        cacheEnabled: Bool = true,
        donationDemand: SSDCheckpointDonationDemand? = nil,
        cachePolicy: RequestCachePolicy = .default,
        engineV2Logprobs: EngineV2LogprobsPlumbing? = nil,
        engineV2Sampling: EngineV2SamplingOverrides? = nil,
        engineV2Vision: EngineV2VisionPlumbing? = nil,
        engineV2Usage: EngineV2RequestUsageSignal? = nil,
        firstContentDeadline: FirstContentDeadline? = nil,
        profile: RequestProfileBuilder? = nil,
        serviceReservationID: String? = nil,
        serviceReservation: ServiceReservationLifetime? = nil,
        nativeConsumerLeaseProvider: (@Sendable (String, ModelRegistryEntry) async throws -> NativeLocalConsumerLease?)? = nil,
        promptWork: PromptWork? = nil,
        promptTokenCarry: SealedPromptTokenCarry? = nil,
        measurementPurpose: EngineMeasurementPurpose = .serving
    ) {
        self.measurementPurpose = measurementPurpose
        self.coordinatorProfile = profile
        self.registryProvider = registryProvider
        self.ensureLoaded = ensureLoaded
        self.reserveModel = reserveModel
        self.releaseModel = releaseModel
        self.nativeConsumerLeaseProvider = nativeConsumerLeaseProvider
        self.defaultMaxTokens = defaultMaxTokens
        self.templateControls = templateControls
        self.cacheScope = cacheScope
        self.visionCacheScope = visionCacheScope
        self.nativeLocalCacheScope = nil
        self.nativeDiffusionCacheScope = nil
        self.cacheEnabled = cacheEnabled
        self.donationDemand = donationDemand
        self.cachePolicy = cachePolicy
        self.engineV2Logprobs = engineV2Logprobs
        self.engineV2Sampling = engineV2Sampling
        self.engineV2Vision = engineV2Vision
        self.engineV2Usage = engineV2Usage
        self.allowInternalToolSchemaMetadata = true
        self.firstContentDeadline = firstContentDeadline
        self.promptWork = promptWork
        self.promptTokenCarry = promptTokenCarry
        self.serviceReservationID = serviceReservationID
        self.serviceReservation = serviceReservation
        self.acquire = nil
        self.tokenizerProvider = nil
        self.modelTypeProvider = nil
        self.availableModelsOverride = nil
    }

    /// I1: atomic-acquire init. Use this when the backing store can
    /// guarantee that `ensureLoaded` + `lookup` + `reserve` run inside
    /// a single critical section so a concurrent eviction cannot pick
    /// the just-loaded model in between the three calls.
    ///
    /// `acquire(modelId:)` MUST return with the model loaded AND
    /// pinned (release is via the returned `OneShotRelease`).
    /// `tokenizerProvider(modelId:)` is used for the token-utility
    /// endpoints; pass `nil` for `modelId` when the request did not
    /// name one and let the implementation pick any resident model.
    /// `availableModels()` MUST return the advertised catalog so the
    /// `/v1/models` discovery endpoint sees the full set (P2 #3).
    public init(
        acquire: @escaping @Sendable (String) async throws -> AcquiredModel,
        tokenizerProvider: @escaping @Sendable (String?) async throws -> TokenizerResolution,
        availableModels: @escaping @Sendable () async -> [String],
        defaultMaxTokens: Int = 4096,
        templateControls: ChatTemplateControls = .init(),
        nativeLocalCacheScope: String? = nil,
        nativeDiffusionCacheScope: String? = nil,
        modelTypeProvider: (@Sendable (String) async -> String?)? = nil,
        seedsContentForUnknownPromptTail: Bool = false,
        engineV2Logprobs: EngineV2LogprobsPlumbing? = nil,
        cachePolicy: RequestCachePolicy = .default
    ) {
        self.measurementPurpose = .serving
        self.acquire = acquire
        self.tokenizerProvider = tokenizerProvider
        self.modelTypeProvider = modelTypeProvider
        self.seedsContentForUnknownPromptTail = seedsContentForUnknownPromptTail
        self.availableModelsOverride = availableModels
        self.registryProvider = nil
        self.ensureLoaded = { _ in }
        self.reserveModel = { _ in }
        self.releaseModel = { _ in }
        self.nativeConsumerLeaseProvider = nil
        self.defaultMaxTokens = defaultMaxTokens
        self.templateControls = templateControls
        self.cacheScope = ""
        self.visionCacheScope = nil
        self.nativeLocalCacheScope = nativeLocalCacheScope
        self.nativeDiffusionCacheScope = nativeDiffusionCacheScope
        self.cacheEnabled = true
        self.donationDemand = nil
        self.cachePolicy = cachePolicy
        // The single-Mac --local path serves SSE frames inside the upstream
        // router, so there is no provider seam to decorate frames with
        // logprobs (none emitted). The cluster's API decorates its own frames
        // (`LocalChatUploadResponder`) and passes the plumbing here.
        self.engineV2Logprobs = engineV2Logprobs
        // Same reason: the --local path decodes the raw body inside the
        // upstream router, so `logit_bias`/`seed` cannot be recovered here
        // (the upstream request shape omits them — see the KNOWN DEVIATION on
        // `translate(...)`).
        self.engineV2Sampling = nil
        // nil ⇒ `.production` at the routing site — the --local path gets
        // the same vision-through-v2 behavior as the coordinator path.
        self.engineV2Vision = nil
        // The --local path serves SSE frames inside the upstream router
        // (no provider frame decorator), so there is nowhere to splice
        // cached_tokens — same scoping as `engineV2Logprobs`.
        self.engineV2Usage = nil
        // Off unless a loopback test run asks for the coordinator's shapes.
        self.allowInternalToolSchemaMetadata = LocalToolSchemaMetadata.current
        self.firstContentDeadline = nil
        self.promptWork = nil
        self.promptTokenCarry = nil
        self.serviceReservationID = nil
        self.serviceReservation = nil
        self.coordinatorProfile = nil
    }

    // MARK: - MLXServerEngine

    public func availableModels() async throws -> [MLXServerModel] {
        if let override = availableModelsOverride {
            return await override().sorted().map { id in
                MLXServerModel(
                    id: id, contextLength: Qwen4SupportPolicy.contextLimit(modelID: id))
            }
        }
        let registry = await (registryProvider?() ?? [:])
        return registry.keys.sorted().map { id in
            let entry = registry[id]
            let bridge = entry?.engineV2Bridge
            return MLXServerModel(
                id: id,
                contextLength: bridge?.advertisedContextTokens ?? bridge?.modelWindowTokens
                    ?? Qwen4SupportPolicy.contextLimit(
                        modelID: id, modelType: entry?.modelType))
        }
    }

    /// `seedsContentForUnknownPromptTail`'s seed: an empty closed think block (content mode) for a streamed
    /// think-tag request; nil otherwise.
    private func contentSeed(parser: ReasoningParserFormat?, stream: Bool?) -> String? {
        guard seedsContentForUnknownPromptTail, stream == true, parser == .qwen3 || parser == .deepseekR1 else { return nil }
        return ReasoningPromptProbe.thinkOpen + ReasoningPromptProbe.thinkClose
    }

    public func streamChatCompletion(
        request: OpenAIChatCompletionRequest
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        // A local HTTP engine may be shared by concurrent Chat/Responses calls.
        // The fallback usage channel belongs to this request, never to the engine.
        let requestUsage = engineV2Usage ?? EngineV2RequestUsageSignal.localRequest ?? EngineV2RequestUsageSignal()
        guard Self.wrapsAutoCallRetry() else {
            return try await streamChatCompletionAttempt(request: request, requestUsage: requestUsage)
        }
        // An Inkling 2, Gemma 4 or Qwen4 `auto` request whose call is refused before
        // anything leaves may be served once more on this Mac, its call framed
        // (`InklingAutoCallRetry`, `GemmaAutoCallRetry`, `Qwen4AutoCallRetry`); the preparation
        // records the row it submits.
        let row = InklingAutoCallRetry.Row()
        let started = ContinuousClock.now
        let first = try await InklingAutoCallRetry.$current.withValue(.first(row)) {
            try await streamChatCompletionAttempt(request: request, requestUsage: requestUsage)
        }
        guard let submitted = row.admitted else { return first }
        let sharedUsage = engineV2Usage
        // A row admitted for Gemma 4's resample serves only a schema refusal
        // its checks found for `format` or `pattern` alone; one admitted for
        // the chosen-tool retry, a schema refusal of one declared function's
        // call for anything else; any other refusal stands.
        let gemmaRetries = row.admittedForResample || row.admittedForChosenToolRetry
        let retryable: @Sendable (Error) -> Bool = { failure in
            // A row admitted beside its loop exit (`GemmaRetryBesideLoopExit`):
            // once the exit fired, its continuation served the call, and that
            // refusal stands.
            guard !row.loopExitFired else { return false }
            guard InklingAutoCallRetry.isRetryable(failure) else { return false }
            guard gemmaRetries else { return true }
            return GemmaFormatResample.isSchemaRefusal(failure)
                && (row.resamplesRefusal || row.chosenToolRefusal != nil)
        }
        let deadline = firstContentDeadline
        return InklingAutoCallRetry.splice(first: first, retryable: retryable) {
            let attempt: InklingAutoCallRetry.Attempt
            if !gemmaRetries {
                attempt = .retry
            } else if row.resamplesRefusal {
                attempt = .resample
            } else if let chosen = row.chosenToolRefusal {
                attempt = .retryChosen(chosen)
            } else {
                throw InklingAutoCallRetry.NotRetried()
            }
            // The failed row leaves the engine first: the retry never shares
            // the Mac's width with it, and nothing it records lands after.
            guard await submitted.bridge.waitForRowRelease(
                requestId: submitted.requestId, within: InklingAutoCallRetry.rowReleaseBound)
            else { throw InklingAutoCallRetry.NotRetried() }
            // A Gemma 4 resample or chosen-tool retry starts only while the
            // whole exchange still fits (`GemmaFormatResample.startBound`),
            // nor once the first-content deadline would release its held
            // thought before its call could be checked.
            if gemmaRetries, !GemmaFormatResample.startsInTime(elapsed: ContinuousClock.now - started) {
                throw InklingAutoCallRetry.NotRetried()
            }
            if gemmaRetries, !GemmaFormatResample.holdsInTime(remaining: deadline.map {
                $0.instant - InklingToolReasoningHold.deadlineMargin - ContinuousClock.now
            }) {
                throw InklingAutoCallRetry.NotRetried()
            }
            // The response's usage is the retry's alone.
            let usage: EngineV2RequestUsageSignal
            if let sharedUsage {
                await sharedUsage.awaitEarlierAttempt()
                sharedUsage.discardFailedAttemptOutput()
                usage = sharedUsage
            } else {
                usage = EngineV2RequestUsageSignal()
            }
            // As a loop exit's continuation: the request's prompt progress has ended.
            return try await InklingAutoCallRetry.$current.withValue(attempt) {
                try await LocalPrefillProgress.$current.withValue(nil) {
                    try await streamChatCompletionAttempt(request: request, requestUsage: usage)
                }
            }
        }
    }

    /// One serving attempt of `streamChatCompletion`: the request with its usage signal.
    private func streamChatCompletionAttempt(
        request rawRequest: OpenAIChatCompletionRequest, requestUsage: EngineV2RequestUsageSignal
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        let request = ChatTemplateFixes.droppingClientBudgetMarkers(rawRequest)
        // Capture before acquisition and tokenization consume the budget.
        // Preparation can run on another task, so the value is passed
        // explicitly instead of being read from the task-local again.
        let distributedRequestOrigin = DistributedRequestOrigin.current
        let templateControls = self.templateControls.resolvingPromptDate()
        try checkFirstContentDeadline()
        if MediaIngest.hasAudio(request) {
            let knownType: String?
            if let modelTypeProvider {
                knownType = await modelTypeProvider(request.model)
            } else {
                let resident = await (registryProvider?() ?? [:])
                knownType = resident[request.model]?.modelType
            }
            try checkFirstContentDeadline()
            try MediaIngest.rejectUnsupportedAudio(request, modelType: knownType)
        }
        // Only invalid native-control evidence warrants this extra read-only
        // resident lookup. It must never load/provision, infer type from the
        // requested name, or convert cancellation into a cold-model fallback.
        if templateControls.rawMiMoControls.invalid || templateControls.rawFlintControls.invalid {
            let knownType: String?
            if let tokenizerProvider {
                do { knownType = try await tokenizerProvider(request.model).modelType }
                catch MultiModelBatchSchedulerEngineError.modelNotLoaded(_) { knownType = nil }
                catch MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization { knownType = nil }
            } else {
                let resident = await (registryProvider?() ?? [:])
                knownType = resident[request.model]?.modelType
            }
            try checkFirstContentDeadline()
            try ProviderPromptContractPipeline.validateNativeControls(templateControls, modelType: knownType)
        }

        // I1: prefer the atomic-`acquire` path. The legacy three-closure
        // path is racy across actor hops (ensureLoaded → lookup →
        // reserve) and is retained only for ProviderLoop where
        // `requestToModel[id] = modelId` pins the slot before load and
        // closes the same race at the caller side.
        let acquired = try await acquireForCompletion(modelId: request.model)
        // Time spent in a cluster pair's request queue is not the pair's
        // first-token or request budget: those start when the queue lets go.
        let origin = acquired.queueExitedAt.map { exited in distributedRequestOrigin.map { max($0, exited) } ?? exited }
            ?? distributedRequestOrigin
        // Preparation, on this task or the lease's child task, decodes media.
        return try await VideoReaderFailureReport.reporting(to: (engineV2Vision ?? .production).emitTelemetry) {
            try await MeFirstOwnerRequest.$makeRoom.withValue(acquired.makeRoomForOwner) {
                try await OwnerMemoryWait.$current.withValue(ownerMemoryWait) {
                    try await prepareAcquiredCompletion(
                        request: request, templateControls: templateControls, requestUsage: requestUsage,
                        distributedRequestOrigin: origin, acquired: acquired)
                }
            }
        }
    }

    /// Keep registry/acquisition snapshots out of the parent preparation frame.
    /// A native lease starts with an armed handoff even across the async owner
    /// factory. Bind it before observing cancellation, so stop cannot mistake
    /// the factory-return/bind interval for completed host work.
    private func acquireForCompletion(modelId: String) async throws -> AcquiredModel {
        if let acquire { return try await acquire(modelId) }
        try await ensureLoaded(modelId)
        try checkFirstContentDeadline()
        let registry = await (registryProvider?() ?? [:])
        try checkFirstContentDeadline()
        guard let entry = registry[modelId] else {
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        }
        await reserveModel(modelId)
        let lease: NativeLocalConsumerLease?
        if let nativeConsumerLeaseProvider {
            do {
                lease = try await nativeConsumerLeaseProvider(modelId, entry)
            } catch {
                // No release token exists yet. The provider must cold-dispose any
                // stored unreturned lease; this is the original no-work reserve
                // unwind, not a second lease or native completion authority.
                await releaseModel(modelId)
                throw error
            }
        } else {
            lease = nil
        }
        return AcquiredModel(tokenizer: entry.tokenizer,
            releaseToken: OneShotRelease(release: releaseModel, modelId: modelId,
                                         nativeConsumerLease: lease),
            modelType: entry.modelType, container: entry.container,
            diffusionContainer: entry.diffusionContainer, isVLM: entry.isVLM,
            engineV2Bridge: entry.engineV2Bridge, visionGate: entry.visionGate)
    }

    private func prepareAcquiredCompletion(
        request: OpenAIChatCompletionRequest, templateControls: ChatTemplateControls,
        requestUsage: EngineV2RequestUsageSignal,
        distributedRequestOrigin: ContinuousClock.Instant?, acquired: consuming AcquiredModel
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        guard let lease = acquired.nativeConsumerLease else {
            return try await prepareCompletion(request: request, templateControls: templateControls,
                requestUsage: requestUsage, distributedRequestOrigin: distributedRequestOrigin,
                acquired: consume acquired)
        }
        let releaseBox = acquired.releaseToken
        // A second token cannot adopt, abandon, fire or cancel a first token's
        // live lease. Fail before any preparation or model consumer starts.
        guard releaseBox.nativeBindingAccepted else { throw NativeLocalConsumerOwnershipError.invalidBinding }
        let payload = NativeLocalAcquisitionPayload(consume acquired)
        return try await withTaskCancellationHandler {
            let task: Task<AsyncThrowingStream<MLXServerGenerationEvent, Error>, Error>
            do {
                task = try lease.startPreparation {
                    guard let acquired = payload.take() else { throw NativeLocalConsumerOwnershipError.invalidBinding }
                    do {
                        return try await prepareCompletion(request: request, templateControls: templateControls,
                            requestUsage: requestUsage, distributedRequestOrigin: distributedRequestOrigin,
                            acquired: consume acquired)
                    } catch {
                        await releaseBox.fire()
                        throw error
                    }
                }
            } catch {
                // Registration lost to close; no task has acquired the payload.
                // Dispose aliases BEFORE resolving the original armed handoff.
                payload.discard()
                if let refusal = error as? NativeLocalConsumerOwnershipError, refusal == .closed {
                    try lease.discardUnstartedPreparation()
                    await releaseBox.fire()
                }
                try Task.checkCancellation()
                throw error
            }
            return try await task.value
        } onCancel: {
            lease.closeAndCancel()
        }
    }

    /// One local line per text request's prompt preparation
    /// (`darkbloom.request.prep`): the prompt's size, the normalization and the
    /// tokenizer's chat-template call (Jinja render and BPE encode), and the
    /// request profile's stamps up to it (ms from the profile's anchor, the
    /// request frame's receipt): dequeue, decrypt, parse, admission, task
    /// spawn, preparation start and end. No request content.
    static let promptPrepLogger = Logger(label: "darkbloom.request.prep")

    /// The vision memory gate's refusals: the projected media decode and KV
    /// tokens only. No request content.
    static let mediaGateLogger = Logger(label: "darkbloom.media.gate")

    static func promptPrepMetadata(promptTokens: Int, timing: ProviderPromptContractPipeline.PrepTiming)
        -> Logger.Metadata
    {
        ["prompt_tokens": .stringConvertible(promptTokens),
         "normalize_ms": .stringConvertible(Double(timing.normalizeMicroseconds) / 1000),
         "template_tokenize_ms": .stringConvertible(Double(timing.templateTokenizeMicroseconds) / 1000)]
    }

    static func promptPrepStamps(_ f: RequestProfileBuilder.Fields) -> Logger.Metadata {
        var result: Logger.Metadata = [:]
        let stamps: [(String, RequestProfileBuilder.Stamp)] = [
            ("dequeued_at_ms", .dequeued), ("decrypted_at_ms", .decrypted), ("parsed_at_ms", .parsed),
            ("admission_at_ms", .admission), ("task_spawned_at_ms", .taskSpawned),
            ("load_wait_start_at_ms", .loadWaitStart), ("load_wait_end_at_ms", .loadWaitEnd),
            ("prep_start_at_ms", .promptPrepStart), ("prep_end_at_ms", .promptPrepEnd),
        ]
        for (name, stamp) in stamps {
            if let offset = f.offset(stamp) { result[name] = .stringConvertible(Double(offset) / 1000) }
        }
        return result
    }

    private func prepareCompletion(
        request: OpenAIChatCompletionRequest, templateControls: ChatTemplateControls,
        requestUsage: EngineV2RequestUsageSignal,
        distributedRequestOrigin: ContinuousClock.Instant?, acquired: consuming AcquiredModel
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        var request = request
        let tokenizer = acquired.tokenizer
        let modelType = acquired.modelType
        let releaseBox = acquired.releaseToken
        let container = acquired.container
        let diffusionContainer = acquired.diffusionContainer
        let isVLM = acquired.isVLM
        let engineV2Bridge = acquired.engineV2Bridge
        let visionGate = acquired.visionGate
        let modelId = request.model
        try await checkFirstContentDeadline(releasing: releaseBox)
        // Inkling 2's engine output cap (`InklingMaxTokensCap`): none unless
        // this Mac's key sets one (nothing here runs without it). With it, an
        // Inkling 2 request that is not a pair's asks the engine for at most
        // C tokens on the text and media paths, so its KV prepay is its prompt
        // plus C; the profile records that it applied. Nothing above reads
        // max_tokens (the deadline check reads only the clock).
        if InklingMaxTokensCap.current != nil,
           let cap = InklingMaxTokensCap.apply(
               to: &request, modelType: modelType,
               servesPair: engineV2Bridge?.servesDistributedPair != false) {
            profile?.set(.maxTokensCap, cap)
        }

        let localCacheScope = diffusionContainer != nil
            ? nativeDiffusionCacheScope ?? nativeLocalCacheScope : nativeLocalCacheScope
        let requestCacheScope = cacheScope.isEmpty ? (localCacheScope ?? cacheScope) : cacheScope
        let prepared: ToolChoicePromptPolicy.Prepared
        let nativeMiMoThinkingEnabled: Bool
        let nativeReasoningBudget: NativeReasoningBudget?
        // A GLM request on a cluster pair (`Prepared.glm5PairPostValidation`).
        let glm5PairPostValidation = GLM5NextPromptPolicy.applies(modelType: modelType)
            ? engineV2Bridge?.servesDistributedPair == true : false
        do {
            try checkFirstContentDeadline()
            try ProviderPromptContractPipeline.validateNativeControls(templateControls, modelType: modelType)
            try FlintRequestPolicy.validate(request, controls: templateControls, modelType: modelType)
            request = try templateControls.restoringOriginalRequest(
                request, modelType: modelType, museReferencePrompt: museGlimmerReferencePrompt)
            try MediaIngest.rejectUnsupportedAudio(request, modelType: modelType)
            if modelType == "mimo_v2" {
                try MiMoV26TemplateFix.validateRequest(request)
                nativeMiMoThinkingEnabled = try MiMoV26TemplateFix.effectiveThinkingEnabled(
                    request: request, controls: templateControls)
                nativeReasoningBudget = templateControls.rawMiMoControls.reasoningBudgetTokens.map {
                    .init(maximumTokens: $0, family: .mimoV26)
                }
                if nativeReasoningBudget != nil, await engineV2Bridge?.supportsNativeReasoningBudgets != true {
                    throw NativeReasoningBudget.refusal("this MiMo route cannot preserve a reasoning budget")
                }
            } else { nativeMiMoThinkingEnabled = true; nativeReasoningBudget = nil }
            try ReasoningEffortPolicy.validate(request, controls: templateControls, modelType: modelType)
            // The tool-choice policy, the auto-call check and the retry framing
            // (`servingToolPolicy`, the seam the engine-level tests run).
            prepared = try Self.servingToolPolicy(
                request, modelType: modelType, controls: templateControls,
                allowInternalSchemaMetadata: allowInternalToolSchemaMetadata,
                glm5PairPostValidation: glm5PairPostValidation,
                museReferencePrompt: museGlimmerReferencePrompt)
            try checkFirstContentDeadline()
        } catch {
            await releaseBox.fire()
            throw error
        }
        emitToolConstraintTelemetry(
            operation: "tool_constraint_mode",
            reason: prepared.mode.telemetryValue)
        if case .retry? = InklingAutoCallRetry.current {
            emitToolConstraintTelemetry(operation: "tool_constraint_retry", reason: prepared.mode.telemetryValue)
        }
        // Gemma 4's resample: its count only, a closed token; never the
        // refused attempt's output (`GemmaFormatResample`).
        if case .resample? = InklingAutoCallRetry.current {
            emitToolConstraintTelemetry(operation: "tool_call_resample", reason: prepared.mode.telemetryValue)
        }
        // Gemma 4's chosen-tool retry: its count only, never the function's name.
        if case .retryChosen? = InklingAutoCallRetry.current {
            emitToolConstraintTelemetry(operation: "tool_call_chosen_retry", reason: prepared.mode.telemetryValue)
        }

        // Muse Glimmer images ride the text route below (`MuseGlimmerImagePrefill`):
        // its prompt pipeline, parser, constraints and stream, with the image
        // features spliced at their spans. A slot that serves no images, video,
        // an image outside a user message and a forced tool choice are refused
        // here, before any decode, reservation or tower work.
        let museImageEncoder: MuseGlimmerImageEncoder?
        if MuseGlimmerModelPolicy.isModelType(modelType), MediaIngest.hasMedia(request) {
            do {
                let service = await container?.perform { context in
                    (context.processor as? MuseGlimmerServingProcessor)?.images
                }
                museImageEncoder = try MuseGlimmerImagePrefill.servingEncoder(
                    service: service, request: request, prepared: prepared, modelID: modelId)
            } catch {
                await releaseBox.fire()
                // The wire carries the closed code only; the reason (fixed
                // text, never request content) is left in this Mac's log.
                if case .mediaUnsupportedByModel(_, let reason?) = error as? MultiModelBatchSchedulerEngineError {
                    Self.mediaGateLogger.notice("Muse Glimmer image request refused", metadata: ["reason": "\(reason)"])
                }
                throw error
            }
        } else {
            museImageEncoder = nil
        }

        let qwenOutputContext = ChatTemplateFixContext(modelId: modelId, modelType: modelType)
        var toolHandler: BatchedToolStreamHandler?
        var nativeMediaTools = false
        do {
            try checkFirstContentDeadline()
            if let diffusionContainer, MediaIngest.hasMedia(request) {
                nativeMediaTools = await diffusionContainer.perform { $0.processor != nil }
            } else if isVLM, let container, MediaIngest.hasMedia(request) {
                nativeMediaTools = await container.perform { ctx in
                    ctx.model is MLXVLM.Qwen4Exp || ctx.model is MLXVLM.PrismHadamardQwen35
                }
            }
            if !MediaIngest.hasMedia(request) || nativeMediaTools || museImageEncoder != nil
                || modelType == "mimo_v2" || GLM5NextPromptPolicy.applies(modelType: modelType) {
                toolHandler = try ToolStreamPreparation.makeHandler(
                    request: request, prepared: prepared, modelType: modelType)
            } else {
                toolHandler = nil
            }
            try checkFirstContentDeadline()
        } catch {
            await releaseBox.fire()
            throw error
        }

        // Multimodal (image/video) requests can't flow through the token-only
        // batched TEXT paths. For VLM models they are handled here: on a
        // EngineV2 with precomputed vision-tower embeddings (v0.7.5, below).
        // Production slots always have a bridge; the bridge-less branch is
        // retained only for injected/test registry entries.
        //
        // ORDERING CONTRACT: this media check MUST stay above the text bridge.
        // A VLM slot's bridge owns the exact same text tower used by direct VLM
        // forwards, but media must first run the wrapper's vision tower and
        // splice its embeddings; token-only preparation would discard media.
        // GLM media needs an engine issued for prepared causal media. Refuse
        // before any decode, vision reservation or tower work otherwise.
        let glmMedia = GLM5NextPromptPolicy.applies(modelType: modelType) && MediaIngest.hasMedia(request)
        if glmMedia, await engineV2Bridge?.servesGLM5NextMedia != true {
            await releaseBox.fire()
            throw MultiModelBatchSchedulerEngineError.mediaUnsupportedByModel(modelId)
        }
        // GLM's JSON answer and forced calls are withheld until they validate,
        // so its reasoning must already be a separate typed channel, as on the
        // native families.
        let withholdsGLMOutput = GLM5NextPromptPolicy.withholdsOutput(prepared, modelType: modelType)
        // One Mac's media path withholds and validates a JSON answer as its
        // text path does. A forced call is withheld and validated on the text
        // path only, and the pair's media routes withhold neither, so media
        // with either is refused before any media work.
        if glmMedia, withholdsGLMOutput, prepared.requiresToolCall || glm5PairPostValidation
            || engineV2Bridge?.clusterGLMMediaIngress != nil || engineV2Bridge?.clusterGLMImageConfiguration != nil {
            await releaseBox.fire()
            let (mode, refusal): (String, InferenceRefusalReason) = prepared.requiresToolCall
                ? ("required/named tool_choice", .unsupportedForcedToolChoice)
                : ("JSON response_format", .unsupportedResponseFormat)
            throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                "GLM5: \(mode) is not supported with image or video input", refusal: refusal)
        }
        // Declined reasoning is classified on the native channel and dropped
        // there, so GLM routes reasoning to that channel whenever it is withheld.
        let withholdsReasoning = ProviderPromptContractPipeline.withholdsReasoning(
            request, controls: templateControls, modelType: modelType)
        // Muse Glimmer's reasoning is a framed Onyx message (`to=self`) that the
        // logprobs filter cannot separate from the answer without risking leaking
        // withheld reasoning tokens; refuse the combination upfront with a typed 400
        // rather than silently dropping logprob entries.
        if MuseGlimmerModelPolicy.isModelType(modelType), engineV2Logprobs != nil, withholdsReasoning {
            await releaseBox.fire()
            throw MultiModelBatchSchedulerEngineError.unsupportedOutputControl(
                "\(EngineV2Translation.unsupportedOutputControlPrefix): logprobs are not supported when reasoning is excluded or disabled for Muse Glimmer")
        }
        // Inkling 2 with thinking off may also keep the model from opening a
        // thought (`Inkling2ThinkingOffPolicy`), on the coordinator path and the
        // local API alike.
        let bansThought = Inkling2ThinkingOffPolicy.bansThought(
            request, controls: templateControls, modelType: modelType)
        let requestSampling = Inkling2ThinkingOffPolicy.requestSampling(
            overlay: engineV2Sampling, request: request, bansThought: bansThought,
            tokenToId: { tokenizer.inner.convertTokenToId($0) })
        let glmWithholdsReasoning = GLM5NextPromptPolicy.withholdsReasoning(templateControls, modelType: modelType)
        // GLM images and video on the tensor-parallel pair: the product's own
        // media preparation on this leader, the vision tower on rank 0.
        if glmMedia, let bridge = engineV2Bridge, bridge.clusterGLMMediaIngress != nil {
            do {
                return try await prepareClusterGLMMedia(request: request, templateControls: templateControls,
                    requestUsage: requestUsage, prepared: prepared, toolHandler: toolHandler, acquired: consume acquired)
            } catch { await releaseBox.fire(); throw error }
        }
        if glmMedia, let bridge = engineV2Bridge, await bridge.clusterGLMImageConfiguration != nil {
            do {
                return try await prepareClusterGLMImage(request: request, templateControls: templateControls,
                    requestUsage: requestUsage, prepared: prepared, toolHandler: toolHandler, acquired: consume acquired)
            } catch { await releaseBox.fire(); throw error }
        }
        if MediaIngest.hasMedia(request), let bridge = engineV2Bridge,
            bridge.clusterQwenMediaIngress != nil {
            do {
                return try await prepareClusterQwenMedia(request: request, templateControls: templateControls,
                    requestUsage: requestUsage, prepared: prepared, toolHandler: toolHandler, acquired: consume acquired)
            } catch { await releaseBox.fire(); throw error }
        }
        if modelType == "mimo_v2", MediaIngest.hasMedia(request) {
            do {
                return try await prepareNativeMiMoMedia(request:request,templateControls:templateControls,
                    requestUsage:requestUsage,prepared:prepared,toolHandler:toolHandler,
                    thinkingEnabled:nativeMiMoThinkingEnabled,reasoningBudget:nativeReasoningBudget,acquired:consume acquired)
            } catch {
                await releaseBox.fire()
                throw MiMoV26EncodedMediaIngress.outwardFailure(error)
            }
        }
        if museImageEncoder == nil, MediaIngest.hasMedia(request),
            (isVLM && container != nil) || diffusionContainer != nil {
            try await checkFirstContentDeadline(releasing: releaseBox)
            var visionRequest = request
            visionRequest.tools = prepared.tools
            visionRequest.messages = ChatTemplateFixes.normalizeMessages(
                prepared.messages,
                context: ChatTemplateFixContext(
                    modelId: request.model, modelType: modelType))
            try await checkFirstContentDeadline(releasing: releaseBox)
            // `.auto` constrains nothing and `.none` hides the tools outright
            // (post-generation validation rejects any emitted call), so both
            // ride the media path unchanged. Bonsai's native parser withholds
            // and validates required/named frames exactly as on its text path;
            // other families retain their existing grammar-dependent refusal.
            guard prepared.mode == .auto || prepared.mode == .none
                || ToolChoiceEnforcementPolicy.supportsForcedMedia(
                    context: .init(modelId: modelId, modelType: modelType),
                    nativeWrapperLoaded: nativeMediaTools)
            else {
                await releaseBox.fire()
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    "inference-enforced tool_choice is not supported for multimodal requests",
                    refusal: .unsupportedForcedToolChoice)
            }
            // Media is decoded exactly once by EngineV2VisionPrefill.prepare
            // below, still synchronously inside this async-throws call before
            // any stream is returned. Its MediaError therefore keeps the same
            // clean pre-header 4xx contract without paying a second AVFoundation
            // decode on the first-content critical path. (GLM's reservation
            // reads each image header and video container once more before
            // the gate, metadata only: `GLM5NextMediaShapes.probe`.)
            // Reserve this vision request's unified memory against the 90% cap
            // BEFORE rasterizing. The vision path bypasses the batched
            // `submitTokenized` reservation, so it commits two kinds of memory the
            // cap would otherwise track only reactively: (1) the media-decode RAM
            // — CIImage rasters + Swift Data pixel buffers, which are NOT MLX
            // arrays and so are invisible to the cap's live MLX counters; (2) the
            // generation KV cache (kvBytesPerToken × maxOutputTokens), which IS
            // MLXArray-backed but grows in a detached decode task with no
            // per-request reservation, so N concurrent media requests can
            // over-commit it against unreserved headroom. Reserving both up front
            // gives the vision path the same preemptive gate the batched path has;
            // if it won't fit we reject with a retryable error instead of OOMing.
            // Released on every exit.
            let mediaReqId = "vlm-\(UUID().uuidString.prefix(12))"
            var projectedBytes = MediaIngest.projectedDecodeBytes(visionRequest)
            // Scheduler-free vision gate (v0.7.5): the per-slot
            // `VisionMemoryGate` carries the slot's fp16 KV rate + context
            // window and reserves against the same shared budget the old
            // scheduler surface did. A nil gate (standalone/unit tests
            // without a shared ledger) degrades to "always proceed" —
            // identical to the old nil-kvBudget scheduler behavior.
            let mediaGate = visionGate
                ?? VisionMemoryGate(kvBudget: nil, fp16KVBytesPerToken: 0, contextLength: 0)
            // Full KV-token span the vision cache will hold: prompt text + image/
            // video soft tokens + generated output (clamped to the context). The
            // vision path bypasses the batched KV reservation, so charging only the
            // output tokens would under-count the prompt + vision tokens that also
            // occupy KV.
            var kvTokens = MediaIngest.projectedKVTokens(
                visionRequest, defaultMaxTokens: defaultMaxTokens,
                contextLength: mediaGate.contextLength)
            if !glmMedia, let container, Qwen4SupportPolicy.isQwen4ModelType(modelType) {
                // A native Qwen4 image is charged its own visual tokens, not a flat 1,024.
                kvTokens = await Qwen4ImageReservation.kvTokens(
                    container: container, request: visionRequest, defaultMaxTokens: defaultMaxTokens,
                    contextLength: mediaGate.contextLength, generic: kvTokens)
            }
            if glmMedia, let container {
                // GLM's tower runs inside this reservation, priced from each
                // image's and video's own geometry (or its processor's caps).
                let reservation = await GLM5NextVisionBudget.mediaReservation(
                    container: container, request: visionRequest,
                    defaultMaxTokens: defaultMaxTokens, contextLength: mediaGate.contextLength,
                    generic: .init(bytes: projectedBytes, kvTokens: kvTokens))
                projectedBytes = reservation.bytes
                kvTokens = reservation.kvTokens
            }
            // Before the reservation: a request that waits for its turn holds none.
            var imageTurn: ImagePromptTurns.Turn?
            if engineV2Bridge != nil, container != nil, Qwen4SupportPolicy.isQwen4ModelType(modelType),
                ImagePromptsInTurn.isEnabled() {
                do {
                    imageTurn = try await ImagePromptTurns.process.next()
                } catch {
                    await releaseBox.fire()
                    throw error
                }
            }
            let mediaReserved = await mediaGate.reserve(
                requestId: mediaReqId, mediaDecodeBytes: projectedBytes,
                kvTokens: kvTokens)
            do {
                try checkFirstContentDeadline()
            } catch {
                if mediaReserved {
                    await mediaGate.release(requestId: mediaReqId)
                }
                await releaseBox.fire()
                throw error
            }
            if !mediaReserved {
                // Every route's request is refused here at once, the owner's
                // on the local API too (`RouteLimits.MediaMemory`).
                switch RoutePolicy.limits(for: servingRoute, at: engineV2Bridge?.servingFrontEnd ?? .oneMac).mediaMemory {
                case .refusedAtOnce: break
                }
                await releaseBox.fire()
                // This request's media does not fit this Mac now. That does not
                // disprove its text capacity, so the coordinator re-routes it
                // without a capacity strike (`media_memory_unavailable`).
                Self.mediaGateLogger.notice("vision request refused by the media memory gate", metadata: [
                    "media_decode_mib": "\(projectedBytes / (1024 * 1024))", "kv_tokens": "\(kvTokens)"])
                throw MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable
            }
            // MEDIA → ENGINE V2: image, video, and mixed requests use the
            // wrapper's vision tower/projector, then prefill its same owned
            // text tower through CBv2. Per-image / per-video-frame embeddings
            // ride `CBv2Request.multimodal` and are spliced at placeholder
            // spans with bidirectional masks and chunk snapping.
            //
            // FAIL LOUD (v0.7.5): a construction failure is REFUSED — ERROR
            // `engine_v2_vision_refusal` telemetry (tagged with the media
            // kind) + a retriable 503 (`EngineV2VisionPrefill.constructionRefusal`)
            // so the coordinator's pre-content failover reroutes invisibly. The
            // legacy wrapper path below is NOT reachable for media on a
            // v2-bridged slot anymore (the pre-release silent fallback is gone).
            // `MediaFailure.outward` maps every throw, here and on both pair routes.
            // These throws are NOT refusals: `CancellationError` (the
            // caller went away — propagate, 499), `MediaError`
            // (deterministic input fault — keeps its 4xx mapping), the
            // bridge's `tokenBudgetExhausted` admission refusal (capacity,
            // not a construction fault), and every media fault
            // `EngineV2VisionPrefill.clientFault(for:)` answers with 400:
            // `noProcessedMedia` (no media consumed), `mediaRoleNotRendered`
            // (media the chat template does not place),
            // `unsupportedMedia` (the loaded family rejects this shape) and
            // the processor's refusal of the media itself (e.g. an image side
            // below Qwen's resize factor). Rerouting those would fail
            // identically on every equivalent provider, one Mac or a pair.
            if let bridge = engineV2Bridge {
                let plumbing = engineV2Vision ?? .production
                // Vision eval precedes bridge admission and has no text-token
                // work bound. Keep this marker through the handoff: the
                // multimodal lease then stays unqualified until retirement.
                let preparationActivity = bridge.serviceBudget?.beginUnboundedActivity()
                defer { preparationActivity?.finish() }
                do {
                    try checkFirstContentDeadline()
                    profile?.mark(.promptPrepStart)
                    let visionPrepStart = SuspendingClock.now
                    var visionPrepared: EngineV2VisionPrefill.PreparedSubmission
                    if let diffusionContainer {
                        visionPrepared = try await EngineV2VisionPrefill.prepareDiffusion(container: diffusionContainer,
                            request: visionRequest, templateControls: templateControls)
                    } else if let container {
                        // GLM normalizes the original request exactly as its text path does.
                        if engineV2Vision == nil {
                            visionPrepared = try await EngineV2VisionPrefill.prepare(
                                container: container, request: glmMedia ? request : visionRequest,
                                templateControls: templateControls,
                                featureCache: bridge.visionFeatureCache,
                                visionCacheScope: visionCacheScope, profile: profile)
                        } else {
                            visionPrepared = try await plumbing.prepare(
                                container, glmMedia ? request : visionRequest, templateControls)
                        }
                    } else {
                        throw EngineV2VisionPrefillError.unsupportedVLM("missing typed model owner")
                    }
                    if let profile {
                        // Media prompt prep = decode + vision tower; one lock.
                        let visionPrepUs = RequestProfileBuilder.microseconds(
                            SuspendingClock.now - visionPrepStart)
                        let visionPromptTokens = Int64(visionPrepared.promptTokens.count)
                        profile.update { f, now in
                            f.mark(.promptPrepEnd, offsetUs: now)
                            f.set(.promptTokens, visionPromptTokens)
                            f.add(.visionPrep, us: visionPrepUs)
                        }
                    }
                    // MLX vision evaluation mutates container/Metal state and is
                    // not safely cancellable. Reject immediately after it returns.
                    try checkFirstContentDeadline()
                    let visionRequestId = "req-\(UUID().uuidString.prefix(12))"
                    if visionPrepared.promptTokens.count <= ImagePromptsInTurn.longestPrompt {
                        imageTurn?.belongs(to: visionRequestId)
                        visionPrepared.turn = imageTurn
                    }
                    imageTurn = nil
                    // Hash the evaluated media while its reservation still
                    // owns the preparation peak. Bind cache lookup to actual
                    // native features/positions, never a filename or URL.
                    let mediaPrefixIdentity: CBv2HybridPrefixIdentity?
                    if diffusionContainer != nil, cacheEnabled {
                        mediaPrefixIdentity = try visionPrepared.hybridPrefixIdentity()
                    } else if nativeMediaTools, Qwen4SupportPolicy.isOwnedModelID(modelId), cacheEnabled,
                       await bridge.ssdHybridCheckpointStore != nil {
                        mediaPrefixIdentity = try visionPrepared.hybridPrefixIdentity(
                            canonicalQwen4TextTail: true)
                    } else {
                        mediaPrefixIdentity = nil
                    }
                    try checkFirstContentDeadline()
                    // Hand off memory accounting to the bridge BEFORE
                    // submit: the decode-phase peak this vision reservation
                    // covered (CIImage rasters, tower activations) is
                    // behind us — the embeddings were eval'ed inside
                    // `prepare` — and `submitTokenized`'s shared-budget
                    // gate re-reserves the SAME KV span (prompt incl. soft
                    // tokens + max_tokens at the fp16 rate) against the
                    // SAME `GlobalKVCacheBudget`. Holding both across the
                    // submit would double-charge that span, spuriously
                    // rejecting near-headroom requests that fit under a
                    // single reservation (`token_budget_exhausted`).
                    // `release` is idempotent, so the catch-arms below (and
                    // the post-throw paths they share with `prepare`
                    // failures) stay correct as written.
                    await mediaGate.release(requestId: mediaReqId)
                    try checkFirstContentDeadline()
                    // Initialize the think parser from the rendered media
                    // prompt: reasoning for an open block, content for a
                    // pre-closed block (thinking-disabled media). The stop
                    // scope starts in the same state.
                    let promptReasoningPrefix = ReasoningPromptProbe.streamingPrefix(
                        reasoningParser: visionRequest.reasoningParser,
                        stream: visionRequest.stream,
                        promptTokens: visionPrepared.promptTokens,
                        modelType: modelType,
                        decodeTail: { tokenizer.inner.decode(tokenIds: $0, skipSpecialTokens: false) }
                    )
                    let reasoningPrefix = promptReasoningPrefix
                        ?? contentSeed(parser: visionRequest.reasoningParser, stream: visionRequest.stream)
                    // Before submission, so a parser that fails to resolve
                    // leaves no engine row behind (`QwenStrayThinkClose`).
                    let mediaToolHandler = try QwenStrayThinkClose.mediaToolHandler(
                        existing: toolHandler, prefix: promptReasoningPrefix, request: visionRequest,
                        prepared: prepared, context: qwenOutputContext)
                    // The text path's loop guard, and Gemma's exit from a
                    // repeating thought (`GenerationLoopGuardPolicy`,
                    // `GenerationLoopExitThinkingPolicy`). The answer after the
                    // thought is one more row over the same media input, so the
                    // exit needs a prompt with plain positions (Gemma's).
                    var exitThinking = visionPrepared.positionState == nil
                        ? GenerationLoopExitThinkingPolicy.resolve(
                            modelType: modelType, tokenizer: tokenizer.inner,
                            promptTokens: visionPrepared.promptTokens, logprobs: engineV2Logprobs != nil,
                            declaresTools: prepared.tools?.isEmpty == false, setting: exitThinkingSetting,
                            finalExit: gptossFinalExit)
                        : nil
                    if exitThinking != nil, GenerationLoopExitThinkingPolicy.keepsLength(
                        modelType: modelType, modelID: request.model, setting: exitThinkingSetting) {
                        exitThinking = nil
                    }
                    if exitThinking != nil, bridge.servesDistributedPair { exitThinking = nil }
                    // A JSON answer over images or video takes the text path's
                    // grammar (`MediaJSONAnswers`), over the rendered media
                    // prompt and sized, as there, for the output the bridge
                    // resolves for this prompt (the engine refuses a constraint
                    // whose budget differs). GLM's media path withholds and
                    // checks its own JSON answers.
                    var mediaAnswerConstraint: (any CBv2TokenConstraint)?
                    if MediaJSONAnswers.enabled, !glmMedia, visionRequest.responseFormat?.requiresJSONOutput == true {
                        var sized = visionRequest
                        sized.maxTokens = bridge.outputTokens(
                            requested: visionRequest.maxTokens, promptTokens: visionPrepared.promptTokens.count,
                            route: servingRoute)
                        let servesPair = bridge.servesDistributedPair
                        let acceptsConstraints = bridge.acceptsTokenConstraints
                        if let answer = MediaJSONAnswers.constraint(
                            request: sized, tokenizer: tokenizer, modelID: request.model, modelType: modelType,
                            defaultMaxTokens: bridge.defaultMaxTokens, stopTokenIDs: bridge.stopTokenIds,
                            promptTokens: visionPrepared.promptTokens, servesDistributedPair: servesPair,
                            acceptsTokenConstraints: acceptsConstraints) {
                            visionRequest.maxTokens = sized.maxTokens
                            mediaAnswerConstraint = answer
                        }
                    }
                    // A constrained Qwen-family answer is validated when it
                    // ends, so its reasoning is a separate channel, as on the
                    // text path.
                    let mediaJSONAnswer = mediaAnswerConstraint as? JSONAnswerConstraint
                    let loopGuard = GenerationLoopGuardPolicy.resolve(
                        modelType: modelType, request: visionRequest, prepared: prepared,
                        tokenConstraint: mediaAnswerConstraint, setting: loopGuardSetting,
                        exitThinking: exitThinking)
                    // The native channel's initial state, as on the text path; nil
                    // keeps the raw-text route.
                    let mediaNativePrefix = mediaJSONAnswer?.channelPrefix
                        ?? (nativeMediaTools || glmWithholdsReasoning || withholdsGLMOutput
                        ? (ReasoningPromptProbe.streamingPrefix(forPromptTail:
                            tokenizer.inner.decode(tokenIds: Array(visionPrepared.promptTokens.suffix(ReasoningPromptProbe.tailTokenCount)),
                                                   skipSpecialTokens: false)) ?? "<think></think>")
                        : QwenStrayThinkClose.nativePrefix(promptReasoningPrefix,
                            context: qwenOutputContext))
                    let stopStringScope = Inkling2PromptContract.stopStringScope(
                        modelType: modelType, prepared: prepared) ?? ReasoningStopScope.scope(
                        reasoningParser: visionRequest.reasoningParser,
                        reasoningPrefix: reasoningPrefix,
                        parsesToolCalls: toolHandler != nil,
                        thoughtOpensOnlyBeforeAnswer: ReasoningStopScope.thoughtOpensOnlyBeforeAnswer(
                            nativePrefix: mediaNativePrefix, reasoningPrefix: reasoningPrefix))
                    // Qualified native media shares text's request-owned
                    // parser. Other VLMs retain their legacy media behavior.
                    let upstream = try await bridge.submitTokenized(
                        promptTokens: visionPrepared.promptTokens,
                        request: Self.translate(
                            openAIRequest: visionRequest, defaultMaxTokens: defaultMaxTokens,
                            logprobs: engineV2Logprobs != nil ? true : nil,
                            topLogprobs: engineV2Logprobs?.topLogprobs,
                            logitBias: requestSampling?.logitBias,
                            seed: requestSampling?.seed),
                        requestId: visionRequestId,
                        cacheScope: requestCacheScope,
                        cacheEnabled: cacheEnabled,
                        cachePolicy: cachePolicy,
                        // Media requests are prefix-cache-excluded engine-
                        // side (hit tokens always 0), but the signal still
                        // reaches its terminal so the frames loop never
                        // waits on an unset box.
                        usageSignal: requestUsage,
                        multimodal: visionPrepared.multimodalInput(),
                        hybridPrefixIdentity: mediaPrefixIdentity,
                        mediaKind: visionPrepared.mediaKind,
                        tokenConstraint: mediaAnswerConstraint,
                        stopStringScope: stopStringScope,
                        donationDemand: donationDemand,
                        firstContentDeadline: firstContentDeadline,
                        profile: profile,
                        serviceReservationID: serviceReservationID,
                        serviceReservation: serviceReservation,
                        promptWork: promptWork,
                        distributedRequestOrigin: distributedRequestOrigin,
                        measurementPurpose: measurementPurpose,
                        loopGuard: loopGuard
                    )
                    do {
                        try checkFirstContentDeadline()
                    } catch {
                        await bridge.cancel(requestId: visionRequestId)
                        throw error
                    }
                    var events = upstream
                    var cancelEvents: @Sendable () async -> Void = { await bridge.cancel(requestId: visionRequestId) }
                    if let exitThinking, loopGuard != nil {
                        // The answer after a thought the guard ended, as on the
                        // text path, over the same evaluated media input.
                        let base = visionRequest
                        let continuationId = visionRequestId + "-exit"
                        let defaultMaxTokens = defaultMaxTokens
                        let sampling = requestSampling
                        let measurementPurpose = measurementPurpose
                        let cacheScope = requestCacheScope
                        let cacheEnabled = cacheEnabled
                        let cachePolicy = cachePolicy
                        let donationDemand = donationDemand
                        let promptTokens = visionPrepared.promptTokens
                        let multimodal = visionPrepared.multimodalInput()
                        let mediaKind = visionPrepared.mediaKind
                        // The continuation's output starts after the end of
                        // thinking, so stop strings apply from its first token
                        // (inside the answer, when the exit itself opened it).
                        let continuationStopScope = exitThinking.answerStopScope
                            ?? Inkling2PromptContract.stopStringScope(modelType: modelType, prepared: prepared)
                            ?? ReasoningStopScope.scope(
                            reasoningParser: visionRequest.reasoningParser, reasoningPrefix: nil,
                            parsesToolCalls: toolHandler != nil)
                        let spliced = LoopExitThinkingContinuation.splice(
                            first: upstream,
                            cancelFirst: cancelEvents,
                            exit: exitThinking,
                            promptTokens: promptTokens,
                            outputBudget: bridge.outputTokens(requested: base.maxTokens, promptTokens: promptTokens.count,
                                                              route: servingRoute),
                            submit: { continuationPrompt, budget, cancelled in
                                guard await bridge.waitForRowRelease(requestId: visionRequestId, within: .seconds(5)) else {
                                    throw LoopExitThinkingContinuation.RowNotReleased()
                                }
                                // As the text path: no continuation row once the
                                // consumer or the splice's control was cancelled.
                                try Task.checkCancellation()
                                guard !cancelled() else { throw CancellationError() }
                                var next = base
                                next.maxTokens = budget
                                return try await LocalPrefillProgress.$current.withValue(nil) {
                                    try await MeFirstOwnerRequest.$makeRoom.withValue(nil) {
                                        try await bridge.submitTokenized(
                                            promptTokens: continuationPrompt,
                                            request: Self.translate(
                                                openAIRequest: next, defaultMaxTokens: defaultMaxTokens,
                                                logitBias: sampling?.logitBias, seed: sampling?.seed),
                                            requestId: continuationId,
                                            cacheScope: cacheScope,
                                            cacheEnabled: cacheEnabled,
                                            cachePolicy: cachePolicy,
                                            multimodal: multimodal,
                                            mediaKind: mediaKind,
                                            stopStringScope: continuationStopScope,
                                            donationDemand: donationDemand,
                                            firstContentDeadline: nil,
                                            measurementPurpose: measurementPurpose,
                                            // A loop in the answer still ends it as `length`.
                                            loopGuard: GenerationLoopGuardPolicy.resolve(
                                                modelType: modelType, request: next, prepared: prepared,
                                                tokenConstraint: nil, setting: loopGuardSetting))
                                    }
                                }
                            },
                            cancelContinuation: { await bridge.cancel(requestId: continuationId) },
                            onOutcome: { outcome in
                                LoopExitThinkingContinuation.logger.notice(
                                    "loop guard ended a thought", metadata: [
                                        "request_id": .string(visionRequestId),
                                        "outcome": .string(outcome.description),
                                        "media_kind": .string(mediaKind.rawValue)])
                            })
                        events = spliced.events
                        cancelEvents = spliced.cancel
                    }
                    return try await makeDeadlineCheckedEventStream(
                        upstream: events,
                        cancelUpstream: cancelEvents,
                        toolHandler: mediaToolHandler,
                        prepared: prepared,
                        releaseBox: releaseBox,
                        usageSignal: requestUsage,
                        reasoningPrefix: reasoningPrefix,
                        nativeReasoningPrefix: mediaNativePrefix,
                        recordsWithheldOutput: withholdsGLMOutput,
                        preserveInnerReasoningSpans: ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(
                            .init(modelId: modelId, modelType: modelType)),
                        nativeGemmaChannels: diffusionContainer != nil && modelType == "diffusion_gemma",
                        nativeGemmaReasoningEnabled: modelType != "diffusion_gemma"
                            || DiffusionGemmaReasoningControl.enabled(for: visionRequest, controls: templateControls),
                        absorbStrayThinkClose: QwenStrayThinkClose.applies(qwenOutputContext),
                        answerFormat: mediaJSONAnswer?.format,
                        withholdReasoning: withholdsReasoning,
                        nativeInklingChannels: Inkling2PromptContract.applies(modelType: modelType),
                        inklingStreamsCalls: Inkling2PromptContract.applies(modelType: modelType)
                            && ToolStreamPreparation.streamsInklingCalls(request: visionRequest, prepared: prepared)
                    )
                } catch {
                    // Every failed media construction releases the same reservations
                    // before classifying the failure or publishing refusal telemetry.
                    await mediaGate.release(requestId: mediaReqId)
                    await releaseBox.fire()
                    let mediaKind = EngineV2VisionPrefill.mediaKind(of: visionRequest)
                    throw MediaFailure.outward(error, route: .singleMac, modelId: modelId, mediaKind: mediaKind) { event in
                        Self.mediaGateLogger.notice("media prefill construction refused", metadata: [
                            "model_id": .string(modelId), "media_kind": .string(mediaKind.rawValue),
                            "detail": .string(EngineV2VisionPrefill.refusalDetail(for: error))])
                        plumbing.emitTelemetry(event)
                    }
                }
            }

            // ONE ENGINE (v0.7.5): media can only serve through a v2 bridge.
            // A media request reaching a slot with NO bridge is a wiring bug
            // — the same fail-loud backstop as the text path's, never a
            // silent legacy serve (the legacy wrapper stream died with the
            // legacy engine).
            await mediaGate.release(requestId: mediaReqId)
            await releaseBox.fire()
            throw MultiModelBatchSchedulerEngineError.generationFailed(
                "internal error: model '\(modelId)' has no serving engine for media (no v2 bridge)")
        }

        // If we reach here with media still present, the resolved model is NOT
        // a usable VLM (either `!isVLM`, or it is flagged VLM but no container
        // was handed to us, so the vision prepare/generate path is unavailable).
        // The batched text path below silently discards image/video parts, so
        // letting media fall through would answer a vision question from text
        // alone — a wrong, confusing result. Fail closed with a 4xx instead.
        // Muse Glimmer's images continue on the text route with their spans.
        if MediaIngest.hasMedia(request), museImageEncoder == nil {
            await releaseBox.fire()
            throw MultiModelBatchSchedulerEngineError.mediaUnsupportedByModel(modelId)
        }

        let requestId = "req-\(UUID().uuidString.prefix(12))"
        // Rendering and tokenizing count against the serving width: a full
        // Mac refuses before that work, and submission takes the share over.
        let preparation: PromptPreparationShare?
        do {
            preparation = try await engineV2Bridge?.acquirePromptPreparation(
                requestID: requestId, firstContentDeadline: firstContentDeadline)
        } catch {
            await releaseBox.fire()
            throw error
        }
        defer { preparation?.end() }
        // An idle engine holds a lone first step while this prompt is prepared
        // (`DARKBLOOM_CBV2_PREP_HOLD_MAX_MS`). The submit below ends the
        // announcement as the request is queued; this `defer` ends it on every
        // other path (a throw, a cancellation, a request served elsewhere).
        let enginePreparation = await engineV2Bridge?.beginPromptPreparation()
        defer { enginePreparation?.end() }

        // Inkling 2 with thinking off, with no tools or with `auto` tools, may
        // answer at once: its prompt then ends with an open answer message
        // (`Inkling2AnswerPrefill`), where a call can still open the answer.
        // With a forced call it ends with an empty thought instead, and the
        // call follows at once.
        let answerPrefillKind = Inkling2AnswerPrefill.kind(
            request, controls: templateControls, modelType: modelType, prepared: prepared,
            logprobs: engineV2Logprobs != nil)
        let answerPrefill = answerPrefillKind.flatMap {
            Inkling2AnswerPrefill.tokens(for: $0, tokenToId: { tokenizer.inner.convertTokenToId($0) })
        }
        let startsInAnswer = answerPrefill != nil && answerPrefillKind?.startsInAnswer == true
        let promptTokens: [Int]
        let prepTiming: ProviderPromptContractPipeline.PrepTiming
        let museImages: EngineV2VisionPrefill.PreparedSubmission?
        // Tower work precedes bridge admission and has no text-token bound;
        // as on the generic media path, the marker spans the handoff.
        let museImageActivity = museImageEncoder == nil
            ? nil : engineV2Bridge?.serviceBudget?.beginUnboundedActivity()
        defer { museImageActivity?.finish() }
        if let museImageEncoder {
            let started = ContinuousClock.now
            profile?.mark(.promptPrepStart)
            let images = try await prepareMuseGlimmerImages(
                encoder: museImageEncoder, request: request, prepared: prepared,
                tokenizer: tokenizer.inner, modelType: modelType, templateControls: templateControls,
                visionGate: visionGate, releaseBox: releaseBox)
            museImages = images
            promptTokens = images.promptTokens
            let elapsedUs = RequestProfileBuilder.microseconds(ContinuousClock.now - started)
            prepTiming = .init(normalizeMicroseconds: 0, templateTokenizeMicroseconds: elapsedUs)
            profile?.update { f, _ in f.add(.visionPrep, us: elapsedUs) }
        } else {
            museImages = nil
            do {
                try checkFirstContentDeadline()
                // Profiler: template render + BPE encode is the dominant CPU
                // stage before submit.
                profile?.mark(.promptPrepStart)
                let measured = try ProviderPromptContractPipeline.tokenizeMeasured(
                    prepared: prepared,
                    request: request,
                    tokenizer: tokenizer.inner,
                    modelType: modelType,
                    templateControls: templateControls,
                    // Token reuse is partitioned exactly like the prefix KV cache.
                    // The prompt-token piece cache keeps a prompt's token IDs past
                    // the request, so a memory_only request does not use it.
                    promptCacheScope: cacheEnabled && cachePolicy == .default ? requestCacheScope : nil,
                    carriedPromptTokens: cacheEnabled && cachePolicy == .default ? promptTokenCarry : nil)
                promptTokens = measured.tokens + (answerPrefill ?? [])
                prepTiming = measured.timing
                try checkFirstContentDeadline()
            } catch {
                emitToolConstraintTelemetry(
                    operation: "tool_constraint_compile_rejection",
                    reason: prepared.mode.telemetryValue,
                    severity: .warn)
                await releaseBox.fire()
                throw error
            }
        }
        var prepLine = Self.promptPrepMetadata(promptTokens: promptTokens.count, timing: prepTiming)
        if let profile {
            let promptTokenCount = Int64(promptTokens.count)
            let answeredAtOnce = startsInAnswer
            let answeredAtOnceWithTools = answeredAtOnce && answerPrefillKind == .autoTools
            let calledAtOnce = answerPrefill != nil && answerPrefillKind == .forcedCall
            let reasoningDeclined = Inkling2PromptContract.declinesReasoning(
                controls: templateControls, modelType: modelType)
            profile.update { f, now in
                f.mark(.promptPrepEnd, offsetUs: now)
                f.set(.promptTokens, promptTokenCount)
                if answeredAtOnce { f.set(.answerPrefillApplied, true) }
                if answeredAtOnceWithTools { f.set(.answerPrefillToolsApplied, true) }
                if calledAtOnce { f.set(.answerPrefillForcedCallApplied, true) }
                if reasoningDeclined { f.set(.reasoningDeclined, true) }
                prepLine.merge(Self.promptPrepStamps(f)) { first, _ in first }
            }
        }
        Self.promptPrepLogger.info("Prompt preparation", metadata: prepLine)

        // The rendered prompt determines whether output starts in reasoning
        // or content mode. Seed that state before any model output so neither
        // thinking-enabled nor thinking-disabled answers buffer until finish.
        do {
            try checkFirstContentDeadline()
        } catch {
            await releaseBox.fire()
            throw error
        }
        let promptReasoningPrefix = ReasoningPromptProbe.streamingPrefix(
            reasoningParser: request.reasoningParser,
            stream: request.stream,
            promptTokens: promptTokens,
            modelType: modelType,
            decodeTail: { tokenizer.inner.decode(tokenIds: $0, skipSpecialTokens: false) }
        )
        let reasoningPrefix = promptReasoningPrefix
            ?? contentSeed(parser: request.reasoningParser, stream: request.stream)
        do {
            try checkFirstContentDeadline()
        } catch {
            await releaseBox.fire()
            throw error
        }

        // Parser resolution precedes both text and qualified native media.
        var tokenConstraint: (any CBv2TokenConstraint)?
        do {
            try checkFirstContentDeadline()
            guard let bridge = engineV2Bridge else {
                throw MultiModelBatchSchedulerEngineError.generationFailed(
                    "internal error: model '\(modelId)' has no serving engine (no v2 bridge)")
            }
            // The output the bridge resolves for this prompt (an omitted
            // max_tokens is its default cut to the window; a slot held to its
            // model window cuts one that would pass it), named on the request so
            // the token constraint is sized for the engine request's budget: the
            // engine refuses a constraint whose budget differs
            // (tokenConstraintBudgetMismatch).
            request.maxTokens = bridge.outputTokens(requested: request.maxTokens, promptTokens: promptTokens.count,
                                                    route: servingRoute)
            let toolConstraintStart = SuspendingClock.now
            // Only a JSON answer's admission reads the slot's engine.
            let answersJSON = request.responseFormat?.requiresJSONOutput == true
            tokenConstraint = try ToolConstraintFactory.make(
                prepared: prepared,
                request: request,
                tokenizer: tokenizer,
                modelContext: ChatTemplateFixContext(
                    modelId: request.model, modelType: modelType),
                defaultMaxTokens: bridge.defaultMaxTokens,
                stopTokenIDs: bridge.stopTokenIds,
                nativePromptTokens: promptTokens,
                servesDistributedPair: answersJSON ? bridge.servesDistributedPair : false,
                acceptsTokenConstraints: answersJSON ? bridge.acceptsTokenConstraints : false,
                cacheScope: cacheEnabled && cachePolicy == .default ? requestCacheScope : nil)
            // Grammar compile (Gemma) can take the tool-constraint lock on the
            // first build per stop-set, and a JSON answer builds its vocabulary
            // on the first request per tokenizer; only those are worth a lock.
            if prepared.tools?.isEmpty == false || tokenConstraint is JSONAnswerConstraint {
                profile?.markDuration(.toolConstraint, start: toolConstraintStart)
            }
            try checkFirstContentDeadline()
        } catch {
            await releaseBox.fire()
            throw error
        }
        // `strict` calls on the Qwen 3.5 text route, and every `auto` call on
        // Nemotron 3.5 Lightning: their arguments follow the declared schemas
        // in the sampler. A request the grammar declines, or a slot that
        // cannot run it, is served as before.
        if tokenConstraint == nil, let bridge = engineV2Bridge,
           QwenStrictToolGrammar.isEnabled(modelId: request.model, modelType: modelType),
           QwenStrictToolGrammar.isCandidate(prepared: prepared, parser: toolHandler?.format, modelType: modelType) {
            let start = SuspendingClock.now
            let pair = bridge.servesDistributedPair
            let native = bridge.tracksNativeShutdown
            tokenConstraint = QwenStrictToolGrammar.constraint(
                prepared: prepared, request: request, parser: toolHandler?.format, tokenizer: tokenizer,
                modelType: modelType, defaultMaxTokens: bridge.defaultMaxTokens, stopTokenIDs: bridge.stopTokenIds,
                promptTokens: promptTokens, runsTokenConstraints: !pair && !native)
            // The first such request per tokenizer builds its vocabulary.
            profile?.markDuration(.toolConstraint, start: start)
        }
        // `ToolArgumentGrammar`: a forced Qwen 3.5–3.8 or Nemotron 3.5 call held
        // to its declaration (Qwen4's is built with its native framing above).
        // A request the grammar declines keeps the guard below.
        if tokenConstraint == nil, let bridge = engineV2Bridge, prepared.mode.requiresInferenceConstraint,
           ToolArgumentGrammar.covers(modelType: modelType),
           let parser = toolHandler?.format, parser == .qwen35 || parser == .nemotron {
            let start = SuspendingClock.now
            let pair = bridge.servesDistributedPair
            let native = bridge.tracksNativeShutdown
            if !pair && !native {
                tokenConstraint = QwenStrictToolGrammar.forcedConstraint(
                    prepared: prepared, request: request, parser: parser, tokenizer: tokenizer,
                    modelType: modelType, defaultMaxTokens: bridge.defaultMaxTokens,
                    stopTokenIDs: bridge.stopTokenIds, promptTokens: promptTokens)
            }
            profile?.markDuration(.toolConstraint, start: start)
        }
        // Qwen 3.5–3.8 forced calls (`required` or named): no end of turn while
        // a call frame is open (`QwenCallEndGuard`); everything else free. A
        // request the guard declines is served as before.
        if tokenConstraint == nil, let bridge = engineV2Bridge,
           QwenCallEndGuard.isCandidate(prepared: prepared, parser: toolHandler?.format, modelType: modelType) {
            let start = SuspendingClock.now
            let pair = bridge.servesDistributedPair
            let native = bridge.tracksNativeShutdown
            tokenConstraint = QwenCallEndGuard.constraint(
                prepared: prepared, request: request, parser: toolHandler?.format, tokenizer: tokenizer,
                modelType: modelType, defaultMaxTokens: bridge.defaultMaxTokens, stopTokenIDs: bridge.stopTokenIds,
                promptTokens: promptTokens, runsTokenConstraints: !pair && !native)
            profile?.markDuration(.toolConstraint, start: start)
        }
        // GPT-OSS `auto` calls: a header that names a declared function is
        // held to that function's schema; a name no declared function
        // continues releases the rest of the answer, and the stream refuses
        // the call (`undeclared_name`). Everything else stays free. A request
        // the grammar declines is served as before.
        if tokenConstraint == nil, let bridge = engineV2Bridge,
           GPTOSSAutoToolGrammar.isCandidate(prepared: prepared, modelType: modelType) {
            let start = SuspendingClock.now
            let pair = bridge.servesDistributedPair
            let native = bridge.tracksNativeShutdown
            tokenConstraint = GPTOSSAutoToolGrammar.constraint(
                prepared: prepared, modelType: modelType, tokenizer: tokenizer,
                maxTokens: request.maxTokens ?? bridge.defaultMaxTokens, stopTokenIDs: bridge.stopTokenIds,
                promptTokens: promptTokens, runsTokenConstraints: !pair && !native, logitsWidth: bridge.logitsWidth)
            profile?.markDuration(.toolConstraint, start: start)
        }
        // A tool-free GPT-OSS JSON answer: free analysis, then the final
        // message held to the request's format. A request the grammar
        // declines keeps prompt-only steering, as before.
        if tokenConstraint == nil, let bridge = engineV2Bridge,
           GPTOSSJSONAnswers.isCandidate(request: request, modelType: modelType) {
            let start = SuspendingClock.now
            let pair = bridge.servesDistributedPair
            let native = bridge.tracksNativeShutdown
            tokenConstraint = GPTOSSJSONAnswers.constraint(
                request: request, modelType: modelType, tokenizer: tokenizer,
                maxTokens: request.maxTokens ?? bridge.defaultMaxTokens, stopTokenIDs: bridge.stopTokenIds,
                promptTokens: promptTokens, runsTokenConstraints: !pair && !native)
            profile?.markDuration(.toolConstraint, start: start)
        }
        // Inkling 2 `auto` calls, where this Mac's switch is on: a call holds a
        // declared name and that function's schema; thoughts and answers stay
        // free (`InklingAutoToolGrammar`). A request the grammar declines is
        // served as before.
        if tokenConstraint == nil, let bridge = engineV2Bridge,
           InklingAutoToolGrammar.isCandidate(prepared: prepared, modelType: modelType) {
            let start = SuspendingClock.now
            let pair = bridge.servesDistributedPair
            let native = bridge.tracksNativeShutdown
            tokenConstraint = InklingAutoToolGrammar.constraint(
                prepared: prepared, request: request, tokenizer: tokenizer,
                maxTokens: request.maxTokens ?? bridge.defaultMaxTokens, stopTokenIDs: bridge.stopTokenIds,
                promptTokens: promptTokens, logprobs: engineV2Logprobs != nil,
                runsTokenConstraints: !pair && !native)
            profile?.markDuration(.toolConstraint, start: start)
        }
        // Keep orphan protection when the auto grammar attaches or declines.
        if tokenConstraint == nil, let bridge = engineV2Bridge,
           GemmaOrphanCallGuard.isCandidate(prepared: prepared, modelType: modelType)
            || GemmaAutoToolGrammar.isCandidate(prepared: prepared, modelType: modelType) {
            let start = SuspendingClock.now
            let pair = bridge.servesDistributedPair
            let native = bridge.tracksNativeShutdown
            tokenConstraint = Self.gemmaAutoConstraint(
                prepared: prepared, request: request, tokenizer: tokenizer, modelType: modelType,
                maxTokens: request.maxTokens ?? bridge.defaultMaxTokens, stopTokenIDs: bridge.stopTokenIds,
                logprobs: engineV2Logprobs != nil, servesDistributedPair: pair,
                tracksNativeShutdown: native, logitsWidth: bridge.logitsWidth,
                cacheScope: cacheEnabled && cachePolicy == .default ? requestCacheScope : nil)
            profile?.markDuration(.toolConstraint, start: start)
            // Upgrade toolHandler to stream `auto` call deltas ONLY when the
            // sampler actually attached `GemmaAutoToolConstraint`; declined
            // requests (cluster pairs, unverified tokenizers, maxStates/budget
            // failures, format/pattern schemas) keep complete-call withholding.
            if tokenConstraint is GemmaAutoToolConstraint || tokenConstraint is GemmaGuardedAutoConstraint,
               toolHandler != nil {
                toolHandler = try ToolStreamPreparation.makeHandler(
                    request: request, prepared: prepared, modelType: modelType,
                    gemmaAutoToolGrammar: true)
            }
        }
        // Qwen4 `auto` calls stream only for the tools the attached grammar
        // holds to their whole declaration; the handler is made again to do so.
        let qwen4Delivery = toolHandler == nil ? nil : Qwen4StreamedCallCoverage.delivery(
            prepared: prepared, request: request, constraint: tokenConstraint, modelType: modelType)
        if let qwen4Calls = qwen4Delivery?.calls {
            do {
                toolHandler = try ToolStreamPreparation.makeHandler(
                    request: request, prepared: prepared, modelType: modelType, qwen4Calls: qwen4Calls)
            } catch {
                await releaseBox.fire()
                throw error
            }
        }
        let answerStopFilter = (tokenConstraint as? FlintAnswerStopConstraint)?.makeStreamFilter()
        // A constrained JSON answer is validated when generation ends, so its
        // reasoning must already be a separate channel: validation sees only
        // the answer.
        let jsonAnswer = tokenConstraint as? JSONAnswerConstraint
        // A loop inside the thought ends the thought, not the answer, on a
        // single Mac's text row without logprobs (`GenerationLoopExitThinkingPolicy`).
        var exitThinking = GenerationLoopExitThinkingPolicy.resolve(
            modelType: modelType, tokenizer: tokenizer.inner, promptTokens: promptTokens,
            logprobs: engineV2Logprobs != nil, declaresTools: prepared.tools?.isEmpty == false,
            setting: exitThinkingSetting, finalExit: gptossFinalExit)
        // Qwen's families take it only on the builds the A/B proved, or that a list set on the Mac names.
        if exitThinking != nil, GenerationLoopExitThinkingPolicy.keepsLength(
            modelType: modelType, modelID: request.model, setting: exitThinkingSetting) { exitThinking = nil }
        if exitThinking != nil, engineV2Bridge?.servesDistributedPair != false { exitThinking = nil }
        if nativeReasoningBudget != nil { exitThinking = nil }
        // A Gemma 4 resample admitted beside the loop exit serves the request
        // as sent without one, so one response never joins two splices
        // (`GemmaRetryBesideLoopExit`); a loop in it ends as `length`.
        if exitThinking != nil, case .resample? = InklingAutoCallRetry.current,
           GemmaRetryBesideLoopExit.applies(modelType: modelType) { exitThinking = nil }
        // A continuation row would resubmit the prompt without its image
        // spans, so exit-thinking must not apply to image prompts.
        if museImages != nil { exitThinking = nil }
        // Inkling 2's thought budget (`InklingThoughtBudget`): none unless this
        // Mac's key sets one. It ends a thought through the same exit, so it
        // builds that exit when the loop exit's own list leaves it out; a loop
        // still takes the exit only where that list allows it (`loopExits`).
        let loopExits = exitThinking != nil
        var thoughtBudget: Int?
        // Nothing here runs without the key, so an unset key leaves the request as before.
        if InklingThoughtBudget.current != nil, nativeReasoningBudget == nil {
            thoughtBudget = InklingThoughtBudget.resolve(
                modelType: modelType, requested: templateControls.reasoningBudgetTokens,
                logprobs: engineV2Logprobs != nil,
                servesPair: engineV2Bridge?.servesDistributedPair != false)
        }
        if museImages == nil, exitThinking == nil, thoughtBudget != nil {
            exitThinking = GenerationLoopExitThinkingPolicy.resolve(
                modelType: modelType, tokenizer: tokenizer.inner, promptTokens: promptTokens,
                logprobs: engineV2Logprobs != nil, declaresTools: prepared.tools?.isEmpty == false,
                setting: .modelTypes([modelType?.lowercased() ?? ""]), finalExit: gptossFinalExit)
        }
        let loopGuard = GenerationLoopGuardPolicy.resolve(
            modelType: modelType, request: request, prepared: prepared, tokenConstraint: tokenConstraint,
            setting: loopGuardSetting, exitThinking: exitThinking, loopExits: loopExits, thoughtBudget: thoughtBudget)
        // The output's route, chosen before submission: the stop scope below
        // reads the thought as the route's reader does.
        let modelContext = ChatTemplateFixContext(modelId: modelId, modelType: modelType)
        // GLM calls stream to a client that streams; the frames are read from
        // the answer channel, after its reasoning is split off.
        let streamsGLMCalls = toolHandler?.format == .glm5
            && ToolStreamPreparation.streamsGLMCalls(request: request, prepared: prepared, modelType: modelType)
        // The native channel's initial state; nil keeps the raw-text route
        // (the tool handler first, then the downstream think parser).
        let nativeReasoningPrefix: String?
        var promotesTrailingReasoningCalls = false
        if modelType == "mimo_v2" {
            // MiMo ON/unset emits only the assistant header, not an open think
            // span. Empty initial content state keeps native splitting active
            // without fabricating prompt/seed bytes. Output permission is the
            // independently validated Boolean, never this generic probe.
            nativeReasoningPrefix = ""
        } else if let channelPrefix = jsonAnswer?.channelPrefix {
            nativeReasoningPrefix = channelPrefix
        } else if ToolChoiceEnforcementPolicy.usesNativeTextChannels(modelContext) || withholdsGLMOutput
            || glmWithholdsReasoning || streamsGLMCalls {
            nativeReasoningPrefix = ReasoningPromptProbe.streamingPrefix(forPromptTail:
                tokenizer.inner.decode(tokenIds: Array(promptTokens.suffix(ReasoningPromptProbe.tailTokenCount)),
                                       skipSpecialTokens: false)) ?? "<think></think>"
            // An `auto` GLM call from a thought that never closed stays a
            // call, as on the raw-text route (`GLM5ToolSuffix.trailingCalls`).
            promotesTrailingReasoningCalls = streamsGLMCalls && prepared.mode == .auto
        } else if Qwen35TemplateFix.routesReasoningBeforeTools(format: toolHandler?.format,
            requiresToolCall: prepared.requiresToolCall, context: modelContext) {
            // The think parser's own seed, the prompt's think state, starts the
            // split: reasoning is classified before tool parsing, with call
            // frames found by the Qwen parser's own scanner. Without a seed, or
            // with another requested tool parser, the output keeps the raw-text
            // route.
            nativeReasoningPrefix = reasoningPrefix
            promotesTrailingReasoningCalls = true
        } else {
            nativeReasoningPrefix = QwenStrayThinkClose.nativePrefix(promptReasoningPrefix, context: modelContext)
        }
        // Stops skip a thought only where the route's reader opens one
        // (`ReasoningStopScope.thoughtOpensOnlyBeforeAnswer`).
        let stopStringScope = (!startsInAnswer ? nil
            : answerPrefillKind == .autoTools ? Inkling2AnswerPrefill.toolsStopStringScope
            : Inkling2AnswerPrefill.stopStringScope)
            ?? Inkling2PromptContract.stopStringScope(modelType: modelType, prepared: prepared)
            ?? ReasoningStopScope.scope(
            reasoningParser: request.reasoningParser, reasoningPrefix: reasoningPrefix,
            parsesToolCalls: toolHandler != nil,
            thoughtOpensOnlyBeforeAnswer: ReasoningStopScope.thoughtOpensOnlyBeforeAnswer(
                nativePrefix: nativeReasoningPrefix, reasoningPrefix: reasoningPrefix))

        // ONE ENGINE (v0.7.5): every production slot — ProviderLoop AND
        // the standalone server — carries a v2 bridge; the tokenized
        // prompt submits through it. The bridge yields the identical
        // `AsyncStream<GenerationEvent>` shape, so everything downstream —
        // tool-call parsing, SSE framing, error→status mapping, billing
        // extraction — is engine-agnostic. A TEXT request that reaches an
        // entry with NO bridge is a hard internal error (500) —
        // structurally unreachable, kept as loud insurance per the
        // fail-loud contract (the legacy scheduler is deleted).
        let upstream: AsyncStream<GenerationEvent>
        let cancelUpstream: @Sendable () async -> Void
        if let bridge = engineV2Bridge {
            do {
                try checkFirstContentDeadline()
                upstream = try await EngineV2.$promptPreparation.withValue(enginePreparation) {
                    try await bridge.submitTokenized(
                        promptTokens: promptTokens,
                        // Sampling/stop/max-token translation reuses the OpenAI →
                        // internal request mapping (`EngineV2Translation` reads the
                        // internal shape). `logprobs`/`top_logprobs` arrive through
                        // `engineV2Logprobs`. Sealed-body sampling controls
                        // (`engineV2Sampling`) override the decoded upstream fields;
                        // standalone requests use the upstream fields.
                        // `requestSampling` adds Inkling 2's thought ban to either.
                        request: Self.translate(
                            openAIRequest: request, defaultMaxTokens: defaultMaxTokens,
                            logprobs: engineV2Logprobs != nil ? true : nil,
                            topLogprobs: engineV2Logprobs?.topLogprobs,
                            logitBias: requestSampling?.logitBias,
                            seed: requestSampling?.seed,
                            // Exact Flint matches stops on its answer channel only.
                            engineStopStrings: modelType != "flint", nativeReasoningBudget: nativeReasoningBudget),
                        requestId: requestId,
                        // Same per-tenant scope the legacy submit threads into the
                        // checkpoint cache; the bridge maps it to CBv2Request.cacheSalt
                        // (TB-007/T-041 — LIVE as of v0.7.5 when PrefixCachePolicy
                        // funds the cache).
                        cacheScope: requestCacheScope,
                        cacheEnabled: cacheEnabled,
                        cachePolicy: cachePolicy,
                        usageSignal: requestUsage,
                        // Muse Glimmer images: evaluated causal spans with no
                        // prefix identity, so the row neither reuses nor
                        // publishes the prefix cache and is never drafted.
                        multimodal: museImages?.multimodalInput(),
                        mediaKind: museImages == nil ? nil : .image,
                        tokenConstraint: tokenConstraint,
                        stopStringScope: stopStringScope,
                        donationDemand: donationDemand,
                        firstContentDeadline: firstContentDeadline,
                        profile: profile,
                        serviceReservationID: serviceReservationID,
                        serviceReservation: serviceReservation,
                        promptWork: promptWork,
                        distributedRequestOrigin: distributedRequestOrigin,
                        measurementPurpose: measurementPurpose,
                        loopGuard: loopGuard
                    )
                }
                do {
                    try checkFirstContentDeadline()
                } catch {
                    await bridge.cancel(requestId: requestId)
                    throw error
                }
            } catch {
                await releaseBox.fire()
                throw error
            }
            cancelUpstream = { await bridge.cancel(requestId: requestId) }
        } else {
            // Fail-loud backstop: no engine at all on the entry. This can
            // only mean a wiring bug — surface it as a 500 provider fault,
            // never a silent degrade.
            await releaseBox.fire()
            throw MultiModelBatchSchedulerEngineError.generationFailed(
                "internal error: model '\(modelId)' has no serving engine (no v2 bridge)")
        }
        var events = upstream
        var cancelEvents = cancelUpstream
        if let exitThinking, loopGuard != nil, let bridge = engineV2Bridge {
            // The answer after a thought the guard ended: one more engine row on
            // the same slot, with the row's own tokens and the end of thinking.
            let base = request
            let continuationId = requestId + "-exit"
            let defaultMaxTokens = defaultMaxTokens
            let sampling = requestSampling
            let measurementPurpose = measurementPurpose
            let cacheScope = requestCacheScope
            let cacheEnabled = cacheEnabled
            let cachePolicy = cachePolicy
            let donationDemand = donationDemand
            // The continuation's output starts after the end of thinking, so
            // stop strings apply from its first token, whatever the prompt opened
            // (inside the answer, when the exit itself opened it).
            let continuationStopScope = exitThinking.answerStopScope
                ?? Inkling2PromptContract.stopStringScope(modelType: modelType, prepared: prepared)
                ?? ReasoningStopScope.scope(
                reasoningParser: request.reasoningParser, reasoningPrefix: nil, parsesToolCalls: toolHandler != nil)
            // A usage signal belongs to one engine request: the continuation
            // has its own, and the stop that ended the answer is the request's.
            let continuationUsage = EngineV2RequestUsageSignal()
            // The continuation's prompt ends at the next assistant message, as
            // the request's does, so a GPT-OSS `auto` grammar starts over there.
            let autoToolGrammar = tokenConstraint as? GPTOSSAutoToolConstraint
            // A Gemma orphan-call guard continues from the row's own state.
            let gemmaOrphanGuard = tokenConstraint as? GemmaOrphanCallGuardConstraint
            let gemmaGuarded = tokenConstraint as? GemmaGuardedAutoConstraint
            let spliced = LoopExitThinkingContinuation.splice(
                first: upstream,
                cancelFirst: cancelUpstream,
                exit: exitThinking,
                promptTokens: promptTokens,
                // The output the bridge resolved for the row, as it sized the
                // row's service allowance.
                outputBudget: bridge.outputTokens(requested: base.maxTokens, promptTokens: promptTokens.count,
                                                  route: servingRoute),
                submit: { continuationPrompt, budget, cancelled in
                    // The stopped row's stream can end before it releases its
                    // serving slot (a row with a retirement handle): until then
                    // it still counts against the Mac's width.
                    guard await bridge.waitForRowRelease(requestId: requestId, within: .seconds(5)) else {
                        throw LoopExitThinkingContinuation.RowNotReleased()
                    }
                    // A consumer that stopped reading the spliced stream (its
                    // `onTermination(.cancelled)` cancels this task) gets no
                    // continuation row, nor does a cancel that reached only the
                    // splice's control (the local API's disconnect hook).
                    try Task.checkCancellation()
                    guard !cancelled() else { throw CancellationError() }
                    var next = base
                    next.maxTokens = budget
                    var continuationConstraint: (any CBv2TokenConstraint)? = try autoToolGrammar?.withMaxTokens(budget)
                    if let gemmaGuarded {
                        continuationConstraint = try gemmaGuarded.continuing(
                            after: Array(continuationPrompt.dropFirst(promptTokens.count)), maxTokens: budget)
                    } else if let gemmaOrphanGuard {
                        continuationConstraint = gemmaOrphanGuard.continuing(
                            after: Array(continuationPrompt.dropFirst(promptTokens.count)), maxTokens: budget)
                    }
                    // As model calibration submits: the request's prompt progress
                    // has ended, and the owner's make-room hook is the row's.
                    return try await LocalPrefillProgress.$current.withValue(nil) {
                        try await MeFirstOwnerRequest.$makeRoom.withValue(nil) {
                            try await bridge.submitTokenized(
                                promptTokens: continuationPrompt,
                                request: Self.translate(
                                    openAIRequest: next, defaultMaxTokens: defaultMaxTokens,
                                    logitBias: sampling?.logitBias, seed: sampling?.seed,
                                    engineStopStrings: modelType != "flint"),
                                requestId: continuationId,
                                cacheScope: cacheScope,
                                cacheEnabled: cacheEnabled,
                                cachePolicy: cachePolicy,
                                usageSignal: continuationUsage,
                                tokenConstraint: continuationConstraint,
                                stopStringScope: continuationStopScope,
                                donationDemand: donationDemand,
                                firstContentDeadline: nil,
                                measurementPurpose: measurementPurpose,
                                // A loop in the answer still ends it as `length`.
                                loopGuard: GenerationLoopGuardPolicy.resolve(
                                    modelType: modelType, request: next, prepared: prepared,
                                    tokenConstraint: continuationConstraint, setting: loopGuardSetting))
                        }
                    }
                },
                cancelContinuation: { await bridge.cancel(requestId: continuationId) },
                onOutcome: { outcome in
                    if case .continued = outcome {
                        requestUsage.record(matchedStopSequence: continuationUsage.matchedStopSequence)
                    }
                    LoopExitThinkingContinuation.logger.notice(
                        "loop guard ended a thought", metadata: [
                            "request_id": .string(requestId), "outcome": .string(outcome.description)])
                })
            events = spliced.events
            cancelEvents = spliced.cancel
        }
        // A first attempt that may be served once more on this Mac should its
        // `auto` call be refused before anything leaves (`InklingAutoCallRetry`):
        // the row it submitted, which the retry waits out. A Gemma 4 row may
        // also be admitted beside its loop exit (`GemmaRetryBesideLoopExit`):
        // it keeps the exit, and is retried only while the exit has not fired.
        let besideLoopExit = GemmaRetryBesideLoopExit.applies(modelType: modelType)
        if case .first(let retry)? = InklingAutoCallRetry.current, let bridge = engineV2Bridge,
           releaseBox.nativeConsumerLease == nil, exitThinking == nil || loopGuard == nil || besideLoopExit,
           Self.admitsAutoCallRetry(prepared: prepared, request: request, modelType: modelType,
               logprobs: engineV2Logprobs != nil),
           bridge.servesDistributedPair == false, bridge.tracksNativeShutdown == false {
            retry.admit(requestId: requestId, bridge: bridge)
            if besideLoopExit, let exitThinking { retry.watch(loopExit: exitThinking.record) }
        } else if case .first(let retry)? = InklingAutoCallRetry.current, let bridge = engineV2Bridge,
           releaseBox.nativeConsumerLease == nil, exitThinking == nil || loopGuard == nil || besideLoopExit,
           case let (resamples, retriesChosen) = (
               Self.admitsFormatResample(prepared: prepared, request: request, modelType: modelType,
                   logprobs: engineV2Logprobs != nil,
                   temperature: request.temperature ?? bridge.samplingDefaults.temperature ?? 0,
                   topK: request.topK ?? bridge.samplingDefaults.topK ?? 0,
                   seeded: (engineV2Sampling?.seed ?? request.seed) != nil),
               Self.admitsChosenToolRetry(prepared: prepared, request: request, modelType: modelType,
                   logprobs: engineV2Logprobs != nil)),
           resamples || retriesChosen,
           bridge.servesDistributedPair == false, bridge.tracksNativeShutdown == false {
            // Or, with no framed retry, Gemma 4's one resample of a call
            // refused for `format` or `pattern` alone (`GemmaFormatResample`)
            // and its one retry on the function a refused call chose
            // (`GemmaChosenToolRetry`).
            if resamples { retry.allowResample() }
            if retriesChosen { retry.allowChosenToolRetry() }
            retry.admit(requestId: requestId, bridge: bridge)
            if besideLoopExit, let exitThinking { retry.watch(loopExit: exitThinking.record) }
        }

        // After a plain text reply the slot may prefill the next turn's known
        // prefix (`EngineV2Factory.turnContinuationKey`). A request whose answer
        // is constrained, validated or withheld is left alone, and so is a
        // Muse Glimmer image prompt: a text render of its next turn would
        // carry no image spans.
        var turnContinuation: TurnContinuationSource?
        if museImages == nil, let bridge = engineV2Bridge, bridge.turnContinuationCells != nil, cacheEnabled,
            cachePolicy == .default, !requestCacheScope.isEmpty, tokenConstraint == nil,
            measurementPurpose == .serving, releaseBox.nativeConsumerLease == nil,
            request.responseFormat == nil, prepared.responseFormat == nil,
            prepared.glmResponseFormat == nil, jsonAnswer == nil, !withholdsGLMOutput
        {
            let source = request
            let renderTokenizer = tokenizer.inner
            let allowsSchemaMetadata = allowInternalToolSchemaMetadata
            turnContinuation = TurnContinuationSource(
                promptTokens: promptTokens,
                stream: request.stream == true,
                reasoningParser: request.reasoningParser ?? ProviderLoop.inferReasoningParser(for: modelType),
                render: { reply, probe in
                    var next = source
                    next.messages.append(OpenAIChatMessage(role: .assistant, content: .text(reply)))
                    next.messages.append(OpenAIChatMessage(role: .user, content: .text(probe)))
                    let nextPrepared = try ToolChoicePromptPolicy.prepare(
                        next, modelType: modelType, allowInternalSchemaMetadata: allowsSchemaMetadata,
                        glm5PairPostValidation: glm5PairPostValidation)
                    return try ProviderPromptContractPipeline.tokenize(
                        prepared: nextPrepared, request: next, tokenizer: renderTokenizer,
                        modelType: modelType, templateControls: templateControls)
                },
                submit: { source, shared in
                    await bridge.continueTurn(
                        after: requestId, source: source, shared: shared, cacheScope: requestCacheScope)
                })
        }
        return try await makeDeadlineCheckedEventStream(
            upstream: events,
            cancelUpstream: cancelEvents,
            toolHandler: toolHandler,
            // By default an Inkling 2 or Gemma 4 `auto` request with declared
            // tools keeps `length` after whole calls, whether or not the tool
            // grammar held them (`LengthFinishWithCallsPolicy`).
            prepared: prepared.keepingLength(inklingAutoTools: LengthFinishWithCallsPolicy.appliesByDefault(
                prepared: prepared, modelType: modelType)),
            releaseBox: releaseBox,
            usageSignal: requestUsage,
            reasoningPrefix: reasoningPrefix,
            nativeReasoningPrefix: nativeReasoningPrefix,
            recordsWithheldOutput: withholdsGLMOutput,
            preserveInnerReasoningSpans: ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(modelContext),
            promotesTrailingReasoningCalls: promotesTrailingReasoningCalls,
            streamsGLMCalls: streamsGLMCalls,
            nativeGemmaChannels: modelType == "diffusion_gemma",
            nativeGemmaReasoningEnabled: modelType != "diffusion_gemma"
                || DiffusionGemmaReasoningControl.enabled(for: request, controls: templateControls),
            nativeMiMoChannels: modelType == "mimo_v2",
            nativeMiMoThinkingEnabled: nativeMiMoThinkingEnabled,
            absorbStrayThinkClose: ToolChoiceEnforcementPolicy.absorbsStrayThinkClose(modelContext),
            answerStopFilter: answerStopFilter,
            answerFormat: jsonAnswer?.format,
            withholdReasoning: withholdsReasoning,
            rewriteHarmonyFinalHeaders: HarmonyFinalHeaderFilter.applies(to: request, modelId: modelId, modelType: modelType),
            nativeInklingChannels: Inkling2PromptContract.applies(modelType: modelType),
            inklingStreamsCalls: Inkling2PromptContract.applies(modelType: modelType)
                && ToolStreamPreparation.streamsInklingCalls(request: request, prepared: prepared),
            inklingStartsInAnswer: startsInAnswer,
            gemmaThoughtText: InklingToolReasoningHold.writesGemmaThoughtText(modelType: modelType),
            qwen4Reasoning: InklingToolReasoningHold.writesQwen4Reasoning(modelType: modelType),
            harmonyCallRecovery: GPTOSSToolCallRecovery.make(modelType: modelType, format: toolHandler?.format,
                prepared: prepared, loopExit: loopGuard == nil ? nil : exitThinking?.record,
                enabled: GPTOSSToolCallRecovery.enabled),
            nativeGlimmerChannels: MuseGlimmerModelPolicy.isModelType(modelType),
            // A returned `<think>` thought leaves logprobs only on this text route,
            // and only for Qwen4-35B-A3B (`returnedThoughtSpanReasoning`); other
            // routes and families keep today's entries.
            thinkSpanReasoning: Self.returnedThoughtSpanReasoning(
                modelType: modelType, parser: request.reasoningParser),
            qwen4Delivery: qwen4Delivery,
            turnContinuation: turnContinuation
        )
    }

    @inline(__always)
    private func checkFirstContentDeadline() throws {
        try Task.checkCancellation()
        try firstContentDeadline?.check()
    }

    /// Whose request this engine serves (`ServingRoute.current`), for a limit that differs by route. Read inside
    /// `streamChatCompletion`, which binds the local API's owner's wait around the request's preparation.
    private var servingRoute: ServingRoute { .current(firstContentDeadline: firstContentDeadline) }

    private func prepareClusterGLMImage(request: OpenAIChatCompletionRequest,
        templateControls: ChatTemplateControls, requestUsage: EngineV2RequestUsageSignal,
        prepared: ToolChoicePromptPolicy.Prepared, toolHandler: BatchedToolStreamHandler?,
        acquired: consuming AcquiredModel
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        try checkFirstContentDeadline()
        guard engineV2Logprobs == nil, request.responseFormat?.requiresJSONOutput != true,
              let bridge = acquired.engineV2Bridge, let binding = try await bridge.clusterGLMImageIngress() else {
            throw MultiModelBatchSchedulerEngineError.multimodalRejected("GLM cluster image output controls")
        }
        let maximum = request.maxTokens ?? binding.defaultOutput
        let host = try binding.ingress.prepare(request: request, controls: templateControls,
            tokenizer: acquired.tokenizer.inner, maximumPromptTokens: binding.maximumPrompt, maximumOutputTokens: maximum)
        let constraint = try ToolConstraintFactory.make(prepared: prepared, request: request,
            tokenizer: acquired.tokenizer, modelContext: .init(modelId: request.model, modelType: acquired.modelType),
            defaultMaxTokens: maximum, stopTokenIDs: bridge.stopTokenIds, nativePromptTokens: host.tokens)
        guard constraint == nil else {
            throw MultiModelBatchSchedulerEngineError.multimodalRejected("GLM cluster image token constraints")
        }
        try checkFirstContentDeadline()
        let id = "req-" + UUID().uuidString
        let upstream = try await bridge.submitTokenized(promptTokens: host.tokens,
            request: Self.translate(openAIRequest: request, defaultMaxTokens: maximum,
                logitBias: engineV2Sampling?.logitBias, seed: engineV2Sampling?.seed),
            requestId: id, cacheScope: cacheScope, cacheEnabled: false, usageSignal: requestUsage,
            clusterStillImages: host.wire, mediaKind: .image, firstContentDeadline: firstContentDeadline, profile: profile,
            measurementPurpose: measurementPurpose, loopGuard: GenerationLoopGuardPolicy.exempt(.pairMedia))
        do {
            try checkFirstContentDeadline()
            // The rendered image prompt may already leave a think block open.
            // Seed the parser before forwarding output, including length stops
            // that arrive before the model emits the closing marker.
            let reasoningPrefix = ReasoningPromptProbe.streamingPrefix(
                reasoningParser: request.reasoningParser, stream: request.stream,
                promptTokens: host.tokens,
                decodeTail: { acquired.tokenizer.inner.decode(tokenIds: $0, skipSpecialTokens: false) }
            ) ?? contentSeed(parser: request.reasoningParser, stream: request.stream)
            let withheld = pairWithheldReasoningPrefix(controls: templateControls, modelType: acquired.modelType,
                promptTokens: host.tokens, tokenizer: acquired.tokenizer.inner)
            return try await makeDeadlineCheckedEventStream(
                upstream: upstream, cancelUpstream: { await bridge.cancel(requestId: id) },
                toolHandler: toolHandler, prepared: prepared, releaseBox: acquired.releaseToken, usageSignal: requestUsage,
                reasoningPrefix: reasoningPrefix, nativeReasoningPrefix: withheld,
                preserveInnerReasoningSpans: ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(
                    .init(modelId: request.model, modelType: acquired.modelType)),
                withholdReasoning: withheld != nil)
        } catch { await bridge.cancel(requestId: id); throw error }
    }

    /// Reasoning a pair media request excludes is withheld as the single-Mac
    /// media path withholds it: classified on the native channel from the
    /// rendered prompt's think state and dropped there (still counted). Nil
    /// when the request keeps its reasoning, so the parser seed alone applies.
    private func pairWithheldReasoningPrefix(controls: ChatTemplateControls, modelType: String?,
        promptTokens: [Int], tokenizer: any MLXLMCommon.Tokenizer
    ) -> String? {
        guard GLM5NextPromptPolicy.withholdsReasoning(controls, modelType: modelType) else { return nil }
        return ReasoningPromptProbe.streamingPrefix(forPromptTail: tokenizer.decode(
            tokenIds: Array(promptTokens.suffix(ReasoningPromptProbe.tailTokenCount)), skipSpecialTokens: false))
            ?? "<think></think>"
    }

    /// GLM-5.3-Flash images and video on the tensor-parallel pair, served as
    /// the single-Mac product serves them: the same tool-choice rule, the same
    /// prompt, spans and patches (`DistributedGLMMediaIngress`), no token
    /// constraint, no prefix reuse, the same sampling translation and the same
    /// error answers. The pair's ranks run the vision tower and decode.
    private func prepareClusterGLMMedia(request: OpenAIChatCompletionRequest,
        templateControls: ChatTemplateControls, requestUsage: EngineV2RequestUsageSignal,
        prepared: ToolChoicePromptPolicy.Prepared, toolHandler: BatchedToolStreamHandler?,
        acquired: consuming AcquiredModel
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        try checkFirstContentDeadline()
        guard let bridge = acquired.engineV2Bridge, let ingress = bridge.clusterGLMMediaIngress else {
            throw MultiModelBatchSchedulerEngineError.mediaUnsupportedByModel(request.model)
        }
        let modelType = acquired.modelType
        var visionRequest = request
        visionRequest.tools = prepared.tools
        visionRequest.messages = ChatTemplateFixes.normalizeMessages(prepared.messages,
            context: ChatTemplateFixContext(modelId: request.model, modelType: modelType))
        guard prepared.mode == .auto || prepared.mode == .none
            || ToolChoiceEnforcementPolicy.supportsForcedMedia(
                context: .init(modelId: request.model, modelType: modelType), nativeWrapperLoaded: false) else {
            throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                "inference-enforced tool_choice is not supported for multimodal requests",
                refusal: .unsupportedForcedToolChoice)
        }
        let host: DistributedGLMMediaIngress.Prepared
        do {
            profile?.mark(.promptPrepStart)
            let started = SuspendingClock.now
            // GLM normalizes the original request exactly as its text path does.
            host = try await ingress.prepare(request: request, controls: templateControls,
                tokenizer: acquired.tokenizer.inner)
            if let profile {
                let micros = RequestProfileBuilder.microseconds(SuspendingClock.now - started)
                let count = Int64(host.tokens.count)
                profile.update { f, now in
                    f.mark(.promptPrepEnd, offsetUs: now); f.set(.promptTokens, count); f.add(.visionPrep, us: micros)
                }
            }
        } catch {
            throw MediaFailure.outward(
                error, route: .glmPair, modelId: request.model,
                mediaKind: EngineV2VisionPrefill.mediaKind(of: request),
                emitTelemetry: (engineV2Vision ?? .production).emitTelemetry)
        }
        try checkFirstContentDeadline()
        let id = "req-" + UUID().uuidString
        let upstream = try await bridge.submitTokenized(promptTokens: host.tokens,
            request: Self.translate(openAIRequest: visionRequest, defaultMaxTokens: defaultMaxTokens,
                logprobs: engineV2Logprobs != nil ? true : nil, topLogprobs: engineV2Logprobs?.topLogprobs,
                logitBias: engineV2Sampling?.logitBias, seed: engineV2Sampling?.seed),
            requestId: id, cacheScope: cacheScope, cacheEnabled: false,
            usageSignal: requestUsage, clusterGLMMedia: host.wire, mediaKind: host.mediaKind,
            firstContentDeadline: firstContentDeadline, profile: profile, measurementPurpose: measurementPurpose,
            loopGuard: GenerationLoopGuardPolicy.exempt(.pairMedia))
        do {
            try checkFirstContentDeadline()
            // Seed the parser from the rendered media prompt: reasoning for an
            // open block, content for a closed one (thinking-disabled media).
            let reasoningPrefix = ReasoningPromptProbe.streamingPrefix(
                reasoningParser: visionRequest.reasoningParser, stream: visionRequest.stream,
                promptTokens: host.tokens,
                decodeTail: { acquired.tokenizer.inner.decode(tokenIds: $0, skipSpecialTokens: false) }
            ) ?? contentSeed(parser: visionRequest.reasoningParser, stream: visionRequest.stream)
            let withheld = pairWithheldReasoningPrefix(controls: templateControls, modelType: modelType,
                promptTokens: host.tokens, tokenizer: acquired.tokenizer.inner)
            return try await makeDeadlineCheckedEventStream(
                upstream: upstream, cancelUpstream: { await bridge.cancel(requestId: id) },
                toolHandler: toolHandler, prepared: prepared, releaseBox: acquired.releaseToken, usageSignal: requestUsage,
                reasoningPrefix: reasoningPrefix, nativeReasoningPrefix: withheld,
                preserveInnerReasoningSpans: ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(
                    .init(modelId: request.model, modelType: modelType)),
                withholdReasoning: withheld != nil)
        } catch { await bridge.cancel(requestId: id); throw error }
    }

    /// The loaded pair explicitly owns Qwen's actual vision tower and MRoPE.
    /// Preprocessing stays in the admitted host scope; encoded inputs remain
    /// charged through both submission completion and native retirement.
    private func prepareClusterQwenMedia(request: OpenAIChatCompletionRequest,
        templateControls: ChatTemplateControls, requestUsage: EngineV2RequestUsageSignal,
        prepared: ToolChoicePromptPolicy.Prepared, toolHandler: BatchedToolStreamHandler?,
        acquired: consuming AcquiredModel
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        try checkFirstContentDeadline()
        guard let bridge = acquired.engineV2Bridge, let ingress = bridge.clusterQwenMediaIngress,
            let hostBudget = bridge.clusterQwenMediaHostBudget else {
            throw MultiModelBatchSchedulerEngineError.mediaUnsupportedByModel(request.model)
        }
        // JSON/schema prompt preparation and response validation are shared with
        // standalone serving. They do not require a native token constraint.
        guard prepared.mode == .auto || prepared.mode == .none else {
            throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                "inference-enforced tool_choice is not supported for multimodal requests",
                refusal: .unsupportedForcedToolChoice)
        }
        var visionRequest = request
        visionRequest.tools = prepared.tools
        visionRequest.messages = ChatTemplateFixes.normalizeMessages(prepared.messages,
            context: ChatTemplateFixContext(modelId: request.model, modelType: acquired.modelType))
        let host: DistributedQwenMediaIngress.Prepared
        do {
            profile?.mark(.promptPrepStart)
            let started = SuspendingClock.now
            host = try await ingress.prepare(request: visionRequest, controls: templateControls,
                tokenizer: acquired.tokenizer.inner, hostBudget: hostBudget)
            if let profile {
                let micros = RequestProfileBuilder.microseconds(SuspendingClock.now - started)
                let count = Int64(host.tokens.count)
                profile.update { f, now in
                    f.mark(.promptPrepEnd, offsetUs: now); f.set(.promptTokens, count); f.add(.visionPrep, us: micros)
                }
            }
        } catch {
            throw MediaFailure.outward(
                error, route: .qwenPair, modelId: request.model,
                mediaKind: EngineV2VisionPrefill.mediaKind(of: visionRequest),
                emitTelemetry: (engineV2Vision ?? .production).emitTelemetry)
        }
        defer { host.lifetime.releaseIfUnsubmitted() }
        try checkFirstContentDeadline()
        let id = "req-" + UUID().uuidString
        let translated = Self.translate(openAIRequest: visionRequest, defaultMaxTokens: defaultMaxTokens,
            logprobs: engineV2Logprobs != nil ? true : nil, topLogprobs: engineV2Logprobs?.topLogprobs,
            logitBias: engineV2Sampling?.logitBias, seed: engineV2Sampling?.seed)
        let upstream = try await host.lifetime.withSubmission(requestID: id) { wire, _ in
            try await bridge.submitTokenized(promptTokens: host.tokens, request: translated,
                requestId: id, cacheScope: cacheScope, cacheEnabled: false,
                usageSignal: requestUsage, clusterQwenMedia: wire, qwenMediaLifetime: host.lifetime,
                mediaKind: host.mediaKind, firstContentDeadline: firstContentDeadline,
                profile: profile, measurementPurpose: measurementPurpose,
                loopGuard: GenerationLoopGuardPolicy.exempt(.pairMedia))
        }
        do {
            try checkFirstContentDeadline()
            let promptReasoningPrefix = ReasoningPromptProbe.streamingPrefix(
                reasoningParser: visionRequest.reasoningParser, stream: visionRequest.stream,
                promptTokens: host.tokens,
                decodeTail: { acquired.tokenizer.inner.decode(tokenIds: $0, skipSpecialTokens: false) }
            )
            let reasoningPrefix = promptReasoningPrefix
                ?? contentSeed(parser: visionRequest.reasoningParser, stream: visionRequest.stream)
            let modelContext = ChatTemplateFixContext(modelId: request.model, modelType: acquired.modelType)
            let mediaToolHandler = try QwenStrayThinkClose.mediaToolHandler(
                existing: toolHandler, prefix: promptReasoningPrefix, request: visionRequest,
                prepared: prepared, context: modelContext)
            return try await makeDeadlineCheckedEventStream(
                upstream: upstream, cancelUpstream: { await bridge.cancel(requestId: id) },
                toolHandler: mediaToolHandler, prepared: prepared, releaseBox: acquired.releaseToken, usageSignal: requestUsage,
                reasoningPrefix: reasoningPrefix,
                nativeReasoningPrefix: QwenStrayThinkClose.nativePrefix(promptReasoningPrefix,
                    context: modelContext),
                preserveInnerReasoningSpans: ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(modelContext),
                absorbStrayThinkClose: QwenStrayThinkClose.applies(modelContext),
                withholdReasoning: ProviderPromptContractPipeline.withholdsReasoning(
                    visionRequest, controls: templateControls, modelType: acquired.modelType))
        } catch { await bridge.cancel(requestId: id); throw error }
    }

    /// Same authenticated parser, acquired lease, bridge, tool validator and
    /// native reasoning router as text. Never enter generic VLM generation.
    private func prepareNativeMiMoMedia(request: OpenAIChatCompletionRequest,
        templateControls: ChatTemplateControls, requestUsage: EngineV2RequestUsageSignal,
        prepared: ToolChoicePromptPolicy.Prepared, toolHandler: BatchedToolStreamHandler?,
        thinkingEnabled: Bool, reasoningBudget: NativeReasoningBudget?, acquired: consuming AcquiredModel
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent,Error> {
        try checkFirstContentDeadline()
        try templateControls.rawMiMoControls.validateMedia(modelType:acquired.modelType)
        if let bridge = acquired.engineV2Bridge, let binding = try await bridge.draftMiMoImageIngress() {
            guard reasoningBudget == nil else {
                throw NativeReasoningBudget.refusal("MiMo cluster media does not support reasoning budgets")
            }
            guard engineV2Logprobs == nil,request.responseFormat?.requiresJSONOutput != true else {
                throw MultiModelBatchSchedulerEngineError.multimodalRejected("MiMo cluster media output controls")
            }
            let normalized = try ProviderPromptContractPipeline.normalizedInput(prepared:prepared,request:request,
                modelType:acquired.modelType,templateControls:templateControls,preserveMiMoMediaParts:true)
            let maximum = request.maxTokens ?? binding.defaultOutput
            let host = try binding.ingress.prepare(normalized:normalized,tokenizer:acquired.tokenizer.inner,
                maximumPromptTokens:binding.maximumPrompt,maximumOutputTokens:maximum)
            let constraint = try ToolConstraintFactory.make(prepared:prepared,request:request,
                tokenizer:acquired.tokenizer,modelContext:.init(modelId:request.model,modelType:acquired.modelType),
                defaultMaxTokens:maximum,stopTokenIDs:bridge.stopTokenIds,nativePromptTokens:host.tokens)
            guard constraint == nil else {
                throw MultiModelBatchSchedulerEngineError.multimodalRejected("MiMo cluster media token constraints")
            }
            try checkFirstContentDeadline()
            let id = "req-" + UUID().uuidString
            let upstream = try await bridge.submitTokenized(promptTokens:host.tokens,
                request:Self.translate(openAIRequest:request,defaultMaxTokens:maximum,
                    logitBias:engineV2Sampling?.logitBias,seed:engineV2Sampling?.seed),
                requestId:id,cacheScope:cacheScope,cacheEnabled:true,cachePolicy:cachePolicy,usageSignal:requestUsage,
                mimoClusterImages:host.wire,firstContentDeadline:firstContentDeadline,profile:profile,
                measurementPurpose:measurementPurpose,loopGuard:GenerationLoopGuardPolicy.exempt(.pairMedia))
            do {
                return try makeEventStream(upstream:upstream,cancelUpstream:{ await bridge.cancel(requestId:id) },
                    toolHandler:toolHandler,prepared:prepared,releaseBox:acquired.releaseToken,
                    usageSignal:requestUsage,nativeReasoningPrefix:"",
                    preserveInnerReasoningSpans:ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(
                        .init(modelId:request.model,modelType:acquired.modelType)),
                    nativeMiMoChannels:true,nativeMiMoThinkingEnabled:thinkingEnabled)
            } catch { await bridge.cancel(requestId:id);throw error }
        }
        guard engineV2Logprobs == nil, request.minP == nil || request.minP == 0,
              request.responseFormat?.requiresJSONOutput != true,
              let bridge = acquired.engineV2Bridge, acquired.nativeConsumerLease != nil else {
            throw MultiModelBatchSchedulerEngineError.multimodalRejected("native media output controls are unsupported")
        }
        let binding = try await bridge.nativeMiMoDecodedMediaBinding()
        if MediaIngest.hasAudio(request) {
            let audio = try await bridge.nativeMiMoDecodedAudioBinding()
            guard audio.load === binding.load else { throw MiMoV26ServingLoadError.nativeOwnerMismatch }
        }
        try checkFirstContentDeadline()
        // Compose with the reviewed native prepared-media deadline packet.
        // The SAME authenticated absolute deadline reaches existing atomic
        // SDK admission below; missing rates/expired clocks still refuse.
        // Never bypass it with a fabricated nil or text-only cost proof.
        let normalized = try ProviderPromptContractPipeline.normalizedInput(prepared:prepared,
            request:request,modelType:acquired.modelType,templateControls:templateControls,
            preserveMiMoMediaParts:true)
        let maximumOutput = request.maxTokens ?? binding.defaultMaxTokens
        let started = SuspendingClock.now
        profile?.mark(.promptPrepStart)
        let native = try await binding.load.prepareEncodedMediaInOwnedTask(normalized:normalized,
            controls:templateControls,maximumOutputTokens:maximumOutput,sampling:binding.sampling,acquired:acquired)
        defer {
            if let input = native.request.multimodal { native.engine.discardUnsubmittedNativeMedia(input) }
        }
        try checkFirstContentDeadline()
        if let profile {
            let elapsed = RequestProfileBuilder.microseconds(SuspendingClock.now - started)
            profile.update { fields, now in
                fields.mark(.promptPrepEnd,offsetUs:now)
                fields.set(.promptTokens,Int64(native.request.promptTokens.count))
                fields.add(.visionPrep,us:elapsed)
            }
        }
        let constraint = try ToolConstraintFactory.make(prepared:prepared,request:request,
            tokenizer:acquired.tokenizer,modelContext:.init(modelId:request.model,modelType:acquired.modelType),
            defaultMaxTokens:maximumOutput,stopTokenIDs:bridge.stopTokenIds,
            nativePromptTokens:native.request.promptTokens)
        guard constraint == nil else {
            throw MultiModelBatchSchedulerEngineError.multimodalRejected("native media token constraints are unsupported")
        }
        let id = "req-" + UUID().uuidString
        let upstream = try await bridge.submitTokenized(promptTokens:native.request.promptTokens,
            request:Self.translate(openAIRequest:request,defaultMaxTokens:maximumOutput,
                logitBias:engineV2Sampling?.logitBias,seed:engineV2Sampling?.seed,
                nativeReasoningBudget:reasoningBudget),
            requestId:id,cacheScope:cacheScope,cacheEnabled:false,usageSignal:requestUsage,
            multimodal:native.request.multimodal,
            // The native channel splits this output (`nativeReasoningPrefix: ""` below).
            stopStringScope:ReasoningStopScope.scope(reasoningParser:request.reasoningParser,reasoningPrefix:nil,
                parsesToolCalls:toolHandler != nil,thoughtOpensOnlyBeforeAnswer:true),
            firstContentDeadline:firstContentDeadline,profile:profile,
            measurementPurpose:measurementPurpose,loopGuard:GenerationLoopGuardPolicy.exempt(.nativeMiMoMedia))
        // Install the ONE existing router/forwarder before any post-submit
        // cancellation veto. Its protected mode drains actual terminal/error.
        do {
            return try makeEventStream(upstream:upstream,cancelUpstream:{ await bridge.cancel(requestId:id) },
                toolHandler:toolHandler,prepared:prepared,releaseBox:acquired.releaseToken,
                usageSignal:requestUsage,nativeReasoningPrefix:"",
                preserveInnerReasoningSpans:ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(
                    .init(modelId:request.model,modelType:acquired.modelType)),
                nativeMiMoChannels:true,nativeMiMoThinkingEnabled:thinkingEnabled,
                nativeMediaTerminalDrain:true)
        } catch {
            await bridge.cancel(requestId:id)
            throw error
        }
    }

    private func checkFirstContentDeadline(
        releasing releaseBox: OneShotRelease
    ) async throws {
        do {
            try checkFirstContentDeadline()
        } catch {
            await releaseBox.fire()
            throw error
        }
    }

    /// Muse Glimmer image preparation on the text route, under the media
    /// memory gate: every image is reserved at its ceiling (tower working
    /// set, evaluated features, `maximumPromptTokensPerImage` KV tokens)
    /// before any decode, and the reservation is released once the features
    /// are evaluated, where the bridge's own admission takes over. Refusals
    /// keep the generic media path's mappings: deadline, cancellation and
    /// input faults as they are, the request's own image faults as 400s, and
    /// anything else as a retryable construction refusal.
    private func prepareMuseGlimmerImages(
        encoder: MuseGlimmerImageEncoder, request: OpenAIChatCompletionRequest,
        prepared: ToolChoicePromptPolicy.Prepared, tokenizer: any MLXLMCommon.Tokenizer,
        modelType: String?, templateControls: ChatTemplateControls,
        visionGate: VisionMemoryGate?, releaseBox: OneShotRelease
    ) async throws -> EngineV2VisionPrefill.PreparedSubmission {
        try await checkFirstContentDeadline(releasing: releaseBox)
        let mediaReqId = "vlm-\(UUID().uuidString.prefix(12))"
        let mediaGate = visionGate
            ?? VisionMemoryGate(kvBudget: nil, fp16KVBytesPerToken: 0, contextLength: 0)
        let reservation = MuseGlimmerVisionBudget.reservation(
            request: request, defaultMaxTokens: defaultMaxTokens, contextLength: mediaGate.contextLength)
        let (bytes, overflow) = MediaIngest.projectedDecodeBytes(request)
            .addingReportingOverflow(reservation.bytes)
        let projectedBytes = overflow ? UInt64.max : bytes
        guard await mediaGate.reserve(
            requestId: mediaReqId, mediaDecodeBytes: projectedBytes, kvTokens: reservation.kvTokens)
        else {
            await releaseBox.fire()
            Self.mediaGateLogger.notice("vision request refused by the media memory gate", metadata: [
                "media_decode_mib": "\(projectedBytes / (1024 * 1024))",
                "kv_tokens": "\(reservation.kvTokens)"])
            throw MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable
        }
        do {
            let images = try await MuseGlimmerImagePrefill.prepare(
                prepared: prepared, request: request, tokenizer: tokenizer, modelType: modelType,
                templateControls: templateControls, encoder: encoder,
                checkpoint: { try checkFirstContentDeadline() })
            await mediaGate.release(requestId: mediaReqId)
            return images.submission
        } catch {
            await mediaGate.release(requestId: mediaReqId)
            await releaseBox.fire()
            if let failure = error as? PreContentDeadlineFailure { throw failure }
            if error is CancellationError { throw CancellationError() }
            if let mediaError = error as? MediaIngest.MediaError { throw mediaError }
            if let engineError = error as? MultiModelBatchSchedulerEngineError { throw engineError }
            if let clientFault = MuseGlimmerImagePrefill.clientFault(for: error, modelID: request.model) {
                throw clientFault
            }
            (engineV2Vision ?? .production).emitTelemetry(EngineV2VisionPrefill.refusalTelemetryEvent(
                modelId: request.model, mediaKind: .image, error: error))
            throw EngineV2VisionPrefill.constructionRefusal(for: error, mediaKind: .image)
        }
    }

    /// Build the outer event stream only while the absolute pre-content
    /// deadline remains live. `makeEventStream` starts its forwarding task
    /// synchronously, so an expiry observed after construction must cancel the
    /// engine row and release the model pin before the throw escapes.
    private func makeDeadlineCheckedEventStream(
        upstream: AsyncStream<GenerationEvent>,
        cancelUpstream: @escaping @Sendable () async -> Void,
        toolHandler: BatchedToolStreamHandler?,
        prepared: ToolChoicePromptPolicy.Prepared,
        releaseBox: OneShotRelease,
        usageSignal: EngineV2RequestUsageSignal,
        reasoningPrefix: String? = nil,
        nativeReasoningPrefix: String? = nil,
        recordsWithheldOutput: Bool = false,
        preserveInnerReasoningSpans: Bool = false,
        promotesTrailingReasoningCalls: Bool = false,
        streamsGLMCalls: Bool = false,
        nativeGemmaChannels: Bool = false,
        nativeGemmaReasoningEnabled: Bool = true,
        nativeMiMoChannels: Bool = false,
        nativeMiMoThinkingEnabled: Bool = true,
        absorbStrayThinkClose: Bool = false,
        answerStopFilter: FlintAnswerStopFilter? = nil,
        answerFormat: JSONAnswerFormat? = nil,
        withholdReasoning: Bool = false,
        rewriteHarmonyFinalHeaders: Bool = false,
        nativeInklingChannels: Bool = false,
        inklingStreamsCalls: Bool = false,
        inklingStartsInAnswer: Bool = false,
        gemmaThoughtText: Bool = false,
        qwen4Reasoning: Bool = false,
        harmonyCallRecovery: GPTOSSToolCallRecovery? = nil,
        nativeGlimmerChannels: Bool = false,
        thinkSpanReasoning: Bool = false,
        qwen4Delivery: Qwen4StreamedCallCoverage.Delivery? = nil,
        turnContinuation: TurnContinuationSource? = nil
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        do {
            try checkFirstContentDeadline()
        } catch {
            await cancelUpstream()
            await releaseBox.fire()
            throw error
        }
        do {
            let stream = try makeEventStream(
                upstream: upstream,
                cancelUpstream: cancelUpstream,
                toolHandler: toolHandler,
                prepared: prepared,
                releaseBox: releaseBox,
                usageSignal: usageSignal,
                reasoningPrefix: reasoningPrefix,
                nativeReasoningPrefix: nativeReasoningPrefix,
                recordsWithheldOutput: recordsWithheldOutput,
                preserveInnerReasoningSpans: preserveInnerReasoningSpans,
                promotesTrailingReasoningCalls: promotesTrailingReasoningCalls,
                streamsGLMCalls: streamsGLMCalls,
                nativeGemmaChannels: nativeGemmaChannels,
                nativeGemmaReasoningEnabled: nativeGemmaReasoningEnabled,
                nativeMiMoChannels: nativeMiMoChannels,
                nativeMiMoThinkingEnabled: nativeMiMoThinkingEnabled,
                absorbStrayThinkClose: absorbStrayThinkClose,
                answerStopFilter: answerStopFilter,
                answerFormat: answerFormat,
                withholdReasoning: withholdReasoning,
                rewriteHarmonyFinalHeaders: rewriteHarmonyFinalHeaders,
                nativeInklingChannels: nativeInklingChannels,
                inklingStreamsCalls: inklingStreamsCalls,
                inklingStartsInAnswer: inklingStartsInAnswer,
                gemmaThoughtText: gemmaThoughtText,
                qwen4Reasoning: qwen4Reasoning,
                harmonyCallRecovery: harmonyCallRecovery,
                nativeGlimmerChannels: nativeGlimmerChannels,
                thinkSpanReasoning: thinkSpanReasoning,
                qwen4Delivery: qwen4Delivery,
                turnContinuation: turnContinuation)
            try checkFirstContentDeadline()
            return stream
        } catch {
            releaseBox.nativeConsumerLease?.closeAndCancel()
            await cancelUpstream()
            await releaseBox.fire()
            throw error
        }
    }

    /// Translate an engine `GenerationEvent` stream into the upstream
    /// `MLXServerGenerationEvent` shape, with tool-call parsing, usage/info
    /// framing, structured-error promotion, and release-on-every-exit.
    /// Shared by the batched/v2 TEXT path and the v0.7.5 media-through-v2
    /// path (which passes `toolHandler: nil` — see the routing comment —
    /// except a closed-thought Qwen prompt, `QwenStrayThinkClose.mediaToolHandler`)
    /// so the downstream SSE/billing contract is identical for both.
    private func makeEventStream(
        upstream: AsyncStream<GenerationEvent>,
        cancelUpstream: @escaping @Sendable () async -> Void,
        toolHandler: BatchedToolStreamHandler?,
        prepared: ToolChoicePromptPolicy.Prepared,
        releaseBox: OneShotRelease,
        usageSignal: EngineV2RequestUsageSignal,
        reasoningPrefix: String? = nil,
        nativeReasoningPrefix: String? = nil,
        recordsWithheldOutput: Bool = false,
        preserveInnerReasoningSpans: Bool = false,
        promotesTrailingReasoningCalls: Bool = false,
        streamsGLMCalls: Bool = false,
        nativeGemmaChannels: Bool = false,
        nativeGemmaReasoningEnabled: Bool = true,
        nativeMiMoChannels: Bool = false,
        nativeMiMoThinkingEnabled: Bool = true,
        nativeMediaTerminalDrain: Bool = false,
        absorbStrayThinkClose: Bool = false,
        answerStopFilter: FlintAnswerStopFilter? = nil,
        answerFormat: JSONAnswerFormat? = nil,
        withholdReasoning: Bool = false,
        rewriteHarmonyFinalHeaders: Bool = false,
        nativeInklingChannels: Bool = false,
        inklingStreamsCalls: Bool = false,
        inklingStartsInAnswer: Bool = false,
        gemmaThoughtText: Bool = false,
        gemmaHoldEnabled: Bool = InklingToolReasoningHold.gemmaEnabled,
        qwen4Reasoning: Bool = false,
        qwen4HoldEnabled: Bool = InklingToolReasoningHold.qwen4Enabled,
        harmonyCallRecovery: GPTOSSToolCallRecovery? = nil,
        nativeGlimmerChannels: Bool = false,
        thinkSpanReasoning: Bool = false,
        qwen4Delivery: Qwen4StreamedCallCoverage.Delivery? = nil,
        turnContinuation: TurnContinuationSource? = nil
    ) throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        // A declined thought on the raw-text route, where the downstream
        // `<think>` parser (seeded with `reasoningPrefix`, set only for the
        // `qwen3` / `deepseek_r1` formats) would split and send it, is split
        // on the native channel from the same seed instead, so the router
        // withholds it (`ProviderPromptContractPipeline.declinesReasoning`).
        let nativeReasoningPrefix = nativeReasoningPrefix
            ?? (withholdReasoning ? Self.declinedThoughtSeed(reasoningPrefix) : nil)
        // Read where the stream starts, inside the coordinator path's scope.
        let withheldReasoningHeartbeat = InklingWithheldReasoningHeartbeat.enabled
        // The serving path holds this request's heartbeat until its first call
        // or answer byte (`InklingToolHeartbeatHold`), so its event does not
        // start the response for the call check (`InklingAutoCallCheck`).
        let heartbeatHeld = withheldReasoningHeartbeat && prepared.validatesAutoCallsBeforeStart
            && InklingToolHeartbeatHold.enabled
        // An Inkling 2 `auto` tool request's visible thought waits for its
        // first call or answer byte the same way (`InklingToolReasoningHold`).
        let holdsReasoning = InklingToolReasoningHold.applies(
            prepared: prepared, nativeInklingChannels: nativeInklingChannels,
            servesCoordinator: withheldReasoningHeartbeat || InklingToolReasoningHold.labLocal,
            withholdsReasoning: withholdReasoning,
            logprobs: engineV2Logprobs != nil)
        // A Gemma 4 `auto` tool request's thought, which reaches this stream
        // as answer text, waits for the first byte past it the same way
        // (`InklingToolReasoningHold.Mode.gemmaThoughtText`).
        let holdsGemmaThought = InklingToolReasoningHold.appliesToGemma(
            prepared: prepared, gemmaThoughtText: gemmaThoughtText,
            servesCoordinator: withheldReasoningHeartbeat || InklingToolReasoningHold.labLocal,
            logprobs: engineV2Logprobs != nil, enabled: gemmaHoldEnabled)
        // A Qwen4 `auto` tool request's thought, the native router's reasoning
        // deltas, waits for its first call or answer byte the same way, when its
        // own switch is on (`InklingToolReasoningHold.appliesToQwen4`, off by default).
        let holdsQwen4Thought = InklingToolReasoningHold.appliesToQwen4(
            prepared: prepared, qwen4Reasoning: qwen4Reasoning,
            servesCoordinator: withheldReasoningHeartbeat || InklingToolReasoningHold.labLocal,
            withholdsReasoning: withholdReasoning, logprobs: engineV2Logprobs != nil, enabled: qwen4HoldEnabled)
        let reasoningHoldDeadline = firstContentDeadline
        let glimmerReferenceCalls = museGlimmerReferenceToolCalls
        // One forwarding implementation preserves all parser/event bytes. The
        // native path changes only task ownership and cancellation handoff.
        let forward: @Sendable (AsyncThrowingStream<MLXServerGenerationEvent, Error>.Continuation,
                                @Sendable () -> Void) async -> Void = { continuation, removeDisconnect in
                defer { removeDisconnect() }
                var promptTokenCount = 0
                var completionTokens = 0
                var startedAt = Date()
                var firstTokenAt: Date?
                var lastTokenAt: Date?
                var stopReason: String = "stop"
                // The engine said "stop" itself; a stream that ends without a
                // reason keeps the default above and is not a finished reply.
                var engineReportedStop = false
                var failed: String?
                var observedEngineTerminal = false
                var mediaParserFailure: Error?
                // Typed platform/engine terminal (deadline lease / watchdog),
                // carrying the cause + reconciled usage so they survive the
                // throw instead of being flattened into a string by `failed`.
                var failedTerminal: MultiModelBatchSchedulerEngineError?
                // A streamed Qwen4 call this response leaves open is counted by what ended it.
                // A cancel is counted where it is seen: finishing the stream cancels this task too.
                let qwen4Calls = qwen4Delivery?.calls
                defer {
                    qwen4Calls?.end(stopReason == "length" && failed == nil && failedTerminal == nil
                        ? .cut : .interrupted)
                }
                var router = NativeToolStreamRouter(handler: toolHandler,
                    requiresToolCall: prepared.requiresToolCall, nativePrefix: nativeReasoningPrefix,
                    // The set `ToolArgumentNulls` value only: Qwen 3.6's unset default is the
                    // handler's (`makeHandler`); a Qwen frame's parse-or-not check here agrees either way.
                    tools: ToolArgumentSchemas.parserSpecs(prepared.tools),
                    preserveInnerReasoningSpans: preserveInnerReasoningSpans,
                    promotesTrailingReasoningCalls: promotesTrailingReasoningCalls,
                    nativeGemmaChannels: nativeGemmaChannels,
                    nativeGemmaReasoningEnabled: nativeGemmaReasoningEnabled,
                    nativeMiMoChannels: nativeMiMoChannels,
                    nativeMiMoThinkingEnabled: nativeMiMoThinkingEnabled,
                    nativeMiMoRequiresConstraint: nativeMiMoChannels && prepared.mode.requiresInferenceConstraint,
                    absorbStrayThinkClose: absorbStrayThinkClose,
                    withholdReasoning: withholdReasoning, streamedCalls: prepared,
                    streamsGLMCalls: streamsGLMCalls,
                    nativeInklingChannels: nativeInklingChannels, inklingStreamsCalls: inklingStreamsCalls,
                    inklingStartsInAnswer: inklingStartsInAnswer,
                    withheldReasoningHeartbeat: withheldReasoningHeartbeat,
                    nativeGlimmerChannels: nativeGlimmerChannels,
                    glimmerReferenceCalls: glimmerReferenceCalls,
                    glimmerDeclaredTools: nativeGlimmerChannels ? prepared.declaredTools?.map { $0.toolSpec() } : nil,
                    qwen4Calls: qwen4Calls)
                // Withheld reasoning must not return as logprob entry tokens. A
                // prompt that opens the thought (GLM with thinking on, which
                // seeds the native channel with an open block) starts inside it.
                // Inkling 2 frames its thoughts as messages, not `<think>` spans,
                // and returns only its answer's entries even when it returns the thought.
                // A returned `<think>` thought is dropped too (`ReturnedThoughtLogprobs`),
                // except where the entries ride the reasoning frames (a relay channel).
                var reasoningLogprobs = WithheldReasoningLogprobs.forRequest(
                    withholdsReasoning: withholdReasoning, logprobs: engineV2Logprobs != nil,
                    inklingChannels: nativeInklingChannels,
                    startsInThought: WithheldReasoningLogprobs.startsInThought(
                        nativePrefix: nativeReasoningPrefix, parserSeed: reasoningPrefix,
                        withholdsReasoning: withholdReasoning),
                    thinkSpanReasoning: thinkSpanReasoning,
                    coversReasoning: engineV2Logprobs?.relay != nil)
                // That filter reads think tags. Muse Glimmer's reasoning is a
                // framed message it cannot tell from the answer, so a request
                // that declines reasoning gets no logprob entries at all,
                // never its withheld reasoning's.
                let withholdsEveryLogprob = nativeGlimmerChannels && withholdReasoning
                // Raw output passes this holdback before channel/tool parsing,
                // so a matched answer stop and its tail are never parsed.
                var answerStops = answerStopFilter
                // GPT-OSS answers under `final <|constrain|>json` reach the Harmony parser as `final`.
                var finalHeaders = rewriteHarmonyFinalHeaders ? HarmonyFinalHeaderFilter() : nil
                // Exact Flint's prepared format, or the format a constrained
                // Qwen answer was compiled with.
                var formatOutput = (answerFormat ?? prepared.responseFormat).map(JSONAnswerOutput.init)
                var glmAnswer = prepared.glmResponseFormat.map(GLM5NextResponseFormatOutput.init)
                // GPT-OSS calls its Harmony parser does not see (`GPTOSSToolCallRecovery`).
                var callRecovery = harmonyCallRecovery
                // Held visible thought (`InklingToolReasoningHold`): it is not
                // sent, so it does not start the response for the call check.
                let reasoningHoldMode: InklingToolReasoningHold.Mode = holdsGemmaThought ? .gemmaThoughtText : .inklingReasoning
                var reasoningHold = InklingToolReasoningHold.Gate(releaseAt: holdsReasoning || holdsGemmaThought || holdsQwen4Thought
                    ? InklingToolReasoningHold.releaseAt(start: .now, deadline: reasoningHoldDeadline,
                        fallback: InklingToolReasoningHold.fallback(for: reasoningHoldMode)) : nil,
                    mode: reasoningHoldMode)
                // The reply as the client receives it, kept only when a turn
                // continuation may follow this request.
                var replyCapture = turnContinuation.map {
                    TurnReplyCapture(stream: $0.stream, reasoningParser: $0.reasoningParser)
                }
                /// A GLM JSON answer leaves only after it validates; its
                /// reasoning and every other event stream unchanged.
                func deliver(_ routed: MLXServerGenerationEvent) {
                    formatOutput?.observe(routed)
                    if glmAnswer == nil {
                        replyCapture?.observe(routed)
                        continuation.yield(routed)
                    } else if let visible = glmAnswer?.withholding(routed) {
                        continuation.yield(visible)
                    } else {
                        return
                    }
                    if !(heartbeatHeld && routed == InklingWithheldReasoningHeartbeat.event) {
                        router.responseStarted = true
                    }
                }
                func releaseHeldReasoning() {
                    for held in reasoningHold.release() { deliver(held) }
                }
                /// The held thought leaves first, in one piece, with the first
                /// event that is not reasoning; held, it is generated output not
                /// framed yet, as a withheld thought is.
                func send(_ routed: MLXServerGenerationEvent) {
                    // Gemma 4's thought is answer text here: the gate passes
                    // what is past the thought, after the thought in one piece.
                    if reasoningHold.takesText, case .content(let text) = routed {
                        let leaving = reasoningHold.pass(text: text)
                        if leaving.isEmpty, !text.isEmpty { usageSignal.recordWithheldOutput() }
                        for event in leaving { deliver(event) }
                        return
                    }
                    if reasoningHold.holds(routed) {
                        usageSignal.recordWithheldOutput()
                        return
                    }
                    releaseHeldReasoning()
                    deliver(routed)
                }
                func emit(_ event: MLXServerGenerationEvent) {
                    for routed in callRecovery?.route(event) ?? [event] { send(routed) }
                }
                /// After the terminal frame and the release: a reply that ended
                /// on its own, with no tool call and no matched stop sequence,
                /// starts the idle prefill of the next turn's known prefix.
                func continueTurn(hasToolCalls: Bool) {
                    guard let turnContinuation, engineReportedStop, stopReason == "stop", !hasToolCalls,
                        answerStops?.matchedSequence == nil, usageSignal.matchedStopSequence == nil,
                        let reply = replyCapture?.finish()
                    else { return }
                    turnContinuation.start(reply: reply)
                }
                startedAt = Date()

                #if DEBUG
                if releaseBox.nativeConsumerLease != nil, let hold = _testNativeForwardingHold {
                    await hold(.beforeForward)
                }
                #endif
                // Owner-driven close can cancel this Task while a client is
                // still listening, unlike a vanished onTermination consumer.
                // Do not seed content or manufacture a successful empty stop.
                if releaseBox.nativeConsumerLease != nil, Task.isCancelled {
                    await cancelUpstream()
                    await releaseBox.fire()
                    continuation.finish(throwing: CancellationError())
                    return
                }

                // Restore the prompt-side reasoning state in the downstream
                // parser before model output. This prefix emits no SSE frame
                // and bypasses the tool handler because it is not generated
                // output. Real content and usage continue through the normal
                // event handling below.
                if let reasoningPrefix, !router.usesNativeChannels {
                    replyCapture?.observe(.content(reasoningPrefix))
                    continuation.yield(.content(reasoningPrefix))
                }

                eventLoop: for await event in upstream {
                    #if DEBUG
                    if releaseBox.nativeConsumerLease != nil, let hold = _testNativeForwardingHold {
                        await hold(.receivedEvent(event))
                    }
                    #endif
                    if nativeMediaTerminalDrain,
                       (releaseBox.nativeConsumerLease?.snapshot().phase != .active || mediaParserFailure != nil) {
                        switch event {
                        case .chunk, .logprobs: continue
                        default: break
                        }
                    }
                    if Task.isCancelled {
                        // Preserve already-observed engine terminal/error
                        // precedence, including a failure just returned by
                        // next() before this cancellation check. Other native
                        // events must not become new visible content/success.
                        if releaseBox.nativeConsumerLease != nil {
                            switch event {
                            case .terminal, .error: break
                            default: break eventLoop
                            }
                        } else {
                            await cancelUpstream()
                            await releaseBox.fire()
                            qwen4Calls?.end(.cancelled)
                            continuation.finish()
                            return
                        }
                    }
                    // The hold's time ran out: the held thought leaves now and
                    // the response streams on as before.
                    for held in reasoningHold.expire() { deliver(held) }
                    switch event {
                    case .logprobs(let entries):
                        // Nothing after a repeat-call guard's stop leaves.
                        guard !withholdsEveryLogprob, !usageSignal.stoppedAtRepeat, let engineV2Logprobs else { continue }
                        let requested = engineV2Logprobs.requested(entries)
                        let visible = reasoningLogprobs?.visible(requested) ?? requested
                        // Before the chunk these entries precede, as the frames
                        // loop expects of its relay.
                        if let relay = engineV2Logprobs.relay { relay.append(visible) }
                        else { continuation.yield(.logprobs(visible)) }
                    case .chunk(let generated):
                        if firstTokenAt == nil { firstTokenAt = Date() }
                        lastTokenAt = Date()
                        // Before any frame: generated output ends the
                        // pre-content interval even while it is withheld.
                        if recordsWithheldOutput, !generated.isEmpty { usageSignal.recordWithheldOutput() }
                        let released = answerStops?.ingest(generated) ?? generated
                        let text = finalHeaders?.ingest(released) ?? released
                        if !text.isEmpty {
                            do {
                                func forward(_ slice: String) throws {
                                    let events = try router.process(slice)
                                    // Before any later frame: see recordWithheldReasoning.
                                    Self.recordWithheldReasoning(router.takeWithheldReasoning(), on: usageSignal,
                                        nativeInklingChannels: nativeInklingChannels)
                                    for routed in events { emit(routed) }
                                    qwen4Calls?.delivered()
                                }
                                if nativeInklingChannels && prepared.checksEveryInklingCall && router.streamsToolCalls {
                                    try NativeToolStreamRouter.forEachInklingMessageSlice(text, forward)
                                } else {
                                    try forward(text)
                                }
                                if router.stoppedAtRepeat, !usageSignal.stoppedAtRepeat {
                                    // A guard ended the response at a call (an identical
                                    // repeat, `InklingRepeatCallGuard`, or a same-tool rule,
                                    // `InklingSameToolGuard`): stop the row now. The
                                    // bridge ends it as a normal `stop`, never a cancel the
                                    // client or the coordinator sees, and this loop drains
                                    // to its terminal usage; later chunks route nothing.
                                    usageSignal.markStoppedAtRepeat()
                                    await cancelUpstream()
                                }
                            } catch {
                                await cancelUpstream()
                                if nativeMediaTerminalDrain {
                                    mediaParserFailure = error
                                    continue eventLoop
                                }
                                await releaseBox.fire()
                                continuation.finish(throwing: error)
                                return
                            }
                        }
                    case .info(let p, let c, _, let reason):
                        observedEngineTerminal = true
                        promptTokenCount = p
                        completionTokens = c
                        // Engine-reported finish reason ("stop"/"length");
                        // nil (cancel-partials, older paths) keeps "stop".
                        // Threaded into ServerGenerationInfo.stopReason below,
                        // which MLXOpenAIService emits as finish_reason —
                        // max_tokens truncations now reach clients as "length".
                        if let reason { stopReason = reason }
                        // A repeat-call guard's stop ends with the calls kept
                        // (`tool_calls`), even if the engine reached its limit first.
                        if usageSignal.stoppedAtRepeat { stopReason = "stop" }
                        if stopReason == "length" { router.outputReachedTokenLimit() }
                        engineReportedStop = reason == "stop"
                    case .error(let message):
                        observedEngineTerminal = true
                        failed = message
                        if LocalDeadlineOutcome.isLegacyDeadline(message) { LocalDeadlineOutcome.current?.markReached() }
                    case .terminal(let cause, let message, let p, let c):
                        observedEngineTerminal = true
                        // A local request's overall deadline is answered busy (`LocalDeadlineOutcome`).
                        if LocalDeadlineOutcome.isDeadline(cause) { LocalDeadlineOutcome.current?.markReached() }
                        // Preserve the machine-readable cause AND the
                        // engine-reconciled usage (partial generation included)
                        // so the provider can emit terminal_cause/attempt_usage
                        // instead of a generic string with zero usage. The
                        // human-readable message is cause-prefixed so the wire
                        // `error` field is informative on its own.
                        failedTerminal = .platformTerminal(
                            cause: cause,
                            message: "\(cause.rawValue): \(message)",
                            attemptUsage: UsageInfo(
                                promptTokens: UInt64(max(0, p)),
                                completionTokens: UInt64(max(0, c))))
                    }
                }

                if let failedTerminal {
                    // A typed terminal wins over any legacy string: it carries
                    // the cause + usage the status mapper and coordinator need.
                    await releaseBox.fire()
                    continuation.finish(throwing: failedTerminal)
                    return
                }

                if let failed {
                    if failed == "tool_constraint_impossible_state" {
                        emitToolConstraintTelemetry(
                            operation: "tool_constraint_impossible",
                            reason: prepared.mode.telemetryValue,
                            severity: .error)
                    }
                    await releaseBox.fire()
                    // P2 #6: parse the bridge's structured error prefix
                    // (`token_budget_exhausted: ...`, `... queue full`,
                    // `multimodal_rejected: ...`, etc.)
                    // into a typed error so the status mapper can
                    // return 429/503 instead of collapsing every
                    // admission failure into 500.
                    continuation.finish(
                        throwing: MultiModelBatchSchedulerEngineError
                            .fromSchedulerMessage(failed)
                    )
                    return
                }

                // AsyncStream.next() may return nil on cancellation WITHOUT
                // entering the loop body. A native owner close must not turn
                // that nil into successful tool flushing or .info(stop).
                // Already-observed typed/legacy engine failures above win.
                if nativeMediaTerminalDrain, !observedEngineTerminal {
                    await releaseBox.fire()
                    continuation.finish(throwing:MultiModelBatchSchedulerEngineError.generationFailed(
                        "native media stream closed without a terminal event"))
                    return
                }
                if let mediaParserFailure {
                    await releaseBox.fire()
                    continuation.finish(throwing:mediaParserFailure)
                    return
                }
                if releaseBox.nativeConsumerLease != nil, Task.isCancelled {
                    await cancelUpstream()
                    await releaseBox.fire()
                    continuation.finish(throwing: CancellationError())
                    return
                }
                if nativeMediaTerminalDrain,
                   releaseBox.nativeConsumerLease?.snapshot().phase != .active {
                    await releaseBox.fire()
                    continuation.finish(throwing:CancellationError())
                    return
                }

                // Flush and validate parsed calls. Gemma required/named are
                // sampler-constrained; Qwen required/named are prompt-forced
                // and fail closed here before a call is exposed. This remains
                // defense in depth for every mode. An answer the engine cut
                // at the token limit ends as a normal `length` finish instead
                // (`TokenLimitCutPolicy`): what left stays as generated, a
                // withheld answer leaves as generated, and checks the cut
                // broke drop what they would refuse. A stop sequence matched
                // on the last budgeted token ended the answer, not the limit.
                var answerTail = answerStops?.finish()
                // Text the GPT-OSS header filter still holds leaves with that tail.
                if var filter = finalHeaders { answerTail = filter.ingest(answerTail ?? "") + filter.finish() }
                // Exact Flint matched a client stop in its answer bytes, while
                // streaming or in the flush above: the stop ended the answer
                // where the caller asked, possibly before its JSON value was
                // complete, and what preceded it has left.
                let endedAtAnswerStop = answerStops?.matchedSequence != nil
                let cutAtLimit = prepared.cutAtLimit(finishReason: stopReason) && !endedAtAnswerStop
                /// The answer's own end checks, after the calls': constrained
                /// response_format (exact Flint, the JSON-answer families) holds
                /// the completed content, not a truncated or schema-invalid
                /// prefix, and GLM's withheld JSON answer leaves only once it
                /// validates; a cut answer, or a Flint answer a client stop
                /// ended, leaves as generated.
                /// At a cut: a structured answer whose check, which the cut
                /// skips, would have refused it.
                var answerLeftUnchecked = false
                func finishAnswer(hasToolCalls: Bool) throws {
                    if cutAtLimit {
                        answerLeftUnchecked =
                            (formatOutput.map { (try? $0.validate(finishReason: stopReason)) == nil } ?? false)
                            || (!hasToolCalls && (glmAnswer.map { !$0.answerValidates(finishReason: stopReason) }
                                ?? false))
                    } else if !endedAtAnswerStop {
                        try formatOutput?.validate(finishReason: stopReason)
                    }
                    if let answer = try glmAnswer?.finalAnswer(finishReason: stopReason,
                        hasToolCalls: hasToolCalls, cutAtLimit: cutAtLimit)
                    {
                        continuation.yield(answer)
                    }
                }
                /// What the cut and the strict leniency changed, so the
                /// refusals they replace stay measurable.
                func emitLeniencyTelemetry(hasToolCalls: Bool, droppedCalls: Int, strictAsGenerated: Bool) {
                    if cutAtLimit {
                        let outcomes = [
                            ("open_call", router.callsLeftOpenAtCut > 0),
                            ("dropped_calls", droppedCalls + router.callsDroppedAtCut > 0),
                            ("dropped_frame", router.hasNativeToolFailure || router.glmFramesDroppedAtCut || router.truncatedToolCall),
                            ("forced_no_call", prepared.requiresToolCall && !hasToolCalls),
                            ("unchecked_answer", answerLeftUnchecked),
                        ]
                        for (reason, happened) in outcomes where happened {
                            emitToolConstraintTelemetry(operation: "tool_constraint_cut", reason: reason)
                        }
                    }
                    if strictAsGenerated || router.strictCallsReturnedAsGenerated > 0 {
                        emitToolConstraintTelemetry(operation: "tool_constraint_strict_as_generated",
                            reason: prepared.mode.telemetryValue, severity: .warn)
                    }
                    // A Qwen frame the output ended inside, closed at the end
                    // (`QwenOpenCallClosurePolicy`), whose call then passed.
                    if router.callsClosedAtEnd > 0 {
                        emitToolConstraintTelemetry(operation: "tool_call_closed_at_end",
                            reason: prepared.mode.telemetryValue)
                    }
                }
                // The text the end of generation flushes leaves only after the
                // calls' checks: a refusal with nothing else sent stays one the
                // router can fail over on.
                var flushed: [MLXServerGenerationEvent] = []
                do {
                    if let answerTail, !answerTail.isEmpty {
                        flushed += try router.process(answerTail)
                    }
                    flushed += try router.finishText(cutAtLimit: cutAtLimit)
                    Self.recordWithheldReasoning(router.takeWithheldReasoning(), on: usageSignal,
                        nativeInklingChannels: nativeInklingChannels)
                } catch {
                    await releaseBox.fire()
                    continuation.finish(throwing: error)
                    return
                }
                if router.streamsToolCalls {
                    // Streamed calls (`auto`, forced Gemma 4, Qwen 3.5–3.8,
                    // GPT-OSS, MiMo V2.6, Nemotron 3.5 and Bonsai 2 calls, and
                    // GLM's `auto` and forced calls, to a client that streams)
                    // already left as deltas, each validated when its frame
                    // closed; settle a call closed by a stop token and re-check
                    // the whole set. The other terminal checks match the
                    // complete-call path below.
                    do {
                        let settled = try router.finishToolCalls(truncated: stopReason == "length",
                            cutAtLimit: cutAtLimit)
                        for routed in flushed + settled { emit(routed) }
                        qwen4Calls?.delivered()
                        if let recovered = callRecovery?.finish(stopReason: stopReason, cutAtLimit: cutAtLimit,
                            hasCalls: !router.completedToolCalls.isEmpty) {
                            for routed in recovered.release { send(routed) }
                            if let call = recovered.call { for routed in try router.recovered(call) { send(routed) } }
                        }
                        if !cutAtLimit { try router.checkNativeToolFailure() }
                        // A cut ends `length` (`TokenLimitCutPolicy`): a forced call it left
                        // open is not a missing call, as on the complete-call path.
                        if !(cutAtLimit && prepared.requiresToolCall) {
                            try ToolConstraintValidation.validate(router.completedToolCalls, prepared: prepared,
                                responseStarted: router.responseStarted)
                        }
                        try finishAnswer(hasToolCalls: !router.completedToolCalls.isEmpty)
                        usageSignal.recordToolCalls(ToolCallTally(
                            returned: router.completedToolCalls.count + router.callsClosedUnparsed,
                            breakingDeclaration: router.callsBreakingDeclaration + router.callsClosedUnparsed))
                    } catch {
                        await releaseBox.fire()
                        continuation.finish(throwing: error)
                        return
                    }
                    if prepared.mode.requiresInferenceConstraint, !cutAtLimit || !router.completedToolCalls.isEmpty {
                        emitToolConstraintTelemetry(
                            operation: "tool_constraint_valid",
                            reason: prepared.mode.telemetryValue)
                    }
                    // A streamed GLM frame that became text is the parse
                    // failure the complete-call path reports here.
                    if !cutAtLimit, router.toolParseFailures + router.glmUnparsedFrames > 0 {
                        emitToolConstraintTelemetry(
                            operation: "tool_constraint_fallback",
                            reason: "parser",
                            severity: .warn)
                    }
                    emitLeniencyTelemetry(hasToolCalls: !router.completedToolCalls.isEmpty, droppedCalls: 0,
                        strictAsGenerated: false)
                    releaseHeldReasoning()
                    Self.yieldTerminalInfo(continuation, promptTokenCount: promptTokenCount,
                        completionTokens: completionTokens, startedAt: startedAt,
                        firstTokenAt: firstTokenAt, lastTokenAt: lastTokenAt,
                        stopReason: stopReason, matchedAnswerStop: answerStops?.matchedSequence,
                        truncatedToolCall: router.truncatedToolCall,
                        lengthFinishWithCalls: prepared.lengthFinishWithCalls,
                        usageSignal: usageSignal)
                    await releaseBox.fire()
                    continueTurn(hasToolCalls: !router.completedToolCalls.isEmpty)
                    continuation.finish()
                    return
                }
                let finished: (calls: [ToolCall], residual: String?)
                do {
                    finished = try router.finishCompleteCalls(truncated: stopReason == "length",
                        cutAtLimit: cutAtLimit)
                    if !cutAtLimit { try router.checkNativeToolFailure() }
                } catch {
                    await releaseBox.fire()
                    continuation.finish(throwing: error)
                    return
                }
                var toolCalls = ParallelToolCallPolicy.admitted(finished.calls, prepared: prepared)
                let residual = finished.residual
                // Checked against what left before the flush (see `flushed`).
                let strictAsGenerated = prepared.strictCallsAsGenerated && router.responseStarted
                    && !prepared.returnsAutoCallsAsGenerated && !cutAtLimit && !toolCalls.isEmpty
                    && (try? ToolConstraintValidation.validate(toolCalls, prepared: prepared,
                        truncated: stopReason == "length")) == nil
                var droppedCalls: Int
                do {
                    // `ToolCallSchemaGuard`: each withheld call checked against the
                    // declaration as received, repaired where that is safe; one that
                    // still breaks it is refused while nothing has left, dropped after.
                    let guarded = try ToolCallSchemaGuard.settle(toolCalls, prepared: prepared,
                        modelID: prepared.guardModelID, modelType: prepared.guardModelType,
                        responseStarted: router.responseStarted,
                        cutAtLimit: cutAtLimit && !router.settledGemmaCallsAtLimit,
                        truncated: stopReason == "length" && !router.settledGemmaCallsAtLimit)
                    let guardDropped = toolCalls.count - guarded.count
                    toolCalls = guarded
                    droppedCalls = try ToolConstraintValidation.validateWithheld(&toolCalls, prepared: prepared,
                        truncated: stopReason == "length" && !router.settledGemmaCallsAtLimit,
                        cutAtLimit: cutAtLimit && !router.settledGemmaCallsAtLimit,
                        responseStarted: router.responseStarted)
                    droppedCalls += guardDropped
                } catch {
                    await releaseBox.fire()
                    continuation.finish(throwing: error)
                    return
                }
                for routed in flushed { emit(routed) }
                // At a cut, a residual that opens a frame is the frame the cut
                // left: dropped, and the response finishes `length`
                // (`TokenLimitCutPolicy.cutFramesEndAtLength`).
                let shownResidual = cutAtLimit
                    ? router.settleCompleteCallsAtCut(residual: residual, droppedCalls: droppedCalls,
                        calls: toolCalls.count, prepared: prepared)
                    : residual
                // A native frame the cut left unparsed is never published as
                // text. A forced choice's answer is calls only; `none` releases
                // text the parser held, a partial start tag (`<`), as `auto`
                // does (MiMo V2.6). A response format keeps its earlier output:
                // exact Flint with one and declared tools also runs a `none`
                // parser, and its residual stays unpublished.
                if prepared.mode == .auto || (prepared.mode == .none && prepared.responseFormat == nil),
                   let shownResidual, !shownResidual.isEmpty, !router.hasNativeToolFailure {
                    emit(router.visibleEvent(shownResidual))
                }
                if let recovered = callRecovery?.finish(stopReason: stopReason, cutAtLimit: cutAtLimit,
                    hasCalls: !toolCalls.isEmpty) {
                    for routed in recovered.release { send(routed) }
                    if let call = recovered.call { toolCalls = [call] }
                }
                if prepared.mode == .auto, !cutAtLimit, router.toolParseFailures > 0 {
                    emitToolConstraintTelemetry(
                        operation: "tool_constraint_fallback",
                        reason: "parser",
                        severity: .warn)
                }
                do {
                    try finishAnswer(hasToolCalls: !toolCalls.isEmpty)
                } catch {
                    await releaseBox.fire()
                    continuation.finish(throwing: error)
                    return
                }
                usageSignal.recordToolCalls(ToolCallTally(returned: toolCalls.count,
                    breakingDeclaration: ToolConstraintValidation.countBreakingDeclaration(toolCalls,
                        prepared: prepared, responseStarted: router.responseStarted)))
                if prepared.mode.requiresInferenceConstraint, !cutAtLimit || !toolCalls.isEmpty {
                    emitToolConstraintTelemetry(
                        operation: "tool_constraint_valid",
                        reason: prepared.mode.telemetryValue)
                }
                emitLeniencyTelemetry(hasToolCalls: !toolCalls.isEmpty, droppedCalls: droppedCalls,
                    strictAsGenerated: strictAsGenerated)
                // Checked calls (or a thought-only answer) leave after the thought.
                releaseHeldReasoning()
                for toolCall in toolCalls {
                    if case .holds(let reason) = qwen4Delivery {
                        Qwen4StreamedCallCounters.shared.record(model: prepared.guardModelID, outcome: .held, reason: reason)
                    }
                    continuation.yield(.toolCall(toolCall))
                }
                Self.yieldTerminalInfo(continuation, promptTokenCount: promptTokenCount,
                    completionTokens: completionTokens, startedAt: startedAt,
                    firstTokenAt: firstTokenAt, lastTokenAt: lastTokenAt,
                    stopReason: stopReason, matchedAnswerStop: answerStops?.matchedSequence,
                    truncatedToolCall: router.truncatedToolCall,
                    lengthFinishWithCalls: prepared.lengthFinishWithCalls, usageSignal: usageSignal)
                await releaseBox.fire()
                continueTurn(hasToolCalls: !toolCalls.isEmpty)
                continuation.finish()
        }
        if let lease = releaseBox.nativeConsumerLease {
            let pair = AsyncThrowingStream<MLXServerGenerationEvent, Error>.makeStream()
            let disconnect = NativeLocalDisconnectRegistration()
            let handoff = try lease.makeForwardingHandoff(cancelForwardingTask:!nativeMediaTerminalDrain,cancel: {
                await cancelUpstream()
                await releaseBox.fire()
            }, operation: {
                await forward(pair.continuation, { disconnect.remove() })
            })
            // The actual forwarding handle and its termination obligation are
            // installed before either disconnect or body work can run.
            pair.continuation.onTermination = { @Sendable _ in handoff.terminate() }
            disconnect.set(LocalRequestCancellation.current?.register { handoff.cancel() })
            handoff.activate()
            return pair.stream
        }
        // Exact existing non-native cancellation/release behavior.
        let disconnect = LocalRequestCancellation.current?.register {
            Task { await cancelUpstream() }
        }
        return AsyncThrowingStream { continuation in
            let task = Task { await forward(continuation, { disconnect?.remove() }) }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
                Task {
                    await cancelUpstream()
                    await releaseBox.fire()
                }
            }
        }
    }

    /// The terminal usage/timing event every successful stream ends with.
    private static func yieldTerminalInfo(
        _ continuation: AsyncThrowingStream<MLXServerGenerationEvent, Error>.Continuation,
        promptTokenCount: Int, completionTokens: Int, startedAt: Date, firstTokenAt: Date?,
        lastTokenAt: Date?, stopReason: String, matchedAnswerStop: String?, truncatedToolCall: Bool,
        lengthFinishWithCalls: Bool, usageSignal: EngineV2RequestUsageSignal
    ) {
        var stopReason = stopReason
        if let matchedAnswerStop {
            // OpenAI semantics, even if the match landed on the final
            // budgeted token: the stop sequence ended the answer.
            stopReason = "stop"
            usageSignal.record(matchedStopSequence: matchedAnswerStop)
        }
        let now = Date()
        let promptTime = (firstTokenAt ?? now).timeIntervalSince(startedAt)
        let generateTime = (lastTokenAt ?? now)
            .timeIntervalSince(firstTokenAt ?? startedAt)
        var info = ServerGenerationInfo(
            promptTokens: promptTokenCount,
            completionTokens: completionTokens,
            promptTime: max(0, promptTime),
            generationTime: max(0, generateTime),
            stopReason: stopReason,
            cachedPromptTokens: usageSignal.prefixCacheHitTokens)
        // The SDK keeps the engine's reason over `tool_calls` for a cut call;
        // a response the limit ended keeps `length` after whole calls too
        // (`LengthFinishWithCallsPolicy`). A matched stop sequence is `stop`.
        info.truncatedToolCall = truncatedToolCall || (lengthFinishWithCalls && stopReason == "length")
        continuation.yield(.info(info))
    }

    /// The native channel's start for a declined thought on the raw-text
    /// route: the downstream parser's own `<think>` seed, when it is one.
    static func declinedThoughtSeed(_ reasoningPrefix: String?) -> String? {
        let open = ReasoningPromptProbe.thinkOpen
        guard reasoningPrefix == open || reasoningPrefix == open + ReasoningPromptProbe.thinkClose else { return nil }
        return reasoningPrefix
    }

    #if DEBUG
    /// Exercise the production forwarding body with real host streams. This
    /// bypasses only acquisition/tokenization, never substitutes parser output.
    func _testMakeEventStream(
        upstream: AsyncStream<GenerationEvent>,
        cancelUpstream: @escaping @Sendable () async -> Void,
        prepared: ToolChoicePromptPolicy.Prepared,
        releaseBox: OneShotRelease,
        reasoningPrefix: String? = nil,
        toolHandler: BatchedToolStreamHandler? = nil,
        nativeReasoningPrefix: String? = nil,
        promotesTrailingReasoningCalls: Bool = false,
        streamsGLMCalls: Bool = false,
        recordsWithheldOutput: Bool = false,
        usageSignal: EngineV2RequestUsageSignal = EngineV2RequestUsageSignal(),
        preserveInnerReasoningSpans: Bool = false,
        absorbStrayThinkClose: Bool = false,
        answerStopFilter: FlintAnswerStopFilter? = nil,
        answerFormat: JSONAnswerFormat? = nil,
        rewriteHarmonyFinalHeaders: Bool = false,
        nativeMiMoChannels: Bool = false,
        nativeMiMoThinkingEnabled: Bool = true,
        withholdReasoning: Bool = false,
        nativeInklingChannels: Bool = false, inklingStreamsCalls: Bool = false,
        gemmaThoughtText: Bool = false,
        gemmaHoldEnabled: Bool = InklingToolReasoningHold.gemmaEnabled,
        qwen4Reasoning: Bool = false,
        qwen4HoldEnabled: Bool = InklingToolReasoningHold.qwen4Enabled,
        harmonyCallRecovery: GPTOSSToolCallRecovery? = nil,
        nativeGlimmerChannels: Bool = false,
        thinkSpanReasoning: Bool = false,
        qwen4Delivery: Qwen4StreamedCallCoverage.Delivery? = nil,
        turnContinuation: TurnContinuationSource? = nil
    ) throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        try makeEventStream(upstream: upstream, cancelUpstream: cancelUpstream,
            toolHandler: toolHandler, prepared: prepared, releaseBox: releaseBox,
            usageSignal: usageSignal, reasoningPrefix: reasoningPrefix,
            nativeReasoningPrefix: nativeReasoningPrefix, recordsWithheldOutput: recordsWithheldOutput,
            preserveInnerReasoningSpans: preserveInnerReasoningSpans,
            promotesTrailingReasoningCalls: promotesTrailingReasoningCalls, streamsGLMCalls: streamsGLMCalls,
            nativeMiMoChannels: nativeMiMoChannels, nativeMiMoThinkingEnabled: nativeMiMoThinkingEnabled,
            absorbStrayThinkClose: absorbStrayThinkClose,
            answerStopFilter: answerStopFilter, answerFormat: answerFormat, withholdReasoning: withholdReasoning,
            rewriteHarmonyFinalHeaders: rewriteHarmonyFinalHeaders,
            nativeInklingChannels: nativeInklingChannels, inklingStreamsCalls: inklingStreamsCalls,
            gemmaThoughtText: gemmaThoughtText,
            gemmaHoldEnabled: gemmaHoldEnabled, qwen4Reasoning: qwen4Reasoning, qwen4HoldEnabled: qwen4HoldEnabled,
            harmonyCallRecovery: harmonyCallRecovery,
            nativeGlimmerChannels: nativeGlimmerChannels,
            thinkSpanReasoning: thinkSpanReasoning,
            qwen4Delivery: qwen4Delivery,
            turnContinuation: turnContinuation)
    }

    /// The production forwarding body with the text path's own channel set-up
    /// (`TextOutputRouting.resolve`), as `prepareCompletion` passes it.
    func _testMakeEventStream(
        upstream: AsyncStream<GenerationEvent>,
        cancelUpstream: @escaping @Sendable () async -> Void,
        prepared: ToolChoicePromptPolicy.Prepared,
        releaseBox: OneShotRelease,
        toolHandler: BatchedToolStreamHandler?,
        routing: TextOutputRouting,
        reasoningPrefix: String? = nil,
        recordsWithheldOutput: Bool = false,
        usageSignal: EngineV2RequestUsageSignal = EngineV2RequestUsageSignal()
    ) throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        try makeEventStream(upstream: upstream, cancelUpstream: cancelUpstream,
            toolHandler: toolHandler, prepared: prepared, releaseBox: releaseBox,
            usageSignal: usageSignal, reasoningPrefix: reasoningPrefix,
            nativeReasoningPrefix: routing.nativeReasoningPrefix, recordsWithheldOutput: recordsWithheldOutput,
            preserveInnerReasoningSpans: routing.preserveInnerReasoningSpans,
            promotesTrailingReasoningCalls: routing.promotesTrailingReasoningCalls,
            streamsGLMCalls: routing.streamsGLMCalls, nativeGemmaChannels: routing.nativeGemmaChannels,
            nativeMiMoChannels: routing.nativeMiMoChannels,
            absorbStrayThinkClose: routing.absorbStrayThinkClose)
    }
    #endif

    public func tokenize(_ request: TokenizeRequest) async throws -> TokenizeResponse {
        let resolved = try await resolveTokenizer(modelId: request.model)
        let tokens = resolved.tokenizer.inner.encode(
            text: request.prompt,
            addSpecialTokens: request.addSpecialTokens ?? true
        )
        return TokenizeResponse(tokens: tokens)
    }

    public func detokenize(_ request: DetokenizeRequest) async throws -> DetokenizeResponse {
        let resolved = try await resolveTokenizer(modelId: request.model)
        let text = resolved.tokenizer.inner.decode(
            tokenIds: request.tokens,
            skipSpecialTokens: request.skipSpecialTokens ?? false
        )
        return DetokenizeResponse(text: text)
    }

    public func applyTemplate(_ request: ApplyTemplateRequest) async throws -> TokenizeResponse {
        let resolved = try await resolveTokenizer(modelId: request.model)
        if resolved.modelType == "mimo_v2" {
            let chat = OpenAIChatCompletionRequest(model: request.model ?? "",
                messages: request.messages, tools: request.tools)
            try MiMoV26TemplateFix.validateRequest(chat)
        }
        let messages = request.messages.map { $0.templateMessageDict() }
        // The body's tools are its declarations, unrepaired: GPT-OSS renders
        // them as its served prompt does (`GPTOSSToolSchemaRender`).
        let tools = GPTOSSToolSchemaRender.servedTools(request.tools,
            modelId: request.model, modelType: resolved.modelType)?.map { $0.toolSpec() }
        // Drop JSON `null` / `Optional` leaves the Jinja bridge
        // can't convert before rendering (mirrors `streamChatCompletion`).
        let fixContext = ChatTemplateFixContext(
            modelId: request.model, modelType: resolved.modelType)
        let tokens = try resolved.tokenizer.inner.applyChatTemplate(
            messages: ChatTemplateFixes.normalizeMessages(messages, context: fixContext),
            tools: ChatTemplateFixes.normalizeTools(tools, context: fixContext, declared: request.tools),
            additionalContext: nil
        )
        return TokenizeResponse(tokens: tokens)
    }

    // MARK: - Tokenizer resolution

    /// Resolve the tokenizer for a request. If the request specifies a
    /// `model`, prefer that. Otherwise fall back to any resident model
    /// (sorted for determinism). Throws when no model is loaded.
    private func resolveTokenizer(modelId: String?) async throws -> TokenizerResolution {
        if let tokenizerProvider {
            return try await tokenizerProvider(modelId)
        }
        let registry = await (registryProvider?() ?? [:])
        if let modelId, let entry = registry[modelId] {
            return TokenizerResolution(
                tokenizer: entry.tokenizer, modelType: entry.modelType)
        }
        if let modelId, registry[modelId] == nil {
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        }
        if let firstKey = registry.keys.min(),
            let entry = registry[firstKey]
        {
            return TokenizerResolution(
                tokenizer: entry.tokenizer, modelType: entry.modelType)
        }
        throw MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization
    }

    private func emitToolConstraintTelemetry(
        operation: String,
        reason: String,
        severity: TelemetrySeverity = .info
    ) {
        let event = TelemetryEvent(
            source: .provider,
            severity: severity,
            kind: .engineHealth,
            message: "engine_v2: tool constraint state"
        ).withFields([
            "component": .string("engine"),
            "backend": .string("engine_v2"),
            "operation": .string(operation),
            "reason": .string(reason),
        ])
        TelemetryClient.shared.emit(event)
    }
}

extension MultiModelBatchSchedulerEngine {
    /// Records reasoning the router withheld. Inkling 2 withholds its thought
    /// only when the request turned thinking off
    /// (`Inkling2PromptContract.withholdsReasoning`): that thought is not
    /// reasoning the request asked for, so it ends the pre-content interval but
    /// isn't counted in `reasoning_tokens`; its tokens stay in
    /// `completion_tokens`. Reasoning another model withholds because the
    /// client declined to receive it (`reasoning.exclude`) is still counted.
    static func recordWithheldReasoning(_ text: String, on usageSignal: EngineV2RequestUsageSignal,
                                        nativeInklingChannels: Bool) {
        guard !text.isEmpty else { return }
        if nativeInklingChannels {
            usageSignal.recordWithheldOutput()
        } else {
            usageSignal.recordWithheldReasoning(text)
        }
    }
}

extension MultiModelBatchSchedulerEngine {
    /// Whether a request that RETURNS its reasoning drops the thought's entries
    /// from its logprobs (`ReturnedThoughtLogprobs`): Qwen4-35B-A3B's model types
    /// only (`ReturnedThoughtLogprobs.applies`), and only where the reasoning is a
    /// `<think>` span. Every other family returns its thought's entries as
    /// before. A request that WITHHOLDS its reasoning is filtered whatever this
    /// says (`WithheldReasoningLogprobs.forRequest`'s first term).
    static func returnedThoughtSpanReasoning(modelType: String?, parser: ReasoningParserFormat?) -> Bool {
        ReturnedThoughtLogprobs.applies(toModelType: modelType)
            && WithheldReasoningLogprobs.thinkSpanReasoning(
                parser: parser, nativeGemmaChannels: modelType == "diffusion_gemma",
                nativeMiMoChannels: modelType == "mimo_v2")
    }
}
