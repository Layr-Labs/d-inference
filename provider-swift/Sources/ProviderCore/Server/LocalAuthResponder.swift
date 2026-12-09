import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

/// Bearer-token auth for the local (direct-mode) OpenAI server. Wraps the
/// upstream router so every inference route requires `Authorization: Bearer
/// <token>`, closing the "any local process / hostile webpage can use my GPU"
/// hole that an unauthenticated loopback server (with `CORS: *`) has.
///
/// Exemptions: `OPTIONS` preflights (so CORS still works) and `GET /health` /
/// `GET /` (liveness, no secret). When `token` is nil or empty (`--no-auth`),
/// bearer auth is skipped, but the responder still enforces loopback `Host` /
/// `:authority`, loopback-or-absent `Origin`, and rejects `Sec-Fetch-Site:
/// cross-site` with `403` (and no CORS headers) to block DNS rebinding and
/// blind cross-origin browser requests. Authenticated `401` responses carry
/// `Access-Control-Allow-Origin: *` so browser clients can read the error body.
public struct LocalAuthResponder<Inner: HTTPResponder>: HTTPResponder {
    public typealias Context = Inner.Context

    public let inner: Inner
    public let token: String?
    /// A pair's API: the pair's key, taken beside `token` (`LocalInferenceHTTPConfig.pairToken`).
    public let pairToken: String?

    public init(inner: Inner, token: String?, pairToken: String? = nil) {
        self.inner = inner
        self.token = token
        self.pairToken = pairToken
    }

    public func respond(to request: Request, context: Context) async throws -> Response {
        if !LocalAuthPolicy.requiresAuth(token: token) {
            if let refusal = LocalAuthPolicy.noAuthRefusal(
                request: request,
                hasNetworkPeer: LocalHTTPClient.hasNetworkPeer
            ) {
                return LocalAuthPolicy.noAuthRefusalResponse(refusal)
            }
            return try await inner.respond(to: request, context: context)
        }
        let authorization = request.headers[.authorization]
        guard LocalAuthPolicy.authorize(
            method: request.method,
            path: request.uri.path,
            authorizationHeader: authorization,
            token: token,
            pairToken: pairToken
        ) else { return LocalAuthPolicy.unauthorizedResponse() }
        if let token, let pairToken, !pairToken.isEmpty, let authorization,
           !LocalAuthPolicy.constantTimeEquals(pairToken, token),
           LocalAuthPolicy.constantTimeEquals(authorization, "Bearer \(pairToken)") {
            return try await LocalHTTPClient.$fromAnotherMachine.withValue(true) {
                try await LocalHTTPClient.$paidNetworkFallbackPermitted.withValue(false) {
                    try await inner.respond(to: request, context: context)
                }
            }
        }
        return try await inner.respond(to: request, context: context)
    }
}

/// The pure local-auth policy, factored out of the generic responder so it can
/// be unit-tested directly (no HTTP stack, no valid `Inner` type required).
public enum LocalAuthPolicy {
    /// True when local API-key authentication is required (non-empty token).
    public static func requiresAuth(token: String?) -> Bool {
        !(token ?? "").isEmpty
    }

    public enum NoAuthRequestRefusal: Equatable, Sendable {
        case invalidHost
        case crossOrigin
    }

    private static let secFetchSiteHeader = HTTPField.Name("Sec-Fetch-Site")!

    /// Checks whether an unauthenticated (`--no-auth`) request is permitted:
    ///   * `Host` / `:authority` must name a loopback host (`127.0.0.0/8`,
    ///     `::1`, or `localhost`), and cannot be omitted over a network socket.
    ///   * `Sec-Fetch-Site` must not contain `cross-site`.
    ///   * Any `Origin` header present must be an `http(s)` loopback origin.
    static func noAuthRefusal(request: Request, hasNetworkPeer: Bool) -> NoAuthRequestRefusal? {
        if !isLoopbackHostAuthorized(request: request, hasNetworkPeer: hasNetworkPeer) {
            return .invalidHost
        }
        let originHeaders = request.headers.filter { $0.name == .origin }.map(\.value)
        let fetchSiteHeaders = request.headers.filter { $0.name == secFetchSiteHeader }.map(\.value)
        if !isLoopbackOriginAuthorized(originHeaders: originHeaders, fetchSiteHeaders: fetchSiteHeaders) {
            return .crossOrigin
        }
        return nil
    }

