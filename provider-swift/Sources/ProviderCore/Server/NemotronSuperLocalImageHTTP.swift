import Foundation
import Jinja
import MLXLMCommon
import MLXLMServer
import MLXVLM

/// The Super chat route over one loaded owner. Text renders with the owner's
/// own tokenizer and runs on its text binding; inline images, or one inline
/// video, run on the owner's image binding, target-only when the owner
/// speculates for text.
/// Both stream through the reference reasoning, tool and structured-output
/// parsers. The qualification runner installs `service` on the local HTTP
/// stack (`LocalInferenceHTTP` plumbs it); a managed provider slot serves
/// coordinator and local-endpoint requests through
/// `engine(body:hasMedia:cacheScope:)`. The type name predates text support.
struct NemotronSuperLocalImageHTTP: Sendable {
    /// Makes one request's call grammar from its plan, raw body, submitted
    /// prompt and the output the bridge resolves for that prompt
    /// (`NemotronSuperToolGrammar`); nil: none.
    typealias ToolGrammar = @Sendable (NemotronSuperRequestPlan, Data, [Int], Int) -> (any CBv2TokenConstraint)?

    private let images: NemotronSuperLocalImageBinding
    private let text: NemotronSuperLocalBinding
    private let tokenizer: TokenizerHandle
    private let template: Data
    private let owner: NemotronSuperLocalBridgeBuilder.Owner
    /// The longest a media request waits for a busy slot
    /// (`NemotronSuperServingPolicy.stackedMediaWait`); only a test shortens it.
    private let stackedMediaWait: Duration
    /// Replaces `NemotronSuperToolGrammar`; only a test sets it.
    private var toolGrammar: ToolGrammar?

    init(owner: NemotronSuperLocalBridgeBuilder.Owner, templateBytes: Data,
         stackedMediaWait: Duration = NemotronSuperServingPolicy.stackedMediaWait) throws {
        _ = try NemotronSuperPromptContract.verifiedTemplate(templateBytes)
        // The owner's own bindings: no lease or slot is manufactured, and both
        // refuse once the owner closes or retains a fault.
        text = try owner.localTextBinding()
        images = try owner.localImageBinding()
        tokenizer = owner.bridge.tokenizer
        template = templateBytes
        self.owner = owner
        self.stackedMediaWait = stackedMediaWait
    }

    #if DEBUG
    /// TEST SEAM (debug builds only): `toolGrammar` replaces the call grammar's construction.
    init(owner: NemotronSuperLocalBridgeBuilder.Owner, templateBytes: Data, toolGrammar: @escaping ToolGrammar) throws {
        try self.init(owner: owner, templateBytes: templateBytes)
        self.toolGrammar = toolGrammar
    }
    #endif

    /// The model id every request must name.
    var modelID: String { owner.modelID }
    /// The owner speculates for text requests.
    var speculates: Bool { owner.speculates }

    /// Reference prompt length of a text request, the usage floor when a
    /// stream ends before its terminal usage; 0 for media or a refused body.
    func promptTokenCount(body: Data, trustsSchemaMetadata: Bool = false) -> Int {
        guard let plan = try? NemotronSuperRequestPlan(body: body, modelID: owner.modelID,
                                                       trustsSchemaMetadata: trustsSchemaMetadata), !plan.hasMedia,
            let tokens = try? plan.textPromptTokens(body: body, templateBytes: template,
                                                    tokenizer: tokenizer.inner)
        else { return 0 }
        return tokens.count
    }

    /// Rejects new text work and joins it. `Owner.closeAfterDrain()` drains
    /// this text binding again, then the image binding, before retirement.
    func drain() async { await text.drain() }

    func service(body: Data, request: OpenAIChatCompletionRequest,
                 responseStore: InMemoryResponseStore, metrics: ServerMetrics,
                 logprobs: EngineV2LogprobsChannel? = nil,
                 cachePolicy: RequestCachePolicy = .default) -> MLXOpenAIService? {
        guard request.model == owner.modelID else { return nil }
        return MLXOpenAIService(engine: engine(body: body, hasMedia: MediaIngest.hasMedia(request),
                                               logprobs: logprobs, cachePolicy: cachePolicy),
            responseStore: responseStore, metrics: metrics)
    }

