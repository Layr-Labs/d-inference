// Shared builder for the local OpenAI-compatible HTTP endpoint.
//
// Both serve modes expose the SAME Hummingbird application — the only
// difference is WHERE the loaded models come from:
//   * `darkbloom start --local`            → StandaloneServer's own v2 slot cache
//   * `darkbloom start --local-endpoint`   → the live ProviderLoop's modelSlots
//     (unified mode: serve the public fleet AND a local endpoint off ONE shared
//     set of loaded models, so weights load once and local + coordinator
//     requests feed the same continuous-batching engine).
//
// The HTTP layer is fully decoupled from the model registry via three closures,
// so this builder is the single source of truth for routing, CORS, auth, and
// engine-error → OpenAI-envelope mapping; the caller supplies how to acquire a
// model, resolve a tokenizer, and list the advertised catalog.

import Darwin
import Foundation
import HTTPTypes
import Hummingbird
import MLXLMServer
import NIOCore

/// Loopback bind and `Host`-header policy for unauthenticated (`--no-auth`)
/// local inference servers.
public enum LocalBindPolicy {
    public struct NoAuthBindRefusal: Error, CustomStringConvertible, LocalizedError, Equatable, Sendable {
        public let bind: String
        public let description: String

        public init(bind: String) {
            self.bind = bind
            self.description =
                "`--no-auth` requires a loopback `--bind` address (`127.0.0.1`, `::1`, or `localhost`), "
                + "not \"\(bind)\". Remove `--no-auth` to serve on LAN or tailnet with a local API key."
        }

        public var errorDescription: String? { description }
    }

    private static func isLoopbackIPv4(_ text: String) -> Bool {
        var address = in_addr()
        guard inet_pton(AF_INET, text, &address) == 1 else { return false }
        return (UInt32(bigEndian: address.s_addr) >> 24) == 127
    }

    private static func isLoopbackIPv6(_ text: String) -> Bool {
        var address = in6_addr()
        guard inet_pton(AF_INET6, text, &address) == 1 else { return false }
        return withUnsafeBytes(of: address) { bytes in
            bytes.count == 16 && bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
        }
    }

    private static func isValidPort(_ text: Substring) -> Bool {
        guard !text.isEmpty, !text.hasPrefix("0"),
              text.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(text)
        else { return false }
        return (1...65535).contains(port)
    }

    /// True when `raw` is a loopback bind address: `localhost`, IPv4
    /// `127.0.0.0/8` (such as `127.0.0.1`), or IPv6 `::1` (optionally bracketed
    /// as `[::1]`).
    public static func isLoopbackAddress(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count > 2 {
            return isLoopbackIPv6(String(trimmed.dropFirst().dropLast()))
        }
        if trimmed.lowercased() == "localhost" { return true }
        return isLoopbackIPv4(trimmed) || isLoopbackIPv6(trimmed)
    }

    /// True when an HTTP `Host` header or `:authority` names a loopback host
    /// with an optional valid decimal port (`1...65535`). Rejects userinfo,
    /// paths, whitespace, non-loopback domains, and DNS-rebinding hostnames
    /// such as `evil.example` or `127.0.0.1.evil.example`.
    public static func isLoopbackHostHeader(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty,
              !value.contains(where: { $0.isWhitespace || $0 == "@" || $0 == "/" || $0 == "\\" })
        else { return false }
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else { return false }
            let literal = String(value[value.index(after: value.startIndex)..<close])
            let remainder = value[value.index(after: close)...]
            if !remainder.isEmpty {
                guard remainder.hasPrefix(":"), isValidPort(remainder.dropFirst()) else { return false }
            }
            return isLoopbackIPv6(literal)
        }
        let colons = value.indices.filter { value[$0] == ":" }
        if colons.count == 1, let colon = colons.first {
            guard isValidPort(value[value.index(after: colon)...]) else { return false }
            let host = String(value[..<colon])
            return host.lowercased() == "localhost" || isLoopbackIPv4(host)
        }
        if colons.isEmpty {
            return value.lowercased() == "localhost" || isLoopbackIPv4(value)
        }
        return isLoopbackIPv6(value)
    }

    /// True when an HTTP `Origin` header names an `http` or `https` loopback
    /// origin (`127.0.0.0/8`, `[::1]`, or `localhost` with an optional valid
    /// port) with no userinfo, path, query, or fragment. Rejects `"null"`,
    /// non-HTTP(S) schemes, and all non-loopback origins.
    public static func isLoopbackOrigin(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespaces)
        let lower = value.lowercased()
        let authority: Substring
        if lower.hasPrefix("http://") {
            authority = value.dropFirst("http://".count)
        } else if lower.hasPrefix("https://") {
            authority = value.dropFirst("https://".count)
        } else {
            return false
        }
        guard !authority.isEmpty,
              !authority.contains(where: { $0.isWhitespace || $0 == "?" || $0 == "#" })
        else { return false }
        // In a serialized URL origin, IPv6 literals must be bracketed (`[::1]`).
        if !authority.hasPrefix("["), authority.filter({ $0 == ":" }).count > 1 {
            return false
        }
        return isLoopbackHostHeader(String(authority))
    }

    /// Refuses starting an unauthenticated (`--no-auth`) local inference server
    /// on a non-loopback bind address. Authenticated LAN/tailnet binds remain
    /// allowed.
    public static func validateBind(host: String, authRequired: Bool) throws {
        guard !authRequired else { return }
        guard isLoopbackAddress(host) else {
            throw NoAuthBindRefusal(bind: host)
        }
    }
}

