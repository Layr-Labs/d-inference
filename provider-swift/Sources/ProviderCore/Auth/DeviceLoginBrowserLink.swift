import Foundation

/// Which sign-in link from a device-code answer `login` may open in the browser by itself.
///
/// Only an `https` link with no user info, on the coordinator's own host or a host under its parent domain (a
/// coordinator at `api.example.com` may send `console.example.com`), and only in plain URL characters. Anything else
/// is still shown to the user (`onDisplayCode`), so they can open it themselves, but nothing opens it for them.
enum DeviceLoginBrowserLink {
    /// The link to open, rebuilt from its parsed parts; nil when it may not be opened automatically.
    static func openable(_ link: String, coordinatorURL: String) -> String? {
        guard link.unicodeScalars.allSatisfy(isPlainURLCharacter),
              let components = URLComponents(string: link),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              let host = hostName(components.percentEncodedHost),
              let coordinator = hostName(URLComponents(string: coordinatorURL)?.percentEncodedHost),
              accepts(host, from: coordinator)
        else { return nil }
        return components.url?.absoluteString
    }

    /// The coordinator's host, or one under the domain one label above it. An address literal, or a host whose parent
    /// would be a bare top-level label, allows only itself.
    private static func accepts(_ host: String, from coordinator: String) -> Bool {
        if host == coordinator { return true }
        let labels = coordinator.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 3, labels.last?.contains(where: \.isLetter) == true else { return false }
        let parent = labels.dropFirst().joined(separator: ".")
        return host == parent || host.hasSuffix("." + parent)
    }

    /// A lowercase DNS name without a trailing dot; nil for none, a percent-encoded host or an address literal in
    /// brackets.
    private static func hostName(_ raw: String?) -> String? {
        guard var host = raw?.lowercased(), !host.contains("%"), !host.contains("["), !host.contains(":") else {
            return nil
        }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, !host.hasPrefix("."), !host.contains("..") else { return nil }
        return host
    }

    /// Printable ASCII other than space and the characters RFC 3986 never allows unencoded.
    private static func isPlainURLCharacter(_ scalar: Unicode.Scalar) -> Bool {
        (0x21...0x7E).contains(scalar.value) && !"\"<>\\^`{|}".unicodeScalars.contains(scalar)
    }
}