    /// The engine for one immutable raw request body. `cacheScope` partitions
    /// prefix reuse (nil: none); the hook's single local operator shares one
    /// partition. Image requests reuse only within their image identity.
    /// `trustsSchemaMetadata`: see `NemotronSuperRequestPlan`. A `logprobs`
    /// request's entries leave on the caller's `logprobs` channel, which
    /// splices them into the response; without one it is refused. A text
    /// request reports its prefix-cache outcome to `usageSignal` (the
    /// coordinator request's, which also carries its cache receipts), else to
    /// its own. A coordinator request's `firstContentDeadline` bounds how long
    /// a media request that finds the owner busy may wait, and lets the owner
    /// refuse at once a request its measured pace cannot answer in time
    /// (`NemotronSuperFirstContentPace`). A local request has no deadline.
    /// `cancelCause` reads why the request was cancelled (its cancellation
    /// token's cause): a coordinator's first-content timeout is a miss.
    func engine(body: Data, hasMedia: Bool, cacheScope: String? = "",
                trustsSchemaMetadata: Bool = false,
                logprobs: EngineV2LogprobsChannel? = nil,
                usageSignal: EngineV2RequestUsageSignal? = nil,
                donationDemand: SSDCheckpointDonationDemand? = nil,
                cachePolicy: RequestCachePolicy = .default,
                firstContentDeadline: FirstContentDeadline? = nil,
                cancelCause: (@Sendable () -> InferenceEarlyEndCause?)? = nil) -> any MLXServerEngine {
        let route: SuperHTTPEngine.Route = hasMedia ? .image(images) : .text(text, tokenizer)
        return SuperHTTPEngine(route: route, body: body, template: template, owner: owner,
                               cacheScope: cacheScope, trustsSchemaMetadata: trustsSchemaMetadata,
                               logprobs: logprobs, usageSignal: usageSignal, donationDemand: donationDemand,
                               cachePolicy: cachePolicy,
                               firstContentDeadline: firstContentDeadline, cancelCause: cancelCause,
                               stackedMediaWait: stackedMediaWait, toolGrammar: toolGrammar)
    }
}


/// A service instance owns exactly one immutable raw request. Unknown raw-body
/// controls are preserved for the plan's and owners' fail-closed validation.
private struct SuperHTTPEngine: MLXServerEngine {
    enum Route: Sendable {
        case text(NemotronSuperLocalBinding, TokenizerHandle)
        case image(NemotronSuperLocalImageBinding)
    }
    let route: Route
    let body: Data
    let template: Data
    let owner: NemotronSuperLocalBridgeBuilder.Owner
    let cacheScope: String?
    let trustsSchemaMetadata: Bool
    let logprobs: EngineV2LogprobsChannel?
    /// The caller's signal for this request's prefix-cache outcome; a text
    /// request without one submits under its own.
    let usageSignal: EngineV2RequestUsageSignal?
    /// The coordinator's repeat hint for a text request's durable checkpoint write.
    let donationDemand: SSDCheckpointDonationDemand?
    /// The sealed cache policy for a text request's prefix reuse.
    let cachePolicy: RequestCachePolicy
    /// The coordinator's first-content deadline; nil for a local request.
    let firstContentDeadline: FirstContentDeadline?
    /// Why the request was cancelled, if it was; nil without a cancellation token.
    let cancelCause: (@Sendable () -> InferenceEarlyEndCause?)?
    /// The hook's bound on a media request's wait for a busy slot.
    let stackedMediaWait: Duration
    /// A test's call grammar; nil builds `NemotronSuperToolGrammar`'s.
    let toolGrammar: NemotronSuperLocalImageHTTP.ToolGrammar?

    func availableModels() async throws -> [MLXServerModel] { [] }
    func tokenize(_ request: TokenizeRequest) async throws -> TokenizeResponse { throw unsupported() }
    func detokenize(_ request: DetokenizeRequest) async throws -> DetokenizeResponse { throw unsupported() }
    func applyTemplate(_ request: ApplyTemplateRequest) async throws -> TokenizeResponse { throw unsupported() }
    private func unsupported() -> MultiModelBatchSchedulerEngineError {
        .requestRejected("the Super owner exposes only its bound chat request")
    }

