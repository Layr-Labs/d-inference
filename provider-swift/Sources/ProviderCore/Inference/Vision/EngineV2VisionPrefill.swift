// Copyright © 2026 Eigen Labs.
//
// ContinuousBatchingV2 — media-prefill construction for VLM slots.
//
// Gemma 4 and Qwen3.5 retain their existing image/video paths. Qwen3-VL MoE
// is served directly by CBv2 for text and images; video remains fail-closed
// until its tower and position behavior are production-proven. The engine
// contract carries placeholder-token spans plus one precomputed
// `[1, spanTokens, hidden]` embedding per span. Qwen3-VL additionally carries
// DeepStack arrays ordered by language-layer injection point and media span,
// explicit M-RoPE positions, and causal visual spans. The engine splices these
// arrays over text embeddings before forwarding the loaded model directly.
//
//   1. decode media EXACTLY as the legacy path does
//      (`MediaIngest.buildUserInput` — same caps, same errors; inline videos
//      remain in owned memory-backed AVFoundation assets);
//   2. run the SAME `Gemma4Processor.prepare` the legacy path runs (same
//      resize/normalization, same chat templating, same per-image
//      `boi + <|image|> × imageSeqLength + eoi` expansion, same per-video
//      `timestamp + boi + <|video|> × count + eoi` block PER SAMPLED FRAME,
//      ≤32 frames uniformly sampled) to get the tokenized prompt + packed
//      pixels;
//   3. run the wrapper's vision tower + multimodal projector through the
//      public per-image / per-video-frame seams
//      (`Gemma4.perImageVisionFeatures` / `.perVideoFrameVisionFeatures` —
//      the SAME arrays `prepare` would scatter, the video seam selecting
//      the per-frame video patch budget), and eval them here, under the
//      container's serial isolation, so the engine's step loop never pays
//      the tower cost (the CBv2 contract calls the embeddings closure once
//      on the submit thread; we hand it precomputed arrays);
//   4. locate the placeholder runs of BOTH token ids in the tokenized
//      prompt — in prompt order — and carve one `CBv2ImageSpan` per image
//      and per sampled video frame (ascending, non-overlapping, in-prompt —
//      matching engine validation; adjacent media carve into adjacent
//      spans, which the engine coalesces into one bidirectional block,
//      exactly the wrapper's contiguous-run semantics). Runs pair with
//      features strictly by prompt order per kind, so interleaved
//      image/video requests keep their interleave.
//
// FAIL-LOUD CONTRACT (v0.7.5): every throw out of `prepare` lands in the
// scheduler engine's catch → ERROR `engine_v2_vision_refusal` telemetry +
// a retriable 503 (`constructionRefusal(for:mediaKind:)`:
// `.mediaPreparationRefused`, or `.mediaMemoryUnavailable` for a transient
// reader fault, neither a verdict on the slot's text/KV capacity) so the
// coordinator's pre-content failover reroutes the request invisibly. There is
// NO legacy fallback for media on a v2-bridged slot (the pre-release `engine_v2_vision_fallback` WARN
// is gone with it). Deterministic input faults (`MediaError` — malformed/
// oversized media, or an intentionally unsupported family/media pairing — and
// the media faults `clientFault(for:)` names) keep their 4xx mapping and are
// not refusals.
//
// FAIL-LOUD REQUIRES SURVIVING: a refusal contract is only worth what the
// process is worth, and MLX's default error handler is `fatalError` — a C++
// fault under this file used to kill the daemon outright, with every
// co-batched request on it. Two changes close that:
//
//   1. `prepare` runs under `MLX.withError`, and the recorded fault is checked
//      at every `eval` site (not just on block exit — the handler records and
//      RETURNS), so an MLX fault becomes a Swift throw the catch arms above
//      already handle: one failed request, not one dead provider.
//   2. Every Qwen tower is driven ONE IMAGE AT A TIME; the existing Qwen3.5
//      video path remains one full T×H×W clip at a time. Each subject is
//      admitted against `MTLDevice.maxBufferLength` first
//      (`VisionTowerBudget`), so the dominant N×N attention allocation grows
//      with one media subject rather than the request's total patch count.
//      Qwen3-VL video is rejected before processor/tower work.
//
// BACKEND NOTE: CBv2 multimodal prefill requires a KV backend whose layer
// caches AFFIRM `CBv2MultimodalSpanCapableCache.honorsSpanMaskContexts`;
// one that does not vouch rejects at submit with
// `CBv2MultimodalError.unsupportedBackend`. Both shipping backends now
// vouch — contiguous always did, and the paged cache applies the
// bidirectional-within-block overlay in `PagedLayerCache.attendQueryBlock`
// (WS-2.2) — so `EngineV2KVBackendPolicy.applySlotVetoes` no longer forces
// VLM slots to contiguous unconditionally; it forces them only while the
// paged cache does NOT vouch. Qwen3-VL's model capability veto independently
// forces contiguous KV, so its image path cannot reach the unproven paged
// route. The submit-time rejection is otherwise unreachable in production:
// media reaches only a backend that affirmed it can serve span masks. If that
// rejection ever fires it maps to a deterministic
// 4xx via `multimodal_rejected:` (see
// `EngineV2Translation.admissionErrorMessage`) and doubles as the loud
// signal that the claim and the implementation disagreed.
//
// STREAM NOTE: the engine's steps run on the process default GPU stream. With
// `DARKBLOOM_TTFT_MEDIA_PREP_STREAM` on (the default), a Qwen 3.5-family
// wrapper runs the processor and the tower on a GPU stream of their own
// (`onMediaPrepStream`), and so does a Qwen4 wrapper where
// `DARKBLOOM_FAST_IMAGE_PREPARATION` is on (by default on an M5 Ultra only) and
// a Gemma 4 wrapper when `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM` opts it in, so
// its tower's command buffers are no longer ordered behind the running rows'
// steps, nor theirs behind the tower's. The kernels and inputs are the same,
// so the embeddings are expected to be too.

import Foundation
import MLX
import MLXLMCommon
import MLXLMServer
import MLXVLM
import ProviderCoreFoundation

/// Coarse media shape of a request, for telemetry tagging only (rides the
/// `media_kind` field). Never carries media content.
public enum EngineV2MediaKind: String, Sendable {
    case image
    case video
    case mixed
}

