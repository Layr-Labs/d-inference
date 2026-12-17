import Foundation

/// Opt-in fast path for the provider's outbound encrypted response frame path.
///
/// `DARKBLOOM_PROVIDER_WIRE_FAST_PATH=1` (surrounding whitespace trimmed) selects
/// the allocation-reduced seal and JSON encode path, which emits byte-for-byte
/// the same WebSocket frames as the parent path. Any other value, or unset,
/// keeps the parent path unchanged. Forwarded to the installed LaunchAgent at
/// its exact value.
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
