import CryptoKit
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import MLX
import MLXLMCommon
import MLXNN
import NIOCore
import NIOEmbedded
import Testing
@testable import ProviderCore

// The standalone server delegates routing / decoding / SSE formatting
// to the upstream `MLXLMServer` library. These tests verify the Darkbloom
// policy layer — lazy-load wiring, error mapping, LRU reservation
// accounting, and (v0.7.5 one-engine) the v2 slot construction: the
// supported-set catalog gate, the KV re-slice across slots, the
// engineV2-populated `AcquiredModel` entries, and the 32 MiB chat-route
// body ceiling — plus a smoke test that the upstream router is reachable.

@Test func standaloneServerHealthEndpointUsesUpstreamRouter() async throws {
    let app = standaloneTestServer().makeApplication()

    try await app.test(.router) { client in
        try await client.execute(uri: "/health", method: .get) { response in
            #expect(response.status == .ok)
            let body = String(buffer: response.body)
            #expect(body.contains(#""status":"ok""#))
            // Upstream sets the server name to "mlx-server".
            #expect(body.contains(#""server":"mlx-server""#))
        }
    }
}

@Test func standaloneServerV1HealthAliasIsServed() async throws {
    let app = standaloneTestServer().makeApplication()

    try await app.test(.router) { client in
        try await client.execute(uri: "/v1/health", method: .get) { response in
            #expect(response.status == .ok)
        }
    }
}

@Test func standaloneServerModelsEndpointReturnsAdvertisedCatalog() async throws {
    // P2 #3: `/v1/models` is a discovery endpoint — clients call it
    // before their first request to pick a valid model id. The
    // engine's `availableModels` is wired through the
    // `advertisedModelIds()` closure in `StandaloneServer+HTTP.swift`,
    // so the response reflects the configured catalog regardless of
    // whether any model is currently resident. The pre-MLXLMServer
    // implementation reported the catalog here; the rewrite briefly
    // regressed to "currently-loaded" semantics and this test
    // pins the restored behaviour. (v0.7.5: the fixture must be a
    // CBv2-supported family or the catalog gate drops it — that gate
    // has its own test below.)
    let model = ModelInfo(
        id: "mlx-community/gemma-4-26B-A4B-it-qat-4bit",
        modelType: "gemma4",
        quantization: "4bit",
        sizeBytes: 15_000_000_000,
        estimatedMemoryGb: 16.0
    )
    // Bind the server to a local so its lifetime extends across the
    // `app.test(...)` call — the engine's `availableModels` closure
    // captures `[weak self]` against this actor, so if the StandaloneServer
    // temporary is dropped between `makeApplication()` and the request
    // the closure would return `[]` and we'd be testing the wrong thing.
    let server = standaloneTestServer(models: [model])
    let app = server.makeApplication()

    try await app.test(.router) { client in
        try await client.execute(uri: "/v1/models", method: .get) { response in
            #expect(response.status == .ok)
            let body = String(buffer: response.body)
            #expect(body.contains(#""object":"list""#))
            // P2 #3: the advertised catalog must be returned even
            // though no model is resident at startup.
            #expect(body.contains(#""id":"mlx-community\/gemma-4-26B-A4B-it-qat-4bit""#)
                || body.contains(#""id":"mlx-community/gemma-4-26B-A4B-it-qat-4bit""#),
                "advertised model id must appear in /v1/models response (P2 #3), got: \(body)")
        }
    }
    _ = server // hold the reference until after the request body runs
}

@Test func standaloneServerReportsModelNotFoundForUnknownModel() async throws {
    let token = "dk-local-cors-test"
    let app = StandaloneServer(config: StandaloneServerConfig(authToken: token)).makeApplication()

    try await app.test(.router) { client in
        try await client.execute(
            uri: "/v1/chat/completions",
            method: .post,
            headers: [.contentType: "application/json", .authorization: "Bearer \(token)"],
            body: ByteBuffer(string: #"{"model":"mlx-test","messages":[{"role":"user","content":"hello"}],"stream":false}"#)
        ) { response in
            // P2 #4: the standalone server's lazy loader rejects an
            // unknown model id with
            // `StandaloneServerError.modelNotFound` -> translated to
            // `MultiModelBatchSchedulerEngineError.modelNotLoaded`
            // by `acquireModel`. `CORSResponder` then maps that to
            // 404 via `ProviderLoop.mapInferenceErrorToStatus` and
            // emits an OpenAI-shaped error envelope.
            #expect(response.status == .notFound,
                "unknown model id must surface as 404 (P2 #4), got \(response.status)")
            let body = String(buffer: response.body)
            #expect(body.contains(#""error""#),
                "404 body must be the OpenAI error envelope, got \(body)")
            #expect(!body.contains("mlx-test"),
                "fixed error envelope must not reflect request-derived model ids, got \(body)")
            #expect(body.contains(InferenceFailureCode.modelUnavailable.message),
                "error envelope must use the fixed model-unavailable message, got \(body)")
            #expect(response.headers[.accessControlAllowOrigin] == "*",
                "CORS allow-origin header must be present on authenticated engine-error responses (P2 #7)")
        }
    }
}

// P2 #7: CORS-related coverage for the wrapped responder (authenticated mode).

@Test func standaloneServerOptionsPreflightReturns204WithCORSHeaders() async throws {
    let app = StandaloneServer(config: StandaloneServerConfig(authToken: "dk-local-cors-test")).makeApplication()

    try await app.test(.router) { client in
        try await client.execute(
            uri: "/v1/chat/completions",
            method: .options
        ) { response in
            #expect(response.status == .noContent,
                "OPTIONS preflight must return 204 No Content")
            #expect(response.headers[.accessControlAllowOrigin] == "*")
            #expect(response.headers[.accessControlAllowMethods]?.contains("POST") == true)
            #expect(response.headers[.accessControlAllowHeaders]?.contains("content-type") == true)
        }
    }
}

@Test func standaloneServerSetsCORSHeaderOnNormalResponses() async throws {
    let app = StandaloneServer(config: StandaloneServerConfig(authToken: "dk-local-cors-test")).makeApplication()

    try await app.test(.router) { client in
        try await client.execute(uri: "/health", method: .get) { response in
            #expect(response.status == .ok)
            #expect(response.headers[.accessControlAllowOrigin] == "*",
                "CORS allow-origin must be added on every authenticated response (P2 #7)")
        }
    }
}

@Test func standaloneServerStopAndWaitReleaseResidentBridgeAndSSDResources() async {
    // Give the real listener and shutdown tasks their own executor. Concurrent
    // MLX tests can occupy the parent process until the bind deadline expires.
    await #expect(processExitsWith: .success) {
        try await assertStandaloneStopReleasesResidentResources()
    }
}