    /// `request` already carries the service's response-format instruction.
    func streamChatCompletion(request: OpenAIChatCompletionRequest) async throws
        -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        let owner = self.owner
        guard request.model == owner.modelID else { throw unsupported() }
        let media = if case .text = route { false } else { true }
        // A media request may wait for a busy slot while the media answers
        // ahead of it stream, within its first-content budget less the owner's
        // recent media first-chunk time; text never does.
        let stackedUntil = media ? NemotronSuperServingPolicy.stackedMediaWaitEnd(
            firstContentDeadline: firstContentDeadline?.instant,
            expectedFirstChunk: owner.expectedMediaFirstChunk, wait: stackedMediaWait) : nil
        // The owner admits its configured concurrency before the request plan
        // decodes the body, the prompt is rendered or media is reserved, so a
        // busy owner refuses at once, unless every admitted request's answer
        // has ended (`NemotronSuperServingPolicy.finishingWait`) or, for media,
        // is a media answer already streaming (`stackedUntil`): then this one
        // waits for the admission, reserving nothing, instead of bouncing.
        // Every exit before the task takes it over returns it.
        let waitCancellation = SuperWaitCancellation()
        let waitRegistration = LocalRequestCancellation.current?.register { waitCancellation.cancel() }
        let admitted = await owner.admitLocalRequest(waitingUpTo: NemotronSuperServingPolicy.finishingWait,
            stackedUntil: stackedUntil, cancelled: { waitCancellation.isCancelled })
        waitRegistration?.remove()
        guard admitted else {
            if Task.isCancelled || waitCancellation.isCancelled { throw CancellationError() }
            throw MultiModelBatchSchedulerEngineError.queueFull("the Super owner is busy")
        }
        let progress = NemotronSuperLocalBridgeBuilder.Owner.LocalRequestProgress(isMedia: media)
        owner.beginLocalRequest(progress, firstContentDeadline: firstContentDeadline?.instant)
        var admissionTransferred = false
        defer { if !admissionTransferred { owner.finishLocalRequest(progress) } }
        let output: NemotronSuperLocalOutput
        let carriedLogprobs: NemotronSuperCarriedLogprobs?
        let execute: @Sendable (@escaping @Sendable (GenerationEvent) async -> Void) async throws -> Void
        // The engine records reused prompt tokens here before terminal usage.
        var textUsage: EngineV2RequestUsageSignal?
        do {
            let plan = try NemotronSuperRequestPlan(body: body, formatted: request, modelID: owner.modelID,
                                                    trustsSchemaMetadata: trustsSchemaMetadata)
            let streaming = request.stream == true
            output = try NemotronSuperLocalOutput(plan: plan, streaming: streaming)
            // The relay hands the caller's channel the entries the output
            // shows, before the output's events; a complete response carries
            // the same ones as its stream.
            carriedLogprobs = try (plan.topLogprobs > 0 ? self.logprobs : nil).map {
                try NemotronSuperCarriedLogprobs(plan: plan, streaming: streaming, carried: $0)
            }
            let logprobs = carriedLogprobs?.produced
            // `auto` calls sample under the call grammar, on text and media
            // alike (`NemotronSuperToolGrammar`); a declined request is served as before.
            let bridge = owner.bridge, body = self.body, toolGrammar = self.toolGrammar
            let servesPair = bridge.servesDistributedPair, nativeTracked = bridge.tracksNativeShutdown
            let runsTokenConstraints = !servesPair && !nativeTracked
            // Whose request the bridge will take this for (its submission carries no budget). Super's route binds
            // no owner's wait, so a local request is never the owner's here (`ServingRoute.internal`).
            let servingRoute = ServingRoute.current(firstContentDeadline: nil)
            let toolConstraint: @Sendable ([Int]) -> (any CBv2TokenConstraint)? = { tokens in
                // The engine refuses a constraint whose budget differs from its request's.
                let maxTokens = bridge.outputTokens(requested: plan.request.maxTokens, promptTokens: tokens.count,
                                                    route: servingRoute)
                if let toolGrammar { return toolGrammar(plan, body, tokens, maxTokens) }
                return NemotronSuperToolGrammar.constraint(plan: plan, body: body, tokenizer: bridge.tokenizer,
                    promptTokens: tokens, stopTokenIDs: bridge.stopTokenIds, maxTokens: maxTokens,
                    runsTokenConstraints: runsTokenConstraints)
            }
            switch route {
            case .image(let images):
                // The same plan as text: its tools, tool choice and response
                // format reach the media prompt, and `output` validates the answer.
                let template = self.template, cacheScope = self.cacheScope, cachePolicy = self.cachePolicy
                execute = { onEvent in
                    try await images.runEncoded(body: body, plan: plan, templateBytes: template,
                                                cacheScope: cacheScope, cachePolicy: cachePolicy, logprobs: logprobs,
                                                stackedUntil: stackedUntil,
                                                admitPrompt: { try owner.admitFirstContent(progress, kind: $0, promptTokens: $1) },
                                                laneWaited: { owner.noteMediaLaneWait(progress) },
                                                toolConstraint: toolConstraint,
                                                onEvent: onEvent)
                }
            case .text(let binding, let tokenizer):
                // Rendered before headers: template and tool errors keep their status.
                let tokens = try plan.textPromptTokens(body: body, templateBytes: template,
                                                       tokenizer: tokenizer.inner)
                try owner.admitFirstContent(progress, kind: .text, promptTokens: tokens.count)
                let translated = plan.bridgeRequest
                let cacheScope = self.cacheScope, usageSignal = self.usageSignal ?? EngineV2RequestUsageSignal()
                let donationDemand = self.donationDemand, cachePolicy = self.cachePolicy
                let tokenConstraint = toolConstraint(tokens)
                let loopGuard = plan.loopGuard(
                    exitThinking: plan.exitThinking(promptTokens: tokens, tokenizer: tokenizer.inner),
                    tokenConstraint: tokenConstraint)
                textUsage = usageSignal
                execute = { onEvent in
                    try await binding.run(request: translated, promptTokens: tokens,
                                          cacheScope: cacheScope, logprobs: logprobs, usageSignal: usageSignal,
                                          donationDemand: donationDemand, cachePolicy: cachePolicy,
                                          loopGuard: loopGuard, tokenConstraint: tokenConstraint, onEvent: onEvent)
                }
            }
        } catch { throw SuperHTTPErrors.map(error, media: media) }
        let pair = AsyncThrowingStream<MLXServerGenerationEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let relay = SuperImageHTTPRelay(continuation: pair.continuation, output: output, logprobs: carriedLogprobs,
                                        usageSignal: textUsage,
                                        onFirstChunk: { owner.noteLocalFirstChunk(progress) },
                                        onAnswerEnded: { owner.noteLocalAnswerEnded(progress) })
        let scope = LocalRequestCancellation.current
        let cancelCause = self.cancelCause
        let task = Task {
            let registration = scope?.register { relay.cancel() }
            // Cancelled for the coordinator's first-content timeout: a miss for
            // the owner's pace, if it had no first chunk.
            var firstContentTimedOut = false
            defer {
                registration?.remove()
                owner.finishLocalRequest(progress, firstContentTimedOut: firstContentTimedOut)
            }
            do {
                try Task.checkCancellation()
                try await execute { event in await relay.accept(event) }
                try Task.checkCancellation()
                await relay.complete()
            } catch {
                firstContentTimedOut = (error is CancellationError || Task.isCancelled)
                    && cancelCause?()?.isFirstContentTimeout == true
                await relay.fail(SuperHTTPErrors.map(error, media: media))
            }
        }
        admissionTransferred = true
        relay.installCancellation { task.cancel() }
        pair.continuation.onTermination = { _ in task.cancel() }
        // Media and bridge-admission refusals precede the first native chunk,
        // where the stream starts, so they keep their pre-header status. This
        // also keeps transport preparation cancellation attached until then.
        try await withTaskCancellationHandler {
            try await relay.waitUntilStarted()
        } onCancel: { task.cancel() }
        return pair.stream
    }
}

