import Foundation
import Testing
@testable import ProviderCore

/// The saved provider token is handed out only for a request to the origin (scheme, host and effective port) of the
/// coordinator recorded as its issuer. Each case runs in a child process with a token path of its own.
@Suite struct ProviderTokenOriginTests {
    @Test func theTokenIsGivenOnlyForItsIssuersOrigin() async {
        await #expect(processExitsWith: .success) {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("token-origin-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            setenv("DARKBLOOM_AUTH_TOKEN_PATH", root.appendingPathComponent("auth_token").path, 1)
            try AuthTokenStore.save("issued-token", coordinatorURL: "https://coordinator.invalid/v1/device/token")

            for same in ["https://coordinator.invalid", "https://COORDINATOR.invalid:443/v1/provider/account-earnings",
                         "wss://coordinator.invalid/ws/provider", "https://coordinator.invalid./v1/waitlists"] {
                #expect(AuthTokenStore.load(forOrigin: same) == "issued-token", "\(same)")
            }
            for other in ["http://coordinator.invalid", "https://coordinator.invalid:8443",
                          "https://other-coordinator.invalid", "https://coordinator.invalid.other.invalid",
                          "https://user@coordinator.invalid", "not a url", ""] {
                #expect(AuthTokenStore.load(forOrigin: other) == nil, "\(other)")
                #expect(!AuthTokenStore.issued("issued-token", to: other), "\(other)")
            }
            #expect(!AuthTokenStore.issued("another-token", to: "https://coordinator.invalid"), "the record names its token")
        }
    }

    /// A token saved without an issuer (by an older build) is never handed out: the owner signs in again.
    @Test func aTokenWithoutAnIssuerGoesNowhere() async {
        await #expect(processExitsWith: .success) {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("token-origin-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            setenv("DARKBLOOM_AUTH_TOKEN_PATH", root.appendingPathComponent("auth_token").path, 1)
            try AuthTokenStore.save("unrecorded-token")
            #expect(AuthTokenStore.load() == "unrecorded-token")
            #expect(AuthTokenStore.load(forOrigin: "https://coordinator.invalid") == nil)
            #expect(AuthTokenStore.load(forOrigin: BuildEnvironment.current.coordinatorHTTPURL) == nil)
        }
    }

    /// Signing in to another coordinator replaces the token and its record; signing out removes both.
    @Test func aNewSignInMovesTheTokenAndSignOutClearsIt() async {
        await #expect(processExitsWith: .success) {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("token-origin-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            setenv("DARKBLOOM_AUTH_TOKEN_PATH", root.appendingPathComponent("auth_token").path, 1)
            try AuthTokenStore.save("first-token", coordinatorURL: "https://first.invalid/v1/device/token")
            try AuthTokenStore.save("second-token", coordinatorURL: "https://second.invalid/v1/device/token")
            #expect(AuthTokenStore.load(forOrigin: "https://first.invalid") == nil)
            #expect(AuthTokenStore.load(forOrigin: "https://second.invalid") == "second-token")
            try AuthTokenStore.delete()
            #expect(AuthTokenStore.load(forOrigin: "https://second.invalid") == nil)
        }
    }
}