/// Network + auth configuration for the local inference HTTP endpoint.
public struct LocalInferenceHTTPConfig: Sendable {
    public let host: String
    public let port: UInt16
    /// Bearer token required on every inference route (nil = open / `--no-auth`).
    public let authToken: String?
    /// True when local API-key authentication is active (false under `--no-auth`).
    public var requiresAuth: Bool { LocalAuthPolicy.requiresAuth(token: authToken) }
    /// A pair's API only: the pair's key (`LocalEndpoint.loadOrCreateClusterToken`), taken beside `authToken`, which is
    /// this Mac's own. Every other Mac of the pair passes its requests on with it (`ClusterLocalRelay`), and tools set
    /// up with it before keep working. Nil everywhere else.
    public let pairToken: String?
    /// Where a request goes when this Mac can't take it (`LocalRouter`); nil serves this Mac's engine only, with
    /// the endpoint's behaviour before the router.
    public let router: LocalRouterConfig?

    public init(host: String = "127.0.0.1", port: UInt16 = BuildEnvironment.current.defaultLocalPort, authToken: String? = nil,
                pairToken: String? = nil, router: LocalRouterConfig? = nil) {
        self.host = host
        self.port = port
        self.authToken = authToken
        self.pairToken = pairToken
        self.router = router
    }
}

/// The concrete responder stack the local endpoint always uses:
/// disconnect ownership → auth → the local router (this Mac first, then the
/// route's upstream hops; a pass-through without a router) → a pair's gate
/// (`LocalPairGateResponder`; a pass-through on every other API) → CORS →
/// MTP-augmented /metrics → chat-upload interception (every body held to its
/// route's limits by `LocalIngress`; the media-bearing chat routes served with
/// their 32 MiB ceiling, see `LocalChatUploadResponder`) → upstream MLXLMServer
/// router. Above the interception only the local router reads a body, and it
/// takes it from `LocalIngress.admit` as well; a layer added there that reads
/// one must too.
public typealias LocalInferenceApplication =
    Application<
        LocalDisconnectResponder<LocalRequestOriginResponder<LocalAuthResponder<LocalRouterResponder<
            LocalPairGateResponder<CORSResponder<
                LocalMetricsResponder<
                    LocalChatUploadResponder<RouterResponder<BasicRequestContext>>>>>>>>>>

