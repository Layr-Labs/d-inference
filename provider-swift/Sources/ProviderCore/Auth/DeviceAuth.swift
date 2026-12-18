/// DeviceAuth -- RFC 8628 device code flow for linking a provider to a Darkbloom account.
///
/// The flow:
/// 1. Provider POSTs to `/v1/device/code` to get a device_code, user_code, and verification_uri.
/// 2. User opens the verification_uri in their browser and enters the user_code.
/// 3. Provider polls `/v1/device/token` until the user approves (or the code expires).
/// 4. On approval, the coordinator returns an auth token which is saved to `~/.darkbloom/auth_token`.

import CryptoKit
import Foundation

// MARK: - Token Storage

public enum AuthTokenStore: Sendable {

    public struct Origin: Codable, Equatable, Sendable {
        public let scheme: String
        public let host: String
        public let port: Int
    }

    public static func normalizedOrigin(of urlString: String) -> Origin? {
        normalizedOrigin(URLComponents(string: urlString))
    }

    public static func normalizedOrigin(of url: URL) -> Origin? {
        normalizedOrigin(URLComponents(url: url, resolvingAgainstBaseURL: true))
    }

    private static func normalizedOrigin(_ components: URLComponents?) -> Origin? {
        guard let components, components.user == nil, components.password == nil,
              var host = components.host?.lowercased() else { return nil }
        let scheme: String
        switch components.scheme?.lowercased() {
        case "ws", "http": scheme = "http"
        case "wss", "https": scheme = "https"
        default: return nil
        }
        if host.hasSuffix(".") { host.removeLast() }
        let explicitPort = components.port
        guard explicitPort != nil || components.rangeOfPort == nil else { return nil }
        let port = explicitPort ?? (scheme == "https" ? 443 : 80)
        guard !host.isEmpty, (1...65535).contains(port) else { return nil }
        return Origin(scheme: scheme, host: host, port: port)
    }

    private struct Issuer: Codable {
        let tokenHash: String
        let coordinatorURL: String
    }

    private static func issuerPath() -> URL { tokenPath().appendingPathExtension("issuer.json") }

    public static func issuer(for token: String) -> String? {
        readIssuer(for: token, from: tokenPath())
    }

    public static func issuerReadOnly(for token: String, home: URL, overridePath: String? = nil) -> String? {
        readIssuer(for: token, from: readOnlyTokenPath(home: home, overridePath: overridePath))
    }

    /// The saved provider token, only for a request to `destination`: the coordinator that issued it must have the same
    /// origin (scheme, host and effective port), so a newly configured coordinator never receives the token another one
    /// issued.
    public static func load(forOrigin destination: String) -> String? {
        guard let token = load() else { return nil }
        return issued(token, to: destination) ? token : nil
    }

    /// Whether the coordinator that issued `token` has `destination`'s origin. That is the coordinator its issuer record
    /// names. A token with no record at all (saved before records were kept) counts as the build's own coordinator's,
    /// the one such a login used unless the configuration named another. A record that is there but can't be read, or
    /// names another token, gives no issuer, so the token goes nowhere.
    public static func issued(_ token: String, to destination: String) -> Bool {
        let issuerURL: String
        if let recorded = issuer(for: token) {
            issuerURL = recorded
        } else if (try? FileManager.default.attributesOfItem(atPath: issuerPath().path)) == nil {
            issuerURL = BuildEnvironment.current.coordinatorHTTPURL
        } else {
            return false
        }
        guard let issued = normalizedOrigin(of: issuerURL) else { return false }
        return normalizedOrigin(of: destination) == issued
    }

