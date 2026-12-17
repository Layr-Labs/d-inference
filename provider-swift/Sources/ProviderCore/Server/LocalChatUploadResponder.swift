// Copyright © 2026 Eigen Labs.
//
// Local chat routes need a 32 MiB body ceiling for inline media. The upstream
// router fixes BasicRequestContext's 2 MiB limit, so these routes collect and
// decode here, then use the same MLXOpenAIService and response framing.

import NIOCore
import Foundation
import HTTPTypes
import Hummingbird
import MLXLMServer
import NIOCore
import NIOFoundationCompat

/// Body-size ceiling for the local inference endpoint's chat routes —
/// matches the coordinator WebSocket path's 32 MiB frame allowance.
public let localInferenceMaxUploadBytes = 32 * 1024 * 1024

/// Most requests one `/v1/chat/completions/batch` body may carry. Its items run
/// one after another and every response is held until the last, so the count,
/// not only the body size, bounds what one batch holds.
let localInferenceMaxBatchRequests = 64

/// Responder that serves the chat-completions POSTs itself (with the
/// raised body ceiling) and forwards everything else to the wrapped
/// upstream router, the SDK's other JSON routes once their bodies pass the
/// same nesting checks. Sits INSIDE `CORSResponder` so its responses get the
/// CORS header and its thrown errors get the OpenAI error-envelope
/// mapping, exactly like upstream-raised ones.
public struct LocalChatUploadResponder<Inner: HTTPResponder>: HTTPResponder
where Inner.Context == BasicRequestContext {
    public typealias Context = BasicRequestContext

    public let inner: Inner
    let serviceForTemplateControls: @Sendable (ChatTemplateControls) -> MLXOpenAIService
    let maxUploadBytes: Int
    let distributedResponses: (any DistributedHTTPResponseProviding)?
    /// The reasoning parser a request that names none is served with, by its model's type (see
    /// `makeLocalInferenceApplication`); nil: the request's own. Without it the local API returned Gemma's thought
    /// channel and GPT-OSS's Harmony markers in `content`, on a single Mac and on a cluster alike.
    let reasoningParserFor: (@Sendable (String) async -> ReasoningParserFormat?)?
    /// What `previous_response_id` continues; the fork's typed Responses request does not carry the field.
    let responseConversations: LocalResponseConversationStore
    /// A raw-body owner's service (Super). Its `logprobs` requests return
    /// entries on the channel this responder passes and splices.
    let serviceForRawChat: (@Sendable (Data, OpenAIChatCompletionRequest, EngineV2LogprobsChannel?)
        -> MLXOpenAIService?)?
    /// A request-owned service for OpenAI `logprobs`/`top_logprobs`, read from
    /// the raw body as the coordinator path reads them. The selected engine
    /// still decides whether capture is supported; nil disables this plumbing.
    let serviceForLogprobs: (@Sendable (ChatTemplateControls, EngineV2LogprobsPlumbing) -> MLXOpenAIService)?
    /// Counts model tokens in returned reasoning for
    /// `usage.completion_tokens_details.reasoning_tokens`; nil reports none.
    let reasoningTokenCounter: (@Sendable (String) async -> (@Sendable (String) -> Int)?)?
    /// How often a streamed request's prompt is commented on until its first token (`LocalPrefillProgress`); nil
    /// comments on none.
    let prefillTicker: LocalPrefillTicker?
    /// The tool-schema `$ref` mode of a request's model (`ToolSchemaRefPolicy`,
    /// see `makeLocalInferenceApplication`); nil resolves none. The coordinator
    /// resolves routed requests itself, so only the local API needs this.
    let toolSchemaRefModeFor: (@Sendable (String) async -> ToolSchemaRefMode)?
    /// Whether a model's collected chat completion keeps only the logprob
    /// entries its stream would carry (the SDK's `CollectedLogprobs`, SDK-L1,
    /// under `DARKBLOOM_COLLECTED_LOGPROBS_AS_STREAMED`); Qwen4-35B-A3B only
    /// (`CollectedLogprobsScope`). Any other model, and every model when
    /// this is nil, keeps every captured entry, as before SDK-L1.
    let collectedLogprobsAsStreamedFor: (@Sendable (String) async -> Bool)?

    init(
        inner: Inner,
        service: MLXOpenAIService,
        maxUploadBytes: Int = localInferenceMaxUploadBytes,
        serviceForTemplateControls: (@Sendable (ChatTemplateControls) -> MLXOpenAIService)? = nil,
        distributedResponses: (any DistributedHTTPResponseProviding)? = nil,
        reasoningParserFor: (@Sendable (String) async -> ReasoningParserFormat?)? = nil,
        responseConversations: LocalResponseConversationStore = LocalResponseConversationStore(),
        serviceForLogprobs: (@Sendable (ChatTemplateControls, EngineV2LogprobsPlumbing) -> MLXOpenAIService)? = nil,
        reasoningTokenCounter: (@Sendable (String) async -> (@Sendable (String) -> Int)?)? = nil,
        prefillTicker: LocalPrefillTicker? = nil,
        serviceForRawChat: (@Sendable (Data, OpenAIChatCompletionRequest, EngineV2LogprobsChannel?)
            -> MLXOpenAIService?)? = nil,
        toolSchemaRefModeFor: (@Sendable (String) async -> ToolSchemaRefMode)? = nil,
        collectedLogprobsAsStreamedFor: (@Sendable (String) async -> Bool)? = nil
    ) {
        self.toolSchemaRefModeFor = toolSchemaRefModeFor
        self.collectedLogprobsAsStreamedFor = collectedLogprobsAsStreamedFor
        self.serviceForLogprobs = serviceForLogprobs
        self.reasoningTokenCounter = reasoningTokenCounter
        self.prefillTicker = prefillTicker
        self.reasoningParserFor = reasoningParserFor
        self.responseConversations = responseConversations
        self.inner = inner
        self.serviceForTemplateControls = serviceForTemplateControls ?? { _ in service }
        self.maxUploadBytes = maxUploadBytes
        self.distributedResponses = distributedResponses
        self.serviceForRawChat = serviceForRawChat
    }

    /// The POST paths that carry inline media and need the raised ceiling.
    static func isChatCompletionsPath(_ path: String) -> Bool {
        path == "/v1/chat/completions" || path == "/chat/completions"
    }

    static func isChatCompletionsBatchPath(_ path: String) -> Bool {
        path == "/v1/chat/completions/batch"
    }

    static func isResponsesCreationPath(_ path: String) -> Bool {
        path == "/v1/responses" || path == "/responses"
    }

    /// The SDK's other JSON routes, which decode their bodies with the same
    /// recursive parsers and keep BasicRequestContext's 2 MiB ceiling.
    static func isSDKJSONBodyPath(_ path: String) -> Bool {
        ["/v1/completions", "/completions", "/completion", "/tokenize", "/detokenize", "/apply-template",
         "/v1/embeddings", "/embeddings", "/embedding"].contains(path)
    }

    /// Tool-call `arguments` hold JSON in a string, which the body scan skips
    /// and template rendering parses recursively on this task's stack.
    /// A request field refused before acceptance (`RequestValidation`): 400
    /// with the reason's fixed message and the reason as its code.
    static func validationRefusal(_ refusal: InferenceRefusalReason) -> Response {
        CORSResponder<Inner>.openAIErrorResponse(status: .badRequest, message: refusal.clientMessage,
                                                 code: refusal.rawValue)
    }

    static func toolCallArgumentsRefusal() -> Response {
        CORSResponder<Inner>.openAIErrorResponse(status: .badRequest, message: JSONNestingLimit.argumentsRefusalMessage)
    }

    static func batchTooLargeRefusal() -> Response {
        CORSResponder<Inner>.openAIErrorResponse(
            status: .badRequest,
            message: "batch exceeds the \(localInferenceMaxBatchRequests)-request local endpoint limit",
            code: "batch_too_large")
    }

    /// The items of a batch body's top-level JSON array, counted without
    /// decoding them: the array's own commas, skipping strings and nested
    /// values. A body that is not an array counts 0 and is left to the decoder.
    static func batchItemCount(_ buffer: ByteBuffer) -> Int {
        buffer.withUnsafeReadableBytes { (bytes: UnsafeRawBufferPointer) -> Int in
            var depth = 0
            var commas = 0
            var hasItem = false
            var inString = false
            var escaped = false
            for byte in bytes {
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == UInt8(ascii: "\\") {
                        escaped = true
                    } else if byte == UInt8(ascii: "\"") {
                        inString = false
                    }
                    continue
                }
                switch byte {
                case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                    break
                case UInt8(ascii: "["), UInt8(ascii: "{"):
                    if depth == 0, byte != UInt8(ascii: "[") { return 0 }
                    if depth == 1 { hasItem = true }
                    depth += 1
                case UInt8(ascii: "]"), UInt8(ascii: "}"):
                    depth -= 1
                    if depth == 0 { return hasItem ? commas + 1 : 0 }
                case UInt8(ascii: ","):
                    if depth == 1 { commas += 1 }
                case UInt8(ascii: "\""):
                    if depth == 0 { return 0 }
                    if depth == 1 { hasItem = true }
                    inString = true
                default:
                    if depth == 0 { return 0 }
                    if depth == 1 { hasItem = true }
                }
            }
            return hasItem ? commas + 1 : 0
        }
    }

    func resolveReasoningParser(_ item: inout LocalChatRequest) async {
        guard item.request.reasoningParser == nil, let reasoningParserFor else { return }
        item.request.reasoningParser = await reasoningParserFor(item.request.model)
    }

    /// A request's own bound on its wait for memory (`OwnerMemoryWait.requestLimit`) holds for everything it runs.
    public func respond(to request: Request, context: Context) async throws -> Response {
        let bound = OwnerMemoryWait.requestLimit(header: request.headers[Self.maxWaitHeader])
        return try await OwnerMemoryWait.$requestLimit.withValue(bound) {
            try await respondWithinItsWait(to: request, context: context)
        }
    }

    private static var maxWaitHeader: HTTPField.Name { HTTPField.Name(OwnerMemoryWait.requestLimitHeaderName)! }

    private func respondWithinItsWait(to request: Request, context: Context) async throws -> Response {
        guard request.method == .post else {
            return try await inner.respond(to: request, context: context)
        }
        let path = request.uri.path
        if Self.isSDKJSONBodyPath(path) {
            var request = request
            let limit = 2 * 1024 * 1024
            let body: ByteBuffer
            do {
                body = try await request.collectBody(upTo: limit)
            } catch is NIOTooManyBytesError {
                return CORSResponder<Inner>.openAIErrorResponse(
                    status: .contentTooLarge,
                    message: "request body exceeds the \(limit / (1024 * 1024)) MiB local endpoint limit")
            }
            guard !JSONNestingLimit.refuses(body) else {
                return CORSResponder<Inner>.openAIErrorResponse(
                    status: .badRequest, message: JSONNestingLimit.refusalMessage)
            }
            // `/apply-template` renders its messages' tool calls, decoding each one's `arguments` as the chat path
            // does (`templateMessageDict`). A body its route can't decode is left to the route's own 400.
            if path == "/apply-template",
               let template = try? JSONDecoder().decode(ApplyTemplateRequest.self, from: Data(buffer: body)),
               JSONNestingLimit.refusesToolCallArguments(in: template.messages) {
                return Self.toolCallArgumentsRefusal()
            }
            return try await inner.respond(to: request, context: context)
        }
        let isBatch = Self.isChatCompletionsBatchPath(path)
        let isResponses = Self.isResponsesCreationPath(path)
        guard isBatch || Self.isChatCompletionsPath(path) || isResponses else {
            return try await inner.respond(to: request, context: context)
        }
        // `DARKBLOOM_TTFT_TRACE`: a streamed chat completion's first-token path, anchored at its arrival here and
        // logged when its body ends. Nil when off.
        let trace = isBatch || isResponses ? nil : LocalTTFTTrace.begin()

        var request = request
        // Responses previously used BasicRequestContext's 2 MiB ceiling.
        let bodyLimit = isResponses ? min(maxUploadBytes, 2 * 1024 * 1024) : maxUploadBytes
        var buffer: ByteBuffer
        do {
            buffer = try await request.collectBody(upTo: bodyLimit)
        } catch is NIOTooManyBytesError {
            // Same 413 status the stock path produces, but with an
            // OpenAI-shaped envelope that names the REAL limit.
            return CORSResponder<Inner>.openAIErrorResponse(
                status: .contentTooLarge,
                message: "request body exceeds the \(bodyLimit / (1024 * 1024)) MiB local endpoint limit"
            )
        }
        // Every parse below recurses per JSON level on this task's stack.
        guard !JSONNestingLimit.refuses(buffer) else {
            return CORSResponder<Inner>.openAIErrorResponse(
                status: .badRequest, message: JSONNestingLimit.refusalMessage)
        }
        // A batch's items are counted before any parse reads them.
        if isBatch, Self.batchItemCount(buffer) > localInferenceMaxBatchRequests {
            return Self.batchTooLargeRefusal()
        }

        // Tool schemas reach this engine without the coordinator's `$ref`
        // resolution, so the local API applies the same per-model rule.
        if let toolSchemaRefModeFor, buffer.readableBytes <= ToolSchemaNormalization.maxNormalizationBytes {
            let body = Data(buffer: buffer)
            let resolved = await ToolSchemaRefResolution.resolveLocalBody(
                body, batch: isBatch, modeFor: toolSchemaRefModeFor)
            if resolved != body { buffer = ByteBuffer(data: resolved) }
        }

        if isResponses {
            var body = buffer
            var inputItems: Data?
            switch LocalResponseConversation.prepare(
                body: Data(buffer: buffer), conversation: responseConversations.conversation(for:)) {
            case .opaque:
                break
            case .prepared(let rewritten, let items):
                if let rewritten { body = ByteBuffer(data: rewritten) }
                inputItems = items
            case .previousResponseNotFound:
                return CORSResponder<Inner>.openAIErrorResponse(
                    status: .badRequest, message: "previous_response_id not found",
                    code: "previous_response_not_found")
            }
            var item: LocalResponseRequest
            switch decodeBody(LocalResponseRequest.self, from: body) {
            case .success(let decoded): item = decoded
            case .failure(let badRequest): return badRequest
            }
            if case .messages(let messages) = item.request.input,
               JSONNestingLimit.refusesToolCallArguments(in: messages) {
                return Self.toolCallArgumentsRefusal()
            }
            // The same opt-out the service's own response store honours.
            if item.request.store == false { inputItems = nil }
            if item.request.reasoning?.parser == nil, let reasoningParserFor,
               let parser = await reasoningParserFor(item.request.model) {
                var reasoning = item.request.reasoning ?? OpenAIResponseReasoningOptions()
                reasoning.parser = parser
                item.request.reasoning = reasoning
            }
            let responseService = serviceForTemplateControls(item.templateControls)
            if item.request.stream == true {
                // The engine reports the prompt into this from admission (on a pair's API, acceptance) to the first
                // token.
                let prefillProgress = prefillTicker.map(LocalPrefillProgress.init)
                let frames = try await LocalPrefillProgress.$current.withValue(prefillProgress) {
                    try await responseService.streamResponseFrames(request: item.request)
                }
                guard let inputItems else { return Self.sseResponse(frames, prefillProgress: prefillProgress) }
                return Self.sseResponse(responseConversations.recording(frames, inputItems: inputItems),
                                        prefillProgress: prefillProgress)
            }
            let response = try await responseService.createResponse(request: item.request)
            if let inputItems {
                responseConversations.record(responseID: response.id, output: response.output, inputItems: inputItems)
            }
            return try Self.jsonResponse(response)
        }

        if isBatch {
            let requests: [LocalChatRequest]
            switch decodeBody([LocalChatRequest].self, from: buffer) {
            case .success(let decoded): requests = decoded
            case .failure(let badRequest): return badRequest
            }
            // The decoded count is the authority; the scan above refuses
            // first without decoding.
            guard requests.count <= localInferenceMaxBatchRequests else { return Self.batchTooLargeRefusal() }
            if requests.contains(where: { JSONNestingLimit.refusesToolCallArguments(in: $0.request.messages) }) {
                return Self.toolCallArgumentsRefusal()
            }
            // Mirror of the upstream batch handler: sequential
            // createChatCompletion calls, one JSON array response.
            var responses: [OpenAIChatCompletionResponse] = []
            responses.reserveCapacity(requests.count)
            for var item in requests {
                await resolveReasoningParser(&item)
                responses.append(
                    try await serviceForTemplateControls(item.templateControls)
                        .createChatCompletion(request: item.request))
            }
            return try Self.jsonResponse(responses)
        }

        var item: LocalChatRequest
        switch decodeBody(LocalChatRequest.self, from: buffer) {
        case .success(let decoded): item = decoded
        case .failure(let badRequest):
            // Both local APIs normalize what the coordinator path normalizes (a
            // scalar `stop`, the `developer` role, content-less messages,
            // hosted tools) and retries, as `ProviderLoop.decodeOpenAIRequest`
            // does; the original error stands when that cannot help.
            guard let repaired = try? InboundChatNormalization.normalize(Data(buffer: buffer)),
                  case .success(let decoded) = decodeBody(LocalChatRequest.self, from: ByteBuffer(data: repaired))
            else { return badRequest }
            item = decoded
        }
        guard !JSONNestingLimit.refusesToolCallArguments(in: item.request.messages) else {
            return Self.toolCallArgumentsRefusal()
        }
        trace?.profile.mark(.parsed)
        if let refusal = RequestValidation.refusal(for: item.request) {
            return Self.validationRefusal(refusal)
        }
        let raw = Data(buffer: buffer), channel = EngineV2LogprobsChannel()
        item.templateControls = item.templateControls.capturingLocalTemplateJSON(from: raw)
        // Optional unpublished-owner hook is reached only after outer auth,
        // body-limit collection and ordinary request decoding. Exact raw bytes
        // retain controls that the upstream request type deliberately omits.
        // Its owner splits its own reasoning channel and refuses a request
        // parser, so the inferred parser applies only to the generic service
        // (the coordinator path likewise sets none for a Super owner).
        // A raw-body owner returns logprobs on its own channel, spliced here;
        // any other request that asks for them gets the request-owned
        // plumbing (`serviceForLogprobs`), whose entries the service encodes
        // in stream order. The generic service ignores them.
        let requestService: MLXOpenAIService
        let logprobs: EngineV2LogprobsChannel?
        if let rawService = serviceForRawChat?(raw, item.request, channel) {
            requestService = rawService
            logprobs =
                (item.templateControls.logprobsRequested
                    && ProviderLoop.extractLogprobsSpec(from: raw) != nil)
                ? channel : nil
        } else if item.templateControls.logprobsRequested, let serviceForLogprobs,
            let spec = ProviderLoop.extractLogprobsSpec(from: raw)
        {
            await resolveReasoningParser(&item)
            let plumbing = EngineV2LogprobsPlumbing(topLogprobs: spec.topLogprobs)
            requestService = serviceForLogprobs(item.templateControls, plumbing)
            logprobs = nil
        } else {
            await resolveReasoningParser(&item)
            requestService = serviceForTemplateControls(item.templateControls)
            logprobs = nil
        }
        let countTokens = await reasoningTokenCounter?(item.request.model)
        // The reasoning the scheduler withholds (`reasoning.exclude`) is
        // recorded here and counted in the usage with the reasoning it sent.
        let usage = EngineV2RequestUsageSignal()
        // Same service entry points as the upstream handler; pre-stream
        // throws (unknown model, admission refusal) travel to
        // `CORSResponder`'s status mapping unchanged.
        if item.request.stream == true {
            // The engine reports the prompt into this from admission (on a pair's API, acceptance) to the first token.
            let prefillProgress = prefillTicker.map(LocalPrefillProgress.init)
            if let distributedResponses {
                let response = try distributedResponses.begin()
                do {
                    guard let channel = LocalHTTPConnectionScope.current else {
                        throw MultiModelBatchSchedulerEngineError.requestRejected("Missing local connection observation")
                    }
                    // A full close is definitive. Input half-close alone is
                    // allowed; the serialized SSE writer probes for write loss.
                    channel.closeFuture.whenComplete { [weak response] _ in
                        guard let response else { return }
                        // Delivery is impossible after a full close. This ends
                        // only the HTTP hold; engine/lease retirement stays held.
                        response.disconnect(); response.finish()
                    }
                    if !channel.isActive { response.disconnect(); response.finish(); throw CancellationError() }
                    let frames = try await DistributedHTTPResponseScope.$current.withValue(response) {
                        try await LocalPrefillProgress.$current.withValue(prefillProgress) {
                            try await EngineV2RequestUsageSignal.$localRequest.withValue(usage) {
                                try await requestService.streamChatCompletionFrames(
                                    request: item.request, frameGenerationErrors: true)
                            }
                        }
                    }
                    return DistributedHTTPEventStream.response(
                        Self.decorating(frames, countTokens: countTokens, usage: usage), control: response,
                        prefillProgress: prefillProgress)
                } catch {
                    response.disconnect(); response.finish(); throw error
                }
            }
            // A raw-body owner's side-channel logprobs are spliced as the stream is read, so its head doesn't wait
            // for engine admission (`LocalHeadHold`).
            let frames = try await LocalTTFTTrace.$current.withValue(trace) {
                try await LocalHeadHold.$enabled.withValue(logprobs == nil) {
                    try await LocalPrefillProgress.$current.withValue(prefillProgress) {
                        try await EngineV2RequestUsageSignal.$localRequest.withValue(usage) {
                            try await requestService.streamChatCompletionFrames(
                                request: item.request, frameGenerationErrors: true)
                        }
                    }
                }
            }
            // A raw-body owner's entries are spliced as the coordinator relay
            // splices them; every other response takes the usage decoration,
            // as the collected path below does.
            if let logprobs {
                return Self.sseResponse(Self.splicingLogprobs(frames, from: logprobs), prefillProgress: prefillProgress,
                                        trace: trace)
            }
            return Self.sseResponse(Self.decorating(frames, countTokens: countTokens, usage: usage),
                                    prefillProgress: prefillProgress, trace: trace)
        }
        // SDK-L1 is Qwen4-35B-A3B's: any other model keeps every captured entry (`collectedLogprobsAsStreamedFor`).
        let asStreamed = await collectedLogprobsAsStreamedFor?(item.request.model) ?? false
        let completion = try await CollectedLogprobs.$override.withValue(asStreamed ? nil : false) {
            try await EngineV2RequestUsageSignal.$localRequest.withValue(usage) {
                try await requestService.createChatCompletion(request: item.request)
            }
        }
        if let logprobs { return try Self.jsonResponse(completion, logprobs: logprobs.drain()) }
        return try Self.jsonResponse(completion, countTokens: countTokens, usage: usage)
    }

    /// Usage decoration preserves the canonical service's event-bound logprobs.
    /// Every usage block carries `completion_tokens_details.reasoning_tokens`
    /// (F23): the reasoning sent and the reasoning withheld (`usage`), counted
    /// in model tokens, 0 when there was none; absent only when there was
    /// reasoning and no counter.
    static func decorating(_ frames: AsyncThrowingStream<String, Error>,
                           countTokens: (@Sendable (String) -> Int)?,
                           usage signal: EngineV2RequestUsageSignal? = nil) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var reasoning = ""
                do {
                    for try await frame in frames {
                        var frame = frame
                        if let parsed = ProviderLoop.parseStreamChunk(frame) {
                            reasoning += parsed.reasoningDelta ?? ""
                            if let usage = parsed.usage {
                                if let count = reasoningTokens(reasoning, withheldIn: signal, countTokens: countTokens) {
                                    frame = ProviderLoop.injectReasoningTokens(into: frame,
                                        reasoningTokens: min(count, max(0, usage.completionTokens)))
                                }
                                if let hits = signal?.prefixCacheHitTokens, hits > 0 {
                                    frame = ProviderLoop.injectCachedTokens(into: frame,
                                        cachedTokens: min(hits, max(0, usage.promptTokens)))
                                }
                            }
                        }
                        continuation.yield(frame)
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A collected completion with every token's logprobs on its choice and
    /// its reasoning tokens in the usage.
    static func jsonResponse(_ completion: OpenAIChatCompletionResponse,
                             countTokens: (@Sendable (String) -> Int)?,
                             usage signal: EngineV2RequestUsageSignal? = nil) throws -> Response {
        guard let bytes = try decoratedJSON(completion, countTokens: countTokens, usage: signal) else {
            return try jsonResponse(completion)
        }
        return Response(status: .ok, headers: [.contentType: "application/json"],
                        body: .init(byteBuffer: ByteBuffer(bytes: bytes)))
    }

    static func decoratedJSON(_ completion: OpenAIChatCompletionResponse,
                              countTokens: (@Sendable (String) -> Int)?,
                              usage signal: EngineV2RequestUsageSignal? = nil) throws -> Data? {
        let data = try JSONEncoder.openAIServer.encode(completion)
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]], !choices.isEmpty else { return nil }
        let reasoning = completion.choices.first?.message.reasoningContent ?? ""
        if var usage = object["usage"] as? [String: Any] {
            var modified = false
            if let count = reasoningTokens(reasoning, withheldIn: signal, countTokens: countTokens) {
                var details = usage["completion_tokens_details"] as? [String: Any] ?? [:]
                details["reasoning_tokens"] = min(count, max(0, completion.usage.completionTokens))
                usage["completion_tokens_details"] = details
                modified = true
            }
            if let hits = signal?.prefixCacheHitTokens, hits > 0 {
                let cached = min(hits, max(0, completion.usage.promptTokens))
                if cached > 0 {
                    var details = usage["prompt_tokens_details"] as? [String: Any] ?? [:]
                    details["cached_tokens"] = cached
                    usage["prompt_tokens_details"] = details
                    modified = true
                }
            }
            if modified { object["usage"] = usage }
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    /// The reasoning tokens of a response: `sent` and what `signal` recorded
    /// as withheld, counted together; 0 when both are empty; nil when there
    /// is reasoning but no counter.
    static func reasoningTokens(_ sent: String, withheldIn signal: EngineV2RequestUsageSignal?,
                                countTokens: (@Sendable (String) -> Int)?) -> Int? {
        let generated = ResponseTextBuffer()
        generated.append(sent)
        signal?.appendWithheldReasoning(to: generated)
        if generated.isEmpty { return 0 }
        guard let countTokens else { return nil }
        return countTokens(generated.withText { $0 })
    }

    /// A raw-body owner's frames with its logprob entries spliced into the
    /// content and reasoning chunks that carry their tokens, as the coordinator
    /// relay splices a Super owner's (`ProviderLoop.injectLogprobs`): entries
    /// wait for the next such frame, and those no such frame follows end with
    /// the stream.
    static func splicingLogprobs(_ frames: AsyncThrowingStream<String, Error>,
                                 from channel: EngineV2LogprobsChannel) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var pending: [SSETokenLogprob] = []
                do {
                    for try await frame in frames {
                        pending += channel.drain()
                        _ = EngineV2LogprobsChannel.capPending(&pending)
                        if !pending.isEmpty, let spliced = ProviderLoop.injectLogprobs(
                            into: frame, entries: pending, includingReasoning: true) {
                            pending = []
                            continuation.yield(spliced)
                        } else {
                            continuation.yield(frame)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `response` with a raw-body owner's entries as `choices[0].logprobs.content`.
    /// The owner leaves on the channel exactly the entries its stream would
    /// carry (`NemotronSuperCarriedLogprobs`). The upstream response has no
    /// logprobs field, so the encoded JSON is edited.
    static func jsonResponse(_ response: OpenAIChatCompletionResponse,
                             logprobs entries: [SSETokenLogprob]) throws -> Response {
        guard !entries.isEmpty else { return try jsonResponse(response) }
        let data = try JSONEncoder.openAIServer.encode(response)
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            var choices = object["choices"] as? [[String: Any]], var choice = choices.first
        else { return try jsonResponse(response) }
        choice["logprobs"] = ["content": entries.map(\.jsonObject)]
        choices[0] = choice
        object["choices"] = choices
        let spliced = try JSONSerialization.data(withJSONObject: object,
                                                 options: [.sortedKeys, .withoutEscapingSlashes])
        return Response(status: .ok, headers: [.contentType: "application/json"],
                        body: .init(byteBuffer: ByteBuffer(bytes: spliced)))
    }

    /// This responder sits outside the router that normally maps decode errors
    /// to HTTP 400. Return the same error envelope explicitly to avoid a 500.
    enum DecodeOutcome<T> {
        case success(T)
        case failure(Response)
    }

    private func decodeBody<T: Decodable>(
        _ type: T.Type, from buffer: ByteBuffer
    ) -> DecodeOutcome<T> {
        let decoder = JSONDecoder()
        // Match Hummingbird's default request decoder.
        decoder.dateDecodingStrategy = .iso8601
        do {
            return .success(try decoder.decode(T.self, from: Data(buffer: buffer)))
        } catch let error as DecodingError {
            return .failure(
                CORSResponder<Inner>.openAIErrorResponse(
                    status: .badRequest,
                    message: Self.badRequestMessage(for: error)))
        } catch {
            return .failure(
                CORSResponder<Inner>.openAIErrorResponse(
                    status: .badRequest,
                    message: "request body failed to decode: \(error)"))
        }
    }

    /// Human-readable 400 detail for a JSON decode failure — the same
    /// classification Hummingbird's stock decode produces.
    static func badRequestMessage(for error: DecodingError) -> String {
        switch error {
        case .dataCorrupted(let context):
            return "The given data was not valid input: \(context.debugDescription)"
        case .keyNotFound(let key, _):
            return "Coding key `\(key.stringValue)` not found."
        case .typeMismatch(_, let context):
            return "Type mismatch: \(context.debugDescription)"
        case .valueNotFound(_, let context):
            return "Value not found: \(context.debugDescription)"
        @unknown default:
            return "Request body failed to decode."
        }
    }

    // MARK: - Response framing (byte-for-byte mirrors of the upstream
    // MLXServerApplication private helpers)

    static func jsonResponse<T: Encodable>(
        _ value: T,
        status: HTTPResponse.Status = .ok
    ) throws -> Response {
        let data = try JSONEncoder.openAIServer.encode(value)
        return Response(
            status: status,
            headers: [.contentType: "application/json"],
            body: .init(byteBuffer: ByteBuffer(bytes: data))
        )
    }

    /// `prefillProgress`: the request's prompt progress, said in the same body from its first frame until its first
    /// token (`LocalPrefillProgress.startComments`). Without it the bytes are the upstream helper's; with it the
    /// frames are still written as they come, and the comments go between them from their own timer.
    ///
    /// The frame task and the timer stop when the body's write ends, however it ends: the body finishes its own
    /// stream on the way out. A write that throws (a cancelled task the writer checks, or a closed channel) leaves
    /// the loop without another `next()`, so the stream's own cancellation handler would not run while the
    /// `Response` is still held.
    ///
    /// `trace` (`DARKBLOOM_TTFT_TRACE`): the first frame's hand-off and each write's return are stamped, the buffers
    /// written one by one, and the trace's line logged when the body's write ends. Nil writes as before.
    static func sseResponse(_ frames: AsyncThrowingStream<String, Error>,
                            prefillProgress: LocalPrefillProgress?, trace: LocalTTFTTrace? = nil) -> Response {
        let (body, continuation) = AsyncThrowingStream<ByteBuffer, Error>.makeStream()
        let task = Task {
            do {
                var iterator = frames.makeAsyncIterator()
                if let first = try await iterator.next() {
                    trace?.markFirstFrameHanded()
                    continuation.yield(ByteBuffer(string: first))
                    prefillProgress?.startComments { continuation.yield(ByteBuffer(string: $0)) }
                }
                while let frame = try await iterator.next() {
                    continuation.yield(ByteBuffer(string: frame))
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in
            task.cancel()
            prefillProgress?.end()
        }
        return Response(
            status: .ok,
            headers: [
                .contentType: "text/event-stream; charset=utf-8",
                .cacheControl: "no-cache",
            ],
            body: .init { writer in
                defer { continuation.finish() }
                if let trace {
                    defer { trace.finish() }
                    for try await buffer in body {
                        try await writer.write(buffer)
                        trace.markWrite()
                    }
                } else {
                    try await writer.write(body)
                }
                try await writer.finish(nil)
            }
        )
    }
}
