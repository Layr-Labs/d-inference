import Foundation

/// The SSD prefix-cache test settings and whether this build honors them from the process environment.
///
/// Debug builds, and builds compiled with `-DDARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV`, honor them. A release build
/// removes them from the process environment it serves with (`SSDPrefixCacheFactory.sanitizedProcessEnvironment`),
/// and its `darkbloom` refuses to start while any of them is set (`PrefixCacheTestEnvironmentGate`), so a run never
/// measures without the SSD cache it asked for. Explicit in-process `environment:` dictionaries are unaffected.
public enum PrefixCacheTestEnvironment {
    public static let allowEphemeralKey = "DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL"
    public static let testRootKey = "DARKBLOOM_PREFIX_CACHE_TEST_ROOT"
    public static let testPersistentKey = "DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY"

    public static let keys: Set<String> = [allowEphemeralKey, testRootKey, testPersistentKey]

    /// Whether this build honors the test settings from the process environment.
    public static var honoredInThisBuild: Bool {
        #if DEBUG || DARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV
        return true
        #else
        return false
        #endif
    }

    /// The test settings present in `environment`, sorted, whatever their value.
    public static func keys(setIn environment: [String: String]) -> [String] {
        keys.filter { environment[$0] != nil }.sorted()
    }
}