private func assertStandaloneStopReleasesResidentResources() async throws {
    let isChildProcess = ExitTest.current != nil
    try #require(isChildProcess)
    let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("standalone-stop-\(UUID().uuidString)", isDirectory: true)
    let dedicatedRoot = parent.appendingPathComponent("kv2", isDirectory: true)
    let modelRoot = dedicatedRoot.appendingPathComponent("aaaaaaaaaaaa", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: parent) }
    try SSDBlockStore.prepareModelRoot(
        dedicatedRoot: dedicatedRoot, modelRoot: modelRoot)

    let cache = SSDPrefixCache(
        config: SSDPrefixCache.Config(
            modelId: "gpt-oss-20b",
            promptContractID: "standalone-test-contract",
            weightHash: "verified-test-hash",
            blockSize: 8,
            adoptionBoundTokens: 0,
            layoutEpoch: "standalone-stop-test",
            root: modelRoot,
            dedicatedRoot: dedicatedRoot,
            ttlSeconds: 900,
            minEffectiveTokens: 8,
            maxStageBytes: 1 << 20,
            maxStageMillis: 1_000,
            nowSeconds: { 10_000 }),
        kekKey: SymmetricKey(size: .bits256),
        kvBudget: nil,
        diskBudget: SSDDiskBudget(),
        diskBudgetBytes: { 1 << 20 })
    let shutdownGate = StandaloneShutdownGate()
    let engine = StandaloneGatedShutdownEngine(gate: shutdownGate)
    let bridge = EngineV2Bridge(
        engine: engine,
        modelId: "gpt-oss-20b",
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        eosTokenIds: [],
        ssdPrefixCache: cache)

    let server = StandaloneServer(config: StandaloneServerConfig(port: 0))
    let weakContainer: StandaloneWeakContainerRef
    do {
        let container = makeStandaloneStubContainer()
        weakContainer = StandaloneWeakContainerRef(container)
        await server.installSlotForTesting(
            modelId: "gpt-oss-20b",
            bridge: bridge,
            container: container,
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            sizing: standaloneSizing(weightsGiB: 1),
            modelType: "gpt_oss")
    }
    #expect(weakContainer.isAlive)
    let cacheClearProbe = StandaloneShutdownCacheClearProbe()
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            clearMemoryCache: {
                cacheClearProbe.record(containerAlive: weakContainer.isAlive)
                MLX.Memory.clearCache()
            },
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))
    try await server.start()
    #expect(await server.waitUntilBound(timeoutSeconds: 10))

    let stopper = Task { await server.stop() }

    // The bridge has entered shutdown, but its engine has not released the
    // barrier. This proves teardown is in flight without relying on a delay.
    await shutdownGate.waitUntilEntered()
    let waiter = Task {
        await server.waitUntilStopped()
        return (
            cacheClosed: cache.isClosed,
            noResidentModels: await server.loadedModelIds().isEmpty
        )
    }
    #expect(!cache.isClosed)
    #expect(engine.shutdownCalls == 0)

    await shutdownGate.release()
    await stopper.value
    let waitResult = await waiter.value
    #expect(engine.shutdownCalls == 1)
    #expect(waitResult.cacheClosed)
    #expect(waitResult.noResidentModels)
    #expect(cache.isClosed)
    #expect(!weakContainer.isAlive)
    #expect(cacheClearProbe.containerAliveness == [false],
        "MLX cache must be cleared once, after the resident model container is released")
}

private actor StandaloneShutdownGate {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private final class StandaloneGatedShutdownEngine: CBv2Engine, @unchecked Sendable {
    private let gate: StandaloneShutdownGate
    private let lock = NSLock()
    private var _shutdownCalls = 0

    init(gate: StandaloneShutdownGate) {
        self.gate = gate
    }

    var shutdownCalls: Int { lock.withLock { _shutdownCalls } }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        continuation.finish()
        return stream
    }

    func cancel(_ id: CBv2RequestID) {}

    func capacity() -> CBv2CapacitySnapshot {
        CBv2CapacitySnapshot(
            activeRequests: 0,
            waitingRequests: 0,
            kvBytesInUse: 0,
            kvBytesCapacity: 0,
            activeTokens: 0)
    }

    func shutdown() async {
        await gate.enterAndWait()
        lock.withLock { _shutdownCalls += 1 }
    }
}

// MARK: - Direct/local mode: bearer-token auth

@Test func standaloneServerEnforcesBearerTokenOnInferenceRoutes() async throws {
    let model = ModelInfo(
        id: "mlx-community/Qwen2.5-7B-4bit",
        modelType: "qwen2",
        quantization: "4bit",
        sizeBytes: 4_000_000_000,
        estimatedMemoryGb: 4.5
    )
    let token = "dk-local-integration-token"
    let server = StandaloneServer(
        config: StandaloneServerConfig(authToken: token),
        models: [model]
    )
    let app = server.makeApplication()

    try await app.test(.router) { client in
        // Health is exempt — liveness probes need no secret.
        try await client.execute(uri: "/health", method: .get) { response in
            #expect(response.status == .ok)
        }
        // /v1/models without a token → 401, with a CORS header so a browser
        // client can still read the error body.
        try await client.execute(uri: "/v1/models", method: .get) { response in
            #expect(response.status == .unauthorized)
            #expect(response.headers[.accessControlAllowOrigin] == "*")
        }
        // Wrong token → 401.
        try await client.execute(
            uri: "/v1/models",
            method: .get,
            headers: [.authorization: "Bearer not-the-token"]
        ) { response in
            #expect(response.status == .unauthorized)
        }
        // Correct token → 200 (advertised catalog).
        try await client.execute(
            uri: "/v1/models",
            method: .get,
            headers: [.authorization: "Bearer \(token)"]
        ) { response in
            #expect(response.status == .ok)
        }
        // OPTIONS preflight stays exempt (CORS).
        try await client.execute(uri: "/v1/chat/completions", method: .options) { response in
            #expect(response.status == .noContent)
        }
    }
}

@Test func standaloneServerWithoutTokenStaysOpen() async throws {
    // Backward-compat / explicit --no-auth: nil token => no enforcement.
    let model = ModelInfo(id: "m", quantization: "4bit", sizeBytes: 1, estimatedMemoryGb: 1)
    let server = standaloneTestServer(models: [model])
    let app = server.makeApplication()
    try await app.test(.router) { client in
        try await client.execute(uri: "/v1/models", method: .get) { response in
            #expect(response.status == .ok)
        }
    }
}

// MARK: - CORSResponder: VLM media-error mapping (local HTTP path)

/// Inner responder stub that always throws a fixed error, so we can drive
/// `CORSResponder.respond` directly and assert how it renders that error —
/// without standing up the whole engine/model stack.
private struct ThrowingResponder<E: Error>: HTTPResponder {
    typealias Context = BasicRequestContext
    let error: E
    func respond(to request: Request, context: Context) async throws -> Response {
        throw error
    }
}

