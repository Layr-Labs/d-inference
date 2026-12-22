import Testing

@testable import ProviderCore

/// The W8E Qwen4 pooled-bank switches are default OFF, forwarded at any
/// non-empty value, and near names are not forwarded.
@Suite("Qwen4 pooled bank switches reach the LaunchAgent")
struct Qwen4PooledBankForwardingTests {
    static let keys = [
        "DARKBLOOM_QWEN4_QSA_POOLED_BANK_KEEP",
        "DARKBLOOM_QWEN4_QSA_POOLED_BANK_TIGHT",
        "DARKBLOOM_QWEN4_QSA_POOLED_APPEND_EVAL",
    ]

    static func forwarded(_ key: String, _ value: String) -> String? {
        LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key]
    }

    @Test func theW8EPooledBankSwitchesAreForwardedAndNearNamesAreNot() {
        for key in Self.keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["0", "1", "true", "bogus"] {
                #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
            }
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(key + "_MAX"), "\(key)")
            #expect(Self.forwarded(key + "2", "1") == nil, "\(key)")
            #expect(Self.forwarded(key.lowercased(), "1") == nil, "\(key)")
        }
    }

    @Test func theW8EPooledBankSwitchesAreOffByDefault() {
        for key in Self.keys {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil, "\(key)")
        }
    }
}
