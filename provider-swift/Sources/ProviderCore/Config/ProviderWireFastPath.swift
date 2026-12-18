import Foundation

/// Default-on fast path for the provider's outbound encrypted response frame path.
///
/// Unset (or any value other than `0`, `false`, `no`, `off`, trimmed,
/// case-insensitive) selects the allocation-reduced seal and JSON encode path,
/// which emits byte-for-byte the same WebSocket frames as the parent path.
/// Setting an off word restores the parent path unchanged. Forwarded to the
/// installed LaunchAgent at its exact value.
public enum ProviderWireFastPath {
    public static let environmentKey = "DARKBLOOM_PROVIDER_WIRE_FAST_PATH"

    private static let offWords: Set<String> = ["0", "false", "no", "off"]

    public static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return true }
        return !offWords.contains(raw)
    }
}
