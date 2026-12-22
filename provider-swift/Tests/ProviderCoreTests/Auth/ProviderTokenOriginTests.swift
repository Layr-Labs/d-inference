import Foundation
import Testing
@testable import ProviderCore

/// The saved provider token is handed out only for a request to the origin (scheme, host and effective port) of the
/// coordinator recorded as its issuer. Each case runs in a child process with a token path of its own.
@Suite struct ProviderTokenOriginTests {
    /// Points the token store at a path in a new directory, and returns that directory for the case to remove.
    static func useTokenPathOfItsOwn() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("token-origin-\(UUID())")
        setenv("DARKBLOOM_AUTH_TOKEN_PATH", root.appendingPathComponent("auth_token").path, 1)
        return root
    }

    @Test func theTokenIsGivenOnlyForItsIssuersOrigin() async {
        await #expect(processExitsWith: .success) {
            let root = Self.useTokenPathOfItsOwn()
            defer { try? FileManager.default.removeItem(at: root) }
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

    /// A token saved before issuer records were kept counts as the build's own coordinator's: it still goes there, and
    /// nowhere else.
    @Test func aTokenWithoutAnIssuerGoesOnlyToTheBuildsCoordinator() async {
        await #expect(processExitsWith: .success) {
            let root = Self.useTokenPathOfItsOwn()
            defer { try? FileManager.default.removeItem(at: root) }
            try AuthTokenStore.save("unrecorded-token")
            #expect(AuthTokenStore.load() == "unrecorded-token")
            #expect(AuthTokenStore.load(forOrigin: BuildEnvironment.current.coordinatorHTTPURL) == "unrecorded-token")
            #expect(AuthTokenStore.load(forOrigin: BuildEnvironment.current.coordinatorWebSocketURL) == "unrecorded-token")
            #expect(AuthTokenStore.load(forOrigin: "https://coordinator.invalid") == nil)
            #expect(AuthTokenStore.load(forOrigin: "wss://coordinator.invalid/ws/provider") == nil)
        }
    }

    /// A record that is there but names another token, or can't be read, gives no issuer: the token goes nowhere, not
    /// even to the build's coordinator. Only a token with no record at all counts as the build coordinator's.
    @Test func anUnusableRecordSendsTheTokenNowhere() async {
        await #expect(processExitsWith: .success) {
            let root = Self.useTokenPathOfItsOwn()
            defer { try? FileManager.default.removeItem(at: root) }
            let build = BuildEnvironment.current.coordinatorHTTPURL
            try AuthTokenStore.save("first-token", coordinatorURL: build + "/v1/device/token")
            try Data("second-token\n".utf8).write(to: root.appendingPathComponent("auth_token"))
            #expect(AuthTokenStore.load() == "second-token")
            #expect(AuthTokenStore.load(forOrigin: build) == nil, "the record names another token")
            let record = root.appendingPathComponent("auth_token.issuer.json")
            try Data(repeating: 0x20, count: 9000).write(to: record)
            #expect(AuthTokenStore.load(forOrigin: build) == nil, "the record is too large to read")
            try FileManager.default.removeItem(at: record)
            #expect(AuthTokenStore.load(forOrigin: build) == "second-token", "no record at all")
        }
    }

    /// The token is saved, and bound to its issuer, as `load` returns it, even when the coordinator's answer had
    /// whitespace around it.
    @Test func aTokenIsBoundAsItIsRead() async {
        await #expect(processExitsWith: .success) {
            let root = Self.useTokenPathOfItsOwn()
            defer { try? FileManager.default.removeItem(at: root) }
            try AuthTokenStore.save(" padded-token\n", coordinatorURL: "https://coordinator.invalid/v1/device/token")
            #expect(AuthTokenStore.load() == "padded-token")
            #expect(AuthTokenStore.issuer(for: "padded-token") == "https://coordinator.invalid/v1/device/token")
            #expect(AuthTokenStore.load(forOrigin: "https://coordinator.invalid") == "padded-token")
            #expect(AuthTokenStore.load(forOrigin: BuildEnvironment.current.coordinatorHTTPURL) == nil)
        }
    }

    /// Registration (`darkbloom start`) asks with the provider socket URL (`wss://…/ws/provider`).
    @Test func registrationUsesTheTokenOnlyWithItsIssuer() async {
        await #expect(processExitsWith: .success) {
            let root = Self.useTokenPathOfItsOwn()
            defer { try? FileManager.default.removeItem(at: root) }
            try AuthTokenStore.save("issued-token", coordinatorURL: "https://coordinator.invalid/v1/device/token")
            #expect(AuthTokenStore.load(forOrigin: "wss://coordinator.invalid/ws/provider") == "issued-token")
            #expect(AuthTokenStore.load(forOrigin: "wss://other-coordinator.invalid/ws/provider") == nil)
            #expect(AuthTokenStore.load(forOrigin: "wss://[::1]/ws/provider") == nil)
        }
    }

    /// Signing in to another coordinator replaces the token and its record; signing out removes both.
    @Test func aNewSignInMovesTheTokenAndSignOutClearsIt() async {
        await #expect(processExitsWith: .success) {
            let root = Self.useTokenPathOfItsOwn()
            defer { try? FileManager.default.removeItem(at: root) }
            try AuthTokenStore.save("first-token", coordinatorURL: "https://first.invalid/v1/device/token")
            try AuthTokenStore.save("second-token", coordinatorURL: "https://second.invalid/v1/device/token")
            #expect(AuthTokenStore.load(forOrigin: "https://first.invalid") == nil)
            #expect(AuthTokenStore.load(forOrigin: "https://second.invalid") == "second-token")
            try AuthTokenStore.delete()
            #expect(AuthTokenStore.load(forOrigin: "https://second.invalid") == nil)
        }
    }
}