/// Construction failures of the v2 media-prefill submission. Every case is
/// caught by the scheduler engine and REFUSED loudly (ERROR telemetry + a
/// retriable 503; the coordinator reroutes) except deterministic request
/// shapes (`noProcessedMedia`, `mediaRoleNotRendered`, `unsupportedMedia`,
/// `placeholderMismatch`, `videoPlaceholderUnavailable` and an artifact-owned
/// tower limit), which map to 400 (`EngineV2VisionPrefill.clientFault(for:)`).
/// Messages are operator-facing and must never embed prompt or media content.
enum EngineV2VisionPrefillError: Error, CustomStringConvertible {
    /// The slot's loaded module is not a supported Gemma 4 or Qwen wrapper.
    case unsupportedVLM(String)
    /// The loaded family intentionally rejects this media shape on every
    /// provider, so rerouting cannot make the request serveable.
    case unsupportedMedia(String)
    /// The processor produced neither image nor video pixels for a media
    /// request — with `DARKBLOOM_MEDIA_ON_EVERY_ROLE` off, every media part
    /// sits on a non-user role, which `buildUserInput` then drops. This shape
    /// is deterministic for the request on EVERY provider, so the routing
    /// engine maps this one case to a 400 client fault instead of a
    /// retriable refusal (failover would burn retries on an identical
    /// outcome).
    case noProcessedMedia
    /// Media in a system, assistant or tool message that the model's chat
    /// template raises on or leaves without a placeholder, so the model could
    /// not see it. Deterministic for the request on every provider; maps to a
    /// 400 (`MultiModelBatchSchedulerEngineError.mediaRoleNotRendered`), as the
    /// reference server refuses an item without a placeholder.
    case mediaRoleNotRendered
    /// The rendered prompt's `kind` placeholders do not pair with the
    /// request's media: its own text carries a placeholder, or the template
    /// did not place an item. `expected` and `found` count runs on one Mac and
    /// expanded tokens on a pair. Deterministic for the request on every
    /// provider, so a 400 before any tower work.
    case placeholderMismatch(kind: EngineV2VisionPrefill.SpanKind, expected: Int, found: Int)
    /// The tower/projector seam returned zero feature arrays for media the
    /// processor did produce pixels for.
    case emptyVisionFeatures(kind: EngineV2VisionPrefill.SpanKind)
    /// A Qwen3-VL image returned a different DeepStack level count or a level
    /// without exactly one embedding for that image.
    case misalignedDeepstack(mediaIndex: Int)
    /// The request carries video but the model config declares no video
    /// placeholder token id (video explicitly disabled for the checkpoint).
    case videoPlaceholderUnavailable
    /// The config maps image and video placeholders to the SAME token id —
    /// runs would be unclassifiable, so the pairing cannot be trusted.
    case conflictingPlaceholderIds(Int)
    /// The tokenized prompt ran out of placeholder runs before every
    /// image's / video frame's span was carved (for video this is one half
    /// of the frame-count/span-count assertion: fewer runs than frames).
    case placeholderRunMissing(kind: EngineV2VisionPrefill.SpanKind, mediaIndex: Int)
    /// A placeholder run is shorter than its feature's soft-token count.
    case placeholderRunTooShort(
        kind: EngineV2VisionPrefill.SpanKind, mediaIndex: Int, expected: Int)
    /// Placeholder tokens remain after all of a kind's features were paired
    /// (for video: more runs than frames — the other half of the
    /// frame-count/span-count assertion). The span/embedding correspondence
    /// cannot be trusted.
    case unexpectedTrailingPlaceholders(kind: EngineV2VisionPrefill.SpanKind, count: Int)
    /// A vision feature has a non-positive soft-token length.
    case invalidFeatureLength(
        kind: EngineV2VisionPrefill.SpanKind, mediaIndex: Int, length: Int)
    /// A processor grid has a non-positive or unrepresentable patch count, so
    /// its pixel rows cannot be located in the packed tensor.
    case invalidVisionGrid(mediaIndex: Int)
    /// The processor's grids do not tile its packed pixel tensor exactly.
    /// Slicing on that disagreement would feed one image's pixels through
    /// another image's grid, so the prefill refuses instead.
    case visionPixelRunMismatch(expected: Int, actual: Int)
    /// A vision tower limit refused the request, predicted from the
    /// processor's grids BEFORE any tower work. The owner says whose limit it
    /// was: the artifact's (every provider refuses the same request), this
    /// Mac's operator's or this GPU's `MTLDevice.maxBufferLength` (another
    /// machine can serve it). The detail is built from integers and literals
    /// only (`VisionTowerBudget`) and is all that `description` shows.
    case towerBudgetExceeded(MediaLimitOwner, String)
    /// MLX refused an allocation the vision tower asked for. Carries only the
    /// two integers MLX itself reported — never its message — so the enum's
    /// content-safe-by-construction invariant survives a foreign fault.
    case towerAllocationRefused(requestedBytes: UInt64, limitBytes: UInt64)
    /// MLX raised a fault the tower could not attribute to an allocation.
    /// Content-free by construction: the stage name is a literal.
    case towerFault(stage: String)

    var description: String {
        switch self {
        case .unsupportedVLM(let type):
            return "engine_v2 media prefill: unsupported VLM wrapper \(type)"
        case .unsupportedMedia(let detail):
            return "engine_v2 media prefill: unsupported media \(detail)"
        case .noProcessedMedia:
            return "engine_v2 media prefill: processor produced no image or video pixels"
        case .mediaRoleNotRendered:
            return
                "engine_v2 media prefill: the chat template did not render media in its message role"
        case .placeholderMismatch(let kind, let expected, let found):
            return "engine_v2 media prefill: \(found) \(kind.rawValue) placeholder(s) where the media "
                + "pairs with \(expected)"
        case .emptyVisionFeatures(let kind):
            return "engine_v2 media prefill: vision tower returned no \(kind.rawValue) features"
        case .misalignedDeepstack(let index):
            return "engine_v2 media prefill: image \(index) returned misaligned DeepStack features"
        case .videoPlaceholderUnavailable:
            return "engine_v2 media prefill: model config has no video placeholder token id"
        case .conflictingPlaceholderIds(let id):
            return "engine_v2 media prefill: image and video share placeholder token id \(id)"
        case .placeholderRunMissing(let kind, let index):
            return "engine_v2 media prefill: no placeholder run for \(kind.noun) \(index)"
        case .placeholderRunTooShort(let kind, let index, let expected):
            return "engine_v2 media prefill: placeholder run for \(kind.noun) \(index) "
                + "is shorter than its \(expected) soft tokens"
        case .unexpectedTrailingPlaceholders(let kind, let count):
            return "engine_v2 media prefill: \(count) \(kind.rawValue) placeholder token(s) "
                + "left after pairing every \(kind.noun)"
        case .invalidFeatureLength(let kind, let index, let length):
            return "engine_v2 media prefill: \(kind.noun) \(index) produced an invalid "
                + "soft-token count \(length)"
        case .invalidVisionGrid(let index):
            return "engine_v2 media prefill: image \(index) has an unusable patch grid"
        case .visionPixelRunMismatch(let expected, let actual):
            return "engine_v2 media prefill: image grids cover \(actual) of \(expected) "
                + "packed pixel rows"
        case .towerBudgetExceeded(_, let detail):
            return "engine_v2 media prefill: \(detail)"
        case .towerAllocationRefused(let requested, let limit):
            return "engine_v2 media prefill: the vision tower asked MLX for \(requested) B "
                + "in one buffer, above this GPU's \(limit) B limit"
        case .towerFault(let stage):
            return "engine_v2 media prefill: MLX raised a fault during \(stage)"
        }
    }
}

/// Builds `CBv2MultimodalInput` submissions for supported VLM slots. Pure
/// functions; no state.
public enum EngineV2VisionPrefill {

    /// The media kind of one carved span (a span is always exactly one
    /// image or one sampled video frame — never `mixed`).
    public enum SpanKind: String, Sendable, Equatable {
        case image
        case video

        /// Human-readable unit for error messages ("image 2" vs "video
        /// frame 2" — a video span is one FRAME, not one clip).
        var noun: String {
            switch self {
            case .image: return "image"
            case .video: return "video frame"
            }
        }
    }

    /// One carved placeholder run: its engine span plus the media kind it
    /// pairs with. `carveSpans` returns these in prompt order; consuming
    /// each kind's features in that same order reproduces the exact
    /// span/embedding pairing.
    public struct CarvedSpan: Equatable, Sendable {
        public let kind: SpanKind
        public let span: CBv2ImageSpan
    }

    /// One fully-constructed media submission: the processor-expanded
    /// prompt (text + `boi`/placeholder/`eoi` blocks, one block per image
    /// and per sampled video frame), the per-media spans in prompt order,
    /// and the EVALUATED embeddings, one per span in the same order.
    ///
    /// `@unchecked Sendable` justification: the embedding arrays are
    /// `eval`ed before this struct leaves `container.perform` (the
    /// container API requires exactly that), never mutated afterwards, and
    /// ownership passes linearly scheduler-engine → bridge → engine submit.
    public struct PreparedSubmission: @unchecked Sendable {
        public let promptTokens: [Int]
        public let spans: [CBv2ImageSpan]
        public let spanKinds: [SpanKind]
        public let embeddings: [MLXArray]
        /// Optional Qwen DeepStack embeddings. Outer order is the language
        /// layer injection order; each inner array follows `spans`.
        public let deepstackEmbeddings: [[MLXArray]]
        public let attention: CBv2MultimodalAttention
        public let positionState: CBv2PositionState?
        /// Coarse request shape (image / video / mixed) for telemetry.
        public let mediaKind: EngineV2MediaKind
        /// Held by the media input too, so that it lasts as long as the
        /// request (`ImagePromptsInTurn`).
        var turn: ImagePromptTurns.Turn?

        public init(
            promptTokens: [Int], spans: [CBv2ImageSpan], embeddings: [MLXArray],
            spanKinds: [SpanKind]? = nil,
            deepstackEmbeddings: [[MLXArray]] = [],
            attention: CBv2MultimodalAttention = .bidirectionalSpans,
            positionState: CBv2PositionState? = nil,
            mediaKind: EngineV2MediaKind
        ) {
            self.promptTokens = promptTokens
            self.spans = spans
            // Unknown mixed kinds cannot create a cache identity. Keep old
            // constructor callers source-compatible without inventing order.
            self.spanKinds =
                spanKinds
                ?? (mediaKind == .mixed
                    ? []
                    : Array(
                        repeating: mediaKind == .image ? .image : .video, count: spans.count))
            self.embeddings = embeddings
            self.deepstackEmbeddings = deepstackEmbeddings
            self.attention = attention
            self.positionState = positionState
            self.mediaKind = mediaKind
        }

        public func hybridPrefixIdentity(
            canonicalQwen4TextTail: Bool = false
        ) throws -> CBv2HybridPrefixIdentity {
            try EngineV2HybridPrefixIdentityBuilder.make(
                spans: spans, spanKinds: spanKinds, embeddings: embeddings,
                deepstackEmbeddings: deepstackEmbeddings, attention: attention,
                positionState: positionState,
                canonicalQwen4TextTail: canonicalQwen4TextTail)
        }

