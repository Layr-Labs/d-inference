import Foundation

/// Which sign-in link from a device-code answer `login` may open in the browser by itself.
///
/// Only an `https` link with no user info, in plain URL characters, on the coordinator's own host; with the build's
/// own coordinator, also on any host of its domain (`api.darkbloom.dev` sends `console.darkbloom.dev`). Anything else
/// is still shown to the user (`onDisplayCode`), so they can open it themselves, but nothing opens it for them.
enum DeviceLoginBrowserLink {
    /// The link to open, rebuilt from its parsed parts; nil when it may not be opened automatically.
    static func openable(_ link: String, coordinatorURL: String,
                         buildCoordinatorURL: String = BuildEnvironment.current.coordinatorHTTPURL) -> String? {
        guard link.unicodeScalars.allSatisfy(isPlainURLCharacter),
              let components = URLComponents(string: link),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              let host = hostName(components.percentEncodedHost),
              let coordinator = hostName(of: coordinatorURL),
              accepts(host, from: coordinator, build: hostName(of: buildCoordinatorURL))
        else { return nil }
        return components.url?.absoluteString
    }

    private static func hostName(of url: String) -> String? {
        hostName(URLComponents(string: url)?.percentEncodedHost)
    }

    /// The coordinator's host; for the build's own coordinator, also its domain (its last two labels) and every host
    /// under it. Another coordinator's parent domain may be shared by unrelated sites, so it allows only itself.
    private static func accepts(_ host: String, from coordinator: String, build: String?) -> Bool {
        if host == coordinator { return true }
        guard coordinator == build else { return false }
        let domain = coordinator.split(separator: ".").suffix(2).joined(separator: ".")
        return host == domain || host.hasSuffix("." + domain)
    }

    /// A lowercase DNS name (letters, digits, hyphens and dots) without a trailing dot; nil for anything else, such as
    /// a percent-encoded host or an address literal in brackets.
    private static func hostName(_ raw: String?) -> String? {
        guard var host = raw?.lowercased() else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, !host.hasPrefix("."), !host.contains(".."),
              host.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "." })
        else { return nil }
        return host
    }

    /// Printable ASCII other than space and the characters RFC 3986 never allows unencoded.
    private static func isPlainURLCharacter(_ scalar: Unicode.Scalar) -> Bool {
        (0x21...0x7E).contains(scalar.value) && !"\"<>\\^`{|}".unicodeScalars.contains(scalar)
    }
}
