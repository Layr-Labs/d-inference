import Crypto
import Foundation
import ProviderCore

/// Native-only account credential, separate from AuthTokenStore and scoped to its coordinator.
struct DesktopAccountCredential: Codable, Sendable {
  let token: String
  let base: String
  let expiresAt: Date
  var email: String? = nil
  /// The origin that issued `token`: the origin of `base`, the only one sign-in accepts a token from. Nil in sessions
  /// saved by older builds.
  var issuer: AuthTokenStore.Origin? = nil

  static func supports(token: String) -> Bool {
    token.hasPrefix("darkbloom-at-") || token.hasPrefix("eigeninference-pt-")
  }
  static func filename(base: String) -> String {
    let hash = SHA256.hash(data: Data(base.utf8)).map { String(format: "%02x", $0) }.joined()
    return "account-\(hash).json"
  }
  static func legacyAllowed(base: String) -> Bool {
    !(DesktopStorage.read(Bool.self, name: "disabled-" + filename(base: base)) ?? false)
  }
  /// The saved session for `base`, only when `base`'s origin issued it: every read, refresh and remote sign-out sends
  /// its token to `base`. Signing out locally (`remove`) needs no session.
  static func load(base: String) -> Self? {
    guard let value = DesktopStorage.read(Self.self, name: filename(base: base)),
      value.base == base, Self.supports(token: value.token), value.expiresAt > Date(),
      let origin = AuthTokenStore.normalizedOrigin(of: base), value.issued(by: origin)
    else { return nil }
    return value
  }
  static func save(token: String, base: String) throws {
    guard supports(token: token), let issuer = AuthTokenStore.normalizedOrigin(of: base) else {
      throw URLError(.userAuthenticationRequired)
    }
    try DesktopStorage.write(true, name: "disabled-" + filename(base: base))
    // Cap local dashboard use at 30 days. Scoped sessions also expire on the server;
    // older coordinator provider grants have no server-side account-session expiry.
    let session = Self(token: token, base: base, expiresAt: Date().addingTimeInterval(30 * 86400 - 60), issuer: issuer)
    try DesktopStorage.write(session, name: filename(base: base))
  }
  /// Whether `origin` issued this session's token. A session saved by an older build records no issuer: that build
  /// signed in at `olderSignInBase(base)`, so the token is `origin`'s only when that address has the same origin.
  private func issued(by origin: AuthTokenStore.Origin) -> Bool {
    if let issuer { return issuer == origin }
    return AuthTokenStore.normalizedOrigin(of: Self.olderSignInBase(base)) == origin
  }
  /// The address older builds signed in at for a saved base: they converted it a second time by text replacement,
  /// which could change the host or port of an unusual address. Used only to judge the sessions they saved.
  static func olderSignInBase(_ base: String) -> String {
    base.replacingOccurrences(of: "wss://", with: "https://")
      .replacingOccurrences(of: "ws://", with: "http://")
      .replacingOccurrences(of: "/ws/provider", with: "")
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  }
  static func remove(base: String) throws {
    try DesktopStorage.write(true, name: "disabled-" + filename(base: base))
    let url = DesktopStorage.directory.appendingPathComponent(filename(base: base))
    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
  }
}

/// A credential for account reads and the coordinator base it may be sent to, resolved from one configuration read.
struct DesktopAccountRead: Equatable, Sendable {
  let base: String
  let token: String
}

extension DesktopBackend {
  func accountCredentialToken() -> String? {
    guard let config = try? configuration().config else { return nil }
    return DesktopAccountCredential.load(base: coordinatorHTTPBase(config.coordinator.url))?.token
  }
  /// The configured coordinator's dashboard session, else the saved provider token: only while no dashboard sign-in
  /// or sign-out there has turned that fallback off, and only when that coordinator's origin issued it. Callers send
  /// to `base` alone, and resolve again after any suspension before sending (`readUsageJSON` also checks).
  func accountRead() -> DesktopAccountRead? { accountRead(providerTokenAfterSignOut: false) }
  /// As `accountRead`, for the usage history and its settlement join, which keep using the provider token after a
  /// dashboard sign-out, as they always did, but still only with the coordinator that issued it.
  func usageAccountRead() -> DesktopAccountRead? { accountRead(providerTokenAfterSignOut: true) }
  /// Whether `token` is still the credential `accountRead` gives for `base`.
  func accountReadStill(base: String, token: String) -> Bool { accountRead() == DesktopAccountRead(base: base, token: token) }
  /// Whether `token` is still the credential `usageAccountRead` gives for `base`.
  func usageAccountReadStill(base: String, token: String) -> Bool { usageAccountRead() == DesktopAccountRead(base: base, token: token) }
  private func accountRead(providerTokenAfterSignOut: Bool) -> DesktopAccountRead? {
    guard let config = try? configuration().config else { return nil }
    let base = coordinatorHTTPBase(config.coordinator.url)
    if let credential = DesktopAccountCredential.load(base: base) { return DesktopAccountRead(base: base, token: credential.token) }
    guard providerTokenAfterSignOut || DesktopAccountCredential.legacyAllowed(base: base),
      let token = AuthTokenStore.load(forOrigin: base) else { return nil }
    return DesktopAccountRead(base: base, token: token)
  }
  func accountStatus() -> JSONValue {
    guard let config = try? configuration().config,
      let credential = DesktopAccountCredential.load(base: coordinatorHTTPBase(config.coordinator.url))
    else { return .dict(["signed_in": .bool(false), "legacy_data": .bool(accountRead() != nil)]) }
    return .dict(["signed_in": .bool(true), "email": credential.email.map(JSONValue.string) ?? .null,
      "expires_at": .number(credential.expiresAt.timeIntervalSince1970)])
  }
  func clearAccountResources() {
    resourceGeneration += 1
    accountIdentityRead?.cancel(); accountIdentityRead = nil; accountIdentityReadAt = .distantPast
    catalogTask?.cancel(); catalogTask = nil; catalogAt = .distantPast
    accountEarningsTask?.task.cancel(); accountEarningsTask = nil; accountEarningsCache = nil
    for task in resourceTasks.values { task.cancel() }; resourceTasks = [:]; resourceCache = [:]; resourceFailures = [:]
    usageRead?.cancel(); usageRead = nil; usageReadAt = .distantPast; usageArchive = DesktopUsageArchive()
  }
  static func revokeAccount(base: String, token: String) async throws {
    guard token.hasPrefix("darkbloom-at-") else { return }
    guard let url = URL(string: "\(base)/v1/device/token") else { throw URLError(.badURL) }
    var request = URLRequest(url: url); request.httpMethod = "DELETE"; request.timeoutInterval = 5
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    _ = try await CoordinatorURLSession.shared.data(for: request, delegate: NoRedirects())
  }
}
