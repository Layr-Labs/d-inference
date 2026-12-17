import Foundation

/// Opt-in for hardware load, power and fan gauges on the provider-local
/// `/metrics` endpoint. Off unless `DARKBLOOM_HARDWARE_TELEMETRY` is an on word;
/// with it off no monitor, sampler or SMC reader is constructed.
public enum HardwareTelemetrySwitch {
    public static let environmentKey = "DARKBLOOM_HARDWARE_TELEMETRY"

    public static func isEnabled(environment: [String: String]) -> Bool {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return ["1", "true", "yes", "on"].contains(raw)
    }
}
