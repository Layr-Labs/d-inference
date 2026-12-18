import Foundation
import Testing
@testable import ProviderCore

/// `login` opens the coordinator's sign-in link by itself only when it is an `https` URL on the coordinator's host, or,
/// for the build's own coordinator, on its domain; anything else is only shown.
struct DeviceLoginBrowserLinkTests {
    /// Stands in for the build's own coordinator.
    static let build = "https://api.example.test"

    static func openable(_ link: String, coordinator: String = build) -> String? {
        DeviceLoginBrowserLink.openable(link, coordinatorURL: coordinator, buildCoordinatorURL: build)
    }

    @Test(arguments: [
        "https://api.example.test/link",
        "https://console.example.test/link?purpose=desktop_account",
        "https://example.test/link",
        "https://console.dev.example.test/link",
        "HTTPS://CONSOLE.Example.Test/link",
        "https://console.example.test./link",
        "https://console.example.test:8443/link",
    ])
    func aLinkOnTheBuildCoordinatorsSiteOpens(_ link: String) {
        #expect(Self.openable(link) != nil)
    }

    @Test(arguments: [
        "http://console.example.test/link",
        "file:///tmp/link.html",
        "mailto:owner@example.test",
        "--help",
        "/link",
        "https://example.test.elsewhere.test/link",
        "https://elsewhere.test/link",
        "https://notexample.test/link",
        "https://user@console.example.test/link",
        "https://@console.example.test/link",
        "https://user:pass@console.example.test/link",
        "https://console.example.test\\@elsewhere.test/link",
        "https://elsewhere;.example.test/link",
        "https://console.example.test/link with space",
        "https://console.example.test/li\nnk",
        "https://consolé.example.test/link",
        "https://%65xample.test/link",
        "https://[::1]/link",
        "https://test/link",
        "https:///link",
        "",
    ])
    func anyOtherLinkIsOnlyShown(_ link: String) {
        #expect(Self.openable(link) == nil, "\(link)")
    }

    /// Another coordinator's parent domain may be shared by unrelated sites: only its own host opens.
    @Test func anotherCoordinatorAllowsOnlyItsOwnHost() {
        let custom = "https://coordinator.hosting.test"
        #expect(Self.openable("https://coordinator.hosting.test/link", coordinator: custom) != nil)
        #expect(Self.openable("https://coordinator.hosting.test:8443/link", coordinator: custom) != nil)
        #expect(Self.openable("https://other-tenant.hosting.test/link", coordinator: custom) == nil)
        #expect(Self.openable("https://hosting.test/link", coordinator: custom) == nil)
        #expect(Self.openable("https://console.example.test/link", coordinator: custom) == nil)
        #expect(Self.openable("https://10.0.0.5/link", coordinator: "https://10.0.0.5:8443") != nil)
        #expect(Self.openable("https://10.0.0.6/link", coordinator: "https://10.0.0.5") == nil)
    }

    /// The domain allowance needs the build coordinator's exact `https` origin: not plain `http`, not another port.
    @Test func theDomainNeedsTheBuildCoordinatorsExactOrigin() {
        for coordinator in ["http://api.example.test", "ws://api.example.test", "https://api.example.test:8443"] {
            #expect(Self.openable("https://console.example.test/link", coordinator: coordinator) == nil, "\(coordinator)")
            #expect(Self.openable("https://api.example.test/link", coordinator: coordinator) != nil, "\(coordinator)")
        }
        for coordinator in ["https://API.example.test:443/", "wss://api.example.test/ws/provider"] {
            #expect(Self.openable("https://console.example.test/link", coordinator: coordinator) != nil, "\(coordinator)")
        }
    }

    /// The link and code as printed: anything outside printable ASCII is shown as `?`, so no control sequence runs.
    @Test func printedTextIsPlain() {
        #expect(DeviceLoginBrowserLink.displayable("https://console.example.test/link?purpose=desktop_account")
            == "https://console.example.test/link?purpose=desktop_account")
        #expect(DeviceLoginBrowserLink.displayable("ab\u{1B}]8;;file:///x\u{07}cd\n\u{FC}") == "ab?]8;;file:///x?cd??")
    }

    /// What opens is the link as parsed, so the browser gets the URL that was checked.
    @Test func theOpenedLinkIsTheCheckedOne() {
        #expect(Self.openable("https://console.example.test/link?purpose=desktop_account")
            == "https://console.example.test/link?purpose=desktop_account")
    }
}