    private static func readIssuer(for token: String, from path: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: path.appendingPathExtension("issuer.json")) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 8193), data.count <= 8192,
              let issuer = try? JSONDecoder().decode(Issuer.self, from: data),
              issuer.tokenHash == tokenHash(token) else { return nil }
        return issuer.coordinatorURL
    }

    private static func tokenHash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Path to the canonical stored auth token. `LocationOverride.authTokenPath`
    /// moves it, so test harnesses avoid touching the user's login state.
    public static func tokenPath() -> URL {
        if let override = LocationOverride.authTokenPath.value() {
            return URL(fileURLWithPath: override)
        }
        return canonicalTokenPath(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    private static func canonicalTokenPath(home: URL) -> URL {
        BuildEnvironment.current.installDirectory(home: home).appendingPathComponent("auth_token")
    }

    /// Load the saved auth token, if any.
    public static func load() -> String? {
        readToken(from: tokenPath())
    }

    /// Read another user's credentials without writing auth files (the
    /// invoking user of `sudo darkbloom report`). An explicit override wins.
    public static func loadReadOnly(home: URL, overridePath: String? = nil) -> String? {
        readToken(from: readOnlyTokenPath(home: home, overridePath: overridePath))
    }

    private static func readOnlyTokenPath(home: URL, overridePath: String?) -> URL {
        if let overridePath, !overridePath.isEmpty { return URL(fileURLWithPath: overridePath) }
        return canonicalTokenPath(home: home)
    }

    private static func readToken(from path: URL) -> String? {
        guard let content = try? String(contentsOf: path, encoding: .utf8) else {
            return nil
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Save an auth token to disk with restricted permissions (owner read/write only). The token is saved, and its
    /// issuer record bound, exactly as `load` will return it (without surrounding whitespace).
    public static func save(_ token: String, coordinatorURL: String? = nil) throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = tokenPath()
        let dir = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true
        )
        let attributes: [FileAttributeKey: Any] = [
            .posixPermissions: 0o600
        ]
        let issuerFile = issuerPath()
        var written: [URL] = []
        do {
            try token.write(to: path, atomically: true, encoding: .utf8)
            written.append(path)
            try FileManager.default.setAttributes(attributes, ofItemAtPath: path.path)
            if let coordinatorURL {
                let issuer = Issuer(tokenHash: tokenHash(token), coordinatorURL: coordinatorURL)
                try JSONEncoder().encode(issuer).write(to: issuerFile, options: .atomic)
                written.append(issuerFile)
                try FileManager.default.setAttributes(attributes, ofItemAtPath: issuerFile.path)
            } else if FileManager.default.fileExists(atPath: issuerFile.path) {
                try FileManager.default.removeItem(at: issuerFile)
            }
        } catch {
            // A failed login must not leave a token that blocks the next attempt.
            // Only remove files this save wrote, not an unexpected path occupant.
            let saveError = error
            var rollbackError: Error?
            for file in written {
                do { try FileManager.default.removeItem(at: file) }
                catch { if rollbackError == nil { rollbackError = error } }
            }
            throw rollbackError ?? saveError
        }
    }

    /// Delete the auth token file.
    public static func delete() throws {
        let path = tokenPath()
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
        let issuerFile = issuerPath()
        if FileManager.default.fileExists(atPath: issuerFile.path) {
            try FileManager.default.removeItem(at: issuerFile)
        }
    }
}

// MARK: - Device Code Flow

public enum DeviceAuthError: Error, CustomStringConvertible, Sendable {
    case alreadyLoggedIn(tokenPrefix: String)
    case coordinatorUnreachable(String)
    case deviceCodeRequestFailed(String)
    case deviceCodeExpired
    case authorizationFailed(String)
    case invalidResponse(String)

    public var description: String {
        switch self {
        case .alreadyLoggedIn(let prefix):
            return "Already logged in (token: \(prefix)...). Run '\(BuildEnvironment.current.cliName) logout' first to unlink."
        case .coordinatorUnreachable(let detail):
            return "Failed to reach coordinator: \(detail)"
        case .deviceCodeRequestFailed(let detail):
            return "Failed to get device code: \(detail)"
        case .deviceCodeExpired:
            return "Device code expired. Run '\(BuildEnvironment.current.cliName) login' again."
        case .authorizationFailed(let detail):
            return "Authorization failed: \(detail)"
        case .invalidResponse(let detail):
            return "Invalid response from coordinator: \(detail)"
        }
    }
}

/// Convert a coordinator WebSocket URL to an HTTP base URL.
///
/// Examples:
///   - `wss://api.darkbloom.dev/ws/provider` -> `https://api.darkbloom.dev`
///   - `ws://localhost:8080/ws/provider` -> `http://localhost:8080`
public func coordinatorHTTPBase(_ wsURL: String) -> String {
    wsURL
        .replacingOccurrences(of: "wss://", with: "https://")
        .replacingOccurrences(of: "ws://", with: "http://")
        .replacingOccurrences(of: "/ws/provider", with: "")
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
}

/// Run the device code login flow.
///
/// Posts to the coordinator to get a device code, displays the verification URL
/// and user code, then polls until the user authorizes or the code expires.
///
/// - Parameters:
///   - coordinatorURL: The coordinator base HTTP URL (not the WebSocket URL).
///   - onDisplayCode: Callback to display the user code and verification URL.
///     Called once when the device code is received. The caller should print
///     these to the terminal. Parameters: (userCode, verificationURI, expiresInSeconds).
///   - onPollTick: Optional callback on each poll iteration (e.g., to print a dot).
///   - automaticallyOpenBrowser: Open verification immediately by default. Desktop UI
///     disables this so the user can read the code before choosing Open sign-in.
/// - Returns: The auth token string on success.
/// - Throws: `DeviceAuthError` on failure.
@discardableResult
public func performDeviceCodeLogin(
    coordinatorURL: String,
    onDisplayCode: @Sendable (String, String, Int) -> Void,
    onPollTick: (@Sendable () -> Void)? = nil,
    purpose: String? = nil,
    allowLegacyAccountFlow: Bool = false,
    automaticallyOpenBrowser: Bool = true
) async throws -> String {
    try await DeviceLoginClient().login(coordinatorURL: coordinatorURL, onDisplayCode: onDisplayCode,
      onPollTick: onPollTick, purpose: purpose, allowLegacyAccountFlow: allowLegacyAccountFlow,
      automaticallyOpenBrowser: automaticallyOpenBrowser)
}