/// Outward errors never serialize foreign descriptions, which may contain
/// prompt, media or tool data. Each refusal names its cause through its
/// closed failure code: a request control or prompt fault is
/// `invalid_request` on both routes (rendered text that names a media
/// placeholder included); media this route does not serve is
/// `unsupported_media`; media above a limit is `media_too_large`; only
/// corrupt media is `invalid_media`.
enum SuperHTTPErrors {
    static func map(_ error: Error, media: Bool) -> Error {
        // The early first-content refusal keeps its type: the provider loop
        // answers it as `deadline_unreachable`, which the coordinator re-routes.
        if error is CancellationError || error is PreContentDeadlineFailure { return error }
        if error is MultiModelBatchSchedulerEngineError || error is MLXOpenAIServiceError { return error }
        if let failure = error as? NemotronSuperLocalImageBinding.Failure {
            switch failure {
            case .capacity: return MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable
            case .busy: return MultiModelBatchSchedulerEngineError.queueFull("the Super image owner is busy")
            case .closed, .retainedFault:
                return MultiModelBatchSchedulerEngineError.requestRejected("the Super image owner is unavailable")
            case .wrongModel, .unsupportedCapability:
                return invalidRequest
            case .unsupportedMedia(let refusal):
                return MediaIngest.MediaError.unsupportedMedia(refusal.message)
            case .placeholderText:
                // Literal `<image>` text is a request fault on the text route too.
                return invalidRequest
            case .contextExceeded:
                return MultiModelBatchSchedulerEngineError.promptExceedsContext(
                    "the prompt with its image or video features does not fit this model's context window")
            case .invalidInput:
                return MultiModelBatchSchedulerEngineError.multimodalRejected("invalid inline media request")
            case .bodyTooLarge:
                return MediaIngest.MediaError.mediaTooLarge("the inline media request exceeds the Super body bound")
            case .invalidFeatures:
                return MultiModelBatchSchedulerEngineError.generationFailed("native media features were not finite")
            case .inconsistentVideoFeatures:
                return MultiModelBatchSchedulerEngineError.generationFailed(
                    "native video features did not match the admitted layout")
            }
        }
        if let failure = error as? NemotronSuperLocalBinding.Failure {
            switch failure {
            case .drained, .missingBridge:
                return MultiModelBatchSchedulerEngineError.requestRejected("the Super owner is unavailable")
            case .wrongModel, .unsupportedCapability, .invalidTokens:
                return invalidRequest
            }
        }
        if error is NemotronSuperLocalBridgeBuilder.Failure {
            return MultiModelBatchSchedulerEngineError.requestRejected("the Super owner is unavailable")
        }
        if let failure = error as? NemotronSuperLocalOutput.Failure {
            switch failure {
            case .malformedToolFrame:
                return MultiModelBatchSchedulerEngineError.toolChoiceViolation("native tool output is malformed")
            case .limit:
                return MultiModelBatchSchedulerEngineError.generationFailed("native output exceeded its bound")
            case .invalidRequest, .alreadyFinished:
                return MultiModelBatchSchedulerEngineError.generationFailed("native output handling failed")
            }
        }
        // A transient decoder fault and a spent decode allowance are this
        // machine's: another provider may decode the same movie.
        if (error as? VideoReaderFailure)?.isTransient == true {
            return MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable
        }
        if let failure = error as? NemotronSuperVideoDecode.Failure {
            switch failure {
            case .decodeAllowanceSpent:
                return MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable
            case .unsupportedRepresentation:
                return MediaIngest.MediaError.unsupportedMedia(
                    "a video must be H.264 or HEVC in SDR, unmirrored, with one frame size")
            case .limit:
                return MediaIngest.MediaError.mediaTooLarge(
                    "the video exceeds a frame size, frame count or decoded-pixel limit")
            case .invalidVideo, .inconsistentFrames:
                return MultiModelBatchSchedulerEngineError.multimodalRejected("the inline video could not be read")
            }
        }
        if error as? NemotronSuperVideoPreprocessing.Failure == .invalidGeometry {
            return MediaIngest.MediaError.unsupportedMedia(
                "a video's frame size or aspect ratio is outside the model's frame grid")
        }
        if error is VideoReaderFailure || error is NemotronSuperVideoPreprocessing.Failure {
            return MultiModelBatchSchedulerEngineError.multimodalRejected("the inline video could not be read")
        }
        if let failure = error as? NemotronSuperImageDecode.Failure {
            switch failure {
            case .sizeLimit:
                return MediaIngest.MediaError.mediaTooLarge("an image exceeds the per-image byte or pixel limit")
            case .unsupportedEncoding:
                return MediaIngest.MediaError.unsupportedMedia(NemotronSuperImageDecode.unsupportedEncodingMessage)
            case .invalidHeader, .invalidRaster:
                return MultiModelBatchSchedulerEngineError.multimodalRejected("an inline image is corrupt or truncated")
            }
        }
        if let failure = error as? NemotronSuperImagePreprocessing.Failure {
            switch failure {
            case .workspaceLimit:
                return MediaIngest.MediaError.mediaTooLarge("an image is too large to resize for the model")
            case .invalidGeometry:
                return MediaIngest.MediaError.unsupportedMedia(
                    "an image's size or aspect ratio is outside the model's image grid")
            default:
                return MultiModelBatchSchedulerEngineError.multimodalRejected("invalid inline media request")
            }
        }
        // Its own code: `media_too_large`, `unsupported_media` or `invalid_media`.
        if error is MediaIngest.MediaError { return error }
        if case .unknownReasoningEffort(let field)? = error as? NemotronSuperPromptContract.Failure {
            return MultiModelBatchSchedulerEngineError.unsupportedReasoningEffort(field)
        }
        if error as? NemotronSuperPromptContract.Failure == .conflictingReasoningEfforts {
            return MultiModelBatchSchedulerEngineError.conflictingReasoningEfforts
        }
        // The request's controls, tools and prompt: a request fault on both
        // routes, whether or not the request carries media. A refusal the chat
        // template itself raises is one only with media; without, it may be the
        // template's own fault.
        if error is DecodingError || error is NemotronSuperPromptContract.Failure
            || error is NemotronSuperRequestPlan.Failure || error is NemotronSuperOrderedJSON.Failure
            || error is JinjaError || (media && FinalMediaRefusals.enabled && error is TemplateException) {
            return invalidRequest
        }
        return MultiModelBatchSchedulerEngineError.generationFailed(
            media ? "native image execution failed" : "native text execution failed")
    }