    /// Checks `Host` / `:authority` on an unauthenticated (`--no-auth`) request
    /// to block DNS rebinding against loopback. Every present value must name a
    /// loopback host (`127.0.0.0/8`, `::1`, or `localhost`) with an optional
    /// valid port; over a network socket (`hasNetworkPeer == true`) a missing
    /// `Host` / `:authority` is also rejected.
    static func isLoopbackHostAuthorized(request: Request, hasNetworkPeer: Bool) -> Bool {
        let hostHeaders = request.headers.filter { $0.name.canonicalName == "host" }.map(\.value)
        return isLoopbackHostAuthorized(
            authority: request.head.authority,
            hostHeaders: hostHeaders,
            hasNetworkPeer: hasNetworkPeer
        )
    }

    public static func isLoopbackHostAuthorized(
        authority: String?,
        hostHeaders: [String],
        hasNetworkPeer: Bool
    ) -> Bool {
        var values: [String] = []
        if let authority { values.append(authority) }
        values.append(contentsOf: hostHeaders)
        if values.isEmpty { return !hasNetworkPeer }
        return values.allSatisfy(LocalBindPolicy.isLoopbackHostHeader)
    }

    /// Checks `Origin` and `Sec-Fetch-Site` on an unauthenticated (`--no-auth`)
    /// request to block blind cross-origin browser requests (such as `text/plain`
    /// form/fetch POSTs that skip CORS preflight). Absent `Origin` and loopback
    /// `http(s)` origins are allowed unless `Sec-Fetch-Site` reports `cross-site`.
    public static func isLoopbackOriginAuthorized(
        originHeaders: [String],
        fetchSiteHeaders: [String]
    ) -> Bool {
        for raw in fetchSiteHeaders {
            for token in raw.split(separator: ",") {
                if token.trimmingCharacters(in: .whitespaces).lowercased() == "cross-site" {
                    return false
                }
            }
        }
        return originHeaders.allSatisfy(LocalBindPolicy.isLoopbackOrigin)
    }

    static let forbiddenHostBody = Data(
        #"{"error":{"message":"non-loopback Host header rejected when local API authentication is disabled (--no-auth)","type":"invalid_request_error","code":"invalid_host"}}"#.utf8
    )

    static let forbiddenCrossOriginBody = Data(
        #"{"error":{"message":"cross-origin browser request rejected when local API authentication is disabled (--no-auth)","type":"invalid_request_error","code":"cross_origin_forbidden"}}"#.utf8
    )

    static func noAuthRefusalResponse(_ refusal: NoAuthRequestRefusal) -> Response {
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        let body = switch refusal {
        case .invalidHost: forbiddenHostBody
        case .crossOrigin: forbiddenCrossOriginBody
        }
        return Response(
            status: .forbidden,
            headers: headers,
            body: .init(byteBuffer: ByteBuffer(bytes: body))
        )
    }

    /// Authorization decision:
    ///   * nil/empty token              → open (no auth configured)
    ///   * OPTIONS                      → allowed (CORS preflight)
    ///   * GET/HEAD /health, /v1/health, / → allowed (liveness)
    ///   * else                         → requires `Bearer <token>`, or on a pair's API `Bearer <pairToken>`
    ///                                    (constant-time)
    static func authorize(
        method: HTTPRequest.Method,
        path: String,
        authorizationHeader: String?,
        token: String?,
        pairToken: String? = nil
    ) -> Bool {
        guard let token, !token.isEmpty else { return true }
        if method == .options { return true }
        let isLiveness = path == "/health" || path == "/v1/health" || path == "/"
        if isLiveness, method == .get || method == .head { return true }
        guard let header = authorizationHeader else { return false }
        let prefix = "Bearer "
        guard header.hasPrefix(prefix) else { return false }
        let provided = String(header.dropFirst(prefix.count))
        // Both keys are always compared: the time taken says nothing of which one came close.
        let pairToken = pairToken ?? ""
        let matchesOwn = constantTimeEquals(provided, token)
        let matchesPair = constantTimeEquals(provided, pairToken) && !pairToken.isEmpty
        return matchesOwn || matchesPair
    }

    /// Length-checked constant-time comparison. Tokens are fixed-length, so the
    /// early length check leaks nothing useful.
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in ab.indices { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    /// The 401's body. A pair's relay answers it too, word for word, to a caller without a key while it can't pass the
    /// request on (`ClusterLocalRelay.Refusals.unauthorized`).
    static var unauthorizedBody: Data {
        Data(#"{"error":{"message":"missing or invalid local API key — get it from `\#(BuildEnvironment.current.cliName) local`","type":"authentication_error"}}"#.utf8)
    }

    static func unauthorizedResponse() -> Response {
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        headers[.wwwAuthenticate] = "Bearer"
        headers[.accessControlAllowOrigin] = "*"
        return Response(status: .unauthorized, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: unauthorizedBody)))
    }
}
