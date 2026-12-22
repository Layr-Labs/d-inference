import Foundation

/// The coordinator's HTTP base from its configured address (`[coordinator] url`, `--coordinator-url`, or a base already
/// derived from one): `ws` → `http`, `wss` → `https`, a trailing provider socket path (`/ws/provider`) and trailing
/// slashes dropped from the path, and the query and fragment dropped.
///   - `wss://api.darkbloom.dev/ws/provider` → `https://api.darkbloom.dev`
///   - `ws://localhost:8080/ws/provider` → `http://localhost:8080`
///
/// Only the parsed path changes, so the user info, host and port stay as given and the base has the address's own
/// origin (`AuthTokenStore.normalizedOrigin`). The result never ends in a slash or the socket path, so converting it
/// again changes nothing. Every caller that derives a coordinator URL from the configured address uses this. Nil for
/// an address without a host or with a scheme other than `ws`, `wss`, `http` or `https`.
public func coordinatorHTTPBaseURL(_ address: String) -> URL? {
    let httpSchemes = ["ws": "http", "wss": "https", "http": "http", "https": "https"]
    guard var components = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = components.scheme.flatMap({ httpSchemes[$0.lowercased()] }),
          components.host?.isEmpty == false
    else { return nil }
    components.scheme = scheme
    var path = components.percentEncodedPath
    while true {
        if path.hasSuffix("/") {
            path.removeLast()
        } else if path.hasSuffix(providerSocketPath) {
            path.removeLast(providerSocketPath.count)
        } else {
            break
        }
    }
    components.percentEncodedPath = path
    components.query = nil
    components.fragment = nil
    return components.url
}

/// `coordinatorHTTPBaseURL` as text. An address it can't read is returned trimmed and otherwise unchanged, so a request
/// built from it fails rather than going somewhere else.
public func coordinatorHTTPBase(_ address: String) -> String {
    coordinatorHTTPBaseURL(address)?.absoluteString ?? address.trimmingCharacters(in: .whitespacesAndNewlines)
}

private let providerSocketPath = "/ws/provider"
