import Crypto
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import NIOFoundationCompat

/// The local router in the local API's responder stack, between the local key check and CORS (so a request with a
/// bad local key never reaches it, and this Mac's errors arrive as statuses). Without a router it is a pass-through.
public struct LocalRouterResponder<Inner: HTTPResponder>: HTTPResponder where Inner.Context == BasicRequestContext {
    public typealias Context = BasicRequestContext

    public let inner: Inner
    let router: LocalRouter?

    init(inner: Inner, router: LocalRouter?) {
        self.inner = inner
        self.router = router
    }

    public func respond(to request: Request, context: Context) async throws -> Response {
        guard let router else { return try await inner.respond(to: request, context: context) }
        // By the route the SDK router resolves, so every spelling of a routed path is routed (`LocalRoute`).
        let route = LocalRoute(method: request.method, path: request.uri.path)
        if route == .models { return try await router.models(request, context: context, inner: inner) }
        return try await router.route(request, as: route, context: context, inner: inner)
    }
}

/// The router's state and its paths: this Mac (in process, the engine's response returned as it is), passing a
/// request on (`LocalRouterPolicy`), and the merged `/v1/models`.
public final class LocalRouter: Sendable {
    public struct Timing: Sendable {
        /// To put a passed-on request on the wire.
        public var connect: Duration = .seconds(10)
        /// The longest wait for a byte of a passed-on request's answer: `self` may queue for 120 s before its head.
        public var idle: Duration = .seconds(300)
        /// The whole of a model-list read: `/v1/models` never waits long on an unreachable coordinator, and answers
        /// within the 5 s an integration gives it.
        public var list: Duration = .seconds(3)
        public var listTTL: Duration = .seconds(30)
        /// How long the coordinator's count of the owner's Macs serving a model is reused; a failed read isn't kept.
        public var ownedCountTTL: Duration = .seconds(5)
        public var catalogTTL: Duration = .seconds(300)
        /// How long a failed read is remembered, so an unreachable coordinator costs one try per period.
        public var failureTTL: Duration = .seconds(10)
        public init() {}
    }

    public let config: LocalRouterConfig
    let localModels: @Sendable () async -> [String]
    let localLimits: @Sendable (String) async -> LocalModelLimits?
    private let state = LocalRouterState()

    var makeTransport: @Sendable () -> any LocalRouterTransport { config.makeTransport }
    var log: @Sendable (String) -> Void { config.log }
    var timing: Timing { config.timing }

    /// - Parameters:
    ///   - localModels: this Mac's model ids, as its `/v1/models` lists them.
    ///   - localLimits: this Mac's engine limits for a model, when it knows them.
    public init(config: LocalRouterConfig,
                localModels: @escaping @Sendable () async -> [String],
                localLimits: @escaping @Sendable (String) async -> LocalModelLimits? = { _ in nil }) {
        self.config = config
        self.localModels = localModels
        self.localLimits = localLimits
    }

    public static let standardErrorLog: @Sendable (String) -> Void = { line in
        FileHandle.standardError.write(Data(("local router: " + line + "\n").utf8))
    }

    private static func effectiveClientRoute(_ saved: LocalSettings.Route, request: Request? = nil) -> LocalSettings.Route {
        let directLocal = !LocalHTTPClient.fromAnotherMachine && LocalHTTPClient.paidNetworkFallbackPermitted
            && (request.map {
                LocalHTTPClient.isDirectLocalCaller($0, peerIsAnotherMachine: LocalHTTPClient.fromAnotherMachine,
                                                    hasNetworkPeer: LocalHTTPClient.hasNetworkPeer)
            } ?? true)
        return LocalRouterPolicy.route(saved, fromAnotherMachine: !directLocal)
    }

    // MARK: - Inference