@Test func corsResponderMapsVLMMediaErrorTo400OnLocalPath() async throws {
    // Regression: the coordinator WebSocket path maps MediaIngest.MediaError
    // to a 400 (ProviderLoop.mapInferenceErrorToStatus), but the local HTTP path's
    // CORSResponder previously caught only MultiModelBatchSchedulerEngineError /
    // MLXOpenAIServiceError, so a MediaError from the VLM media-cap escaped as the
    // framework's generic 500. CORSResponder now catches it too. Drive the
    // responder directly with a stub that throws the oversize-media error.
    let mediaErr = MediaIngest.MediaError.mediaTooLarge(
        "image is 1600000000 px; per-image cap is 100000000 px")
    let responder = CORSResponder(inner: ThrowingResponder(error: mediaErr))

    let request = Request(
        head: .init(method: .post, scheme: "http", authority: "localhost", path: "/v1/chat/completions"),
        body: .init(buffer: ByteBuffer()))
    let context = BasicRequestContext(
        source: ApplicationRequestContextSource(
            channel: EmbeddedChannel(),
            logger: Logger(label: #function)))

    let response = try await responder.respond(to: request, context: context)

    #expect(response.status == .badRequest,
        "oversized inline media on the local path must map to 400, not a generic 500")
    #expect(response.headers[.accessControlAllowOrigin] == "*",
        "CORS allow-origin must be set on the rendered error response")
}

private final class CollectedResponseBody: ResponseBodyWriter, @unchecked Sendable {
    var bytes = ByteBuffer()
    func write(_ buffer: ByteBuffer) async throws {
        var buffer = buffer
        bytes.writeBuffer(&buffer)
    }
    func finish(_ trailingHeaders: HTTPFields?) async throws {}
}

@Test func corsResponderKeepsGLMPolicyRefusalsClosedAndContentFree() async throws {
    let context = BasicRequestContext(
        source: ApplicationRequestContextSource(
            channel: EmbeddedChannel(), logger: Logger(label: #function)))
    func render(_ error: MultiModelBatchSchedulerEngineError) async throws -> (HTTPResponse.Status, [String: Any]) {
        let request = Request(
            head: .init(method: .post, scheme: "http", authority: "localhost", path: "/v1/chat/completions"),
            body: .init(buffer: ByteBuffer()))
        let response = try await CORSResponder(inner: ThrowingResponder(error: error))
            .respond(to: request, context: context)
        let body = CollectedResponseBody()
        try await response.body.write(body)
        let envelope = try #require(
            JSONSerialization.jsonObject(with: Data(String(buffer: body.bytes).utf8)) as? [String: Any])
        return (response.status, try #require(envelope["error"] as? [String: Any]))
    }
    let (status, refusal) = try await render(.invalidToolPayload("GLM5: caller-detail"))
    #expect(status == .badRequest)
    #expect(refusal["message"] as? String == InferenceFailureCode.invalidRequest.message)
    #expect(refusal["type"] as? String == "invalid_request_error")
    #expect(refusal["code"] == nil)
}

@Test func corsResponderNamesAToolSchemaTheTemplateCannotRender() async throws {
    let context = BasicRequestContext(
        source: ApplicationRequestContextSource(
            channel: EmbeddedChannel(), logger: Logger(label: #function)))
    let request = Request(
        head: .init(method: .post, scheme: "http", authority: "localhost", path: "/v1/chat/completions"),
        body: .init(buffer: ByteBuffer()))
    let response = try await CORSResponder(inner: ThrowingResponder(error: Gemma4UnsupportedToolSchema()))
        .respond(to: request, context: context)
    let body = CollectedResponseBody()
    try await response.body.write(body)
    let envelope = try #require(
        JSONSerialization.jsonObject(with: Data(String(buffer: body.bytes).utf8)) as? [String: Any])
    let refusal = try #require(envelope["error"] as? [String: Any])
    #expect(response.status == .unprocessableContent)
    #expect(refusal["type"] as? String == "invalid_request_error")
    #expect(refusal["code"] as? String == "tool_schema_unsupported")
    #expect(refusal["param"] as? String == "tools")
    #expect((refusal["message"] as? String)?.hasPrefix("Tool schema not supported") == true)
}

private func standaloneTestServer(models: [ModelInfo] = []) -> StandaloneServer {
    StandaloneServer(
        models: models
    )
}

// MARK: - v0.7.5 one-engine: supported-set catalog gate (fail loud)

@Test func standaloneServerDropsModelsWithoutCBv2AdapterFromCatalog() async throws {
    // A qwen2 checkpoint has no CBv2 adapter: it must be dropped from the
    // served catalog at construction (WARN'd server-side; the CLI
    // additionally prints a per-model error and refuses to start when
    // nothing remains). A request for the dropped id then gets a clear
    // 404 — never a silent legacy serve (there is no legacy engine).
    let unsupported = ModelInfo(
        id: "mlx-community/Qwen2.5-7B-4bit",
        modelType: "qwen2",
        quantization: "4bit",
        sizeBytes: 4_000_000_000,
        estimatedMemoryGb: 4.5
    )
    let supported = ModelInfo(
        id: "gemma-4-26b-qat-4bit",
        modelType: "gemma4",
        quantization: "4bit",
        sizeBytes: 15_000_000_000,
        estimatedMemoryGb: 16.0
    )
    let server = StandaloneServer(models: [unsupported, supported])
    #expect(await server.advertisedModelIds() == ["gemma-4-26b-qat-4bit"])

    // setModels applies the same filter (rescan path).
    await server.setModels([unsupported])
    #expect(await server.advertisedModelIds() == [])

    // Request-time: the dropped id surfaces as a clear 404 envelope.
    await server.setModels([unsupported, supported])
    let app = server.makeApplication()
    try await app.test(.router) { client in
        try await client.execute(
            uri: "/v1/chat/completions",
            method: .post,
            headers: [.contentType: "application/json"],
            body: ByteBuffer(string: #"{"model":"mlx-community/Qwen2.5-7B-4bit","messages":[{"role":"user","content":"hi"}],"stream":false}"#)
        ) { response in
            #expect(response.status == .notFound,
                "a model without a CBv2 adapter must 404, got \(response.status)")
            let body = String(buffer: response.body)
            #expect(body.contains(#""error""#))
        }
    }
    _ = server
}

// MARK: - v0.7.5 one-engine: 32 MiB chat-route body ceiling

@Test func localChatBatchRecoversQwenTemplateControlsPerItem() throws {
    let body = Data(#"""
    [
        {"model":"qwen","messages":[],"reasoning_effort":" high ","enable_thinking":false,"preserve_thinking":true},
        {"model":"qwen","messages":[],"reasoning_effort":3,"chat_template_kwargs":{"enable_thinking":true},"preserve_thinking":false}
    ]
    """#.utf8)

    let controls = try JSONDecoder().decode([LocalChatRequest].self, from: body)
        .map(\.templateControls)
    #expect(controls.count == 2)
    #expect(controls[0].reasoningEffort == "high")
    #expect(controls[0].enableThinking == false)
    #expect(controls[0].preserveThinking == true)
    #expect(controls[1].reasoningEffort == nil)
    #expect(controls[1].enableThinking == true)
    #expect(controls[1].preserveThinking == false)
}

@Test func standaloneServerAcceptsChatBodiesPastTheOldTwoMiBLimit() async throws {
    // Regression for the known 413 backlog item: the upstream router's
    // BasicRequestContext pins Hummingbird's 2 MiB decode default, which
    // 413'd inline media at ~1.5 MB of source bytes. The chat routes are
    // now served by LocalChatUploadResponder with a 32 MiB ceiling: a
    // 3 MiB request must get PAST the body limit and reach the engine —
    // observable as the engine's 404 for an unknown model id, not a 413.
    let app = standaloneTestServer().makeApplication()
    let padding = String(repeating: "a", count: 3 * 1024 * 1024)
    let body = #"{"model":"mlx-test","messages":[{"role":"user","content":""# + padding
        + #""}],"stream":false}"#

    try await app.test(.router) { client in
        try await client.execute(
            uri: "/v1/chat/completions",
            method: .post,
            headers: [.contentType: "application/json"],
            body: ByteBuffer(string: body)
        ) { response in
            #expect(response.status == .notFound,
                "a 3 MiB chat body must clear the raised upload ceiling and reach the engine (404 unknown model), got \(response.status)")
        }
        // The streaming variant takes the SSE branch of the interception
        // responder; its pre-stream throw must surface identically.
        let streamingBody = body.replacingOccurrences(
            of: #""stream":false"#, with: #""stream":true"#)
        try await client.execute(
            uri: "/v1/chat/completions",
            method: .post,
            headers: [.contentType: "application/json"],
            body: ByteBuffer(string: streamingBody)
        ) { response in
            #expect(response.status == .notFound)
        }
    }
}

@Test func standaloneServerRejectsChatBodiesOverThirtyTwoMiB() async throws {
    let app = standaloneTestServer().makeApplication()
    // One byte over the ceiling: collected under the 32 MiB limit → 413
    // with an OpenAI-shaped envelope naming the real limit.
    let oversized = ByteBuffer(repeating: UInt8(ascii: "x"),
                               count: localInferenceMaxUploadBytes + 1)

    try await app.test(.router) { client in
        try await client.execute(
            uri: "/v1/chat/completions",
            method: .post,
            headers: [.contentType: "application/json"],
            body: oversized
        ) { response in
            #expect(response.status == .contentTooLarge,
                "a body over 32 MiB must 413, got \(response.status)")
            let body = String(buffer: response.body)
            #expect(body.contains(#""error""#))
            #expect(body.contains("32 MiB"))
        }
    }
}

@Test func standaloneMalformedChatBodyStillMapsTo400() async throws {
    // Regression (independent review P2): the interception responder
    // decodes the body itself, and a raw DecodingError would escape the
    // CORS/error layers as a body-less 500 — the stock Hummingbird decode
    // converts every DecodingError into a 400. Pin the 400.
    let app = standaloneTestServer().makeApplication()
    try await app.test(.router) { client in
        // Type mismatch: "model" must be a string.
        try await client.execute(
            uri: "/v1/chat/completions",
            method: .post,
            headers: [.contentType: "application/json"],
            body: ByteBuffer(string: #"{"model":42,"messages":[]}"#)
        ) { response in
            #expect(response.status == .badRequest,
                "malformed chat JSON must map to 400 like the stock decode path, got \(response.status)")
        }
        // Truncated / non-JSON body.
        try await client.execute(
            uri: "/v1/chat/completions",
            method: .post,
            headers: [.contentType: "application/json"],
            body: ByteBuffer(string: #"{"model":"m","mess"#)
        ) { response in
            #expect(response.status == .badRequest)
        }
    }
}

@Test func standaloneBatchChatRouteGetsTheRaisedCeilingToo() async throws {
    // The batch route decodes [OpenAIChatCompletionRequest] — the same
    // media-capable payload type — so it rides the same 32 MiB ceiling.
    let app = standaloneTestServer().makeApplication()
    let padding = String(repeating: "b", count: 3 * 1024 * 1024)
    let body = #"[{"model":"mlx-test","messages":[{"role":"user","content":""# + padding
        + #""}],"stream":false}]"#
    try await app.test(.router) { client in
        try await client.execute(
            uri: "/v1/chat/completions/batch",
            method: .post,
            headers: [.contentType: "application/json"],
            body: ByteBuffer(string: body)
        ) { response in
            // Past the old 2 MiB limit and into the engine: the unknown
            // model id 404s (a 413 would mean the ceiling never applied).
            #expect(response.status == .notFound,
                "a 3 MiB batch body must clear the raised ceiling, got \(response.status)")
        }
    }
}

@Test func standaloneNonChatRoutesKeepTheUpstreamDecodePath() async throws {
    // The interception is scoped to the chat-completions POSTs; other
    // routes still decode inside the upstream router (2 MiB default).
    // /tokenize with a small body proves the pass-through still routes.
    let app = standaloneTestServer().makeApplication()
    try await app.test(.router) { client in
        try await client.execute(
            uri: "/tokenize",
            method: .post,
            headers: [.contentType: "application/json"],
            body: ByteBuffer(string: #"{"prompt":"hello"}"#)
        ) { response in
            // No model loaded → the engine's tokenizer resolution fails —
            // what matters here is that the route was SERVED by the
            // upstream router (any mapped engine error, never a 413/route
            // miss).
            #expect(response.status != .notImplemented)
            #expect(response.status != .contentTooLarge)
        }
    }
}

// MARK: - v0.7.5 one-engine: v2 slot construction + KV re-slice

private final class StandaloneStubLanguageModel: Module, LanguageModel {
    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters) throws
        -> PrepareResult {
        .tokens(input.text)
    }
    func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
}

private struct StandaloneStubProcessorError: Error {}

private struct StandaloneStubProcessor: UserInputProcessor {
    func prepare(input: UserInput) async throws -> LMInput {
        throw StandaloneStubProcessorError()
    }
}

private func makeStandaloneStubContainer() -> ModelContainer {
    ModelContainer(
        context: ModelContext(
            configuration: ModelConfiguration(id: "test/standalone-stub-model"),
            model: StandaloneStubLanguageModel(),
            processor: StandaloneStubProcessor(),
            tokenizer: StubBridgeTokenizer()
        ))
}

private let standaloneGiB: UInt64 = 1024 * 1024 * 1024
private let standalonePhysicalBytes: UInt64 = 64 * standaloneGiB

private func standaloneSizing(
    weightsGiB: UInt64, kvRate: Int = 20_480, maxContext: Int = 131_072
) -> SlotSizingSnapshot {
    SlotSizingSnapshot(
        weightsBytes: Int(weightsGiB * standaloneGiB),
        fp16KVBytesPerToken: kvRate,
        maxContextLength: maxContext,
        defaultMaxTokens: StandaloneServer.slotDefaultMaxTokens)
}

/// Thread-safe recorder of the grants the scripted engine builder saw.
private final class StandaloneGrantRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _entries: [(modelId: String, grant: Int, engine: InertStubEngine)] = []
    var entries: [(modelId: String, grant: Int, engine: InertStubEngine)] {
        lock.withLock { _entries }
    }
    func record(modelId: String, grant: Int, engine: InertStubEngine) {
        lock.withLock { _entries.append((modelId, grant, engine)) }
    }
}

private struct StandalonePendingLoadObservation: Error {
    let reservedBytes: UInt64
}

private final class StandaloneHashRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String?] = []
    func record(_ value: String?) { lock.withLock { values.append(value) } }
    var snapshot: [String?] { lock.withLock { values } }
}

private func makeStandaloneFakeHFSnapshot(modelId: String) throws -> URL {
    let cacheDir = ModelScanner.defaultCacheDirectory()
        ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    let modelDir = cacheDir.appendingPathComponent(
        "models--\(modelId.replacingOccurrences(of: "/", with: "--"))", isDirectory: true)
    let snapshot = modelDir
        .appendingPathComponent("snapshots", isDirectory: true)
        .appendingPathComponent("main", isDirectory: true)
    try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: snapshot.appendingPathComponent("config.json"))
    return modelDir
}

@Test func standalonePendingLoadReservesWeightsBeforeAwaitingContainer() async throws {
    let modelId = "darkbloom-tests/standalone-pending-\(UUID().uuidString.prefix(8))"
    let fakeDir = try makeStandaloneFakeHFSnapshot(modelId: modelId)
    defer { try? FileManager.default.removeItem(at: fakeDir) }

    let estimatedMemoryGb = 0.25
    let expectedBytes = UInt64(estimatedMemoryGb * 1_073_741_824)
        + UnifiedMemoryCap.minimumLoadKVBytes
    // This checks reservation lifetime, not the host's ability to load a model.
    // Use the scripted machine so the pre-load observation is reached on small runners.
    let server = StandaloneServer(
        models: [
            ModelInfo(
                id: modelId,
                modelType: "gemma4",
                quantization: "4bit",
                sizeBytes: 1,
                estimatedMemoryGb: estimatedMemoryGb)
        ],
        kvBudgetForTesting: ScriptedProviderMemory.budget(modelIDs: [modelId]))
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            beforeWeightLoad: { _ in
                throw StandalonePendingLoadObservation(
                    reservedBytes: await server.debugOutstandingKVReservationBytes())
            },
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))

    do {
        try await server.ensureModelLoaded(modelId)
        Issue.record("expected the pre-weight-load observation to stop the fake load")
    } catch let observation as StandalonePendingLoadObservation {
        #expect(observation.reservedBytes == expectedBytes)
    }
    #expect(await server.debugOutstandingKVReservationBytes() == 0)
}

@Test func standaloneAcquireReturnsV2Entry() async throws {
    let server = standaloneTestServer(models: [
        ModelInfo(
            id: "gemma-4-26b-qat-4bit", modelType: "gemma4", quantization: "4bit",
            sizeBytes: 1, estimatedMemoryGb: 1)
    ])
    let recorder = StandaloneGrantRecorder()
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            makeEngine: { modelId, grant in
                let engine = InertStubEngine(kvBytesCapacity: grant)
                recorder.record(modelId: modelId, grant: grant, engine: engine)
                return engine
            }))

    let bridge = try await server.buildSlotForTesting(
        modelId: "gemma-4-26b-qat-4bit",
        modelType: "gemma4",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: standaloneSizing(weightsGiB: 15))

    // acquireModel returns the v2-shaped entry: bridge populated (the
    // legacy scheduler is gone from the AcquiredModel type entirely —
    // the bridge is the only serving engine).
    let acquired = try await server.acquireModel("gemma-4-26b-qat-4bit")
    #expect(acquired.engineV2Bridge === bridge)
    #expect(acquired.modelType == "gemma4")
    #expect(acquired.visionGate != nil)
    #expect(await server.debugSlotReservationCount(modelId: "gemma-4-26b-qat-4bit") == 1)
    await acquired.releaseToken.fire()
    #expect(await server.debugSlotReservationCount(modelId: "gemma-4-26b-qat-4bit") == 0)

    // A single-model box got the FULL fleet budget (never a static split).
    let expected = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes,
        residentWeightBytes: UInt64(standaloneSizing(weightsGiB: 15).weightsBytes),
        configReserveBytes: 0)
    #expect(recorder.entries.map(\.grant) == [Int(expected)])
}

@Test func standaloneFactoryReceivesVerifiedCacheWeightHash() async throws {
    let server = standaloneTestServer()
    let hashes = StandaloneHashRecorder()
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            onCacheEligibleWeightHash: hashes.record,
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))

    _ = try await server.buildSlotForTesting(
        modelId: "gpt-oss-20b",
        modelType: "gpt_oss",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: standaloneSizing(weightsGiB: 15),
        cacheEligibleWeightHash: "verified-standalone-hash")

    #expect(hashes.snapshot == ["verified-standalone-hash"])
    #expect(SSDPrefixCacheFactory.verifiedWeightHash(hashes.snapshot[0]) != nil)
}

@Test func standaloneFactoryRetainsArtifactIdentityWithoutEnablingCacheReuse() async throws {
    let server = standaloneTestServer()
    let artifacts = StandaloneHashRecorder()
    let cacheHashes = StandaloneHashRecorder()
    let verifiedArtifact = String(repeating: "a", count: 64)
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            onModelArtifactSHA256: artifacts.record,
            onCacheEligibleWeightHash: cacheHashes.record,
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))

    let bridge = try await server.buildSlotForTesting(
        modelId: "outside-ssd-cohort", modelType: "test",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: standaloneSizing(weightsGiB: 15),
        modelArtifactSHA256: verifiedArtifact,
        cacheEligibleWeightHash: nil)

    #expect(artifacts.snapshot == [verifiedArtifact])
    #expect(cacheHashes.snapshot == [nil])
    #expect(await server.slots["outside-ssd-cohort"]?.modelArtifactSHA256 == verifiedArtifact)
    #expect(await server.slots["outside-ssd-cohort"]?.cacheEligibleWeightHash == nil)
    await bridge.shutdown()
}

@Test func standaloneSecondLoadReslicesAndEvictionRegrows() async throws {
    let server = standaloneTestServer()
    let recorder = StandaloneGrantRecorder()
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            makeEngine: { modelId, grant in
                let engine = InertStubEngine(kvBytesCapacity: grant)
                recorder.record(modelId: modelId, grant: grant, engine: engine)
                return engine
            }))

    // Slot A alone: full budget.
    let sizingA = standaloneSizing(weightsGiB: 15, kvRate: 20_480)
    _ = try await server.buildSlotForTesting(
        modelId: "gemma-4-26b-qat-4bit", modelType: "gemma4",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: sizingA)
    let grantA0 = try #require(await server.debugEngineKVGrant(modelId: "gemma-4-26b-qat-4bit"))

    // Slot B loads: A shrinks to its fair share, Σ ≤ the fleet budget,
    // exactly the shared pure policy's targets.
    let sizingB = standaloneSizing(weightsGiB: 12, kvRate: 24_576)
    _ = try await server.buildSlotForTesting(
        modelId: "gpt-oss-20b", modelType: "gpt_oss",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: sizingB)

    // Standalone carves the per-model reserve of its serving set (resident
    // slots here): gemma is unmeasured (default), gpt-oss measured (lower).
    let fleetBudget = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes,
        residentWeightBytes: UInt64(sizingA.weightsBytes + sizingB.weightsBytes),
        activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(
            modelIDs: ["gemma-4-26b-qat-4bit", "gpt-oss-20b"]),
        configReserveBytes: 0)
    let targets = EngineV2KVSizing.resliceGrants(
        existing: [
            .init(
                modelId: "gemma-4-26b-qat-4bit",
                fp16KVBytesPerToken: sizingA.fp16KVBytesPerToken,
                maxContextLength: sizingA.maxContextLength)
        ],
        newcomer: .init(
            modelId: "gpt-oss-20b",
            fp16KVBytesPerToken: sizingB.fp16KVBytesPerToken,
            maxContextLength: sizingB.maxContextLength),
        fleetKVBudgetBytes: fleetBudget)
    let grantA1 = try #require(await server.debugEngineKVGrant(modelId: "gemma-4-26b-qat-4bit"))
    let grantB = try #require(await server.debugEngineKVGrant(modelId: "gpt-oss-20b"))
    #expect(grantA1 == targets["gemma-4-26b-qat-4bit"])
    #expect(grantB == targets["gpt-oss-20b"])
    #expect(grantA1 < grantA0)
    #expect(UInt64(grantA1 + grantB) <= fleetBudget)

    // Evict the LRU idle slot (A — loaded first): B regrows to the FULL
    // budget under its own weights, and A's engine was drained.
    let evicted = await server.evictLRUIdleSlotForTesting()
    #expect(evicted)
    #expect(await server.debugEngineKVGrant(modelId: "gemma-4-26b-qat-4bit") == nil)
    #expect(recorder.entries[0].engine.shutdownCalls == 1)
    // The lone survivor's regrow carves ITS floor (measured gpt-oss), not
    // the evicted gemma's default — the relax is the whole point.
    let fullB = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes,
        residentWeightBytes: UInt64(sizingB.weightsBytes),
        activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(
            modelIDs: ["gpt-oss-20b"]),
        configReserveBytes: 0)
    #expect(await server.debugEngineKVGrant(modelId: "gpt-oss-20b") == Int(fullB))
}

@Test func standaloneEngineV2MaxConcurrentReachesTheBridge() async throws {
    // §1.9: engine_v2_max_concurrent (+ per-model override) must govern
    // standalone engines exactly as it does ProviderLoop ones — clamped
    // to [1, 8] and visible on the bridge's capacity snapshot.
    let server = StandaloneServer(
        config: StandaloneServerConfig(
            engineV2MaxConcurrent: 6,
            engineV2MaxConcurrentByModel: ["gpt-oss-20b": 2]))
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))

    let gptoss = try await server.buildSlotForTesting(
        modelId: "gpt-oss-20b", modelType: "gpt_oss",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: standaloneSizing(weightsGiB: 12, kvRate: 24_576))
    #expect(await gptoss.backendSlotCapacity().maxConcurrency == 2,
        "per-model engine_v2_max_concurrent_by_model override must win")

    let gemma = try await server.buildSlotForTesting(
        modelId: "gemma-4-26b-qat-4bit", modelType: "gemma4",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: standaloneSizing(weightsGiB: 15))
    #expect(await gemma.backendSlotCapacity().maxConcurrency == 6,
        "the box-wide engine_v2_max_concurrent must cover everything else")
}

@Test func standaloneConstructionFailureRestoresGrantsAndMapsTo503Shape() async throws {
    struct BuildFailure: Error {}
    let server = standaloneTestServer()
    let recorder = StandaloneGrantRecorder()
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            makeEngine: { modelId, grant in
                let engine = InertStubEngine(kvBytesCapacity: grant)
                recorder.record(modelId: modelId, grant: grant, engine: engine)
                return engine
            }))
    let sizingA = standaloneSizing(weightsGiB: 15)
    _ = try await server.buildSlotForTesting(
        modelId: "gemma-4-26b-qat-4bit", modelType: "gemma4",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: sizingA)
    let grantA0 = try #require(await server.debugEngineKVGrant(modelId: "gemma-4-26b-qat-4bit"))

    // B's engine construction fails: A must be restored to its EXACT
    // prior grant (shrink → restore trail on the engine).
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            makeEngine: { _, _ in throw BuildFailure() }))
    await #expect(throws: BuildFailure.self) {
        _ = try await server.buildSlotForTesting(
            modelId: "gpt-oss-20b", modelType: "gpt_oss",
            container: makeStandaloneStubContainer(),
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            sizing: standaloneSizing(weightsGiB: 12, kvRate: 24_576))
    }
    #expect(await server.debugEngineKVGrant(modelId: "gemma-4-26b-qat-4bit") == grantA0)
    let updates = recorder.entries[0].engine.capacityUpdates
    #expect(updates.count == 2)
    #expect((updates.first ?? 0) < grantA0)
    #expect(updates.last == grantA0)
    #expect(await server.debugEngineKVGrant(modelId: "gpt-oss-20b") == nil)
}

/// Lock-guarded weak holder so @Sendable probes can ask "is B's container
/// still alive?" at grant-update time.
private final class StandaloneWeakContainerRef: @unchecked Sendable {
    private let lock = NSLock()
    private weak var _value: AnyObject?
    init(_ value: AnyObject) { self._value = value }
    var isAlive: Bool { lock.withLock { _value != nil } }
}

private final class StandaloneShutdownCacheClearProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _containerAliveness: [Bool] = []
    func record(containerAlive: Bool) {
        lock.withLock { _containerAliveness.append(containerAlive) }
    }
    var containerAliveness: [Bool] { lock.withLock { _containerAliveness } }
}

/// Thread-safe trail of (grantBytes, newcomerAliveAtThatInstant).
private final class StandaloneAlivenessTrail: @unchecked Sendable {
    private let lock = NSLock()
    private var _entries: [(bytes: Int, newcomerAlive: Bool)] = []
    func record(bytes: Int, alive: Bool) { lock.withLock { _entries.append((bytes, alive)) }
    }
    var entries: [(bytes: Int, newcomerAlive: Bool)] { lock.withLock { _entries } }
}

@Test func standaloneConstructionFailureReleasesWeightsBeforeRestoringGrants() async throws {
    // Regression (Codex, v0.7.5 review — StandaloneServer unwind ordering):
    // when `darkbloom start --local` shrinks co-resident slots and the v2
    // bridge construction then throws, the failed newcomer's weights must
    // stop being resident BEFORE the survivors' grants are restored — the
    // same ordering ProviderLoop enforces via EngineV2NewcomerBox. Pre-fix,
    // the standalone catch restored grants while the newcomer container was
    // still strongly held by the load path, so a request re-entering the
    // actor for an already-loaded model could be admitted against capacity
    // that assumed the failed weights were gone.
    struct BuildFailure: Error {}
    let server = standaloneTestServer()

    let sizingA = standaloneSizing(weightsGiB: 15, kvRate: 20_480)
    let sizingB = standaloneSizing(weightsGiB: 12, kvRate: 24_576)
    let grantA0 = Int(UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes,
        residentWeightBytes: UInt64(sizingA.weightsBytes),
        configReserveBytes: 0))

    // B's container: the ONLY strong reference lives in the box; the test
    // keeps a weak observer (the scoped `do` drops the local strong ref).
    let weakB: StandaloneWeakContainerRef
    let box: EngineV2NewcomerBox
    do {
        let containerB = makeStandaloneStubContainer()
        weakB = StandaloneWeakContainerRef(containerB)
        box = EngineV2NewcomerBox(containerB)
    }
    #expect(weakB.isAlive)

    // Install survivor A holding the full single-model budget, with a probe
    // engine that records B's aliveness at each grant mutation.
    let trail = StandaloneAlivenessTrail()
    let engineA = InertStubEngine(
        kvBytesCapacity: grantA0,
        onUpdate: { bytes in trail.record(bytes: bytes, alive: weakB.isAlive) })
    let bridgeA = EngineV2Bridge(
        engine: engineA,
        modelId: "gemma-4-26b-qat-4bit",
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        eosTokenIds: [])
    await server.installSlotForTesting(
        modelId: "gemma-4-26b-qat-4bit",
        bridge: bridgeA,
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: sizingA,
        modelType: "gemma4")

    // The newcomer's engine build fails AFTER A was shrunk.
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            makeEngine: { _, _ in throw BuildFailure() }))

    await #expect(throws: BuildFailure.self) {
        _ = try await server.resliceAndBuildSlotForTesting(
            modelId: "gpt-oss-20b",
            modelType: "gpt_oss",
            newcomer: box,
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            sizing: sizingB)
    }

    // Expected two-model shrink target (same pure policy).
    let bothBudget = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes,
        residentWeightBytes: UInt64(sizingA.weightsBytes + sizingB.weightsBytes),
        configReserveBytes: 0)
    let targets = EngineV2KVSizing.resliceGrants(
        existing: [
            .init(
                modelId: "gemma-4-26b-qat-4bit",
                fp16KVBytesPerToken: sizingA.fp16KVBytesPerToken,
                maxContextLength: sizingA.maxContextLength)
        ],
        newcomer: .init(
            modelId: "gpt-oss-20b",
            fp16KVBytesPerToken: sizingB.fp16KVBytesPerToken,
            maxContextLength: sizingB.maxContextLength),
        fleetKVBudgetBytes: bothBudget)
    let shrinkTarget = try #require(targets["gemma-4-26b-qat-4bit"])

    // Trail: [shrink (B resident — inherent to loading), restore].
    let entries = trail.entries
    #expect(entries.count == 2)
    #expect(entries.first?.bytes == shrinkTarget)
    #expect(entries.first?.newcomerAlive == true)
    // THE ORDERING UNDER TEST: at the instant A's grant is restored, B's
    // weights are no longer resident.
    #expect(entries.last?.bytes == grantA0)
    #expect(
        entries.last?.newcomerAlive == false,
        "survivor grants must be restored only AFTER the failed newcomer's weights are released")

    // End state: box drained, A exactly restored, B never installed.
    #expect(box.container == nil)
    #expect(!weakB.isAlive)
    #expect(await server.debugEngineKVGrant(modelId: "gemma-4-26b-qat-4bit") == grantA0)
    #expect(await server.debugEngineKVGrant(modelId: "gpt-oss-20b") == nil)
}

// MARK: - /metrics MTP posture (provider-local observability)
//
// The MTP acceptance counters exist in-engine (`CBv2MTPMetrics`) and in the
// `engine_v2_slot_posture` telemetry event, but until now the local
// `/metrics` endpoint carried none of them — a headless operator could not
// observe acceptance, or that MTP silently never activated
// (`inline_artifact_invalid`). These tests pin the provider-owned lines.

private func stubActiveMTPSnapshot(
    rounds: Int, proposed: Int, accepted: Int
) -> ProviderMTPStatusSnapshot {
    var metrics = CBv2MTPMetrics()
    metrics.active = true
    metrics.rounds = rounds
    metrics.draftedTokens = proposed
    metrics.acceptedTokens = accepted
    let status = MTPActivationStatus(
        configured: true, active: true, reason: nil, source: .inline,
        revision: "inline-test", artifactBytes: 1024, assistantBytes: 512)
    return ProviderMTPStatusSnapshot(status: status, metrics: metrics)
}

/// Line-level Prometheus text-format shape check. Substring assertions alone
/// cannot catch a malformed concat seam (an upstream sample glued to the
/// first MTP header, `mlx_server_uptime_seconds 12# TYPE mtp_enabled gauge`),
/// so every non-empty line must be a `# TYPE`/`# HELP` header or a complete
/// `name{labels} value` sample.
private func expectPrometheusShapedLines(
    _ body: String, sourceLocation: SourceLocation = #_sourceLocation
) {
    let shape =
        #/^(?:# (?:TYPE|HELP) .+|[a-zA-Z_:][a-zA-Z0-9_:]*(?:\{[^}]*\})? -?(?:[0-9][0-9eE+\-.]*|Inf|NaN))$/#
    for line in body.split(separator: "\n", omittingEmptySubsequences: false)
    where !line.isEmpty {
        #expect(
            line.wholeMatch(of: shape) != nil,
            "malformed Prometheus line: \(line.debugDescription)",
            sourceLocation: sourceLocation)
    }
}

@Test func mtpPrometheusRendererEmitsPostureAndCounters() {
    let active = stubActiveMTPSnapshot(rounds: 7, proposed: 21, accepted: 14)
    let disabled = ProviderMTPStatusSnapshot(
        status: .disabled(.inlineArtifactInvalid, configured: true), metrics: nil)
    let text = MTPPrometheusRenderer.render([
        .init(model: "qwen3.6-35b-a3b-vl-mtp-mxfp8", snapshot: active),
        .init(model: "gemma-4\"quoted\\name", snapshot: disabled),
    ])
    #expect(text.contains("# TYPE mtp_enabled gauge"))
    #expect(text.contains(#"mtp_enabled{model="qwen3.6-35b-a3b-vl-mtp-mxfp8"} 1"#))
    #expect(text.contains(#"mtp_active{model="qwen3.6-35b-a3b-vl-mtp-mxfp8"} 1"#))
    #expect(text.contains(#"mtp_rounds_total{model="qwen3.6-35b-a3b-vl-mtp-mxfp8"} 7"#))
    #expect(text.contains(#"mtp_tokens_proposed_total{model="qwen3.6-35b-a3b-vl-mtp-mxfp8"} 21"#))
    #expect(text.contains(#"mtp_tokens_accepted_total{model="qwen3.6-35b-a3b-vl-mtp-mxfp8"} 14"#))
    // A silently-disabled drafter is visible with its concrete reason —
    // the operational hole this endpoint change exists to close…
    #expect(text.contains(#"reason="inline_artifact_invalid"} 1"#))
    #expect(text.contains(#"mtp_active{model="gemma-4\"quoted\\name"} 0"#))
    // …its label values are Prometheus-escaped…
    #expect(text.contains(#"model="gemma-4\"quoted\\name""#))
    // …and the healthy slot carries no inactive-reason line (omitted when
    // productively running, matching the telemetry contract).
    #expect(!text.contains(#"mtp_inactive_reason{model="qwen3.6-35b-a3b-vl-mtp-mxfp8""#))
    // No slots -> no MTP lines at all: the upstream body stays byte-identical.
    #expect(MTPPrometheusRenderer.render([]).isEmpty)
}

/// The controller's chosen depth and request-probe mode's probe outcomes: one counter sample per depth and per
/// outcome; slots without them (no planned step, no probe mode) carry no line.
@Test func mtpPrometheusRendererEmitsDepthStepsAndProbeWindows() {
    var metrics = CBv2MTPMetrics()
    metrics.active = true
    metrics.rounds = 40
    metrics.plannedDepthSteps = [0: 812, 2: 16, 4: 24]
    metrics.probeOutcomes = ["won": 3, "lost": 5, "measuring": 2]
    let status = MTPActivationStatus(
        configured: true, active: true, reason: nil, source: .inline,
        revision: "inline-test", artifactBytes: 1024, assistantBytes: 512)
    let probing = ProviderMTPStatusSnapshot(status: status, metrics: metrics)
    let plain = stubActiveMTPSnapshot(rounds: 0, proposed: 0, accepted: 0)
    let text = MTPPrometheusRenderer.render([
        .init(model: "gemma-4-26b-qat-4bit", snapshot: probing), .init(model: "other", snapshot: plain),
    ])
    #expect(text.contains("# TYPE mtp_depth_steps_total counter"))
    #expect(text.contains(#"mtp_depth_steps_total{model="gemma-4-26b-qat-4bit",depth="0"} 812"#))
    #expect(text.contains(#"mtp_depth_steps_total{model="gemma-4-26b-qat-4bit",depth="4"} 24"#))
    #expect(text.contains("# TYPE mtp_probe_windows_total counter"))
    #expect(text.contains(#"mtp_probe_windows_total{model="gemma-4-26b-qat-4bit",outcome="won"} 3"#))
    #expect(text.contains(#"mtp_probe_windows_total{model="gemma-4-26b-qat-4bit",outcome="lost"} 5"#))
    #expect(text.contains(#"mtp_probe_windows_total{model="gemma-4-26b-qat-4bit",outcome="measuring"} 2"#))
    #expect(!text.contains(#"mtp_depth_steps_total{model="other""#))
    #expect(!text.contains(#"mtp_probe_windows_total{model="other""#))
    expectPrometheusShapedLines(text)
}

@Test func metricsBodyJoinGuaranteesNewlineBetweenUpstreamAndMTPBlock() {
    let snapshot = stubActiveMTPSnapshot(rounds: 1, proposed: 2, accepted: 1)
    let mtp = MTPPrometheusRenderer.render([.init(model: "m", snapshot: snapshot)])
    // REGRESSION: an upstream body WITHOUT a trailing newline plus a resident
    // slot must never glue the final upstream sample and the first MTP
    // `# TYPE` header into one line — the shape that makes Prometheus reject
    // the entire scrape.
    let joined = MTPPrometheusRenderer.joinedBody(
        upstream: "mlx_server_uptime_seconds 12", mtp: mtp)
    #expect(joined.firstMatch(of: #/[0-9]# TYPE/#) == nil)
    #expect(joined.contains("mlx_server_uptime_seconds 12\n# TYPE mtp_enabled gauge\n"))
    expectPrometheusShapedLines(joined)
    // Exactly one separator: an already-terminated upstream body gains no
    // blank line…
    let terminated = MTPPrometheusRenderer.joinedBody(
        upstream: "mlx_server_uptime_seconds 12\n", mtp: mtp)
    #expect(terminated == joined)
    #expect(!terminated.contains("\n\n"))
    // …the body keeps the single trailing newline the text format expects…
    #expect(joined.hasSuffix("\n") && !joined.hasSuffix("\n\n"))
    // …an empty upstream body yields the MTP block alone…
    #expect(MTPPrometheusRenderer.joinedBody(upstream: "", mtp: mtp) == mtp)
    // …and no MTP block leaves the upstream body byte-identical.
    #expect(MTPPrometheusRenderer.joinedBody(upstream: "up 1", mtp: "") == "up 1")
}

@Test func localMetricsEndpointAppendsMTPLinesToUpstreamBody() async throws {
    let snapshot = stubActiveMTPSnapshot(rounds: 3, proposed: 9, accepted: 6)
    let app = makeLocalInferenceApplication(
        config: .init(host: "127.0.0.1", port: 0, authToken: nil),
        defaultMaxTokens: 128,
        acquire: { modelId in
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        },
        tokenizerProvider: { _ in
            throw MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization
        },
        availableModels: { [] },
        mtpSlots: { [.init(model: "qwen3.6-35b-a3b-vl-mtp-mxfp8", snapshot: snapshot)] }
    )
    try await app.test(.router) { client in
        try await client.execute(uri: "/metrics", method: .get) { response in
            #expect(response.status == .ok)
            #expect(response.headers[.contentType] == "text/plain; charset=utf-8")
            let body = String(buffer: response.body)
            // The upstream ServerMetrics body is intact…
            #expect(body.contains("mlx_server_requests_total"))
            #expect(body.contains("mlx_server_uptime_seconds"))
            // …and the provider MTP lines ride behind it.
            #expect(body.contains(#"mtp_enabled{model="qwen3.6-35b-a3b-vl-mtp-mxfp8"} 1"#))
            #expect(body.contains(#"mtp_rounds_total{model="qwen3.6-35b-a3b-vl-mtp-mxfp8"} 3"#))
            #expect(body.contains(#"mtp_tokens_proposed_total{model="qwen3.6-35b-a3b-vl-mtp-mxfp8"} 9"#))
            #expect(body.contains(#"mtp_tokens_accepted_total{model="qwen3.6-35b-a3b-vl-mtp-mxfp8"} 6"#))
            // …with every line individually well-formed: the upstream/MTP
            // seam must never fuse a sample and a `# TYPE` header (the
            // substring checks above would not notice).
            expectPrometheusShapedLines(body)
            #expect(body.firstMatch(of: #/[0-9]# TYPE/#) == nil)
            #expect(body.hasSuffix("\n") && !body.hasSuffix("\n\n"))
        }
    }
}

@Test func standaloneServerMetricsWithoutSlotsServesUpstreamBodyOnly() async throws {
    let server = standaloneTestServer()
    let app = server.makeApplication()
    try await app.test(.router) { client in
        try await client.execute(uri: "/metrics", method: .get) { response in
            #expect(response.status == .ok)
            let body = String(buffer: response.body)
            #expect(body.contains("mlx_server_requests_total"))
            #expect(!body.contains("mtp_"), "no resident slots -> no MTP lines")
            expectPrometheusShapedLines(body)
        }
    }
    _ = server
}

/// Standalone serving carves the same per-model activation floor as the
/// network provider: a gpt-oss-20b-only local server grants KV against the
/// measured 3.5 GiB floor, not the flat 5.5 GiB default — so the tight tier
/// the floor exists for is admitted by `darkbloom local` too.
@Test func standaloneGrantCarvesTheMeasuredFloor() async throws {
    try #require(
        ProcessInfo.processInfo.environment["DARKBLOOM_ACTIVATION_RESERVE_GB"] == nil,
        "DARKBLOOM_ACTIVATION_RESERVE_GB must be unset for this test's arithmetic")
    let modelID = "gpt-oss-20b"
    let floor = UnifiedMemoryCap.activationFloorBytes(forModelIDs: [modelID])
    try #require(floor < UnifiedMemoryCap.defaultActivationReserveBytes)

    let server = standaloneTestServer(models: [
        ModelInfo(
            id: modelID, modelType: "gpt_oss", quantization: "4bit",
            sizeBytes: 1, estimatedMemoryGb: 1)
    ])
    let recorder = StandaloneGrantRecorder()
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            makeEngine: { modelId, grant in
                let engine = InertStubEngine(kvBytesCapacity: grant)
                recorder.record(modelId: modelId, grant: grant, engine: engine)
                return engine
            }))
    _ = try await server.buildSlotForTesting(
        modelId: modelID,
        modelType: "gpt_oss",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: standaloneSizing(weightsGiB: 15))

    let weights = UInt64(standaloneSizing(weightsGiB: 15).weightsBytes)
    let expected = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes, residentWeightBytes: weights,
        activationReserveBytes: floor, configReserveBytes: 0)
    let flat = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes, residentWeightBytes: weights,
        activationReserveBytes: UnifiedMemoryCap.defaultActivationReserveBytes, configReserveBytes: 0)
    #expect(recorder.entries.map(\.grant) == [Int(expected)])
    #expect(Int(expected) != Int(flat))
}

/// `setModels` changes the standalone serving set, which is part of the
/// reserve basis: adding an unmeasured model to a gpt-oss-only server must
/// re-slice the resident grant under the raised (default) floor before the
/// new model can be exposed, not leave it sized under the measured one.
@Test func standaloneSetModelsReslicesUnderTheNewFloor() async throws {
    try #require(
        ProcessInfo.processInfo.environment["DARKBLOOM_ACTIVATION_RESERVE_GB"] == nil,
        "DARKBLOOM_ACTIVATION_RESERVE_GB must be unset for this test's arithmetic")
    let measured = "gpt-oss-20b"
    let unmeasured = "gemma-4-26b-qat-4bit"
    try #require(
        UnifiedMemoryCap.activationFloorBytes(forModelIDs: [measured])
            < UnifiedMemoryCap.activationFloorBytes(forModelIDs: [measured, unmeasured]))

    let measuredInfo = ModelInfo(
        id: measured, modelType: "gpt_oss", quantization: "4bit", sizeBytes: 1, estimatedMemoryGb: 1)
    let unmeasuredInfo = ModelInfo(
        id: unmeasured, modelType: "gemma4", quantization: "4bit", sizeBytes: 1, estimatedMemoryGb: 1)
    let server = standaloneTestServer(models: [measuredInfo])
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))
    _ = try await server.buildSlotForTesting(
        modelId: measured,
        modelType: "gpt_oss",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: standaloneSizing(weightsGiB: 15))
    let weights = UInt64(standaloneSizing(weightsGiB: 15).weightsBytes)
    let underMeasured = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes, residentWeightBytes: weights,
        activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(modelIDs: [measured]),
        configReserveBytes: 0)
    #expect(await server.debugEngineKVGrant(modelId: measured) == Int(underMeasured))

    await server.setModels([measuredInfo, unmeasuredInfo])

    let underRaised = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes, residentWeightBytes: weights,
        activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(
            modelIDs: [measured, unmeasured]),
        configReserveBytes: 0)
    #expect(underRaised < underMeasured)
    #expect(await server.debugEngineKVGrant(modelId: measured) == Int(underRaised))
}

/// `setModels` during an in-flight load defers the survivors' re-slice to
/// the load's completion — and a FAILED load (restore-on-throw puts the old
/// grants back, installs nothing) must still get it: the resident grant
/// ends up sized under the raised floor, not the one it was built under.
@Test func standaloneSetModelsDuringLoadReslicesWhenTheLoadFinishes() async throws {
    try #require(
        ProcessInfo.processInfo.environment["DARKBLOOM_ACTIVATION_RESERVE_GB"] == nil,
        "DARKBLOOM_ACTIVATION_RESERVE_GB must be unset for this test's arithmetic")
    let measured = "gpt-oss-20b"
    let unmeasured = "gemma-4-26b-qat-4bit"
    let measuredInfo = ModelInfo(
        id: measured, modelType: "gpt_oss", quantization: "4bit", sizeBytes: 1, estimatedMemoryGb: 1)
    let unmeasuredInfo = ModelInfo(
        id: unmeasured, modelType: "gemma4", quantization: "4bit", sizeBytes: 1, estimatedMemoryGb: 1)
    let server = standaloneTestServer(models: [measuredInfo])
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))
    _ = try await server.buildSlotForTesting(
        modelId: measured,
        modelType: "gpt_oss",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: standaloneSizing(weightsGiB: 15))
    let weights = UInt64(standaloneSizing(weightsGiB: 15).weightsBytes)
    let underMeasured = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes, residentWeightBytes: weights,
        activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(modelIDs: [measured]),
        configReserveBytes: 0)
    let underRaised = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes, residentWeightBytes: weights,
        activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(
            modelIDs: [measured, unmeasured]),
        configReserveBytes: 0)
    try #require(underRaised < underMeasured)

    // A load is in flight (the marker ensureModelLoaded sets before its gate).
    await server.markLoadInFlightForTesting("org/in-flight")
    await server.setModels([measuredInfo, unmeasuredInfo])
    // Deferred, not applied: the grant is untouched and the re-slice is owed.
    #expect(await server.debugEngineKVGrant(modelId: measured) == Int(underMeasured))
    #expect(await server.hasDeferredModelsUpdateForTesting())

    // The load finishes (success or failure take the same completion step).
    await server.finishLoadForTesting("org/in-flight")
    #expect(!(await server.hasDeferredModelsUpdateForTesting()))
    #expect(await server.debugEngineKVGrant(modelId: measured) == Int(underRaised))
}

/// A `setModels` update whose raised floor would re-slice a resident grant
/// below the serviceability minimum is REFUSED — the current list stays and
/// the resident grant is untouched — exactly as the load path refuses a
/// newcomer that would strand a co-resident slot.
@Test func standaloneSetModelsRefusesARaiseThatStrandsAResidentSlot() async throws {
    try #require(
        ProcessInfo.processInfo.environment["DARKBLOOM_ACTIVATION_RESERVE_GB"] == nil,
        "DARKBLOOM_ACTIVATION_RESERVE_GB must be unset for this test's arithmetic")
    let measured = "gpt-oss-20b"
    let unmeasured = "gemma-4-26b-qat-4bit"
    let measuredInfo = ModelInfo(
        id: measured, modelType: "gpt_oss", quantization: "4bit", sizeBytes: 1, estimatedMemoryGb: 1)
    let unmeasuredInfo = ModelInfo(
        id: unmeasured, modelType: "gemma4", quantization: "4bit", sizeBytes: 1, estimatedMemoryGb: 1)
    // Box arithmetic, self-checked: the measured floor leaves a serviceable
    // grant for the resident slot, the raised floor does not.
    let weightsGiB: UInt64 = 52
    let weights = UInt64(standaloneSizing(weightsGiB: weightsGiB).weightsBytes)
    let underMeasured = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes, residentWeightBytes: weights,
        activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(modelIDs: [measured]),
        configReserveBytes: 0)
    let underRaised = UnifiedMemoryCap.kvBudgetBytes(
        physicalBytes: standalonePhysicalBytes, residentWeightBytes: weights,
        activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(
            modelIDs: [measured, unmeasured]),
        configReserveBytes: 0)
    try #require(underMeasured >= EngineV2KVSizing.minimumServiceableGrantBytes)
    try #require(underRaised < EngineV2KVSizing.minimumServiceableGrantBytes)

    let server = standaloneTestServer(models: [measuredInfo])
    await server.setV2TestHooksForTesting(
        StandaloneServer.V2TestHooks(
            physicalMemoryBytes: standalonePhysicalBytes,
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))
    _ = try await server.buildSlotForTesting(
        modelId: measured,
        modelType: "gpt_oss",
        container: makeStandaloneStubContainer(),
        tokenizer: TokenizerHandle(StubBridgeTokenizer()),
        sizing: standaloneSizing(weightsGiB: weightsGiB))
    #expect(await server.debugEngineKVGrant(modelId: measured) == Int(underMeasured))

    let applied = await server.setModels([measuredInfo, unmeasuredInfo])
    #expect(!applied)
    #expect(await server.debugEngineKVGrant(modelId: measured) == Int(underMeasured))
    // The same list without the unmeasured model is still accepted.
    #expect(await server.setModels([measuredInfo]))
    #expect(await server.debugEngineKVGrant(modelId: measured) == Int(underMeasured))
}
