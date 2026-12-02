import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import MLXLMServer
import NIOCore
import Testing
@testable import ProviderCore

@Suite("Local --no-auth bind, CORS, Origin, and Host hardening")
struct LocalNoAuthHardeningTests {
    // MARK: - Bind policy

    @Test("refuses --no-auth on non-loopback bind addresses", arguments: [
        "0.0.0.0",
        "::",
        "[::]",
        "100.64.0.5",
        "192.168.1.10",
        "10.0.0.1",
        "evil.example",
        "127.0.0.1.evil.example",
        "",
        "   ",
    ])
    func noAuthRefusesNonLoopbackBind(host: String) {
        #expect(!LocalBindPolicy.isLoopbackAddress(host))
        #expect(throws: LocalBindPolicy.NoAuthBindRefusal(bind: host)) {
            try LocalBindPolicy.validateBind(host: host, authRequired: false)
        }
    }

    @Test("allows --no-auth on loopback bind addresses", arguments: [
        "127.0.0.1",
        "127.0.0.2",
        "127.255.255.254",
        "::1",
        "[::1]",
        "localhost",
        "LOCALHOST",
    ])
    func noAuthAllowsLoopbackBind(host: String) throws {
        #expect(LocalBindPolicy.isLoopbackAddress(host))
        try LocalBindPolicy.validateBind(host: host, authRequired: false)
    }

    @Test("authenticated mode keeps LAN and tailnet binds allowed", arguments: [
        "0.0.0.0",
        "::",
        "100.64.0.5",
        "192.168.1.10",
        "127.0.0.1",
        "::1",
        "localhost",
    ])
    func authenticatedModeAllowsAnyBind(host: String) throws {
        try LocalBindPolicy.validateBind(host: host, authRequired: true)
    }

    @Test("StandaloneServer.start refuses --no-auth on 0.0.0.0 before binding")
    func standaloneServerStartRefusesNoAuthNonLoopback() async {
        let server = StandaloneServer(
            config: StandaloneServerConfig(port: 0, host: "0.0.0.0", authToken: nil)
        )
        await #expect(throws: LocalBindPolicy.NoAuthBindRefusal(bind: "0.0.0.0")) {
            try await server.start()
        }
    }

    // MARK: - Host header policy

    @Test("accepts loopback Host headers with optional valid port", arguments: [
        "127.0.0.1",
        "127.0.0.1:8000",
        "127.0.0.2:65535",
        "localhost",
        "LOCALHOST:8001",
        "[::1]",
        "[::1]:8001",
    ])
    func loopbackHostHeadersAccepted(header: String) {
        #expect(LocalBindPolicy.isLoopbackHostHeader(header))
        #expect(LocalAuthPolicy.isLoopbackHostAuthorized(
            authority: header, hostHeaders: [], hasNetworkPeer: true))
    }

    @Test("rejects non-loopback and malformed Host headers", arguments: [
        "evil.example",
        "evil.example:8000",
        "127.0.0.1.evil.example",
        "localhost.evil.example:8000",
        "0.0.0.0",
        "0.0.0.0:8000",
        "[::]:8000",
        "100.64.0.5:8001",
        "192.168.1.10:8001",
        "user@127.0.0.1",
        "127.0.0.1/path",
        "127.0.0.1:0",
        "127.0.0.1:08000",
        "127.0.0.1:70000",
        "127.0.0.1:",
        "[::1",
        "",
        "   ",
    ])
    func nonLoopbackHostHeadersRejected(header: String) {
        #expect(!LocalBindPolicy.isLoopbackHostHeader(header))
        #expect(!LocalAuthPolicy.isLoopbackHostAuthorized(
            authority: header, hostHeaders: [], hasNetworkPeer: true))
        #expect(!LocalAuthPolicy.isLoopbackHostAuthorized(
            authority: nil, hostHeaders: [header], hasNetworkPeer: false))
    }

    @Test("missing Host header is rejected over a network socket and tolerated in-process")
    func missingHostHeaderRequiresInProcessChannel() {
        #expect(!LocalAuthPolicy.isLoopbackHostAuthorized(
            authority: nil, hostHeaders: [], hasNetworkPeer: true))
        #expect(LocalAuthPolicy.isLoopbackHostAuthorized(
            authority: nil, hostHeaders: [], hasNetworkPeer: false))
        #expect(!LocalAuthPolicy.isLoopbackHostAuthorized(
            authority: "127.0.0.1:8001", hostHeaders: ["evil.example"], hasNetworkPeer: true))
    }

    // MARK: - Origin & Sec-Fetch-Site policy

    @Test("accepts loopback http(s) Origin headers", arguments: [
        "http://127.0.0.1",
        "http://127.0.0.1:3000",
        "https://127.0.0.1:8443",
        "http://127.0.0.2:8001",
        "http://localhost",
        "https://localhost:3000",
        "HTTP://LOCALHOST:5173",
        "http://[::1]",
        "https://[::1]:8443",
    ])
    func loopbackOriginHeadersAccepted(origin: String) {
        #expect(LocalBindPolicy.isLoopbackOrigin(origin))
        #expect(LocalAuthPolicy.isLoopbackOriginAuthorized(
            originHeaders: [origin], fetchSiteHeaders: ["same-origin"]))
        #expect(LocalAuthPolicy.isLoopbackOriginAuthorized(
            originHeaders: [origin], fetchSiteHeaders: ["same-site"]))
        #expect(LocalAuthPolicy.isLoopbackOriginAuthorized(
            originHeaders: [origin], fetchSiteHeaders: ["none"]))
        #expect(LocalAuthPolicy.isLoopbackOriginAuthorized(
            originHeaders: [origin], fetchSiteHeaders: []))
    }

    @Test("rejects non-loopback, null, and malformed Origin headers", arguments: [
        "null",
        "https://evil.example",
        "http://evil.example:8000",
        "http://127.0.0.1.evil.example",
        "http://localhost.evil.example:8000",
        "http://evil.localhost:8000",
        "http://0.0.0.0:8000",
        "http://[::]:8000",
        "http://100.64.0.5:8001",
        "http://::1",
        "http:// 127.0.0.1:8000",
        "http://user@127.0.0.1:8000",
        "http://127.0.0.1:8000/path",
        "http://127.0.0.1:8000?query",
        "http://127.0.0.1:8000#frag",
        "darkbloom://app",
        "file://",
        "ftp://127.0.0.1",
        "",
        "   ",
    ])
    func nonLoopbackOriginHeadersRejected(origin: String) {
        #expect(!LocalBindPolicy.isLoopbackOrigin(origin))
        #expect(!LocalAuthPolicy.isLoopbackOriginAuthorized(
            originHeaders: [origin], fetchSiteHeaders: []))
    }

    @Test("rejects Sec-Fetch-Site: cross-site regardless of Origin")
    func secFetchSiteCrossSiteRejected() {
        #expect(LocalAuthPolicy.isLoopbackOriginAuthorized(originHeaders: [], fetchSiteHeaders: []))
        #expect(LocalAuthPolicy.isLoopbackOriginAuthorized(originHeaders: [], fetchSiteHeaders: ["same-origin"]))
        #expect(LocalAuthPolicy.isLoopbackOriginAuthorized(originHeaders: [], fetchSiteHeaders: ["same-site"]))
        #expect(LocalAuthPolicy.isLoopbackOriginAuthorized(originHeaders: [], fetchSiteHeaders: ["none"]))
        #expect(!LocalAuthPolicy.isLoopbackOriginAuthorized(originHeaders: [], fetchSiteHeaders: ["cross-site"]))
        #expect(!LocalAuthPolicy.isLoopbackOriginAuthorized(originHeaders: [], fetchSiteHeaders: ["CROSS-SITE"]))
        #expect(!LocalAuthPolicy.isLoopbackOriginAuthorized(
            originHeaders: ["http://127.0.0.1:3000"], fetchSiteHeaders: ["cross-site"]))
        #expect(!LocalAuthPolicy.isLoopbackOriginAuthorized(
            originHeaders: [], fetchSiteHeaders: ["same-origin, cross-site"]))
        #expect(!LocalAuthPolicy.isLoopbackOriginAuthorized(
            originHeaders: ["http://127.0.0.1:3000", "https://evil.example"], fetchSiteHeaders: []))
    }

    // MARK: - HTTP responder behavior (--no-auth vs authenticated)

    private func makeTestApp(
        authToken: String?,
        tracker: LocalResponseTracker? = nil
    ) -> LocalInferenceApplication {
        makeLocalInferenceApplication(
            config: LocalInferenceHTTPConfig(host: "127.0.0.1", port: 0, authToken: authToken),
            defaultMaxTokens: 32,
            acquire: { id in
                throw MultiModelBatchSchedulerEngineError.modelNotLoaded(id)
            },
            tokenizerProvider: { _ in
                throw MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization
            },
            availableModels: { ["fixture-model"] },
            mtpSlots: { [] },
            responseTracker: tracker
        )
    }

    @Test("--no-auth omits wildcard CORS headers and rejects non-loopback Host, Origin, and Sec-Fetch-Site: cross-site with 403")
    func noAuthOmitsWildcardCORSAndBlocksCrossOriginAndDNSRebinding() async throws {
        let app = makeTestApp(authToken: nil)
        let hostHeader = HTTPField.Name("Host")!
        let secFetchSite = HTTPField.Name("Sec-Fetch-Site")!

        try await app.test(.router) { client in
            // Loopback Host with absent Origin or loopback Origin succeeds, without Access-Control-Allow-Origin: *.
            try await client.execute(
                uri: "/health",
                method: .get,
                headers: [hostHeader: "127.0.0.1:8001", .origin: "http://127.0.0.1:3000", secFetchSite: "same-site"]
            ) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
            }

            try await client.execute(
                uri: "/v1/models",
                method: .get,
                headers: [hostHeader: "localhost:8001"]
            ) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
            }

            // OPTIONS preflight with loopback Origin omits all permissive Access-Control-Allow-* headers under --no-auth.
            try await client.execute(
                uri: "/v1/chat/completions",
                method: .options,
                headers: [hostHeader: "127.0.0.1:8001", .origin: "http://localhost:3000"]
            ) { response in
                #expect(response.status == .noContent)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
                #expect(response.headers[.accessControlAllowMethods] == nil)
                #expect(response.headers[.accessControlAllowHeaders] == nil)
            }

            // Error responses under --no-auth omit Access-Control-Allow-Origin.
            try await client.execute(
                uri: "/v1/chat/completions",
                method: .post,
                headers: [.contentType: "application/json", hostHeader: "127.0.0.1:8001"],
                body: ByteBuffer(string: #"{"model":"missing","messages":[{"role":"user","content":"hi"}]}"#)
            ) { response in
                #expect(response.status == .notFound)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
            }

            // Blind cross-origin POST (e.g. text/plain skipping preflight) is rejected with 403 and no CORS headers.
            for badOrigin in ["https://evil.example", "null", "http://127.0.0.1.evil.example", "darkbloom://app"] {
                try await client.execute(
                    uri: "/v1/chat/completions",
                    method: .post,
                    headers: [.contentType: "text/plain", hostHeader: "127.0.0.1:8001", .origin: badOrigin],
                    body: ByteBuffer(string: #"{"model":"fixture-model","messages":[{"role":"user","content":"hi"}]}"#)
                ) { response in
                    #expect(response.status == .forbidden, "expected 403 for Origin: \(badOrigin)")
                    #expect(response.headers[.accessControlAllowOrigin] == nil)
                    let text = String(buffer: response.body)
                    let error = try JSONDecoder().decode(OpenAIErrorResponse.self, from: Data(text.utf8))
                    #expect(error.error.code == "cross_origin_forbidden")
                }
            }

            // Sec-Fetch-Site: cross-site is rejected even without an Origin header.
            try await client.execute(
                uri: "/v1/chat/completions",
                method: .post,
                headers: [.contentType: "text/plain", hostHeader: "127.0.0.1:8001", secFetchSite: "cross-site"],
                body: ByteBuffer(string: #"{"model":"fixture-model","messages":[{"role":"user","content":"hi"}]}"#)
            ) { response in
                #expect(response.status == .forbidden)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
                let text = String(buffer: response.body)
                let error = try JSONDecoder().decode(OpenAIErrorResponse.self, from: Data(text.utf8))
                #expect(error.error.code == "cross_origin_forbidden")
            }

            // DNS rebinding Host headers are rejected with 403 and no CORS headers.
            for badHost in ["evil.example", "evil.example:8001", "127.0.0.1.evil.example"] {
                try await client.execute(
                    uri: "/v1/models",
                    method: .get,
                    headers: [hostHeader: badHost]
                ) { response in
                    #expect(response.status == .forbidden, "expected 403 for Host: \(badHost)")
                    #expect(response.headers[.accessControlAllowOrigin] == nil)
                    let text = String(buffer: response.body)
                    let error = try JSONDecoder().decode(OpenAIErrorResponse.self, from: Data(text.utf8))
                    #expect(error.error.code == "invalid_host")
                }

                try await client.execute(
                    uri: "/v1/chat/completions",
                    method: .options,
                    headers: [hostHeader: badHost]
                ) { response in
                    #expect(response.status == .forbidden, "expected 403 on OPTIONS for Host: \(badHost)")
                    #expect(response.headers[.accessControlAllowOrigin] == nil)
                }
            }
        }
    }

    @Test("--no-auth over live loopback socket rejects non-loopback Host and cross-site Origin, and omits wildcard CORS")
    func noAuthLiveSocketEnforcesLoopbackHostAndOriginAndOmitsCORS() async throws {
        let app = makeTestApp(authToken: nil)
        let hostHeader = HTTPField.Name("Host")!
        let secFetchSite = HTTPField.Name("Sec-Fetch-Site")!

        try await app.test(.live) { client in
            try await client.execute(uri: "/health", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
            }

            try await client.execute(
                uri: "/v1/models",
                method: .get,
                headers: [hostHeader: "evil.example"]
            ) { response in
                #expect(response.status == .forbidden)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
            }

            try await client.execute(
                uri: "/v1/chat/completions",
                method: .post,
                headers: [.contentType: "text/plain", .origin: "https://evil.example", secFetchSite: "cross-site"],
                body: ByteBuffer(string: "{}")
            ) { response in
                #expect(response.status == .forbidden)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
            }
        }
    }

    @Test("--no-auth over a live socket refuses a request with no Host header with 403 invalid_host")
    func noAuthLiveSocketRefusesMissingHost() async throws {
        let app = makeTestApp(authToken: nil)
        try await app.test(.live) { client in
            let port = UInt16(try #require(client.port))
            // HTTP/1.0 allows a request without Host, so the server parses it and the policy decides
            // (`LocalAuthPolicy.noAuthRefusal` with `LocalHTTPClient.hasNetworkPeer` true). `.live` binds the server to
            // "localhost" (`::1` first on macOS), not to makeTestApp's 127.0.0.1, so the raw client dials "localhost" too.
            let refused = try await HTTPRawSocket.openLocalhost(
                port: port, request: Data("GET /v1/models HTTP/1.0\r\n\r\n".utf8))
            defer { refused.close() }
            let reply = try await refused.read(until: "invalid_host")
            let status = reply.prefix { $0 != "\r" }
            #expect(status.contains(" 403"), "\(status)")
            #expect(!reply.lowercased().contains("access-control-allow-origin"))

            // The same request naming a loopback Host is served.
            let served = try await HTTPRawSocket.openLocalhost(
                port: port, request: Data("GET /v1/models HTTP/1.0\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
            defer { served.close() }
            let ok = try await served.read(until: "fixture-model")
            #expect(ok.prefix { $0 != "\r" }.contains(" 200"))
        }
    }

    @Test("--no-auth drain refusal omits wildcard CORS and rejects non-loopback Host and cross-site requests")
    func noAuthDrainRefusalOmitsWildcardCORSAndRejectsBadHostOrOrigin() async throws {
        let tracker = LocalResponseTracker()
        tracker.setAccepting(false)
        let app = makeTestApp(authToken: nil, tracker: tracker)
        let hostHeader = HTTPField.Name("Host")!
        let secFetchSite = HTTPField.Name("Sec-Fetch-Site")!

        try await app.test(.router) { client in
            try await client.execute(
                uri: "/v1/chat/completions",
                method: .post,
                headers: [.contentType: "application/json", hostHeader: "127.0.0.1:8001"],
                body: ByteBuffer(string: "{}")
            ) { response in
                #expect(response.status == .serviceUnavailable)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
            }

            try await client.execute(
                uri: "/v1/chat/completions",
                method: .post,
                headers: [.contentType: "application/json", hostHeader: "evil.example"],
                body: ByteBuffer(string: "{}")
            ) { response in
                #expect(response.status == .forbidden)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
            }

            try await client.execute(
                uri: "/v1/chat/completions",
                method: .post,
                headers: [.contentType: "text/plain", hostHeader: "127.0.0.1:8001", secFetchSite: "cross-site"],
                body: ByteBuffer(string: "{}")
            ) { response in
                #expect(response.status == .forbidden)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
            }
        }
    }

    @Test("authenticated mode preserves wildcard CORS, cross-origin browser clients, and LAN Host headers")
    func authenticatedModePreservesCORSAndLANHost() async throws {
        let token = "dk-local-auth-hardening-test"
        let app = makeTestApp(authToken: token)
        let hostHeader = HTTPField.Name("Host")!
        let secFetchSite = HTTPField.Name("Sec-Fetch-Site")!

        try await app.test(.router) { client in
            try await client.execute(
                uri: "/v1/chat/completions",
                method: .options,
                headers: [hostHeader: "100.64.0.5:8001", .origin: "https://client.example", secFetchSite: "cross-site"]
            ) { response in
                #expect(response.status == .noContent)
                #expect(response.headers[.accessControlAllowOrigin] == "*")
                #expect(response.headers[.accessControlAllowMethods]?.contains("POST") == true)
                #expect(response.headers[.accessControlAllowHeaders]?.contains("authorization") == true)
            }

            try await client.execute(
                uri: "/v1/models",
                method: .get,
                headers: [hostHeader: "100.64.0.5:8001", .origin: "https://client.example", secFetchSite: "cross-site"]
            ) { response in
                #expect(response.status == .unauthorized)
                #expect(response.headers[.accessControlAllowOrigin] == "*")
            }

            try await client.execute(
                uri: "/v1/models",
                method: .get,
                headers: [
                    hostHeader: "100.64.0.5:8001",
                    .origin: "https://client.example",
                    secFetchSite: "cross-site",
                    .authorization: "Bearer \(token)",
                ]
            ) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.accessControlAllowOrigin] == "*")
            }
        }
    }

    @Test("ClusterLocalRelay 503 refusals omit wildcard CORS only when keyless")
    func clusterLocalRelayRefusalCORSFollowsAuthMode() {
        let keyed = String(decoding: ClusterLocalRelay.answer(
            .notAnswering, to: .keyed, refusals: .generic, allowWildcardCORS: true), as: UTF8.self)
        #expect(keyed.hasPrefix("HTTP/1.1 503 "))
        #expect(keyed.contains("Access-Control-Allow-Origin: *\r\n"))

        let keyless = String(decoding: ClusterLocalRelay.answer(
            .notAnswering, to: .open, refusals: .generic, allowWildcardCORS: false), as: UTF8.self)
        #expect(keyless.hasPrefix("HTTP/1.1 503 "))
        #expect(!keyless.contains("Access-Control-Allow-Origin:"))
    }
}