    /// This Mac first: its engine's answer, streamed or not, is returned as it is with one header added, unless this
    /// Mac can't take the request (`LocalRouterPolicy.passesOn`) and the route dials out. A route with no coordinator
    /// path (`LocalRoute.upstreamPath`) is this Mac's only, and its answer is the engine's, untouched.
    func route<Inner: HTTPResponder>(_ request: Request, as apiRoute: LocalRoute, context: Inner.Context,
                                     inner: Inner) async throws -> Response {
        guard let upstreamPath = apiRoute.upstreamPath else {
            return try await inner.respond(to: request, context: context)
        }
        var request = request
        // Collected once, kept for a pass-on, within the route's own limits (`LocalIngress.admit`). The engine
        // collects the body anyway: it is handed this same buffer, with no copy, and nothing on this Mac's path
        // parses it. Admitted here as well as by this Mac's routes: a pass-on parses the body, recursing per JSON
        // level on this task's stack, and this Mac can answer before its own check runs (a pair's gate refuses a POST
        // at once, 503).
        let body: ByteBuffer
        switch try await LocalIngress.admit(&request, as: apiRoute) {
        case .admitted(let admitted):
            body = admitted
        case .refused(let refusal):
            var response = Self.errorResponse(refusal.status, message: refusal.message, code: refusal.code,
                                              allowWildcardCORS: config.localKeyRequired)
            response.headers[LocalRouterPolicy.servedByHeader] = LocalRouterPolicy.thisMac
            return response
        }
        var (local, reachedDeadline) = try await answerHere(request, context: context, inner: inner)
        guard LocalRouterPolicy.passesOn(localStatus: local.status), !reachedDeadline else { return local }
        // Only a request this Mac can't take reads the saved route (one `stat` of the config file) and the account key;
        // without a key, this Mac's answer stands, saying why when a route asked for your other Macs.
        let effective = config.effectiveRoute()
        guard let key = effective.accountKey else {
            guard let wanted = effective.routeNeedingKey else { return local }
            return needsAccountKey(local, model: Self.model(in: body), route: wanted,
                                   forAnotherCoordinator: effective.keyForAnotherCoordinator, request: request)
        }
        let saved = effective.route
        if local.status == .notFound,
           let answer = try await answerAliasHere(request, body: body, context: context, inner: inner) {
            (local, reachedDeadline) = answer
            guard LocalRouterPolicy.passesOn(localStatus: local.status), !reachedDeadline else { return local }
        }
        let route = Self.effectiveClientRoute(saved, request: request)
        if route != saved { log("paid network fallback requires a direct local client") }
        return try await passOn(body: body, clientHeaders: request.headers, upstreamPath: upstreamPath,
                                route: route, key: key, local: local)
    }

    /// A request that names a public alias of a build this Mac serves is this Mac's: its engine knows builds by their
    /// own ids only, so it is asked once more under the build's id, before any byte. (The coordinator's `self` list
    /// names the owner's builds by their aliases, and would otherwise send it back here.) Read only after this Mac's
    /// 404, with a route that dials out: the catalog is a coordinator read.
    private func answerAliasHere<Inner: HTTPResponder>(_ request: Request, body: ByteBuffer, context: Inner.Context,
                                                      inner: Inner) async throws -> (Response, reachedDeadline: Bool)? {
        guard let model = Self.model(in: body), let catalog = await catalog() else { return nil }
        let local = Set(await localModels())
        guard !local.contains(model), let build = catalog.aliasBuilds[model]?.first(where: local.contains),
              let renamed = Self.replacingModel(in: body, with: build) else { return nil }
        log("this Mac serves the requested alias as one of its own builds; answering here")
        var retry = request
        retry.body = RequestBody(buffer: renamed)
        return try await answerHere(retry, context: context, inner: inner)
    }

    /// This Mac's answer, and whether the request ran to its overall deadline here (`LocalDeadlineOutcome`): such a
    /// request is this Mac's answer, never passed on, where it would start over.
    private func answerHere<Inner: HTTPResponder>(_ request: Request, context: Inner.Context, inner: Inner)
        async throws -> (Response, reachedDeadline: Bool) {
        let deadline = LocalDeadlineOutcome()
        var answer = try await LocalDeadlineOutcome.$current.withValue(deadline) {
            try await inner.respond(to: request, context: context)
        }
        answer.headers[LocalRouterPolicy.servedByHeader] = LocalRouterPolicy.thisMac
        return (answer, deadline.reached)
    }

