import Foundation
import HTTPTypes
import Hummingbird
import Logging
import Testing
@testable import ProviderCore

// Each URL selects its response, so concurrent tests need no global mutable fixture.
private final class DeviceLoginProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "device-login.test" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    let path = request.url!.path
    // The only explicit port served is 44, the one the unusual address names.
    if let port = request.url?.port, port != 44 {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    // These coordinators' token answers come from another origin.
    let answeredFrom = path.contains("answered-elsewhere") && path.hasSuffix("/token")
      ? URL(string: "https://elsewhere.test/v1/device/token")! : request.url!
    let scoped = path.hasPrefix("/scoped") || path.hasPrefix("/wrong")
    let link = path.hasPrefix("/elsewhere") ? "https://elsewhere.test/link" : "https://device-login.test/link"
    let body: String
    if path.hasSuffix("/code") {
      body = """
        {"device_code":"\(scoped ? "desktop-account-code" : "legacy-code")","user_code":"TEST-CODE","verification_uri":"\(link)","expires_in":15,"interval":1\(scoped ? ",\"purpose\":\"desktop_account\"" : "")}
        """
    } else {
      let valid = !path.hasPrefix("/wrong")
      body = """
        {"status":"authorized","token":"\(scoped && valid ? "darkbloom-at-test" : "eigeninference-pt-test")"\(scoped ? ",\"purpose\":\"desktop_account\"" : "")}
        """
    }
    client?.urlProtocol(self, didReceive: HTTPURLResponse(url: answeredFrom, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

private final class LoginCalls: @unchecked Sendable {
  private let lock = NSLock()
  private var urls: [String] = []
  func opened(_ url: String) { lock.withLock { urls.append(url) } }
  var count: Int { lock.withLock { urls.count } }
  var all: [String] { lock.withLock { urls } }
}

struct DeviceCodeLoginTests {
  private func client(_ calls: LoginCalls) -> DeviceLoginClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [DeviceLoginProtocol.self]
    return DeviceLoginClient(session: URLSession(configuration: config), openBrowser: calls.opened,
      saveProviderToken: { _, _ in throw DeviceAuthError.invalidResponse("Account login attempted to replace provider credentials") })
  }

  @Test func olderCoordinatorUsesExistingDeviceEndpointsWithoutChangingProviderCredentials() async throws {
    let calls = LoginCalls()
    let token = try await client(calls).login(coordinatorURL: "https://device-login.test/legacy",
      onDisplayCode: { code, _, _ in #expect(code == "TEST-CODE") }, purpose: "desktop_account", allowLegacyAccountFlow: true)
    #expect(token == "eigeninference-pt-test")
    #expect(calls.count == 1)
  }

  @Test func desktopDisplaysCodeAndPollsWithoutLaunchingBrowser() async throws {
    let calls = LoginCalls()
    let token = try await client(calls).login(coordinatorURL: "https://device-login.test/scoped",
      onDisplayCode: { code, url, _ in
        #expect(code == "TEST-CODE")
        #expect(url == "https://device-login.test/link")
      }, purpose: "desktop_account", allowLegacyAccountFlow: true, automaticallyOpenBrowser: false)
    #expect(token == "darkbloom-at-test")
    #expect(calls.count == 0)
  }

  @Test func scopedCoordinatorStillUsesTheScopedAccountSession() async throws {
    let calls = LoginCalls()
    let token = try await client(calls).login(coordinatorURL: "https://device-login.test/scoped",
      onDisplayCode: { _, _, _ in }, purpose: "desktop_account", allowLegacyAccountFlow: true)
    #expect(token == "darkbloom-at-test")
    #expect(calls.count == 1)
  }

  @Test func scopeMismatchNeverDowngradesAnAcknowledgedAccountGrant() async {
    let calls = LoginCalls()
    await #expect(throws: DeviceAuthError.self) {
      try await client(calls).login(coordinatorURL: "https://device-login.test/wrong",
        onDisplayCode: { _, _, _ in }, purpose: "desktop_account", allowLegacyAccountFlow: true)
    }
  }

  /// A sign-in link on another site is shown, so the owner can open it, but never opened by itself.
  @Test func aLinkOffTheCoordinatorsSiteIsShownButNotOpened() async throws {
    let calls = LoginCalls()
    let token = try await client(calls).login(coordinatorURL: "https://device-login.test/elsewhere",
      onDisplayCode: { _, url, _ in #expect(url == "https://elsewhere.test/link") },
      purpose: "desktop_account", allowLegacyAccountFlow: true)
    #expect(token == "eigeninference-pt-test")
    #expect(calls.count == 0)
  }

  @Test func theCoordinatorsOwnLinkIsOpened() async throws {
    let calls = LoginCalls()
    _ = try await client(calls).login(coordinatorURL: "https://device-login.test/legacy",
      onDisplayCode: { _, _, _ in }, purpose: "desktop_account", allowLegacyAccountFlow: true)
    #expect(calls.all == ["https://device-login.test/link"])
  }

  /// The desktop app passes the base it saves the session under, already converted once. Converting it again changes
  /// nothing, so an address that holds the provider socket path more than once signs in at its own host and port.
  @Test func anUnusualAddressSignsInAtItsOwnOrigin() async throws {
    let configured = coordinatorHTTPBase("wss://device-login.test:44/ws/ws/provider/provider3/ws/provider")
    #expect(configured == "https://device-login.test:44/ws/ws/provider/provider3")
    // Also the base an older build derived from that address, which a second text replacement read as port 443.
    for base in [configured, "https://device-login.test:44/ws/provider3"] {
      let token = try await client(LoginCalls()).login(coordinatorURL: base, onDisplayCode: { _, _, _ in },
        purpose: "desktop_account", allowLegacyAccountFlow: true, automaticallyOpenBrowser: false)
      #expect(token == "eigeninference-pt-test", "\(base)")
    }
  }

  /// A token is accepted only from the origin the requests went to, for older and scoped grants alike.
  @Test func aTokenAnsweredFromAnotherOriginIsRefused() async {
    for path in ["/answered-elsewhere", "/scoped-answered-elsewhere"] {
      do {
        let token = try await client(LoginCalls()).login(coordinatorURL: "https://device-login.test" + path,
          onDisplayCode: { _, _, _ in }, purpose: "desktop_account", allowLegacyAccountFlow: true,
          automaticallyOpenBrowser: false)
        Issue.record("accepted \(token) for \(path)")
      } catch DeviceAuthError.invalidResponse(let detail) {
        #expect(detail == "the token answer didn't come from the coordinator asked", "\(path)")
      } catch {
        Issue.record("unexpected error for \(path): \(error)")
      }
    }
  }

  /// An address with a user name has no origin a token could be bound to: refused before any request.
  @Test func anAddressWithAUserNameIsRefusedBeforeAnyRequest() async {
    do {
      _ = try await client(LoginCalls()).login(coordinatorURL: "https://owner@device-login.test/legacy",
        onDisplayCode: { _, _, _ in Issue.record("asked for a device code") }, purpose: "desktop_account",
        allowLegacyAccountFlow: true, automaticallyOpenBrowser: false)
      Issue.record("signed in")
    } catch DeviceAuthError.invalidCoordinatorURL {
      // Refused before the device-code request.
    } catch {
      Issue.record("unexpected error: \(error)")
    }
  }

  @Test func legacyCompatibilityMustBeExplicitlyEnabled() async {
    let calls = LoginCalls()
    await #expect(throws: DeviceAuthError.self) {
      try await client(calls).login(coordinatorURL: "https://device-login.test/legacy",
        onDisplayCode: { _, _, _ in }, purpose: "desktop_account")
    }
    #expect(calls.count == 0)
  }
  /// The device-login calls follow no redirect, so a token comes only from the coordinator the login was configured
  /// with (the provider flow records that one as the issuer): a poll answered with a redirect yields no token. A local
  /// coordinator answers the poll with a redirect to a path that would serve one.
  @Test(.timeLimit(.minutes(1))) func theTokenPollFollowsNoRedirect() async throws {
    let json: HTTPFields = [.contentType: "application/json"]
    let router = Router()
    router.post("/v1/device/code") { _, _ -> Response in
      Response(status: .ok, headers: json, body: .init(byteBuffer: ByteBuffer(string: """
        {"device_code":"legacy-code","user_code":"TEST-CODE","verification_uri":"https://device-login.test/link","expires_in":2,"interval":1}
        """)))
    }
    router.post("/v1/device/token") { _, _ -> Response in
      Response(status: .temporaryRedirect, headers: [.location: "/followed/v1/device/token"])
    }
    router.post("/followed/v1/device/token") { _, _ -> Response in
      Response(status: .ok, headers: json, body: .init(byteBuffer: ByteBuffer(string: #"{"status":"authorized","token":"eigeninference-pt-test"}"#)))
    }
    let (ports, ready) = AsyncStream.makeStream(of: Int.self)
    var logger = Logger(label: "DeviceLoginRedirectFixture")
    logger.logLevel = .critical
    let app = Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0)),
      onServerRunning: { channel in ready.yield(channel.localAddress?.port ?? 0); ready.finish() }, logger: logger)
    let server = Task {
      defer { ready.finish() }
      try await app.runService(gracefulShutdownSignals: [])
    }
    defer { server.cancel() }
    var iterator = ports.makeAsyncIterator()
    let port = try #require(await iterator.next())
    try #require(port > 0)
    do {
      let token = try await client(LoginCalls()).login(coordinatorURL: "http://127.0.0.1:\(port)",
        onDisplayCode: { _, _, _ in }, purpose: "desktop_account", allowLegacyAccountFlow: true)
      Issue.record("followed a redirect to a token: \(token)")
    } catch DeviceAuthError.deviceCodeExpired {
      // The redirect wasn't followed, so the poll never saw a token before the code expired.
    }
    server.cancel()
    _ = try? await server.value
  }
}
