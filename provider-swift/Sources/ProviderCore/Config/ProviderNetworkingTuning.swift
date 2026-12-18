import Foundation

/// Default-on tuning for the provider's coordinator WebSocket transport.
///
/// Unset (or any value other than `0`, `false`, `no`, `off`, trimmed,
/// case-insensitive) enables the network path tuning: an O(1) inbound
/// flow-control backlog queue, liveness pings suppressed while the link is
/// already receiving frames, and TLS session resumption with TCP Fast Open for
/// coordinator reconnects. Setting an off word restores the parent path
/// unchanged. Forwarded to the installed LaunchAgent at its exact value.
public enum ProviderNetworkingTuning {
    public static let environmentKey = "DARKBLOOM_PROVIDER_NET_TUNING"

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

    /// The process environment read once, like the other provider opt-ins.
    public static let enabledInProcess = isEnabled()
}