        /// The engine-facing input. The closure returns the precomputed
        /// arrays — the contract's "typically it returns precomputed
        /// arrays" fast path, so the engine's submit-thread call does no
        /// vision work.
        public func multimodalInput() -> CBv2MultimodalInput {
            let arrays = embeddings
            let deepstack = deepstackEmbeddings
            let deepstackProvider: (() throws -> [[MLXArray]])? =
                deepstack.isEmpty ? nil : { deepstack }
            return CBv2MultimodalInput(
                spans: spans, attention: attention,
                positionState: positionState,
                deepstackEmbeddings: deepstackProvider
            ) { [turn] in withExtendedLifetime(turn) { arrays } }
        }

        /// Every MLX array the submission hands to the engine.
        var mlxArrays: [MLXArray] {
            embeddings + deepstackEmbeddings.flatMap { $0 }
                + [positionState?.promptPositionIds].compactMap { $0 }
        }
    }

    /// `DARKBLOOM_TTFT_MEDIA_PREP_STREAM`: a Qwen 3.5-family wrapper prepares
    /// media on its own GPU stream (on by default; `0`, `false`, `no` or `off`
    /// restore the process default stream).
    static let mediaPrepStreamEnvironmentKey = "DARKBLOOM_TTFT_MEDIA_PREP_STREAM"