    private func passOn(body: ByteBuffer, clientHeaders: HTTPFields, upstreamPath: String,
                        route: LocalSettings.Route, key: LocalRouterAccountKey, local: Response) async throws -> Response {
        let model = Self.model(in: body)
        func send(_ hop: LocalRouterUpstreamRoute) async throws -> Hop {
            try await self.send(hop, path: upstreamPath, body: body, clientHeaders: clientHeaders, key: key)
        }
        switch route {
        case .thisMac:
            return local  // Not reached: `effectiveRoute` gives a key only to a route that dials out.
        case .myMacsFirst:
            guard LocalHTTPClient.paidNetworkFallbackPermitted, !LocalHTTPClient.fromAnotherMachine,
                  !LocalHTTPClient.hasReverseProxyHeaders(clientHeaders) else { fallthrough }
            // `prefer`: the coordinator takes the owner's Macs first, then the network, among the Macs that can take
            // the request now; a busy Mac of the owner's doesn't hold it while another Mac can take it.
            log("this Mac answered \(local.status.code); passing the request on (prefer)")
            let network: (upstream: LocalRouterUpstreamResponse, bytes: ByteBuffer?)
            switch try await send(.prefer) {
            case .answer(let response): return response
            case .refusal(let upstream, let bytes):
                guard LocalRouterPolicy.asksYourMacs(afterNetworkStatus: upstream.status) else {
                    return relayError(upstream, body: bytes, hop: .prefer, key: key)
                }
                network = (upstream, bytes)
            }
            // The network refused it for money (no balance, the key's spend cap): the owner's Macs, which never spend,
            // once.
            let refusal = network.bytes.flatMap(Self.errorType(in:))
            let reason = refusal == "insufficient_funds" ? "no balance" : refusal ?? "402"
            if let model, await selfHopWouldReturnHere(model: model, key: key) {
                log("the network refused it (\(reason)), and this Mac is the only one of your Macs serving its model")
                return relayError(network.upstream, body: network.bytes, hop: .prefer, key: key)
            }
            log("the network refused it (\(reason)); asking your Macs (self)")
            switch try await send(.mine) {
            case .answer(let response): return response
            case .refusal(let upstream, let bytes):
                guard LocalRouterPolicy.yourMacsCouldNotTakeIt(status: upstream.status) else {
                    return relayError(upstream, body: bytes, hop: .mine, key: key)
                }
                return relayError(network.upstream, body: network.bytes, hop: .prefer, key: key)
            }
        case .myMacs:
            // A `self` hop that could only come back to this Mac is not sent: the coordinator can't leave one Mac
            // out of a `self` request, and would queue it here, where it can't be taken now, for 120 s.
            if let model, await selfHopWouldReturnHere(model: model, key: key) {
                log("this Mac can't take the request and is the only one of your Macs serving its model; not passed on")
                return thisMacOnly(local, model: model)
            }
            log("this Mac answered \(local.status.code); passing the request on (self)")
            switch try await send(.mine) {
            case .answer(let response): return response
            case .refusal(let upstream, let bytes): return relayError(upstream, body: bytes, hop: .mine, key: key)
            }
        }
    }

    /// One upstream hop's outcome: an answer to relay as it is (a 2xx stream, or this Mac's 502 when the coordinator
    /// can't be reached), or the coordinator's refusal with its body read.
    private enum Hop {
        case answer(Response)
        case refusal(LocalRouterUpstreamResponse, ByteBuffer?)
    }

    private func send(_ hop: LocalRouterUpstreamRoute, path: String, body: ByteBuffer, clientHeaders: HTTPFields,
                      key: LocalRouterAccountKey) async throws -> Hop {
        let transport = await state.transport(makeTransport)
        let upstream: LocalRouterUpstreamResponse
        do {
            upstream = try await transport.send(upstreamRequest(
                hop: hop, path: path, body: body, clientHeaders: clientHeaders, key: key))
        } catch let error where error is CancellationError || Task.isCancelled {
            throw CancellationError()
        } catch LocalRouterUpstreamError.uploadBudgetExhausted {
            log("not passed on: \(LocalRouterUpstreamError.uploadBudgetExhausted)")
            var response = Self.errorResponse(.serviceUnavailable, message: "This Mac can't take this request, and "
                + "is already passing on as much request data as it holds at once. Retry in a moment.",
                code: "local_router_busy", allowWildcardCORS: config.localKeyRequired)
            response.headers[.retryAfter] = "1"
            response.headers[LocalRouterPolicy.routeUsedHeader] = hop.rawValue
            return .answer(response)
        } catch {
            log("Darkbloom could not be reached: \(Self.plain(error))")
            var response = Self.errorResponse(.badGateway, message: "This Mac can't take this request, and Darkbloom "
                + "could not be reached to pass it on: \(Self.plain(error)).", code: "darkbloom_unreachable",
                allowWildcardCORS: config.localKeyRequired)
            response.headers[LocalRouterPolicy.routeUsedHeader] = hop.rawValue
            return .answer(response)
        }
        if (200..<300).contains(upstream.status) { return .answer(relay(upstream, hop: hop)) }
        return .refusal(upstream, await Self.collect(upstream.body, limit: 1024 * 1024))
    }