    private static var invalidRequest: Error {
        MultiModelBatchSchedulerEngineError.invalidToolPayload("unsupported or contradictory Nemotron Super request")
    }
}

/// Stream state and startup result are actor-owned. Cancellation registration
/// uses a separate lock so transport callbacks never wait on this actor.
/// Every native chunk passes the request's output parser before it is yielded.
/// The stream starts at the first chunk the parser accepts, even one it
/// withholds, so a held answer's validation failure is a stream error.
/// Parser and validator errors map identically for text and image routes, so
/// the relay maps them with `media: false`.
actor SuperImageHTTPRelay {
    private let continuation: AsyncThrowingStream<MLXServerGenerationEvent, Error>.Continuation
    private var output: NemotronSuperLocalOutput
    /// The response's logprob entries; nil when not requested.
    private var logprobs: NemotronSuperCarriedLogprobs?
    private var startup: Result<Void, Error>?
    private var waiter: CheckedContinuation<Void, Error>?
    private var terminal: ServerGenerationInfo?
    private var failure: Error?
    private let startedAt = Date()
    private var firstChunkAt: Date?
    /// Where the engine recorded the request's reused prompt tokens before
    /// its terminal usage; nil reports none.
    private let usageSignal: EngineV2RequestUsageSignal?
    /// Told once, at the first native chunk: the answer is streaming.
    private let onFirstChunk: (@Sendable () -> Void)?
    /// Told once, when the engine's terminal usage arrives: the answer has
    /// ended and only its settlement remains.
    private let onAnswerEnded: (@Sendable () -> Void)?
    private nonisolated let cancellation = SuperImageHTTPCancellation()

    init(continuation: AsyncThrowingStream<MLXServerGenerationEvent, Error>.Continuation,
         output: NemotronSuperLocalOutput, logprobs: NemotronSuperCarriedLogprobs? = nil,
         usageSignal: EngineV2RequestUsageSignal? = nil, onFirstChunk: (@Sendable () -> Void)? = nil,
         onAnswerEnded: (@Sendable () -> Void)? = nil) {
        self.continuation = continuation
        self.output = output
        self.logprobs = logprobs
        self.usageSignal = usageSignal
        self.onFirstChunk = onFirstChunk
        self.onAnswerEnded = onAnswerEnded
    }
    nonisolated func installCancellation(_ action: @escaping @Sendable () -> Void) { cancellation.install(action) }
    nonisolated func cancel() { cancellation.cancel() }
    func waitUntilStarted() async throws {
        if let startup { return try startup.get() }
        try await withCheckedThrowingContinuation { waiter = $0 }
    }
    private func started(_ result: Result<Void, Error>) {
        guard startup == nil else { return }
        startup = result
        waiter?.resume(with: result); waiter = nil
    }
    func accept(_ event: GenerationEvent) {
        guard failure == nil else { return }
        switch event {
        case .logprobs: break
        case .chunk(let text):
            guard terminal == nil else {
                failure = MultiModelBatchSchedulerEngineError.generationFailed("invalid native terminal order")
                return
            }
            guard !text.isEmpty else { return }
            if firstChunkAt == nil {
                firstChunkAt = Date()
                onFirstChunk?()
            }
            do {
                let events = try output.append(text)
                // Before the events: a frame that shows them finds their entries.
                logprobs?.accept(text, events: events)
                yield(events)
                // Held output (structured content, tool calls) yields nothing
                // until finish; generation has started all the same.
                if failure == nil { started(.success(())) }
            } catch {
                failure = SuperHTTPErrors.map(error, media: false)
                cancel()
            }
        case .info(let prompt, let completion, _, let reason):
            terminal = .init(promptTokens: prompt, completionTokens: completion,
                promptTime: (firstChunkAt ?? Date()).timeIntervalSince(startedAt),
                generationTime: firstChunkAt.map { Date().timeIntervalSince($0) } ?? 0,
                stopReason: reason ?? "stop", cachedPromptTokens: usageSignal?.prefixCacheHitTokens ?? 0)
            onAnswerEnded?()
        case .error(let message):
            failure = MultiModelBatchSchedulerEngineError.fromSchedulerMessage(message)
            if LocalDeadlineOutcome.isLegacyDeadline(message) { LocalDeadlineOutcome.current?.markReached() }
        case .terminal(let cause, let message, let prompt, let completion):
            // A local request's overall deadline is answered busy (`LocalDeadlineOutcome`).
            if LocalDeadlineOutcome.isDeadline(cause) { LocalDeadlineOutcome.current?.markReached() }
            failure = MultiModelBatchSchedulerEngineError.platformTerminal(cause: cause, message: message,
                attemptUsage: .init(promptTokens: UInt64(max(0, prompt)), completionTokens: UInt64(max(0, completion)), reasoningTokens: 0))
        }
    }
    /// Validation runs only after native terminal usage; held tool calls and
    /// structured content leave only if it succeeds, or as generated when the
    /// token limit cut the answer (`TokenLimitCutPolicy`).
    func complete() {
        if let failure { fail(failure); return }
        guard let terminal else {
            fail(MultiModelBatchSchedulerEngineError.generationFailed("native stream ended without terminal usage"))
            return
        }
        let cutAtLimit = output.plan.toolPolicy.cutAtLimit(finishReason: terminal.stopReason)
        let truncated = terminal.stopReason == "length"
        let events: [MLXServerGenerationEvent]
        do { events = try output.finish(cutAtLimit: cutAtLimit, truncated: truncated).events }
        catch { fail(SuperHTTPErrors.map(error, media: false)); return }
        // Before the events, and so before the stream ends: a complete
        // response reads its entries once it has.
        logprobs?.finish(cutAtLimit: cutAtLimit, events: events)
        yield(events)
        if let failure { fail(failure); return }
        yield([.info(terminal)])
        if let failure { fail(failure); return }
        cancellation.clear()
        started(.success(()))
        continuation.finish()
    }
    func fail(_ error: Error) {
        // Backpressure cancellation must not replace its original diagnosis.
        let terminalError = failure ?? error
        cancellation.clear()
        started(.failure(terminalError))
        continuation.finish(throwing: terminalError)
    }
    private func yield(_ events: [MLXServerGenerationEvent]) {
        for event in events {
            guard failure == nil else { return }
            if case .dropped = continuation.yield(event) {
                failure = MultiModelBatchSchedulerEngineError.requestRejected("image response consumer is too slow")
                cancel()
            } else {
                started(.success(()))
            }
        }
    }
}

/// Ends a request's admission wait when its local client disconnects.
private final class SuperWaitCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

private final class SuperImageHTTPCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    private var cancelled = false
    func install(_ action: @escaping @Sendable () -> Void) {
        let run = lock.withLock { self.action = action; return cancelled }
        if run { action() }
    }
    func clear() { lock.withLock { action = nil } }
    func cancel() {
        let callback = lock.withLock { cancelled = true; return action }
        callback?()
    }
}
