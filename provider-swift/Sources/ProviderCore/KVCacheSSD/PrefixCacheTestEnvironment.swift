import Foundation

/// The SSD prefix-cache test settings and whether this build honors them from the process environment.
///
/// Debug builds, and builds compiled with `-DDARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV`, honor them. A release build
/// removes them from the process environment it serves with (`SSDPrefixCacheFactory.sanitizedProcessEnvironment`),
/// and its `darkbloom` refuses to start while any of them is set (`PrefixCacheTestEnvironmentGate`), so a run never
/// measures without the SSD cache it asked for. Explicit in-process `environment:` dictionaries are unaffected.
///
/// Each setting is a `DeveloperSwitch` declared for every build: that declaration is what an explicit dictionary
/// gets. `honoredInThisBuild`, not the declaration, decides whether the process environment reaches them.
public enum PrefixCacheTestEnvironment {
    public static let allowEphemeralKey = DeveloperSwitch.prefixCacheAllowEphemeral.environmentKey
    public static let testRootKey = DeveloperSwitch.prefixCacheTestRoot.environmentKey
    public static let testPersistentKey = DeveloperSwitch.prefixCacheTestPersistentKey.environmentKey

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
