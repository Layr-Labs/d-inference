import Crypto
import Foundation

/// The prefix-cache scope of a local API's requests: the partition their KV,
/// SSD checkpoints and prompt tokens are kept under, never the empty scope and
/// never a coordinator request's (those are 43 base64url characters, without
/// this prefix).
///
/// With this Mac's own key (`LocalEndpoint.loadOrCreateToken`) the scope is
/// derived from it, so the same key finds its saved prefixes after a restart,
/// and a new key starts cold. Everyone who can use the API holds that one key,
/// so this shares nothing across a restart that one start did not share.
/// Without that key (`--no-auth`, or a key someone chose, which could be
/// guessed) the scope is random for each start.
///
/// The scope only names a partition. What a saved prefix may be reused by is
/// still decided by the store: its key, model, weights, prompt contract, build
/// and settings. Network serving keeps its cache key in memory
/// (`SSDCacheKeyScope`), so nothing it saved is readable after a restart
/// whatever this scope is.
enum LocalCacheScope {
    static let prefix = "local-native-"
    static let environmentKey = "DARKBLOOM_LOCAL_CACHE_SCOPE"
    private static let derivation = Data("darkbloom/local-cache-scope/v1".utf8)

    /// A scope no other start has.
    static func perStart() -> String { prefix + UUID().uuidString }

    /// The scope for `authToken`. `DARKBLOOM_LOCAL_CACHE_SCOPE` unset, empty or
    /// `key` derives it; any other value (`start`) is random for each start.
    static func scope(
        authToken: String?, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let choice = environment[environmentKey]?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        guard choice.isEmpty || choice == "key", let authToken, LocalEndpoint.isToken(authToken) else {
            return perStart()
        }
        let digest = HMAC<SHA256>.authenticationCode(for: derivation, using: SymmetricKey(data: Data(authToken.utf8)))
        return prefix + "v1-" + Data(digest).hexString
    }
}
