import Foundation
import Testing
@testable import ProviderCore

/// `login` opens the coordinator's sign-in link by itself only when it is an `https` URL on the coordinator's host or
/// a sibling under its parent domain; anything else is only shown.
struct DeviceLoginBrowserLinkTests {
    static let coordinator = "https://api.example.test"

    @Test(arguments: [
        "https://api.example.test/link",
        "https://console.example.test/link?purpose=desktop_account",
        "https://example.test/link",
        "https://CONSOLE.Example.Test/link",
        "https://console.example.test./link",
        "https://console.example.test:8443/link",
    ])
    func aLinkOnTheCoordinatorsSiteOpens(_ link: String) {
        #expect(DeviceLoginBrowserLink.openable(link, coordinatorURL: Self.coordinator) != nil)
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
        "https://user:pass@console.example.test/link",
        "https://console.example.test\\@elsewhere.test/link",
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
        #expect(DeviceLoginBrowserLink.openable(link, coordinatorURL: Self.coordinator) == nil, "\(link)")
    }

    /// A coordinator on a two-label name or an address allows its own host only.
    @Test func aShortOrAddressCoordinatorAllowsOnlyItself() {
        #expect(DeviceLoginBrowserLink.openable("https://example.test/link", coordinatorURL: "https://example.test") != nil)
        #expect(DeviceLoginBrowserLink.openable("https://other.test/link", coordinatorURL: "https://example.test") == nil)
        #expect(DeviceLoginBrowserLink.openable("https://10.0.0.5/link", coordinatorURL: "https://10.0.0.5:8443") != nil)
        #expect(DeviceLoginBrowserLink.openable("https://9.0.0.5/link", coordinatorURL: "https://10.0.0.5") == nil)
        #expect(DeviceLoginBrowserLink.openable("https://x.0.0.5/link", coordinatorURL: "https://10.0.0.5") == nil)
    }

    /// What opens is the link as parsed, so the browser gets the URL that was checked.
    @Test func theOpenedLinkIsTheCheckedOne() {
        #expect(DeviceLoginBrowserLink.openable("https://console.example.test/link?purpose=desktop_account",
                                                coordinatorURL: Self.coordinator)
            == "https://console.example.test/link?purpose=desktop_account")
    }
}
