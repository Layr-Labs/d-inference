import Foundation
import Testing
@testable import ProviderCore

private let unusualAddresses = [
    "ws://127.0.0.1:5278/ws/ws/provider/provider3/ws/provider",
    "wss://h.invalid:44/ws/ws/provider/provider3/ws/provider",
    "wss://h.invalid/ws/provider/ws/provider",
    "ws://h.invalid/ws/provider//",
    "https://h.invalid//ws/provider",
    "https://h.invalid/a/ws/provider/b",
    "wss://h.invalid/ws%2Fprovider",
    "https://owner@h.invalid/ws/provider",
    "http://[::1]:8080/ws/provider",
    "https://h.invalid./ws/provider",
    "https://h.invalid:443/ws/provider",
    "https://h.invalid?/ws/provider",
    "https://h.invalid#/ws/provider",
    "WSS://Host.invalid/ws/provider",
    "   wss://h.invalid/ws/provider  ",
    "ftp://h.invalid/ws/provider",
    "h.invalid:8080/ws/provider",
    "/ws/provider",
    "not a url",
    "",
]

/// One conversion from the configured coordinator address to its HTTP base, shared by every caller: only the parsed
/// path changes, so the base has the address's own origin, and converting it again changes nothing.
@Suite("Coordinator HTTP base")
struct CoordinatorHTTPBaseTests {
    @Test func theUsualAddressesKeepTheirBase() {
        #expect(coordinatorHTTPBase("wss://api.darkbloom.dev/ws/provider") == "https://api.darkbloom.dev")
        #expect(coordinatorHTTPBase("ws://localhost:8080/ws/provider") == "http://localhost:8080")
        #expect(coordinatorHTTPBase("https://coordinator.invalid") == "https://coordinator.invalid")
        #expect(coordinatorHTTPBase("https://coordinator.invalid/") == "https://coordinator.invalid")
        #expect(coordinatorHTTPBase("https://h.invalid/prefix/ws/provider?x=1#f") == "https://h.invalid/prefix")
        // An explicit default port is kept, and is the same origin as none.
        #expect(coordinatorHTTPBase("wss://api.darkbloom.dev:443/ws/provider") == "https://api.darkbloom.dev:443")
        #expect(AuthTokenStore.normalizedOrigin(of: coordinatorHTTPBase("wss://api.darkbloom.dev:443/ws/provider"))
            == AuthTokenStore.normalizedOrigin(of: "https://api.darkbloom.dev"))
    }

    /// The provider socket path written into the path more than once never changes the host or the port.
    @Test func onlyThePathChanges() {
        let address = "ws://127.0.0.1:5278/ws/ws/provider/provider3/ws/provider"
        #expect(coordinatorHTTPBase(address) == "http://127.0.0.1:5278/ws/ws/provider/provider3")
        #expect(coordinatorHTTPBase(coordinatorHTTPBase(address)) == "http://127.0.0.1:5278/ws/ws/provider/provider3")
        #expect(coordinatorHTTPBase("wss://h.invalid:44/ws/ws/provider/provider3/ws/provider")
            == "https://h.invalid:44/ws/ws/provider/provider3")
    }

    @Test(arguments: unusualAddresses)
    func convertingAgainChangesNothingAndKeepsTheOrigin(address: String) {
        let once = coordinatorHTTPBase(address)
        #expect(coordinatorHTTPBase(once) == once)
        if let origin = AuthTokenStore.normalizedOrigin(of: address) {
            #expect(AuthTokenStore.normalizedOrigin(of: once) == origin)
        }
    }

    @Test func anAddressItCantReadIsLeftAsGiven() {
        for address in ["ftp://h.invalid/ws/provider", "h.invalid:8080/ws/provider", "/ws/provider", "not a url", ""] {
            #expect(coordinatorHTTPBaseURL(address) == nil, "\(address)")
            #expect(coordinatorHTTPBase(address) == address, "\(address)")
        }
    }

    /// Release checks use the same base's origin, without its path or user info.
    @Test func releaseChecksUseTheSameOrigin() {
        #expect(SelfUpdater.releaseCheckBase("wss://api.darkbloom.dev/ws/provider") == "https://api.darkbloom.dev")
        #expect(SelfUpdater.releaseCheckBase("WSS://Host.invalid/prefix/ws/provider") == "https://Host.invalid")
        #expect(SelfUpdater.releaseCheckBase("ws://[::1]:8080/ws/provider") == "http://[::1]:8080")
        #expect(SelfUpdater.releaseCheckBase("https://owner@h.invalid:444/x") == "https://h.invalid:444")
        #expect(SelfUpdater.releaseCheckBase("http://exa mple.invalid") == "http://exa mple.invalid")
        for address in unusualAddresses {
            guard let origin = AuthTokenStore.normalizedOrigin(of: address) else { continue }
            #expect(AuthTokenStore.normalizedOrigin(of: SelfUpdater.releaseCheckBase(address)) == origin, "\(address)")
        }
    }

    /// The local router's upstream is the same base.
    @Test func theLocalRouterUsesTheSameBase() {
        for address in unusualAddresses {
            guard let base = coordinatorHTTPBaseURL(address) else { continue }
            #expect(LocalRouterPolicy.upstreamBaseURL(coordinatorURL: address) == base, "\(address)")
        }
    }
}