    /// The request's `model`, for the checks before a `self` hop; nil when the body isn't a JSON object naming one.
    /// Read only from a request this Mac can't take.
    private static func model(in body: ByteBuffer) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: Data(buffer: body), options: [])) as? [String: Any]
        return object?["model"] as? String
    }

    /// `body` with its top-level `model` set to `model`; nil when the body isn't a JSON object, or holds a
    /// value Foundation's writer cannot write back out (`WritableJSON`).
    private static func replacingModel(in body: ByteBuffer, with model: String) -> ByteBuffer? {
        guard var object = (try? JSONSerialization.jsonObject(with: Data(buffer: body), options: [])) as? [String: Any]
        else { return nil }
        object["model"] = model
        guard let data = try? WritableJSON.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        else { return nil }
        return ByteBuffer(data: data)
    }

    /// Whether a request for `model` this Mac can't start now, for the memory requests already running hold, waits
    /// here for them (`OwnerMemoryWait`) rather than being refused at once for this router to pass on: unless the
    /// route reaches Macs that may take it now (the network, with `my-macs-first`; another of the owner's Macs
    /// serving the model, with `my-macs`). Read only when such a request would wait, so a request this Mac serves
    /// still never reads the config file or the Keychain.
    func waitsHereForMemory(model: String) async -> Bool {
        let effective = config.effectiveRoute()
        guard let key = effective.accountKey else { return true }
        switch Self.effectiveClientRoute(effective.route) {
        case .thisMac:
            return true
        case .myMacsFirst:
            return false
        case .myMacs:
            if await selfHopWouldReturnHere(model: model, key: key) { return true }
            // A Mac that takes coordinator work and serves the model counts itself, so a `self` hop that wouldn't
            // return here has another Mac to go to. One that doesn't (`--local`, `cluster local`) waits unless the
            // owner has a Mac serving it at all (a count the coordinator can't give counts as none).
            if config.takesCoordinatorWork { return false }
            return (await ownedProviderCount(model: model, key: key) ?? 0) == 0
        }
    }

    /// Whether a `self` request could land on this Mac: it takes coordinator work, it serves the model (or a build of
    /// the alias the request names), and the coordinator counts no other Mac of the owner's serving it. A count the
    /// coordinator can't give counts as none, so the `self` hop is skipped (fail closed).
    private func selfHopWouldReturnHere(model: String, key: LocalRouterAccountKey) async -> Bool {
        guard config.takesCoordinatorWork else { return false }
        let local = Set(await localModels())
        var servedHere = local.contains(model)
        if !servedHere, let catalog = await catalog() {
            servedHere = !local.isDisjoint(with: catalog.builds(of: model))
        }
        guard servedHere else { return false }
        return (await ownedProviderCount(model: model, key: key) ?? 0) < 2
    }

    private func upstreamRequest(hop: LocalRouterUpstreamRoute, path: String, body: ByteBuffer,
                                 clientHeaders: HTTPFields, key: LocalRouterAccountKey) -> LocalRouterUpstreamRequest {
        // Only what the coordinator needs: the client's own key and route header are never forwarded.
        let url = upstreamURL(path)
        var headers = baseHeaders(key: key, url: url)
        headers[LocalRouterPolicy.routeHeader.rawName] = hop.rawValue
        headers["Content-Type"] = clientHeaders[.contentType] ?? "application/json"
        headers["Accept"] = clientHeaders[.accept] ?? "*/*"
        return LocalRouterUpstreamRequest(url: url, method: "POST", headers: headers, body: body,
                                          connectTimeout: timing.connect, idleTimeout: timing.idle)
    }

    private func baseHeaders(key: LocalRouterAccountKey?, url: URL) -> [String: String] {
        var headers = ["Accept-Encoding": "identity",
                       "User-Agent": "\(BuildEnvironment.current.cliName)-local-router/\(ProviderCore.version)"]
        // The one place the account key leaves its store: this header, to the coordinator `route key` saved it for
        // only (`effectiveRoute` checks this too; the transport follows no redirect).
        if let key, key.issued(to: url) { headers["Authorization"] = "Bearer " + key.secret }
        return headers
    }

    private func upstreamURL(_ pathAndQuery: String) -> URL {
        URL(string: config.upstreamBaseURL.absoluteString + pathAndQuery) ?? config.upstreamBaseURL
    }

    /// A streamed or collected answer, passed through chunk by chunk as it arrives. A client that leaves stops the
    /// request at the coordinator (on `prefer` the network would go on generating, billed): when a chunk can't be
    /// written, and when its connection closes, even while no chunk flows (the request's disconnect scope, which this
    /// Mac's own streams use too). The server allows input half-close, so a client's normal close (a FIN) is noticed
    /// only when a chunk can't be delivered; a reset is noticed at once. A client that stops reading but stays
    /// connected holds the relay at its write while the answer waits in the transport, which stops the request past
    /// its backlog ceiling (`URLSessionLocalRouterTransport.backlogCeiling`); the next read then ends this body with
    /// an error, never as whole.
    private func relay(_ upstream: LocalRouterUpstreamResponse, hop: LocalRouterUpstreamRoute) -> Response {
        let body = upstream.body, cancel = upstream.cancel
        let scope = LocalRequestCancellation.current
        let registration = scope?.register(cancel)
        return Response(status: .init(code: upstream.status), headers: relayedHeaders(upstream, hop: hop),
                        body: ResponseBody { writer in
                            var ended = false
                            defer {
                                registration?.remove()
                                if !ended { cancel() }
                                withExtendedLifetime(scope) {}
                            }
                            for try await chunk in body { try await writer.write(chunk) }
                            try await writer.finish(nil)
                            ended = true
                        })
    }

    /// The coordinator's refusal as it sent it (status, body, `Retry-After`), with three exceptions: the account key is
    /// never echoed; a refused account key is this Mac's problem, not the client's (502, not 401); and a 402 on the
    /// network hop says first that the network fallback was refused, and why
    /// (`LocalRouterPolicy.networkRefusalPrefix`).
    private func relayError(_ upstream: LocalRouterUpstreamResponse, body: ByteBuffer?,
                            hop: LocalRouterUpstreamRoute, key: LocalRouterAccountKey) -> Response {
        guard var bytes = body else {
            var response = Self.errorResponse(.badGateway, message: "Darkbloom answered \(upstream.status) with an "
                + "error this Mac could not read.", code: "darkbloom_error_unreadable",
                allowWildcardCORS: config.localKeyRequired)
            response.headers[LocalRouterPolicy.routeUsedHeader] = hop.rawValue
            return response
        }
        bytes = Self.redacting(key.secret, in: bytes)
        if upstream.status == 401 || upstream.status == 403 {
            log("Darkbloom refused the saved account key; save a new one with `\(BuildEnvironment.current.cliName) route key`")
            let detail = Self.errorMessage(in: bytes).map { " (\($0))" } ?? ""
            var response = Self.errorResponse(.badGateway, message: "Darkbloom refused this Mac's saved account key"
                + "\(detail). Save a new one with `\(BuildEnvironment.current.cliName) route key`.",
                code: "account_key_refused",
                allowWildcardCORS: config.localKeyRequired)
            response.headers[LocalRouterPolicy.routeUsedHeader] = hop.rawValue
            return response
        }
        if upstream.status == 402, hop == .prefer, let clarified = Self.prefixingMessage(
            in: bytes, with: LocalRouterPolicy.networkRefusalPrefix(errorType: Self.errorType(in: bytes))) {
            bytes = clarified
        }
        return Response(status: .init(code: upstream.status), headers: relayedHeaders(upstream, hop: hop),
                        body: .init(byteBuffer: bytes))
    }

    private func relayedHeaders(_ upstream: LocalRouterUpstreamResponse, hop: LocalRouterUpstreamRoute) -> HTTPFields {
        var headers = HTTPFields()
        // Never the coordinator's `X-Provider-Id`: the answer names no Mac.
        for name in ["content-type", "cache-control", "retry-after", "x-request-id", "x-inference-job-id"] {
            if let value = upstream.headers[name], let field = HTTPField.Name(name) { headers[field] = value }
        }
        headers[LocalRouterPolicy.servedByHeader] = LocalRouterPolicy.darkbloom
        headers[LocalRouterPolicy.routeUsedHeader] = hop.rawValue
        if config.localKeyRequired { headers[.accessControlAllowOrigin] = "*" }
        return headers
    }

    /// This Mac's refusal, said plainly, when its request was not passed on because only this Mac could take it.
    private func thisMacOnly(_ local: Response, model: String) -> Response {
        var response = Self.errorResponse(local.status, message: "This Mac can't take this request right now, and "
            + "none of your other Macs serves \(model), so it was not passed on.", code: "this_mac_only",
            allowWildcardCORS: config.localKeyRequired)
        if let retryAfter = local.headers[.retryAfter] { response.headers[.retryAfter] = retryAfter }
        response.headers[LocalRouterPolicy.servedByHeader] = LocalRouterPolicy.thisMac
        return response
    }

    /// This Mac's refusal, said plainly, when `wanted` would pass the request on but no account key is saved for this
    /// coordinator: the saved `my-macs` or `my-macs-first`, or the route a key gave until `route key --remove`. It
    /// keeps this Mac's status and `Retry-After`. The log says it once, until a key is read again; neither names the key.
    private func needsAccountKey(_ local: Response, model: String?, route wanted: LocalSettings.Route,
                                 forAnotherCoordinator: Bool, request: Request) -> Response {
        let route = Self.effectiveClientRoute(wanted, request: request)
        let cli = BuildEnvironment.current.cliName
        if config.keyCache.missingKeyNoted() {
            let missing = forAnotherCoordinator ? "the saved one isn't saved for this coordinator" : "none is saved"
            log("a request this Mac can't take stays on this Mac: reaching \(Self.reach(route)) needs an account key, "
                + "and \(missing) (`\(cli) route key` saves one)")
        }
        let refusal = local.status == .notFound ? "This Mac doesn't serve \(model ?? "the requested model")"
            : "This Mac can't take this request right now"
        var response = Self.errorResponse(local.status, message: "\(refusal), and reaching \(Self.reach(route)) needs an "
            + "account key: run `\(cli) route key`.", code: "account_key_needed",
            allowWildcardCORS: config.localKeyRequired)
        if let retryAfter = local.headers[.retryAfter] { response.headers[.retryAfter] = retryAfter }
        response.headers[LocalRouterPolicy.servedByHeader] = LocalRouterPolicy.thisMac
        return response
    }

    /// Where `route` passes a request on, in plain words.
    private static func reach(_ route: LocalSettings.Route) -> String {
        route == .myMacsFirst ? "your other Macs or the Darkbloom network" : "your other Macs"
    }

    // MARK: - Models

    func models<Inner: HTTPResponder>(_ request: Request, context: Inner.Context, inner: Inner) async throws -> Response {
        let local = try await inner.respond(to: request, context: context)
        guard local.status == .ok, let data = await Self.collect(local.body, limit: 4 * 1024 * 1024),
              let list = try? JSONDecoder().decode(LocalRouterModelList.self, from: Data(buffer: data))
        else { return local }
        var localLimits: [String: LocalModelLimits] = [:]
        for entry in list.data { localLimits[entry.id] = await self.localLimits(entry.id) }
        var upstream: [(ownedBy: String, entries: [LocalRouterModelEntry])] = []
        var catalog: LocalRouterCatalog?
        let effective = config.effectiveRoute()
        let route = Self.effectiveClientRoute(effective.route, request: request)
        if let key = effective.accountKey {
            async let catalogRead = self.catalog()
            async let mine = upstreamModels(view: .mine, key: key)
            async let network = route == .myMacsFirst ? upstreamModels(view: .network, key: key) : []
            catalog = await catalogRead
            upstream = [(LocalRouterPolicy.myMacs, await mine), (LocalRouterPolicy.darkbloom, await network)]
        }
        let merged = LocalRouterModelMerge.merge(local: list.data, upstream: upstream, localLimits: localLimits,
                                                 catalog: catalog)
        let encoded = try JSONEncoder().encode(LocalRouterModelList(data: merged))
        var headers: HTTPFields = [.contentType: "application/json"]
        if config.localKeyRequired { headers[.accessControlAllowOrigin] = "*" }
        return Response(status: .ok, headers: headers,
                        body: .init(byteBuffer: ByteBuffer(data: encoded)))
    }

    /// The coordinator's model lists the router merges after this Mac's.
    enum UpstreamView: Sendable {
        /// The owner's live models, read with `X-Darkbloom-Route: self`: listed as `my-macs`.
        case mine
        /// The public list, which `prefer` falls back to: listed as `darkbloom`, with `my-macs-first` only.
        case network
    }

    /// The coordinator's model list for the owner (`self`) or the public one, cached for `listTTL`.
    private func upstreamModels(view: UpstreamView, key: LocalRouterAccountKey) async -> [LocalRouterModelEntry] {
        let cacheKey = "\(view)|" + Self.fingerprint(key.secret)
        return await state.lists.value(for: cacheKey, ttl: timing.listTTL, failureTTL: timing.failureTTL) {
            let read = self.modelsRequest("/v1/models", key: key, route: view == .mine ? .mine : nil)
            guard let data = await self.get(read),
                  let list = try? JSONDecoder().decode(LocalRouterModelList.self, from: Data(buffer: data))
            else { return nil }
            return list.data
        } ?? []
    }

    /// The Darkbloom catalog's limits and aliases (keyless), cached for `catalogTTL`. Read only when the route dials out.
    private func catalog() async -> LocalRouterCatalog? {
        await state.catalog.value(for: "catalog", ttl: timing.catalogTTL, failureTTL: timing.failureTTL) {
            guard let data = await self.get(self.modelsRequest("/v1/models/catalog?include_aliases=1", key: nil))
            else { return nil }
            return LocalRouterCatalog.decode(Data(buffer: data))
        }
    }

    /// How many of the owner's Macs serve `model` now, by the coordinator's `self` view of that one model (a Mac
    /// paused for its owner counts); 0 when none does; nil when the coordinator could not say. Reused for
    /// `ownedCountTTL`, so a burst of passed-on requests reads it once; a failed read is asked again.
    private func ownedProviderCount(model: String, key: LocalRouterAccountKey) async -> Int? {
        guard let escaped = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return await state.counts.value(for: model + "|" + Self.fingerprint(key.secret), ttl: timing.ownedCountTTL,
                                        failureTTL: .zero) {
            let transport = await self.state.transport(self.makeTransport)
            let read = self.modelsRequest("/v1/models/" + escaped, key: key, route: .mine)
            guard let response = try? await transport.send(read) else { return nil }
            let body = await Self.collect(response.body, limit: 1024 * 1024)
            if response.status == 404 { return 0 }
            guard response.status == 200, let body,
                  let entry = try? JSONDecoder().decode(LocalRouterOwnedModel.self, from: Data(buffer: body))
            else { return nil }
            return entry.providerCount
        }
    }

    /// A GET of one of the coordinator's model views, with `timing.list` to connect and between bytes: the account
    /// key (none for the keyless catalog) and, for the owner's own view, `X-Darkbloom-Route: self`.
    private func modelsRequest(_ pathAndQuery: String, key: LocalRouterAccountKey?, route: LocalRouterUpstreamRoute? = nil)
        -> LocalRouterUpstreamRequest {
        let url = upstreamURL(pathAndQuery)
        var headers = baseHeaders(key: key, url: url)
        headers["Accept"] = "application/json"
        if let route { headers[LocalRouterPolicy.routeHeader.rawName] = route.rawValue }
        return LocalRouterUpstreamRequest(url: url, method: "GET", headers: headers, body: nil,
                                          connectTimeout: timing.list, idleTimeout: timing.list)
    }

    /// The body of a small GET when the coordinator answered 200, whole within `timing.list`; nil otherwise.
    private func get(_ request: LocalRouterUpstreamRequest) async -> ByteBuffer? {
        let transport = await state.transport(makeTransport)
        let deadline = timing.list
        return await withTaskGroup(of: ByteBuffer?.self) { group in
            group.addTask {
                guard let response = try? await transport.send(request), response.status == 200 else { return nil }
                return await Self.collect(response.body, limit: 4 * 1024 * 1024)
            }
            group.addTask {
                try? await Task.sleep(for: deadline)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: - Helpers

    /// The whole body, or nil past `limit` bytes or on a read error.
    static func collect(_ body: AsyncThrowingStream<ByteBuffer, Error>, limit: Int) async -> ByteBuffer? {
        var collected = ByteBuffer()
        do {
            for try await chunk in body {
                guard collected.readableBytes + chunk.readableBytes <= limit else { return nil }
                collected.writeImmutableBuffer(chunk)
            }
        } catch {
            return nil
        }
        return collected
    }

    /// A response body this Mac's engine made (a JSON list or error), read whole.
    static func collect(_ body: ResponseBody, limit: Int) async -> ByteBuffer? {
        let sink = CollectingBodySink(limit: limit)
        do {
            try await body.write(CollectingBodyWriter(sink: sink))
        } catch {
            return nil
        }
        return sink.buffer
    }

    static func errorResponse(_ status: HTTPResponse.Status, message: String, code: String? = nil,
                              allowWildcardCORS: Bool = true) -> Response {
        var error: [String: Any] = ["message": message, "type": status.code >= 500 ? "server_error" : "invalid_request_error"]
        if let code { error["code"] = code }
        let data = (try? JSONSerialization.data(withJSONObject: ["error": error], options: [.sortedKeys]))
            ?? Data(#"{"error":{"message":"local router error","type":"server_error"}}"#.utf8)
        var headers: HTTPFields = [.contentType: "application/json"]
        if allowWildcardCORS { headers[.accessControlAllowOrigin] = "*" }
        return Response(status: status, headers: headers,
                        body: .init(byteBuffer: ByteBuffer(data: data)))
    }

    static func redacting(_ key: String, in body: ByteBuffer) -> ByteBuffer {
        guard !key.isEmpty, let text = body.getString(at: body.readerIndex, length: body.readableBytes),
              text.contains(key) else { return body }
        return ByteBuffer(string: text.replacingOccurrences(of: key, with: "[account key]"))
    }

    /// The `error.type` of an OpenAI error body: why the coordinator refused.
    static func errorType(in body: ByteBuffer) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(buffer: body)) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return nil }
        return error["type"] as? String
    }

    static func errorMessage(in body: ByteBuffer) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(buffer: body)) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return nil }
        return error["message"] as? String
    }

    /// The same JSON error with `prefix` before its `message`; nil when the body is not an OpenAI error object.
    static func prefixingMessage(in body: ByteBuffer, with prefix: String) -> ByteBuffer? {
        guard var object = try? JSONSerialization.jsonObject(with: Data(buffer: body)) as? [String: Any],
              var error = object["error"] as? [String: Any] else { return nil }
        error["message"] = prefix + ((error["message"] as? String) ?? "")
        object["error"] = error
        guard let data = try? WritableJSON.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return ByteBuffer(data: data)
    }

    static func plain(_ error: Error) -> String {
        if let error = error as? LocalRouterUpstreamError { return error.description }
        return "Darkbloom could not be reached"
    }

    /// Cache identity of a key, so a new key reads anew. Never logged.
    static func fingerprint(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// The router's mutable state: the upstream client, made by the first request that needs it, and the caches.
private actor LocalRouterState {
    private var transport: (any LocalRouterTransport)?
    let lists = LocalRouterCache<[LocalRouterModelEntry]>()
    let catalog = LocalRouterCache<LocalRouterCatalog>()
    let counts = LocalRouterCache<Int>()

    func transport(_ make: @Sendable () -> any LocalRouterTransport) -> any LocalRouterTransport {
        if let transport { return transport }
        let made = make()
        transport = made
        return made
    }
}

/// A small read-through cache: one read in flight per key, its result kept for `ttl` (a failure for `failureTTL`).
actor LocalRouterCache<Value: Sendable> {
    private struct Entry {
        let id: UUID
        let read: Task<Value?, Never>
        var expires: ContinuousClock.Instant?
    }
    private var entries: [String: Entry] = [:]

    func value(for key: String, ttl: Duration, failureTTL: Duration,
               read: @escaping @Sendable () async -> Value?) async -> Value? {
        if let entry = entries[key], entry.expires.map({ ContinuousClock.now < $0 }) ?? true {
            return await entry.read.value
        }
        let entry = Entry(id: UUID(), read: Task { await read() }, expires: nil)
        entries[key] = entry
        let value = await entry.read.value
        if entries[key]?.id == entry.id {
            entries[key]?.expires = ContinuousClock.now.advanced(by: value == nil ? failureTTL : ttl)
        }
        return value
    }
}

private final class CollectingBodySink: @unchecked Sendable {
    let limit: Int
    var buffer = ByteBuffer()
    init(limit: Int) { self.limit = limit }
}

private struct CollectingBodyWriter: ResponseBodyWriter {
    let sink: CollectingBodySink

    struct TooLarge: Error {}

    mutating func write(_ buffer: ByteBuffer) async throws {
        guard sink.buffer.readableBytes + buffer.readableBytes <= sink.limit else { throw TooLarge() }
        sink.buffer.writeImmutableBuffer(buffer)
    }

    consuming func finish(_ trailingHeaders: HTTPFields?) async throws {}
}
