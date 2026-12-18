import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import NIOCore
import Testing
import notify
@testable import ProviderCore

/// The account key goes only to the coordinator `route key` saved it for. A key saved for another origin (scheme,
/// host or port), or one with no recorded coordinator, sends nothing upstream: no inference request, no model list,
/// no catalog read; the answer and the log say to save the key again. The router runs over the stub engine and
/// coordinator (`RouterFixture.upstreamBase`); nothing leaves the process.
@Suite("Local router: the key goes only to its coordinator")
struct LocalRouterKeyCoordinatorTests {
    static var cli: String { BuildEnvironment.current.cliName }

    /// Origins other than `RouterFixture.upstreamBase` (`http://coordinator.invalid:8080`), and none at all.
    static let elsewhere: [AuthTokenStore.Origin?] = [
        RouterFixture.issuer("https://coordinator.invalid:8080"),
        RouterFixture.issuer("http://other-coordinator.invalid:8080"),
        RouterFixture.issuer("http://coordinator.invalid:8081"),
        RouterFixture.issuer("http://coordinator.invalid"),
        nil,
    ]

    static func fixture(route: LocalSettings.Route?, issuer: AuthTokenStore.Origin?) throws -> RouterFixture {
        let fixture = RouterFixture(route: route, key: nil)
        if let issuer {
            try fixture.keys.save(RouterFixture.accountKey, issuer: issuer)
        } else {
            fixture.keys.replace(with: LocalRouterAccountKey(secret: RouterFixture.accountKey, issuer: nil))
        }
        return fixture
    }

    @Test(arguments: [LocalSettings.Route?.none, .myMacs, .myMacsFirst], elsewhere)
    func aKeyForAnotherCoordinatorPassesNothingOn(route: LocalSettings.Route?, issuer: AuthTokenStore.Origin?)
        async throws {
        let fixture = try Self.fixture(route: route, issuer: issuer)
        try await fixture.app.test(.router) { client in
            let refusal = try await LocalRouterMissingKeyTests.chat(client)
            #expect(refusal.status == .notFound && refusal.code == "account_key_needed")
            #expect(refusal.message?.contains("needs an account key: run `\(Self.cli) route key`.") == true)
            try await client.execute(uri: "/v1/models", method: .get, headers: RouterFixture.authorized) { response in
                #expect(response.status == .ok)
                #expect(!String(buffer: response.body).contains("my-macs"))
            }
        }
        #expect(fixture.upstream.requests.isEmpty, "\(fixture.upstream.requests.map(\.url))")
        #expect(fixture.log.lines.filter { $0.contains("the saved one isn't saved for this coordinator") }.count == 1,
                "\(fixture.log.lines)")
        #expect(!fixture.log.lines.joined(separator: "\n").contains(RouterFixture.accountKey))
    }

    /// The coordinator changed under a running router: once `route key` saves the key for it, the next request goes
    /// there with the key, and only there.
    @Test func aKeySavedAgainForThisCoordinatorPassesOnFromTheNextRequest() async throws {
        let fixture = try Self.fixture(route: .myMacs, issuer: RouterFixture.issuer("https://previous-coordinator.invalid"))
        let config = try #require(fixture.routerConfig)
        try await fixture.app.test(.router) { client in
            let before = try await LocalRouterMissingKeyTests.chat(client)
            #expect(before.code == "account_key_needed")
            #expect(fixture.upstream.requests.isEmpty)
            try await LocalRouterMissingKeyTests.changeKey(to: RouterFixture.accountKey, fixture: fixture, config: config)
            let after = try await LocalRouterMissingKeyTests.chat(client)
            #expect(after.status == .ok)
        }
        let sent = fixture.upstream.requests
        #expect(sent.contains { $0.url.path.hasSuffix("/chat/completions") })
        for request in sent {
            #expect(request.url.absoluteString.hasPrefix(RouterFixture.upstreamBase.absoluteString))
            // The public model catalog is read without a key; everything else carries it.
            let expected = request.url.path.hasSuffix("/models/catalog") ? nil : "Bearer " + RouterFixture.accountKey
            #expect(request.headers["Authorization"] == expected, "\(request.url.path)")
        }
    }

    /// The router reads the key once and keeps it; a coordinator the config names differently from the one the key
    /// was saved for never gets it, even with the key already in memory.
    @Test func theSameKeyIsRefusedToARouterForAnotherCoordinator() async throws {
        let keys = CountingAccountKeyStore(RouterFixture.accountKey)
        let upstream = RouterStubUpstream { _ in .json(200, #"{"id":"chatcmpl-up","object":"chat.completion","choices":[]}"#) }
        let factory = RouterTransportFactory(upstream)
        var other = LocalRouterConfig(
            settings: LocalSettings(route: .myMacs), upstreamBaseURL: URL(string: "https://coordinator.invalid:8080")!,
            takesCoordinatorWork: false, accountKeys: keys, makeTransport: { factory.make() }, log: { _ in })
        other.keyChangeNotification = "io.darkbloom.test.route-key-changed." + UUID().uuidString
        #expect(other.effectiveRoute().accountKey == nil)
        #expect(other.effectiveRoute().keyForAnotherCoordinator)
        #expect(other.effectiveRoute().routeNeedingKey == .myMacs)
        #expect(upstream.requests.isEmpty)
    }
}
