import Foundation

/// Shared paged-MTP engine rollback switches read by the linked SDK in every
/// serving process. The provider forwards the operator's exact non-empty value
/// into installed provider and cluster service jobs; foreground and local
/// processes inherit it directly. Unset and empty are dropped so the installed
/// job sees the SDK default, matching the SDK's `!= "0"` parsing where empty
/// keeps the default path on. These keys have no provider default and are not
/// written by `SDKFeatureDefaults`.
enum EngineRollbackForwarding {
    static let keys = [
        "DARKBLOOM_NEMOTRON35_MTP_BATCHED_ATTENTION",
        "DARKBLOOM_PAGED_MTP_MULTI_QUERY",
    ]

    static func forwarded(
        from environment: [String: String],
        injected: Set<String> = SDKFeatureDefaults.injectedKeys
    ) -> [String: String] {
        var out: [String: String] = [:]
        for key in keys where !SDKFeatureDefaults.isInjected(key, in: environment, injected: injected) {
            if let value = environment[key], !value.isEmpty {
                out[key] = value
            }
        }
        return out
    }

    static func merge(
        into environment: [String: String],
        from operatorEnvironment: [String: String],
        injected: Set<String> = SDKFeatureDefaults.injectedKeys
    ) -> [String: String] {
        var out = environment
        for (key, value) in forwarded(from: operatorEnvironment, injected: injected) {
            out[key] = value
        }
        return out
    }
}