/// Builds the local OpenAI-compatible Hummingbird application from a model
/// registry expressed as three closures. Shared by `StandaloneServer` and the
/// unified `ProviderLoop` local endpoint so the wire behaviour can never drift.
///
/// - Parameters:
///   - config: bind host/port and the optional bearer token.
///   - defaultMaxTokens: completion cap applied when a request omits `max_tokens`.
///   - acquire: ensure the model is loaded and return a reservation-held handle
///     (the release token is dropped by the engine when the request finishes).
///   - tokenizerProvider: resolve tokenizer + loaded model type for token utilities.
///   - availableModels: the advertised `/v1/models` catalog (not just the
///     currently-resident subset — discovery clients call it before loading).
///   - mtpSlots: per-slot MTP posture samples for the `/metrics` MTP lines
///     (see `LocalMetricsResponder`) — the resident slots' bridge snapshots,
///     empty when nothing is loaded.
/// - Parameter onServerRunning: invoked by Hummingbird ONCE the socket is
///   actually bound and listening. This is the authoritative "we bound the port"
///   signal — used to write the discovery record only after a confirmed bind
///   (so a port collision never advertises a foreign process). If the bind
///   fails, `runService` throws instead and this never fires.
/// - Parameter modelLimits: this Mac's engine limits for a model (context and
///   output tokens, input modalities), which the router's `/v1/models` carries;
///   nil knows none. The list says whether a model reasons from its type
///   (`modelTypeProvider`, `LocalModelFeatures`).
/// - Parameter prefillTicker: how often a streamed request's prompt is
///   commented on until its first token (`LocalPrefillProgress`); nil, never.
/// - Parameter memoryWaitLimit: how long a request may wait for the memory
///   requests already running hold (`OwnerMemoryWait`); the owner's setting by
///   default, nil (no setting) waiting as long as it takes. A request's own
///   `X-Darkbloom-Max-Wait` can shorten it.
/// - Parameter firstTokenWait: whether a request on a pair waits for its first
///   token past the pair's first-token allowance (`OwnerMemoryWait`); the
///   owner's setting by default.
func makeLocalInferenceApplication(
    config: LocalInferenceHTTPConfig,
    defaultMaxTokens: Int,
    acquire: @escaping @Sendable (String) async throws -> MultiModelBatchSchedulerEngine.AcquiredModel,
    tokenizerProvider: @escaping @Sendable (String?) async throws -> MultiModelBatchSchedulerEngine.TokenizerResolution,
    availableModels: @escaping @Sendable () async -> [String],
    mtpSlots: @escaping @Sendable () async -> [MTPSlotMetricsSample],
    pressureSample: @escaping @Sendable () async -> PressureMetricsSample? = { nil },
    admissionMetrics: @escaping @Sendable () async -> ProviderAdmissionMetricsSnapshot? = { nil },
    hardwareMetrics: (@Sendable () async -> String)? = nil,
    responseTracker: LocalResponseTracker? = nil,
    onServerRunning: @escaping @Sendable (any Channel) async -> Void = { _ in },
    modelTypeProvider: (@Sendable (String) async -> String?)? = nil,
    clusterStatus: (@Sendable (String) async throws -> ClusterLiveStatus)? = nil,
    distributedResponses: (any DistributedHTTPResponseProviding)? = nil,
    nemotronSuperImageHTTP: NemotronSuperLocalImageHTTP? = nil,
    managedSuperEngine: (@Sendable (Data, OpenAIChatCompletionRequest, EngineV2LogprobsChannel?)
        -> (any MLXServerEngine)?)? = nil,
    modelLimits: (@Sendable (String) async -> LocalModelLimits?)? = nil,
    prefillTicker: LocalPrefillTicker? = .standard,
    memoryWaitLimit: Duration? = OwnerMemoryWait.limit(),
    firstTokenWait: Bool = OwnerMemoryWait.waitsForFirstToken(),
    localCachePolicy: RequestCachePolicy = .localServing()
) -> LocalInferenceApplication {
    // The router of `routedResponder` below: after auth (a bad local key never
    // reaches it) and outside CORS (this Mac's engine errors arrive as statuses
    // it can pass on).
    let localRouter = config.router.map { router -> LocalRouter in
        var router = router
        // No upstream hop without the local key: without one (`--no-auth`) anything that reaches the port is a
        // client, and must not borrow the owner's other Macs or balance.
        if (config.authToken ?? "").isEmpty {
            router.localKeyRequired = false
            router.log("no local key (--no-auth): requests stay on this Mac, and the account key is never used")
        }
        // Each model's limits and input come from the server; whether it reasons comes from its type alone, here, for
        // every server (one Mac, a pair's leader, the pair's own API).
        return LocalRouter(config: router, localModels: availableModels, localLimits: { model in
            var limits = await modelLimits?(model) ?? LocalModelLimits()
            limits.reasoning = LocalModelFeatures.reasons(modelID: model, modelType: await modelTypeProvider?(model))
            return limits
        })
    }
    // Every request this API serves is the owner's: one that can't start for the
    // memory requests already running hold waits for them here, unless the
    // router would pass it on to another of the owner's Macs or the network.
    let ownerMemoryWait = OwnerMemoryWait(limit: memoryWaitLimit, waitsForFirstToken: firstTokenWait,
                                          waitsHere: { [localRouter] model in
        await localRouter?.waitsHereForMemory(model: model) ?? true
    })
    // The upstream OpenAI request shape intentionally ignores Qwen's
    // template-only controls. Build a lightweight engine/service facade per
    // chat request so the raw-body controls recovered by
    // `LocalChatUploadResponder` reach tokenization without changing the
    // shared model registry, response store, or metrics identity.
    let responseStore = InMemoryResponseStore()
    let metrics = ServerMetrics()
    // One authenticated local application, not a request-controlled identity:
    // every model's prefix reuse for this API's requests is partitioned by it,
    // so only this API's requests, now or after a restart with the same key,
    // share it (`LocalCacheScope`). Diffusion's lasts one start.
    let nativeCacheScope = LocalCacheScope.scope(authToken: config.authToken)
    let diffusionCacheScope = LocalCacheScope.perStart()
    let serviceForTemplateControls: @Sendable (ChatTemplateControls) -> MLXOpenAIService = {
        controls in
        var engine = MultiModelBatchSchedulerEngine(
            acquire: acquire,
            tokenizerProvider: tokenizerProvider,
            availableModels: availableModels,
            defaultMaxTokens: defaultMaxTokens,
            templateControls: controls,
            nativeLocalCacheScope: nativeCacheScope,
            nativeDiffusionCacheScope: diffusionCacheScope,
            modelTypeProvider: modelTypeProvider,
            seedsContentForUnknownPromptTail: true,
            cachePolicy: localCachePolicy
        )
        engine.ownerMemoryWait = ownerMemoryWait
        return MLXOpenAIService(
            engine: engine, responseStore: responseStore, metrics: metrics)
    }
    let service = serviceForTemplateControls(.init())
    // Request-owned metadata is shared by standalone and cluster HTTP. The
    // distributed response registry controls stream lifetime, not API fields.
    let serviceForLogprobs: @Sendable (ChatTemplateControls, EngineV2LogprobsPlumbing) -> MLXOpenAIService = {
        controls, logprobs in
        var engine = MultiModelBatchSchedulerEngine(
            acquire: acquire, tokenizerProvider: tokenizerProvider, availableModels: availableModels,
            defaultMaxTokens: defaultMaxTokens, templateControls: controls,
            nativeLocalCacheScope: nativeCacheScope, nativeDiffusionCacheScope: diffusionCacheScope,
            modelTypeProvider: modelTypeProvider,
            seedsContentForUnknownPromptTail: true, engineV2Logprobs: logprobs, cachePolicy: localCachePolicy)
        engine.ownerMemoryWait = ownerMemoryWait
        return MLXOpenAIService(engine: engine, responseStore: responseStore, metrics: metrics)
    }
    let reasoningTokenCounter: @Sendable (String) async -> (@Sendable (String) -> Int)? = { model in
        guard let resolution = try? await tokenizerProvider(model) else { return nil }
        let tokenizer = resolution.tokenizer
        return { text in tokenizer.inner.encode(text: text, addSpecialTokens: false).count }
    }
    let router = MLXServerApplication.buildRouter(service: service)
    if let clusterStatus {
        router.get("/v1/cluster/status") { request, _ async throws -> Response in
            let header = HTTPField.Name(ClusterStatusCodec.nonceHeader)!
            guard let nonce = request.headers[header], (try? ClusterStatusCodec.nonce(nonce)) != nil else {
                return Response(status: .badRequest, headers: [.cacheControl: "no-store"])
            }
            do {
                let bytes = try ClusterStatusCodec.encode(await clusterStatus(nonce))
                return Response(status: .ok, headers: [.contentType: "application/json", .cacheControl: "no-store"],
                    body: .init(byteBuffer: ByteBuffer(bytes: bytes)))
            } catch {
                return Response(status: .serviceUnavailable, headers: [.cacheControl: "no-store"])
            }
        }
    }
    // Chat-completions POSTs are served by the interception responder with
    // the 32 MiB body ceiling (the upstream router's BasicRequestContext
    // pins the Hummingbird 2 MiB default, which 413s inline media — see
    // LocalChatUploadResponder); everything else falls through to the
    // upstream router once `LocalIngress` has admitted its body.
    var reasoningParserFor: (@Sendable (String) async -> ReasoningParserFormat?)?
    if let modelTypeProvider {
        // Every model's reasoning in its own field, as the coordinator path resolves it. A think-tag stream whose
        // prompt opens no think block starts in content mode (the local engine's `seedsContentForUnknownPromptTail`),
        // so the answer streams as it comes instead of waiting for a close marker.
        reasoningParserFor = { (model: String) async -> ReasoningParserFormat? in
            guard let type = await modelTypeProvider(model) else { return nil }
            return ProviderLoop.inferReasoningParser(for: type)
        }
    }
    // Tool-schema `$ref` resolution by model (TOOLSCHEMA-REF): the
    // coordinator's default list unless DARKBLOOM_TOOLSCHEMA_REF_RESOLVE_MODELS
    // says otherwise, in the same syntax; GLM keeps raw schemas and MiMo at
    // most the typed mode.
    let toolSchemaRefSetting = ToolSchemaRefPolicy.parse(
        ProcessInfo.processInfo.environment[ToolSchemaRefPolicy.environmentKey])
    if !toolSchemaRefSetting.valid {
        ProviderLogger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "config").warning(
            "\(ToolSchemaRefPolicy.environmentKey): ignored entries (unknown mode or no pattern): "
                + toolSchemaRefSetting.ignored.joined(separator: ", "))
    }
    let toolSchemaRefs = toolSchemaRefSetting.policy
    let toolSchemaRefModeFor: @Sendable (String) async -> ToolSchemaRefMode = { model in
        toolSchemaRefs.mode(forModel: model, modelType: await modelTypeProvider?(model))
    }
    let uploadResponder = LocalChatUploadResponder(
        inner: router.buildResponder(), service: service,
        serviceForTemplateControls: serviceForTemplateControls,
        distributedResponses: distributedResponses,
        // Both the single-Mac and the cluster API: a request naming no parser gets its model's, as the coordinator
        // path resolves it; a model of unknown type keeps the request's own.
        reasoningParserFor: reasoningParserFor,
        // Like the response store above: one per application, so both serve modes continue conversations alike.
        responseConversations: LocalResponseConversationStore(),
        serviceForLogprobs: serviceForLogprobs,
        reasoningTokenCounter: reasoningTokenCounter,
        prefillTicker: prefillTicker,
        serviceForRawChat: { body, request, logprobs in
            if let service = nemotronSuperImageHTTP?.service(body: body, request: request,
                responseStore: responseStore, metrics: metrics, logprobs: logprobs,
                cachePolicy: localCachePolicy) { return service }
            return managedSuperEngine?(body, request, logprobs).map {
                MLXOpenAIService(engine: $0, responseStore: responseStore, metrics: metrics)
            }
        },
        toolSchemaRefModeFor: toolSchemaRefModeFor,
        // SDK-L1 (`CollectedLogprobs`) for Qwen4-35B-A3B only (`CollectedLogprobsScope`):
        // Flash-Next, Qwen 3.x, GLM, Gemma, GPT-OSS, Nemotron and every other
        // model keep every captured entry.
        collectedLogprobsAsStreamedFor: { model in
            CollectedLogprobsScope.applies(toModelType: await modelTypeProvider?(model))
        })
    // GET /metrics is served by the metrics responder: the upstream
    // ServerMetrics body plus the provider-owned MTP posture lines (see
    // LocalMetricsResponder for why the upstream route cannot be extended).
    let authRequired = config.requiresAuth
    let metricsResponder = LocalMetricsResponder(
        inner: uploadResponder, service: service, mtpSlots: mtpSlots,
        pressureSample: pressureSample, admissionMetricsSample: admissionMetrics,
        hardwareMetrics: hardwareMetrics)
    let corsResponder = CORSResponder(inner: metricsResponder, allowWildcardCORS: authRequired)
    // A pair's API refuses at once while its pair takes no requests: behind the key check, and inside the router, which
    // passes the 503 on as any other of this Mac's.
    let routedResponder = LocalRouterResponder(
        inner: LocalPairGateResponder(
            inner: corsResponder, tracker: responseTracker, allowWildcardCORS: authRequired),
        router: localRouter)
    // Auth rejects unauthenticated requests before body/model handling. The
    // outer disconnect layer only binds lifetime; it does not inspect content.
    let authedResponder = LocalAuthResponder(inner: routedResponder, token: config.authToken, pairToken: config.pairToken)

    return Application(
        responder: LocalDisconnectResponder(
            inner: LocalRequestOriginResponder(inner: authedResponder),
            responseTracker: responseTracker,
            observeConnection: distributedResponses != nil,
            refusal: config.pairToken.map { ClusterPairAPIRefusal.admissionRefusal(token: config.authToken, pairToken: $0) },
            allowWildcardCORS: authRequired),
        configuration: .init(
            address: .hostname(config.host, port: Int(config.port)),
            serverName: "darkbloom-provider"
        ),
        onServerRunning: onServerRunning
    )
}