    static func mediaPrepStreamEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !["0", "false", "no", "off"].contains(
            environment[mediaPrepStreamEnvironmentKey]?
                .trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM`: a Gemma 4 wrapper prepares media
    /// on its own GPU stream too. Off unless `1`, `on`, `true` or `yes`
    /// (trimmed, case-insensitive); `0` or any other value keeps the process
    /// default stream. The shared switch's off words turn it off as well.
    /// The name stays outside the `DARKBLOOM_GEMMA4_` prefix, which every
    /// complete-checkpoint identity folds in
    /// (`PrefixCachePolicy.completeCheckpointIdentity`): the switch changes no
    /// numerics, so setting it must not move any model's checkpoint namespace.
    static let gemmaMediaPrepStreamEnvironmentKey = "DARKBLOOM_GEMMA_MEDIA_PREP_STREAM"

    static func gemmaMediaPrepStreamEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        ["1", "on", "true", "yes"].contains(
            environment[gemmaMediaPrepStreamEnvironmentKey]?
                .trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// The wrappers whose media preparation runs on its own GPU stream:
    /// `Qwen35` and its subclasses (Qwen 3.5, 3.6 and 3.8, dense and MoE),
    /// `Qwen4Exp` unless `qwen4` is false (`FastImagePreparation`), and
    /// `Gemma4` when `gemma4OptedIn` (`gemmaMediaPrepStreamEnabled`).
    /// Their processors and towers select kernels by device, shape, dtype and
    /// settings, not by stream, so the embeddings are expected to be
    /// identical (the tests measure it). Gemma 4's processor resizes in Core
    /// Image; its SigLIP tower and projector use stock MLX operations and one
    /// shapeless compiled GELU (`safeGeluApproximate`), whose trace mlx-swift
    /// keys by the task's stream. Fused kernels elsewhere in the SDK run only
    /// on the process default stream (`MLXProcessStreams`), so other families
    /// keep it, including `PrismHadamardQwen35` and `Qwen3VL`, which share the
    /// tower code but are not proven here. `Qwen4Exp` runs only the shared
    /// tower code here; its text model's fused kernels stay on the engine's
    /// stream.
    static func preparesOnOwnStream(
        _ model: Any, gemma4OptedIn: Bool = false, qwen4: Bool = true
    ) -> Bool {
        model is MLXVLM.Qwen35 || (qwen4 && model is MLXVLM.Qwen4Exp)
            || (gemma4OptedIn && model is MLXVLM.Gemma4)
    }

    /// Run `body` on a new GPU stream when `own` is true.
    ///
    /// The engine's steps run on the process default GPU stream, whose
    /// command buffers execute in submission order. On that stream, every
    /// command buffer of the vision tower queued behind the running rows'
    /// steps, and each step behind the tower's buffers submitted before it.
    /// On its own stream, the tower's command queue is not ordered behind the
    /// engine's; the two still share the GPU, memory and `evalLock`.
    ///
    /// Before the pooled stream is released:
    /// - every array the submission carries is evaluated;
    /// - the stream is synchronized on every exit, which takes (and clears) an
    ///   error a failed command buffer stored on it. On success that error
    ///   fails this request through the caller's `MLX.withError`. When `body`
    ///   threw, its error is the one reported and the drain only returns the
    ///   stream clean for the next preparation;
    /// - module construction on first use (a deferred vision tower's load)
    ///   draws its placeholder weights from a task-local random state, so no
    ///   lazy split of the process-global key stays bound to this stream.
    ///   The checkpoint replaces those placeholders, so outputs are unchanged.
    static func onMediaPrepStream(
        _ own: Bool, _ body: () async throws -> PreparedSubmission
    ) async throws -> PreparedSubmission {
        guard own else { return try await body() }
        return try await MLX.Stream.withNewDefaultStream(device: .gpu) {
            try await MLX.withRandomState(MLXRandom.RandomState(seed: 0)) {
                do {
                    let submission = try await body()
                    eval(submission.mlxArrays)
                    MLX.Stream.gpu.synchronize()
                    return submission
                } catch {
                    MLX.Stream.gpu.synchronize()
                    throw error
                }
            }
        }
    }

    /// Build the v2 media submission for `request` over the slot's loaded
    /// VLM container. Decodes the request's media (`MediaIngest.buildUserInput`)
    /// first, then runs processor prepare, the vision tower + projector, and
    /// span carving under the container's serial isolation (the same
    /// serialization the legacy `container.prepare`/`generate` path uses, so
    /// wrapper module access never races).
    /// A Qwen 3.5-family wrapper runs the scoped part on its own GPU stream
    /// (`onMediaPrepStream`) when `ownMediaPrepStream` (default:
    /// `DARKBLOOM_TTFT_MEDIA_PREP_STREAM` in `environment`, on unless an off
    /// word is set) is true; a Gemma 4 wrapper does when, in addition,
    /// `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM` in `environment` opts it in.
    ///
    /// Throws `EngineV2VisionPrefillError` (and any `MediaError`/processor
    /// error the legacy path would also throw) — callers refuse loudly on
    /// every throw except `MediaError` (deterministic client fault, keeps
    /// its 4xx mapping), the media faults `clientFault(for:)` answers with
    /// 400, and `CancellationError` (the caller went away).
    static func prepare(
        container: ModelContainer,
        request: OpenAIChatCompletionRequest,
        templateControls: ChatTemplateControls = .init(),
        ownMediaPrepStream: Bool? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        featureCache: VisionFeatureCache? = nil,
        visionCacheScope: String? = nil,
        profile: RequestProfileBuilder? = nil
    ) async throws -> PreparedSubmission {
        try Task.checkCancellation()
        try MediaIngest.rejectUnsupportedAudio(request)
        if featureCache?.preparationOwner.isClosed == true { throw CancellationError() }
        // Bind native tool/history templating to the actual loaded wrapper,
        // not a caller-supplied model label. Other VLMs retain their path.
        let kind = await container.perform { ctx -> (glm: Bool, gemma: Bool, nativeTools: String?) in
            let nativeTools: String?
            if let qwen = ctx.model as? MLXVLM.Qwen4Exp { nativeTools = qwen.vlmConfiguration.modelType }
            else if ctx.model is MLXVLM.Inkling2VLM { nativeTools = Inkling2ModelIdentity.modelType }
            else if ctx.model is MLXVLM.PrismHadamardQwen35 { nativeTools = "prism_hadamard_qwen35" }
            else { nativeTools = nil }
            return (ctx.model is GLM5NextModel,
                ctx.model is Gemma4 && ctx.processor is Gemma4Processor, nativeTools)
        }
        if featureCache?.preparationOwner.isClosed == true { throw CancellationError() }
        if kind.glm {
            return try await prepareGLM5NextMedia(
                container: container, request: request, templateControls: templateControls)
        }
        // Disabled, unsupported and unscoped requests acquire no cache lease.
        // Eligible work is owned before decode/container suspension so shutdown
        // can signal cancellation before joining its actual completion.
        if let featureCache, featureCache.isEnabled, kind.gemma,
            let scope = visionCacheScope, VisionFeatureCache.isEligible(scope: scope),
            let prepared = try await featureCache.preparationOwner.perform(operation: {
                let transaction = try featureCache.begin(scope: scope)
                defer { transaction.finish() }
                return try await prepareMedia(container: container, request: request,
                    templateControls: templateControls, featureCache: featureCache,
                    visionCacheScope: scope, profile: profile, transaction: transaction,
                    supportedCacheModel: kind.gemma, nativeToolModelType: kind.nativeTools,
                ownMediaPrepStream: ownMediaPrepStream, environment: environment)
            }) {
            return prepared
        }
        return try await prepareMedia(container: container, request: request,
            templateControls: templateControls, featureCache: featureCache,
            visionCacheScope: nil, profile: profile, transaction: nil,
            supportedCacheModel: kind.gemma, nativeToolModelType: kind.nativeTools,
                ownMediaPrepStream: ownMediaPrepStream, environment: environment)
    }

    private static func prepareMedia(
        container: ModelContainer, request: OpenAIChatCompletionRequest,
        templateControls: ChatTemplateControls, featureCache: VisionFeatureCache?,
        visionCacheScope: String?, profile: RequestProfileBuilder?,
        transaction: VisionFeatureCache.Transaction?, supportedCacheModel: Bool,
        nativeToolModelType: String?, ownMediaPrepStream: Bool?, environment: [String: String]
    ) async throws -> PreparedSubmission {
        try Task.checkCancellation()
        if featureCache?.preparationOwner.isClosed == true { throw CancellationError() }
        let nativeToolMessages = nativeToolModelType != nil
        let activity = VisionFeatureCacheActivity()
        defer {
            if supportedCacheModel {
                let counts = activity.counts
                profile?.update { fields, _ in
                    fields.set(.visionFeatureCacheHits, counts.hits)
                    fields.set(.visionEncoderImages, counts.encoded)
                }
            }
        }
        let identityCharge = transaction?.scratch(byteCount: 4096)
        defer { withExtendedLifetime(identityCharge) {} }
        let imageIdentity = identityCharge == nil ? nil : VisionImageIdentityCapture()
        // Same decode path as the legacy stream (same caps, same MediaError
        // surface). Inline video bytes stay in the UserInput's owned
        // memory-backed asset while processor preparation samples and
        // rasterizes its frames; no plaintext file exists to clean up.
        if nativeToolModelType == Inkling2ModelIdentity.modelType {
            try validateInkling2ImageRoles(request)
        }
        // Media in a system, assistant or tool message is kept and placed by
        // the chat template; a request without such media is built as before.
        let everyRole = MediaIngest.placesNonUserMedia(request)
        var userInput = try await MediaIngest.buildUserInput(
            from: request, templateControls: templateControls,
            tools: nativeToolMessages ? request.tools?.map { $0.toolSpec() } : nil,
            preserveTemplateFields: nativeToolMessages,
            keepNonUserMedia: everyRole,
            modelType: nativeToolModelType, imageIdentity: imageIdentity,
            imagesSideBySide: QwenImagePipeline.enabled
                && nativeToolModelType?.hasPrefix("qwen4") == true)
        // The pair's Qwen media path keeps its contract's single-block clips.
        if let video = MediaIngest.videoProcessing(for: request) {
            userInput.processing.video = video
        }
        let towerLimits = VisionTowerBudget.liveLimits
        let mediaPrepStream =
            ownMediaPrepStream ?? Self.mediaPrepStreamEnabled(environment: environment)
        let gemmaMediaPrepStream = Self.gemmaMediaPrepStreamEnabled(environment: environment)
        return try await container.perform(nonSendable: userInput) { ctx, userInput in
            try Task.checkCancellation()
            // MLX's DEFAULT error handler is `fatalError`. A C++ fault raised
            // anywhere under this closure — most consequentially an allocation
            // the Metal allocator refuses because it exceeds
            // `MTLDevice.maxBufferLength` — therefore used to kill the whole
            // provider process, taking every co-batched request with it and
            // leaving a stale pid file behind (v0.8.7, 8 crashes in 9 hours on
            // one node). `withError` installs a task-local handler for the
            // duration of the prefill, so the same fault becomes a Swift throw
            // that the scheduler's existing catch arms turn into one failed
            // request. It is the LAST line of defence: `VisionTowerBudget`
            // refuses the predictable cases deterministically, up front.
            //
            // The handler RECORDS and RETURNS — it does not unwind — so the
            // box is threaded down to every `eval` site and checked there
            // (`throwIfMLXFaulted`) rather than only on block exit. Checking
            // only on exit would let the code run on after a refused
            // allocation and let a later Swift throw hide the real cause.
            do {
                return try await MLX.withError { (mlxErrors: MLX.ErrorBox) in
                    try await Self.onMediaPrepStream(
                        mediaPrepStream
                            && Self.preparesOnOwnStream(
                                ctx.model, gemma4OptedIn: gemmaMediaPrepStream,
                                qwen4: FastImagePreparation.isEnabled(environment: environment))
                    ) {
                        do {
                            let submission = try await Self.buildSubmission(
                                ctx: ctx, userInput: userInput, towerLimits: towerLimits,
                                mlxErrors: mlxErrors, placementCheck: everyRole, transaction: transaction,
                                visionCacheScope: visionCacheScope, rawDigests: imageIdentity?.values ?? [], activity: activity)
                            try Self.throwIfMLXFaulted(mlxErrors)
                            try Task.checkCancellation()
                            transaction?.commit()
                            return submission
                        } catch {
                            // A native fault can invalidate committed features. A
                            // client error or cancellation only aborts this transaction.
                            if mlxErrors.firstError != nil { featureCache?.invalidate() }
                            throw error
                        }
                    }
                }
            } catch let mlxError as MLX.MLXError {
                featureCache?.invalidate()
                throw Self.visionPrefillError(for: mlxError)
            } catch let error where everyRole && Self.isUnrenderedMedia(error) {
                throw EngineV2VisionPrefillError.mediaRoleNotRendered
            }
        }
    }

    /// Convert a recorded MLX fault into our own vocabulary and throw it.
    ///
    /// `MLX.ErrorBox.check()` throws the raw `MLXError`, which would reach the
    /// scheduler's generic catch as a foreign error and lose its numbers to
    /// the telemetry privacy filter. Translating here keeps the operator-facing
    /// byte counts while the enum stays content-safe by construction.
    static func throwIfMLXFaulted(_ box: MLX.ErrorBox) throws {
        if let error = translatedFault(box.firstError) { throw error }
    }

    /// Evaluate Qwen3-VL position ids and cross the MLX error boundary before
    /// the caller may inspect position state or build a submission.
    @inline(__always)
    static func evaluateQwen3VLPositionIds<Result>(
        mlxErrors: MLX.ErrorBox,
        evalPositionIds: () -> Void,
        then makeResult: () throws -> Result
    ) throws -> Result {
        evalPositionIds()
        try throwIfMLXFaulted(mlxErrors)
        return try makeResult()
    }

    /// Whether a submission with media outside user messages failed because
    /// the media and the rendered placeholders do not pair: the processor
    /// consumed none, or span carving found fewer or more placeholder runs
    /// than media (video frames are paired only here). Tower, MLX and other
    /// processor faults are not, and keep their retriable refusal.
    static func isUnrenderedMedia(_ error: Error) -> Bool {
        guard let prefill = error as? EngineV2VisionPrefillError else { return false }
        switch prefill {
        case .noProcessedMedia, .placeholderRunMissing, .unexpectedTrailingPlaceholders:
            return true
        default:
            return false
        }
    }

    /// Whether the processor refused a request with media outside user
    /// messages because the template did not place that media: the template's
    /// own media refusal (Qwen 3.5-3.8: "System message cannot contain
    /// images." / "... videos.") or the processor's placeholder pairing check
    /// (`VLMError.mediaPlaceholderMismatch`). Any other template or processor
    /// error keeps its existing mapping.
    static func isTemplatePlacementRefusal(_ error: Error) -> Bool {
        if case .mediaPlaceholderMismatch? = error as? VLMError { return true }
        guard classifyInferenceErrorReason(error) == .jinjaTemplate else { return false }
        let described = String(describing: error) + "\n" + error.localizedDescription
        return described.contains("cannot contain images")
            || described.contains("cannot contain videos")
    }

    /// The image placeholder token of a loaded Gemma 4 or Qwen wrapper.
    static func imagePlaceholderTokenId(of model: any LanguageModel) -> Int? {
        if let gemma = model as? MLXVLM.Gemma4 { return gemma.imagePlaceholderTokenId }
        return qwenPlaceholderTokenIds(of: model)?.image
    }

    /// Qwen's image and video placeholder tokens, when `model` is a Qwen wrapper.
    static func qwenPlaceholderTokenIds(of model: any LanguageModel) -> (image: Int, video: Int)? {
        if let qwen = model as? MLXVLM.Qwen3VL {
            return (qwen.imagePlaceholderTokenId, qwen.videoPlaceholderTokenId)
        }
        if let qwen = model as? any QwenVisionSeamModel {
            return (qwen.imagePlaceholderTokenId, qwen.videoPlaceholderTokenId)
        }
        return nil
    }

    /// Refuses a Qwen prompt that carries a placeholder of a kind the request
    /// has no media of, such as a video placeholder written in an image
    /// request's text. Qwen's position seam would refuse it after the tower;
    /// Gemma 4 ignores such a token, so only Qwen wrappers check it.
    static func rejectPlaceholdersWithoutMedia(
        ids: (image: Int, video: Int), tokens: [Int], hasImage: Bool, hasVideo: Bool
    ) throws {
        for (kind, id, present) in [(SpanKind.image, ids.image, hasImage), (.video, ids.video, hasVideo)]
        where !present {
            let runs = placeholderRuns(in: tokens, of: id)
            guard runs == 0 else {
                throw EngineV2VisionPrefillError.placeholderMismatch(kind: kind, expected: 0, found: runs)
            }
        }
    }

    /// The number of maximal runs of `id` in `tokens`: one per expanded image.
    static func placeholderRuns(in tokens: [Int], of id: Int) -> Int {
        var runs = 0
        var previous: Int?
        for token in tokens {
            if token == id, previous != id { runs += 1 }
            previous = token
        }
        return runs
    }

    /// The pure half of ``throwIfMLXFaulted(_:)`` — `MLX.ErrorBox` has no
    /// public initializer, so the translation lives here where tests can
    /// reach it.
    static func translatedFault(_ recorded: Error?) -> Error? {
        guard let recorded else { return nil }
        if let mlxError = recorded as? MLX.MLXError {
            return visionPrefillError(for: mlxError)
        }
        return recorded
    }

    /// Reject unsupported direct-wrapper media, run the processor, then
    /// dispatch to the loaded family's builder. Runs under the container's
    /// serial isolation, with MLX faults routed into Swift throws by the caller.
    private static func buildSubmission(
        ctx: ModelContext,
        userInput: UserInput,
        towerLimits: VisionTowerBudget.Limits,
        mlxErrors: MLX.ErrorBox,
        placementCheck: Bool,
        transaction: VisionFeatureCache.Transaction?, visionCacheScope: String?, rawDigests: [Data],
        activity: VisionFeatureCacheActivity
    ) async throws -> PreparedSubmission {
        if let wrapper = ctx.model as? MLXVLM.Qwen4Exp, !wrapper.servesVision {
            throw EngineV2VisionPrefillError.unsupportedMedia(MLXVLM.Qwen4Exp.mediaRejectedMessage)
        }
        if ctx.model is MLXVLM.Qwen3VL, !userInput.videos.isEmpty {
            throw EngineV2VisionPrefillError.unsupportedMedia(
                qwen3VLUnsupportedVideoDetail)
        }
        if let processor = ctx.processor as? Qwen4ExpProcessor {
            try validateQwen4Media(takesVideo: processor.takesVideo, videoCount: userInput.videos.count)
        }
        if let wrapper = ctx.model as? MLXVLM.Inkling2VLM {
            try validateInkling2Media(
                servesVision: wrapper.servesVision, videoCount: userInput.videos.count)
        }
        try Task.checkCancellation()
        let lmInput: LMInput
        // Qwen4's still images on their way while the prompt is built
        // (`QwenImagePipeline`, off by default); nil keeps every step in turn.
        var pendingImages: [QwenPendingImage]?
        do {
            if QwenImagePipeline.enabled, ctx.model is MLXVLM.Qwen4Exp,
                let processor = ctx.processor as? Qwen4ExpProcessor,
                let pieces = try processor.prepareInPieces(input: userInput)
            {
                lmInput = pieces.input
                pendingImages = pieces.images
            } else {
                lmInput = try await ctx.processor.prepare(input: userInput)
            }
        } catch let error where placementCheck && isTemplatePlacementRefusal(error) {
            throw EngineV2VisionPrefillError.mediaRoleNotRendered
        }
        guard lmInput.image != nil || lmInput.video != nil else {
            throw EngineV2VisionPrefillError.noProcessedMedia
        }
        try throwIfMLXFaulted(mlxErrors)

        // [1, L] → [Int]. Forces evaluation of the (tiny, host-built)
        // token array only.
        let promptTokens = lmInput.text.tokens.asArray(Int32.self).map(Int.init)
        // Every image must have exactly its own placeholder run before any
        // tower work (Gemma 4's processor does not count them). With media
        // outside user messages a mismatch is `mediaRoleNotRendered`.
        if lmInput.image != nil, let imageId = imagePlaceholderTokenId(of: ctx.model) {
            let runs = placeholderRuns(in: promptTokens, of: imageId)
            guard runs == userInput.images.count else {
                if placementCheck { throw EngineV2VisionPrefillError.mediaRoleNotRendered }
                throw EngineV2VisionPrefillError.placeholderMismatch(
                    kind: .image, expected: userInput.images.count, found: runs)
            }
        }
        if let ids = qwenPlaceholderTokenIds(of: ctx.model) {
            try rejectPlaceholdersWithoutMedia(
                ids: ids, tokens: promptTokens,
                hasImage: lmInput.image != nil, hasVideo: lmInput.video != nil)
        }

        if let wrapper = ctx.model as? MLXVLM.Inkling2VLM {
            return try buildInkling2Submission(
                wrapper: wrapper, lmInput: lmInput, promptTokens: promptTokens, mlxErrors: mlxErrors
            )
        }
        if let wrapper = ctx.model as? MLXVLM.Qwen3VL {
            return try buildQwen3VLSubmission(
                wrapper: wrapper, lmInput: lmInput, promptTokens: promptTokens,
                towerLimits: towerLimits, mlxErrors: mlxErrors)
        }
        if let wrapper = ctx.model as? any QwenVisionSeamModel {
            return try buildQwenSubmission(
                wrapper: wrapper, lmInput: lmInput, pendingImages: pendingImages,
                promptTokens: promptTokens, towerLimits: towerLimits, mlxErrors: mlxErrors)
        }
        guard let wrapper = ctx.model as? MLXVLM.Gemma4 else {
            throw EngineV2VisionPrefillError.unsupportedVLM(
                String(describing: type(of: ctx.model)))
        }
        let processorIdentity = rawDigests.isEmpty ? nil : transaction.flatMap {
            gemmaProcessorIdentity(ctx: ctx, transaction: $0)
        }
        return try buildGemmaSubmission(
            wrapper: wrapper, lmInput: lmInput, promptTokens: promptTokens,
            mlxErrors: mlxErrors, transaction: transaction, visionCacheScope: visionCacheScope,
            processorIdentity: processorIdentity, rawDigests: rawDigests, activity: activity)
    }

    static let inkling2UnsupportedVideoDetail =
        "Inkling 2 takes still images only; video input is not supported"

    /// Inkling 2 serves images with its own tower and never video: a request
    /// with video, or with media for a checkpoint without the tower, is
    /// refused before any decode or tower work, never silently dropped.
    static func validateInkling2Media(servesVision: Bool, videoCount: Int) throws {
        guard servesVision else {
            throw EngineV2VisionPrefillError.unsupportedMedia(
                MLXVLM.Inkling2VLM.mediaRejectedMessage)
        }
        guard videoCount == 0 else {
            throw EngineV2VisionPrefillError.unsupportedMedia(inkling2UnsupportedVideoDetail)
        }
    }

    static let inkling2ImageRoleDetail =
        "Inkling 2 takes images in user and tool messages only"

    /// Inkling 2's template raises on an image in an assistant or system
    /// message, so such a request is refused before any decode, never
    /// rendered without the image. User and tool-result images both run
    /// through the tower (`MediaIngest.buildUserInput`, `retainToolMedia`).
    static func validateInkling2ImageRoles(_ request: OpenAIChatCompletionRequest) throws {
        for message in request.messages where message.role == .assistant || message.role == .system
        {
            guard case .parts(let parts) = message.content else { continue }
            if parts.contains(where: {
                if case .imageURL = $0 { return true } else { return false }
            }) {
                if MediaIngest.everyRoleEnabled {
                    throw EngineV2VisionPrefillError.mediaRoleNotRendered
                }
                throw EngineV2VisionPrefillError.unsupportedMedia(inkling2ImageRoleDetail)
            }
        }
    }

    /// Inkling 2: each image's merged tower rows replace its placeholder run
    /// (token 200054) as ordinary causal tokens at scalar positions; no
    /// position state, no span mask. One image runs through the tower at a
    /// time (`perImageVisionFeatures`).
    private static func buildInkling2Submission(
        wrapper: MLXVLM.Inkling2VLM,
        lmInput: LMInput,
        promptTokens: [Int],
        mlxErrors: MLX.ErrorBox
    ) throws -> PreparedSubmission {
        guard lmInput.video == nil else {
            throw EngineV2VisionPrefillError.unsupportedMedia(inkling2UnsupportedVideoDetail)
        }
        guard let image = lmInput.image else {
            throw EngineV2VisionPrefillError.emptyVisionFeatures(kind: .image)
        }
        let features = try wrapper.perImageVisionFeatures(
            pixels: image.pixels, frames: image.frames)
        guard !features.isEmpty else {
            throw EngineV2VisionPrefillError.emptyVisionFeatures(kind: .image)
        }
        let carved = try carveSpans(
            tokens: promptTokens,
            imagePlaceholderId: wrapper.imagePlaceholderTokenId,
            imageSpanLengths: features.map { $0.dim(1) },
            videoPlaceholderId: nil,
            videoSpanLengths: [])
        // Materialize the tower output on the request's task, not on the
        // engine's step thread.
        eval(features)
        try throwIfMLXFaulted(mlxErrors)
        return PreparedSubmission(
            promptTokens: promptTokens,
            spans: carved.map(\.span),
            embeddings: features,
            spanKinds: carved.map(\.kind),
            attention: .causal,
            positionState: nil,
            mediaKind: .image)
    }

    static let qwen4UnsupportedVideoDetail = "this Qwen4 build takes images only"

    /// A Qwen4 checkpoint without video settings refuses every video, on every
    /// provider.
    static func validateQwen4Media(takesVideo: Bool, videoCount: Int) throws {
        guard takesVideo || videoCount == 0 else {
            throw EngineV2VisionPrefillError.unsupportedMedia(qwen4UnsupportedVideoDetail)
        }
    }

    static let qwen3VLUnsupportedVideoDetail =
        "Qwen3-VL video media is not production-proven"

    /// Video remains outside the proven Qwen3-VL CBv2 contract. Keep this
    /// check pure and before any tower work so routing tests can pin the exact
    /// unsupported-media refusal used by production.
    static func validateQwen3VLMedia(_ lmInput: LMInput) throws {
        if lmInput.video != nil {
            throw EngineV2VisionPrefillError.unsupportedMedia(
                qwen3VLUnsupportedVideoDetail)
        }
    }

    /// Qwen3-VL MoE: image-only until video parity is proven, causal visual
    /// spans, explicit M-RoPE state, and every DeepStack level aligned with
    /// the final tower embeddings.
    private static func buildQwen3VLSubmission(
        wrapper: MLXVLM.Qwen3VL,
        lmInput: LMInput,
        promptTokens: [Int],
        towerLimits: VisionTowerBudget.Limits,
        mlxErrors: MLX.ErrorBox
    ) throws -> PreparedSubmission {
        try validateQwen3VLMedia(lmInput)
        guard let image = lmInput.image,
            let imageGrids = image.frames,
            !imageGrids.isEmpty
        else {
            throw EngineV2VisionPrefillError.emptyVisionFeatures(kind: .image)
        }

        let vision = try qwen3VLPerImageVisionFeatures(
            wrapper: wrapper, pixels: image.pixels, grids: imageGrids,
            towerLimits: towerLimits, mlxErrors: mlxErrors)
        let carved = try carveSpans(
            tokens: promptTokens,
            imagePlaceholderId: wrapper.imagePlaceholderTokenId,
            imageSpanLengths: vision.features.map { $0.dim(1) },
            videoPlaceholderId: nil,
            videoSpanLengths: [])
        let position = try wrapper.positionResult(
            tokens: lmInput.text.tokens,
            imageGrids: imageGrids,
            videoGrids: nil,
            attentionMask: lmInput.text.mask)
        return try evaluateQwen3VLPositionIds(
            mlxErrors: mlxErrors,
            evalPositionIds: { eval(position.promptPositionIds) }
        ) {
            PreparedSubmission(
                promptTokens: promptTokens,
                spans: carved.map(\.span),
                embeddings: vision.features,
                spanKinds: carved.map(\.kind),
                deepstackEmbeddings: vision.deepstack,
                attention: .causal,
                positionState: CBv2PositionState(
                    promptPositionIds: position.promptPositionIds,
                    decodeDeltas: position.decodeState.deltas),
                mediaKind: .image)
        }
    }

    /// Dense and MoE Qwen3.5/Qwen3.8 and native Qwen4: causal visual tokens, request-owned
    /// M-RoPE position state, one image per tower invocation, and one full
    /// T×H×W tower invocation per video.
    private static func buildQwenSubmission(
        wrapper: any QwenVisionSeamModel,
        lmInput: LMInput,
        pendingImages: [QwenPendingImage]? = nil,
        promptTokens: [Int],
        towerLimits: VisionTowerBudget.Limits,
        mlxErrors: MLX.ErrorBox
    ) throws -> PreparedSubmission {
        // `noProcessedMedia` means "the processor consumed no media", which
        // maps to a deterministic 400. Pixels WITHOUT grids is a different
        // thing — the processor produced something the seam cannot describe —
        // and must keep its retriable refusal rather than tell the caller
        // their media was attached to the wrong role.
        var imageFeatures: [MLXArray] = []
        var imageGrids: [THW] = []
        if let image = lmInput.image {
            guard let grids = image.frames, !grids.isEmpty else {
                throw EngineV2VisionPrefillError.emptyVisionFeatures(kind: .image)
            }
            imageGrids = grids
            if let pendingImages {
                imageFeatures = try qwenPipelinedVisionFeatures(
                    wrapper: wrapper, images: pendingImages, towerLimits: towerLimits,
                    mlxErrors: mlxErrors)
            } else {
                imageFeatures = try qwenPerImageVisionFeatures(
                    wrapper: wrapper, pixels: image.pixels, grids: grids,
                    towerLimits: towerLimits, mlxErrors: mlxErrors)
            }
        }

        var videoFeatures: [MLXArray] = []
        var videoGrids: [THW] = []
        if let video = lmInput.video {
            guard let grids = video.frames, !grids.isEmpty else {
                throw EngineV2VisionPrefillError.emptyVisionFeatures(kind: .video)
            }
            videoGrids = grids
            videoFeatures = try qwenPerVideoVisionFeatures(
                wrapper: wrapper, pixels: video.pixels, grids: grids,
                towerLimits: towerLimits, mlxErrors: mlxErrors)
        }
        guard !imageFeatures.isEmpty || !videoFeatures.isEmpty else {
            throw EngineV2VisionPrefillError.noProcessedMedia
        }

        let carved = try carveSpans(
            tokens: promptTokens,
            imagePlaceholderId: imageFeatures.isEmpty
                ? nil : wrapper.imagePlaceholderTokenId,
            imageSpanLengths: imageFeatures.map { $0.dim(1) },
            videoPlaceholderId: videoFeatures.isEmpty
                ? nil : wrapper.videoPlaceholderTokenId,
            videoSpanLengths: videoFeatures.map { $0.dim(1) })

        // Pair prompt-ordered spans back to their features. Qwen packs each
        // video as ONE contiguous `video_pad` run of T×spatial tokens;
        // `carveSpans` splits that run into adjacent per-frame spans that
        // match the temporal slices `visionFeatures` already returns.
        var embeddings: [MLXArray] = []
        embeddings.reserveCapacity(carved.count)
        var imageCursor = 0
        var videoCursor = 0
        for entry in carved {
            switch entry.kind {
            case .image:
                embeddings.append(imageFeatures[imageCursor])
                imageCursor += 1
            case .video:
                embeddings.append(videoFeatures[videoCursor])
                videoCursor += 1
            }
        }

        let position = try wrapper.positionResult(
            tokens: lmInput.text.tokens,
            imageGrids: imageGrids.isEmpty ? nil : imageGrids,
            videoGrids: videoGrids.isEmpty ? nil : videoGrids,
            attentionMask: lmInput.text.mask)
        // Features are already materialized per image/video; only the
        // position ids are still lazy here.
        eval(position.promptPositionIds)
        try throwIfMLXFaulted(mlxErrors)
        return PreparedSubmission(
            promptTokens: promptTokens,
            spans: carved.map(\.span),
            embeddings: embeddings,
            spanKinds: carved.map(\.kind),
            attention: .causal,
            positionState: CBv2PositionState(
                promptPositionIds: position.promptPositionIds,
                decodeDeltas: position.decodeState.deltas),
            mediaKind: lmInput.video == nil
                ? .image : (lmInput.image == nil ? .video : .mixed))
    }

    /// Evaluates the features of every image and video frame, one at a time
    /// unless `imageByImage` is false (`GemmaImageByImage`).
    static func evaluateGemmaFeatures(
        _ features: [MLXArray], mlxErrors: MLX.ErrorBox,
        imageByImage: Bool = GemmaImageByImage.enabledInProcess
    ) throws {
        for group in imageByImage ? features.map({ [$0] }) : [features] {
            try Task.checkCancellation()
            eval(group)
            try throwIfMLXFaulted(mlxErrors)
        }
    }

    /// Gemma 4: bidirectional span masks, no position state, and a SigLIP
    /// tower whose own seam already forwards one image (or one sampled video
    /// frame) at a time with a fixed per-image patch count.
    private static func buildGemmaSubmission(
        wrapper: MLXVLM.Gemma4,
        lmInput: LMInput,
        promptTokens: [Int],
        mlxErrors: MLX.ErrorBox,
        transaction: VisionFeatureCache.Transaction?, visionCacheScope: String?,
        processorIdentity: String?, rawDigests: [Data], activity: VisionFeatureCacheActivity
    ) throws -> PreparedSubmission {
        // Vision tower + multimodal projector — the SAME arrays the
        // wrapper's own `prepare` scatters: one per image, one per
        // sampled video frame (the video seam applies the per-frame
        // video patch budget, ~70 soft tokens per frame vs 280 per
        // image).
        var imageFeatures: [MLXArray] = []
        if let image = lmInput.image {
            imageFeatures = try gemmaImageFeatures(wrapper: wrapper, image: image,
                transaction: transaction, scope: visionCacheScope,
                processorIdentity: processorIdentity, rawDigests: rawDigests, mlxErrors: mlxErrors, activity: activity)
            guard !imageFeatures.isEmpty else {
                throw EngineV2VisionPrefillError.emptyVisionFeatures(kind: .image)
            }
        }
        var videoFeatures: [MLXArray] = []
        var videoPlaceholderId: Int?
        if let video = lmInput.video {
            guard let videoId = wrapper.videoPlaceholderTokenId else {
                throw EngineV2VisionPrefillError.videoPlaceholderUnavailable
            }
            videoPlaceholderId = videoId
            videoFeatures = wrapper.perVideoFrameVisionFeatures(
                pixels: video.pixels, frames: video.frames)
            guard !videoFeatures.isEmpty else {
                throw EngineV2VisionPrefillError.emptyVisionFeatures(kind: .video)
            }
        }

        // A kind's placeholder id is watched ONLY when that kind has
        // features — mirroring the processor, which expands a
        // placeholder only when it produced the matching pixels (a
        // stray placeholder id of an absent kind stays an ordinary
        // embedded token on both paths).
        let carved = try carveSpans(
            tokens: promptTokens,
            imagePlaceholderId: imageFeatures.isEmpty
                ? nil : wrapper.imagePlaceholderTokenId,
            imageSpanLengths: imageFeatures.map { $0.dim(1) },
            videoPlaceholderId: videoPlaceholderId,
            videoSpanLengths: videoFeatures.map { $0.dim(1) })

        // Pair prompt-ordered spans back to their features. `carveSpans`
        // consumed each kind's features strictly in prompt order, so
        // walking its output with per-kind cursors reproduces the exact
        // pairing (interleaved image/video requests keep their
        // interleave; the engine receives spans and embeddings as
        // parallel arrays).
        var embeddings: [MLXArray] = []
        embeddings.reserveCapacity(carved.count)
        var imageCursor = 0
        var videoCursor = 0
        for entry in carved {
            switch entry.kind {
            case .image:
                embeddings.append(imageFeatures[imageCursor])
                imageCursor += 1
            case .video:
                embeddings.append(videoFeatures[videoCursor])
                videoCursor += 1
            }
        }

        // Materialize the tower output HERE — on the request's task,
        // under container isolation — not lazily on the engine's step
        // thread (where the fused tower graph would stall every
        // co-batched request's decode step for the duration).
        try evaluateGemmaFeatures(embeddings, mlxErrors: mlxErrors)
        return PreparedSubmission(
            promptTokens: promptTokens,
            spans: carved.map(\.span),
            embeddings: embeddings,
            spanKinds: carved.map(\.kind),
            attention: .bidirectionalSpans,
            positionState: nil,
            mediaKind: lmInput.video == nil
                ? .image : (lmInput.image == nil ? .video : .mixed))
    }

    /// Translate an MLX fault into the prefill's content-safe vocabulary.
    ///
    /// MLX's message is produced entirely by its own C++ (shapes and byte
    /// counts; no request data is ever interpolated into it), but the
    /// `EngineV2VisionPrefillError` contract is that a case is content-safe
    /// BY CONSTRUCTION, not by trusting a foreign string. So the allocation
    /// refusal — the one MLX fault an operator actually needs numbers for —
    /// carries the two integers MLX reported and nothing else, and every
    /// other fault degrades to a stage label.
    static func visionPrefillError(for error: MLX.MLXError) -> EngineV2VisionPrefillError {
        guard case .caught(let message) = error else {
            return .towerFault(stage: "vision prefill")
        }
        if message.contains("[metal::malloc]"),
            let (requested, limit) = firstTwoIntegers(in: message)
        {
            return .towerAllocationRefused(requestedBytes: requested, limitBytes: limit)
        }
        return .towerFault(stage: "vision prefill")
    }

    /// The first two decimal integer runs in `text`, or nil.
    static func firstTwoIntegers(in text: String) -> (UInt64, UInt64)? {
        var found: [UInt64] = []
        var current = ""
        for character in text {
            if character.isASCII, character.isNumber {
                current.append(character)
                continue
            }
            if let value = UInt64(current) { found.append(value) }
            current = ""
            if found.count == 2 { break }
        }
        if found.count < 2, let value = UInt64(current) { found.append(value) }
        guard found.count == 2 else { return nil }
        return (found[0], found[1])
    }

    /// Carve one span per image and per sampled video frame out of the
    /// prompt's placeholder runs, walking the prompt LEFT TO RIGHT exactly
    /// once so interleaved image/video media keep their prompt order.
    ///
    /// `imageSpanLengths[i]` is image i's soft-token count
    /// (`imageFeatures[i].dim(1)`); `videoSpanLengths[j]` is frame j's.
    /// Media appear in the prompt in the same order the processor packed
    /// them (both derive from the same message walk; video frames are in
    /// video order then time order), so each encountered run of a kind
    /// pairs with that kind's next unconsumed feature. Each span must sit
    /// on an unbroken run of its placeholder id; adjacent media (a run
    /// longer than one feature, or back-to-back runs of different kinds)
    /// carve into back-to-back spans, which the engine coalesces into one
    /// bidirectional block — the wrapper's contiguous-run mask semantics.
    /// A nil placeholder id disables that kind (its lengths must then be
    /// empty, or `placeholderRunMissing` throws — nothing can ever pair).
    ///
    /// Any leftover or missing placeholder is a hard error (the
    /// span/embedding pairing can't be trusted) — for video these two
    /// errors ARE the frame-count/span-count assertion: the number of
    /// video placeholder runs must equal the number of frames the tower
    /// returned. The caller refuses loudly on every throw.
    ///
    /// Produces spans that satisfy engine validation by construction:
    /// ascending, non-overlapping, positive-length, in-prompt.
    static func carveSpans(
        tokens: [Int],
        imagePlaceholderId: Int?,
        imageSpanLengths: [Int],
        videoPlaceholderId: Int?,
        videoSpanLengths: [Int]
    ) throws -> [CarvedSpan] {
        if let imageId = imagePlaceholderId, let videoId = videoPlaceholderId,
            imageId == videoId
        {
            throw EngineV2VisionPrefillError.conflictingPlaceholderIds(imageId)
        }
        for (index, length) in imageSpanLengths.enumerated() where length <= 0 {
            throw EngineV2VisionPrefillError.invalidFeatureLength(
                kind: .image, mediaIndex: index, length: length)
        }
        for (index, length) in videoSpanLengths.enumerated() where length <= 0 {
            throw EngineV2VisionPrefillError.invalidFeatureLength(
                kind: .video, mediaIndex: index, length: length)
        }

        var spans: [CarvedSpan] = []
        spans.reserveCapacity(imageSpanLengths.count + videoSpanLengths.count)
        var imageCursor = 0
        var videoCursor = 0
        var position = 0
        while position < tokens.count {
            let kind: SpanKind
            if let imageId = imagePlaceholderId, tokens[position] == imageId {
                kind = .image
            } else if let videoId = videoPlaceholderId, tokens[position] == videoId {
                kind = .video
            } else {
                position += 1
                continue
            }
            let placeholderId = tokens[position]
            let lengths = kind == .image ? imageSpanLengths : videoSpanLengths
            let cursor = kind == .image ? imageCursor : videoCursor
            guard cursor < lengths.count else {
                // A run with no feature left to pair with — for video, MORE
                // placeholder runs than sampled frames.
                let trailing = tokens[position...].count(where: { $0 == placeholderId })
                throw EngineV2VisionPrefillError.unexpectedTrailingPlaceholders(
                    kind: kind, count: trailing)
            }
            let length = lengths[cursor]
            let end = position + length
            guard end <= tokens.count,
                tokens[position ..< end].allSatisfy({ $0 == placeholderId })
            else {
                throw EngineV2VisionPrefillError.placeholderRunTooShort(
                    kind: kind, mediaIndex: cursor, expected: length)
            }
            spans.append(
                CarvedSpan(
                    kind: kind, span: CBv2ImageSpan(tokenOffset: position, length: length)))
            if kind == .image { imageCursor += 1 } else { videoCursor += 1 }
            position = end
        }
        guard imageCursor == imageSpanLengths.count else {
            throw EngineV2VisionPrefillError.placeholderRunMissing(
                kind: .image, mediaIndex: imageCursor)
        }
        guard videoCursor == videoSpanLengths.count else {
            // FEWER video placeholder runs than sampled frames — the other
            // half of the frame-count/span-count assertion.
            throw EngineV2VisionPrefillError.placeholderRunMissing(
                kind: .video, mediaIndex: videoCursor)
        }
        return spans
    }

    /// Coarse media shape of `request` (image / video / mixed), for
    /// telemetry tagging on paths where the processor never ran (refusals
    /// can fire before `prepare` produced anything). Scans the messages whose
    /// media the processor consumes (`MediaIngest.messagesKeepingMedia`), so
    /// refusal tags match the success path's `lmInput`-derived kind.
    /// Callers only invoke this for requests that already passed `hasMedia`;
    /// with the switch off, a request whose media all sits on non-user roles
    /// reports `.image` here but never reaches refusal telemetry (it maps to
    /// the deterministic `noProcessedMedia` 400 instead).
    static func mediaKind(of request: OpenAIChatCompletionRequest) -> EngineV2MediaKind {
        var hasImage = false
        var hasVideo = false
        for message in MediaIngest.messagesKeepingMedia(of: request) {
            guard case .parts(let parts) = message.content else { continue }
            for part in parts {
                switch part {
                case .imageURL: hasImage = true
                case .videoURL: hasVideo = true
                // This classifies only supported image/video work. Audio is
                // rejected before preparation and has no vision media kind.
                case .text, .inputAudio, .unsupported: continue
                }
            }
        }
        if hasImage && hasVideo { return .mixed }
        return hasVideo ? .video : .image
    }

    /// ERROR `engine_health` event for a media-prefill construction failure
    /// → loud refusal (v0.7.5; replaces the pre-release fallback WARN — there is
    /// no legacy fallback anymore). Mirrors `EngineV2Config
    /// .emitFallbackTelemetry`'s field shape, plus `multimodal: true` and
    /// the `media_kind` tag (image/video/mixed) so refusal rates are
    /// observable per media shape. Fixed operational keys only — never
    /// prompt/media content.
    ///
    /// PRIVACY: the human-readable `error` field is emitted ONLY for our own
    /// `EngineV2VisionPrefillError` (content-safe by construction — see the
    /// enum doc) and for a `VideoReaderFailure` (reader status and error
    /// domains and codes only). Other throws (processor/MLX/media errors) carry
    /// `error_class` only: `MediaError.invalidURL`, for one, embeds up to
    /// 200 chars of the request's URI. The same throw now comes directly from
    /// this preparer's single decode pass, so filtering by class is the
    /// privacy boundary rather than call-site ordering.
    static func refusalTelemetryEvent(
        modelId: String, mediaKind: EngineV2MediaKind, error: Error
    ) -> TelemetryEvent {
        var event = TelemetryEvent(
            source: .provider,
            severity: .error,
            kind: .engineHealth,
            message: "engine_v2: media request refused — v2 media prefill construction failed"
        )
        var fields: [String: AnyCodableValue] = [
            "component": .string("engine"),
            "operation": .string("engine_v2_vision_refusal"),
            "backend": .string("engine_v2"),
            "model": .string(modelId),
            "multimodal": .bool(true),
            "media_kind": .string(mediaKind.rawValue),
            "error_class": .string(String(reflecting: type(of: error))),
        ]
        if let detail = contentSafeDescription(of: error) {
            fields["error"] = .string(detail)
        }
        event.fields = fields
        return event
    }

    /// Content-safe detail for the client-facing rejection message: our own
    /// errors are content-safe by construction; foreign errors contribute
    /// their type name only (same stance as `refusalTelemetryEvent`).
    static func refusalDetail(for error: Error) -> String {
        contentSafeDescription(of: error) ?? String(reflecting: type(of: error))
    }

    /// Our own errors and a video reader's status and error codes; nil for any
    /// other error, whose description may carry request content.
    private static func contentSafeDescription(of error: Error) -> String? {
        if let visionError = error as? EngineV2VisionPrefillError {
            return String(describing: visionError)
        }
        if let readerFailure = error as? VideoReaderFailure {
            return String(describing: readerFailure)
        }
        return nil
    }

    /// The 400 for a media preparation throw that is the request's own fault.
    /// Every provider serving the artifact, one Mac or a pair, fails it the
    /// same way, so a retriable refusal would only repeat it elsewhere: the
    /// deterministic prefill shapes, and the processor refusing the media
    /// itself (a geometry its resize cannot use, such as Qwen's side below
    /// `patch_size × merge_size` or aspect ratio over 200:1; a video without a
    /// decodable track; a video or audio track whose reader failed twice
    /// without a transient decoder fault; a media count the processor does
    /// not take; media placeholders in the prompt that do not pair with the
    /// media; messages or tool calls Qwen4's native encoder cannot encode).
    /// nil for any other throw, which the caller refuses as a construction
    /// failure.
    /// Processor and encoder text carries media dimensions or request text, so
    /// the messages are fixed.
    static func clientFault(for error: Error) -> MultiModelBatchSchedulerEngineError? {
        if error is Qwen4ChatEncoderError { return chatEncodingRejection }
        if case .mediaRoleNotRendered? = error as? EngineV2VisionPrefillError { return .mediaRoleNotRendered }
        guard case .clientFault(let message) = MediaFailure.disposition(of: error) else { return nil }
        return .multimodalRejected(message)
    }

    /// The 400 for messages or tool calls the model's native chat encoder
    /// refuses, such as tool-call arguments that are not a JSON object.
    static let chatEncodingRejection = MultiModelBatchSchedulerEngineError.invalidToolPayload(
        "invalid_request: this model cannot encode the request's messages or tool calls")

    /// The 400 for a prompt whose media placeholders do not pair with its
    /// media: a placeholder written in the request's text, or one too few.
    static let placeholderMismatchRejection = MultiModelBatchSchedulerEngineError.multimodalRejected(
        "multimodal_rejected: the prompt's media placeholders do not match its media; "
            + "remove placeholder tokens from message text")

    /// The retryable 503 for a media preparation throw that `clientFault(for:)`
    /// leaves to this provider. A reader that failed twice with a transient
    /// decoder fault is `mediaMemoryUnavailable`: this machine's media decode.
    /// Any other throw is the construction refusal `mediaPreparationRefused`.
    /// Neither says anything about the slot's text/KV capacity.
    static func constructionRefusal(for error: Error, mediaKind: EngineV2MediaKind)
        -> MultiModelBatchSchedulerEngineError
    {
        if MediaFailure.disposition(of: error) == .decodeUnavailable { return .mediaMemoryUnavailable }
        return .mediaPreparationRefused(
            "engine_v2 media prefill construction failed "
                + "(media=\(mediaKind.rawValue)): "
                + refusalDetail(for: error)
                + " — request not started; retry on another provider")
    }
}

/// Injectable seam for the scheduler engine's media-through-v2 routing
/// (mirrors `EngineV2LogprobsPlumbing` / `EngineV2SamplingOverrides`): the
/// preparer builds the submission, the sink receives the refusal ERROR.
/// `nil` on the engine ⇒ `.production`. Unit tests inject a scripted
/// preparer so the full routing seam is exercisable without model weights.
public struct EngineV2VisionPlumbing: Sendable {
    let prepare:
        @Sendable (ModelContainer, OpenAIChatCompletionRequest, ChatTemplateControls) async throws
            -> EngineV2VisionPrefill.PreparedSubmission
    let emitTelemetry: @Sendable (TelemetryEvent) -> Void

    init(
        prepare:
            @escaping @Sendable (
                ModelContainer, OpenAIChatCompletionRequest, ChatTemplateControls
            )
            async throws -> EngineV2VisionPrefill.PreparedSubmission,
        emitTelemetry: @escaping @Sendable (TelemetryEvent) -> Void
    ) {
        self.prepare = prepare
        self.emitTelemetry = emitTelemetry
    }

    static let production = EngineV2VisionPlumbing(
        prepare: { container, request, templateControls in
            try await EngineV2VisionPrefill.prepare(
                container: container, request: request,
                templateControls: templateControls)
        },
        emitTelemetry: { TelemetryClient.shared.emit($0) }
    )
}
