import Foundation
import ProviderCore
import Testing

@testable import darkbloom

/// The desktop app's account reads (cloud view, insights, request history, the settlement backfill) and
/// `darkbloom waitlist` send a credential only to the coordinator that issued it. The saved provider token counts for
/// the configured coordinator only when its recorded issuer has that coordinator's origin; after the configuration
/// names another coordinator, nothing is sent with it. Each case runs in a child process over a temporary provider
/// home and the stub coordinator (`CLICommandSandbox`); no request leaves the process.
@Suite("Desktop account reads: the issuing coordinator only")
struct DesktopAccountOriginTests {
    static let base = CLICommandSandbox.coordinatorURL

    /// Points the sandbox's provider configuration at `url`.
    static func configure(_ sandbox: CLICommandSandbox, coordinator url: String) throws {
        try ConfigManager.update(at: sandbox.config) { $0.coordinator.url = url }
        #expect(try ConfigManager.load(from: sandbox.config).coordinator.url == url)
    }

    static func enter() throws -> CLICommandSandbox {
        let sandbox = try CLICommandSandbox.enter()
        setenv("DARKBLOOM_DESKTOP_DIR", sandbox.root.appendingPathComponent("desktop").path, 1)
        return sandbox
    }

    /// The app's "linked" means linked to the configured coordinator: a login another coordinator issued (or one from
    /// before issuer records, while another coordinator is configured) is "linked elsewhere", never sent here.
    @Test func linkedMeansLinkedToTheConfiguredCoordinator() async {
        await #expect(processExitsWith: .success) {
            let sandbox = try Self.enter()
            defer { sandbox.remove() }
            #expect(DesktopBackend.providerLink(coordinatorURL: Self.base) == .unlinked)
            try sandbox.writeToken("eigeninference-pt-issued")
            #expect(DesktopBackend.providerLink(coordinatorURL: Self.base) == .linked)
            #expect(DesktopBackend.providerLink(coordinatorURL: "wss://coordinator.invalid/ws/provider") == .linked)
            #expect(DesktopBackend.providerLink(coordinatorURL: "https://elsewhere.invalid") == .linkedElsewhere)
            // Another token's record left beside it: the token goes nowhere, so it links this Mac nowhere.
            try sandbox.writeToken("eigeninference-pt-unrecorded", issuedBy: nil)
            #expect(DesktopBackend.providerLink(coordinatorURL: Self.base) == .linkedElsewhere)
            #expect(DesktopBackend.providerLink(coordinatorURL: BuildEnvironment.current.coordinatorHTTPURL)
                == .linkedElsewhere)
            // No record at all (saved before records were kept): the build's own coordinator's.
            try FileManager.default.removeItem(at: AuthTokenStore.tokenPath().appendingPathExtension("issuer.json"))
            #expect(DesktopBackend.providerLink(coordinatorURL: Self.base) == .linkedElsewhere)
            #expect(DesktopBackend.providerLink(coordinatorURL: BuildEnvironment.current.coordinatorHTTPURL) == .linked)
        }
    }

    @Test func theProviderTokenCountsOnlyForTheCoordinatorThatIssuedIt() async {
        await #expect(processExitsWith: .success) {
            let sandbox = try Self.enter()
            defer { sandbox.remove() }
            let backend = DesktopBackend(configPath: sandbox.config.path)

            try AuthTokenStore.save("eigeninference-pt-issued", coordinatorURL: Self.base + "/v1/device/token")
            #expect(await backend.accountRead() == DesktopAccountRead(base: Self.base, token: "eigeninference-pt-issued"))

            // Another scheme, host or port: the token is not this coordinator's.
            for other in ["http://coordinator.invalid", "https://coordinator.invalid:8443", "https://elsewhere.invalid"] {
                try Self.configure(sandbox, coordinator: other)
                #expect(await backend.accountRead() == nil, "\(other)")
                #expect(await backend.accountStatus().field("legacy_data") == .bool(false), "\(other)")
            }
            try Self.configure(sandbox, coordinator: Self.base)
            #expect(await backend.accountReadStill(base: Self.base, token: "eigeninference-pt-issued"))
            try Self.configure(sandbox, coordinator: "https://elsewhere.invalid")
            #expect(!(await backend.accountReadStill(base: Self.base, token: "eigeninference-pt-issued")),
                    "a read already under way stops when the coordinator changes")

            // A token an older build saved, with no issuer record, counts as the build's own coordinator's only.
            try Self.configure(sandbox, coordinator: Self.base)
            try sandbox.writeToken("eigeninference-pt-unrecorded", issuedBy: nil)
            #expect(await backend.accountRead() == nil)
            #expect(CoordinatorStub.requests.isEmpty)
        }
    }

    /// Writes a dashboard session as builds before issuer records saved it: no issuer.
    static func writeOlderSession(base: String, token: String) throws {
        let older = DesktopAccountCredential(token: token, base: base, expiresAt: Date().addingTimeInterval(86_400))
        try DesktopStorage.write(older, name: DesktopAccountCredential.filename(base: base))
    }

    /// A dashboard session is used only with the origin that issued it. Older builds converted the saved base a
    /// second time to sign in, so an older session whose base that conversion moved to another host or port was
    /// issued there: no read, refresh or remote sign-out loads it, and signing out still removes it locally. Older
    /// sessions on their own origin, explicit default ports included, keep working, and new ones record their issuer.
    @Test func aSessionIsUsedOnlyWithTheOriginThatIssuedIt() async {
        await #expect(processExitsWith: .success) {
            let sandbox = try Self.enter()
            defer { sandbox.remove() }
            let moved = "http://127.0.0.1:5278/ws/provider3"
            #expect(DesktopAccountCredential.olderSignInBase(moved) == "http://127.0.0.1:52783")
            try Self.writeOlderSession(base: moved, token: "darkbloom-at-older")
            #expect(DesktopAccountCredential.load(base: moved) == nil)
            try DesktopAccountCredential.remove(base: moved)
            #expect(DesktopStorage.read(DesktopAccountCredential.self, name: DesktopAccountCredential.filename(base: moved)) == nil)

            for base in ["https://coordinator.invalid:443", "http://127.0.0.1:5278", "https://h.invalid/prefix"] {
                try Self.writeOlderSession(base: base, token: "darkbloom-at-older")
                #expect(DesktopAccountCredential.load(base: base)?.token == "darkbloom-at-older", "\(base)")
            }
            let backend = DesktopBackend(configPath: sandbox.config.path)
            try Self.writeOlderSession(base: Self.base, token: "darkbloom-at-older")
            #expect(await backend.accountRead() == DesktopAccountRead(base: Self.base, token: "darkbloom-at-older"))
            #expect(await backend.accountStatus().field("signed_in") == .bool(true))

            try DesktopAccountCredential.save(token: "darkbloom-at-new", base: Self.base)
            #expect(DesktopAccountCredential.load(base: Self.base)?.issuer == AuthTokenStore.normalizedOrigin(of: Self.base))
            let recordedElsewhere = DesktopAccountCredential(
                token: "darkbloom-at-elsewhere", base: Self.base, expiresAt: Date().addingTimeInterval(86_400),
                issuer: AuthTokenStore.normalizedOrigin(of: "https://elsewhere.invalid"))
            try DesktopStorage.write(recordedElsewhere, name: DesktopAccountCredential.filename(base: Self.base))
            #expect(DesktopAccountCredential.load(base: Self.base) == nil)
            #expect(await backend.accountRead() == nil)
            #expect(await backend.usageAccountRead() == nil)
            #expect(await backend.accountStatus().field("signed_in") == .bool(false))
        }
    }

    /// A dashboard sign-in is kept per coordinator: the new coordinator's own session is used there, and a sign-out
    /// there turns off the provider-token fallback even for the coordinator that issued the token.
    @Test func aDashboardSessionIsTheConfiguredCoordinatorsOwn() async {
        await #expect(processExitsWith: .success) {
            let sandbox = try Self.enter()
            defer { sandbox.remove() }
            let backend = DesktopBackend(configPath: sandbox.config.path)
            try AuthTokenStore.save("eigeninference-pt-issued", coordinatorURL: Self.base + "/v1/device/token")
            try DesktopAccountCredential.save(token: "darkbloom-at-elsewhere", base: "https://elsewhere.invalid")
            try Self.configure(sandbox, coordinator: "https://elsewhere.invalid")
            #expect(await backend.accountRead()
                == DesktopAccountRead(base: "https://elsewhere.invalid", token: "darkbloom-at-elsewhere"))
            try Self.configure(sandbox, coordinator: Self.base)
            #expect(await backend.accountRead()?.token == "eigeninference-pt-issued")
            try DesktopAccountCredential.remove(base: Self.base)
            #expect(await backend.accountRead() == nil)
            // The usage history keeps the provider token after a sign-out, still with its issuer only.
            #expect(await backend.usageAccountRead() == DesktopAccountRead(base: Self.base, token: "eigeninference-pt-issued"))
            try Self.configure(sandbox, coordinator: "https://other.invalid")
            #expect(await backend.usageAccountRead() == nil)
        }
    }

    /// The last check before a request: the provider token is refused for a URL its issuer doesn't own, before any
    /// byte is sent, and goes with the request to its issuer.
    @Test func aUsageReadSendsTheProviderTokenOnlyToItsIssuer() async {
        await #expect(processExitsWith: .success) {
            let sandbox = try Self.enter()
            defer { sandbox.remove() }
            try AuthTokenStore.save("eigeninference-pt-issued", coordinatorURL: Self.base + "/v1/device/token")
            for other in ["https://elsewhere.invalid", "http://coordinator.invalid", "wss://coordinator.invalid:444"] {
                do {
                    _ = try await DesktopBackend.readUsageJSON(base: other, path: "/v1/provider/account-earnings",
                                                               token: "eigeninference-pt-issued")
                    Issue.record("sent the provider token to \(other)")
                } catch let error as URLError {
                    #expect(error.code == .userAuthenticationRequired, "\(other)")
                }
            }
            #expect(CoordinatorStub.requests.isEmpty)

            CoordinatorStub.install(["/v1/provider/account-earnings": .json(200, #"{"records":[]}"#)])
            _ = try await DesktopBackend.readUsageJSON(base: Self.base, path: "/v1/provider/account-earnings",
                                                       token: "eigeninference-pt-issued")
            let sent = CoordinatorStub.requests
            #expect(sent.map { $0.url?.host } == ["coordinator.invalid"])
            #expect(sent.first?.value(forHTTPHeaderField: "Authorization") == "Bearer eigeninference-pt-issued")
        }
    }

    /// `darkbloom waitlist` asks another coordinator without the login token; its issuer gets it.
    @Test func theWaitlistSendsTheLoginTokenOnlyToItsIssuer() async {
        await #expect(processExitsWith: .success) {
            let sandbox = try Self.enter()
            defer { sandbox.remove() }
            try AuthTokenStore.save("eigeninference-pt-issued", coordinatorURL: Self.base + "/v1/device/token")
            CoordinatorStub.install(["/v1/waitlists": .json(200, #"{"waitlists":[]}"#)])

            try Self.configure(sandbox, coordinator: "https://elsewhere.invalid")
            _ = await FeatureWaitlistAccess.live(configPath: sandbox.config.path).waitlists()
            try Self.configure(sandbox, coordinator: Self.base)
            _ = await FeatureWaitlistAccess.live(configPath: sandbox.config.path).waitlists()

            let sent = CoordinatorStub.requests
            #expect(sent.map { $0.url?.host } == ["elsewhere.invalid", "coordinator.invalid"])
            #expect(sent.first?.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(sent.last?.value(forHTTPHeaderField: "Authorization") == "Bearer eigeninference-pt-issued")
        }
    }
}
