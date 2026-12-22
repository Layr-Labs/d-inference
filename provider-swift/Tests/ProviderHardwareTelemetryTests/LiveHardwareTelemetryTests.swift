import DarkbloomHardwareLoad
import Foundation
import Testing

@testable import ProviderHardwareTelemetry

/// Read-only live observation on the machine running the tests. A VM or CI
/// runner without SMC or IOReport channels may yield an empty or partial
/// block; the assertions stay structural and never require GPU work.
@Suite("Live read-only hardware telemetry")
struct LiveHardwareTelemetryTests {
    @Test func liveMetricsProviderEmitsOnlyValidPrometheusLines() async {
        let provider = HardwareTelemetryObserver.liveMetricsProvider(
            environment: ["DARKBLOOM_HARDWARE_TELEMETRY": "1"], providerPID: { nil })
        let text = await provider?() ?? ""
        print("HARDWARE_TELEMETRY_RECEIPT_BEGIN\n\(text)HARDWARE_TELEMETRY_RECEIPT_END")
        expectPrometheusShapedLines(text)
        if !text.isEmpty {
            #expect(text.contains("darkbloom_hardware_"))
        }
        let fans = ReadOnlySMCFanTelemetry().readTelemetry()
        print("FAN_TELEMETRY_RECEIPT \(String(describing: fans))")
        if let fans {
            #expect(!fans.fans.isEmpty || !fans.temperatures.isEmpty)
            #expect(fans.fans.allSatisfy { $0.actualRPM >= 0 && $0.maximumRPM >= $0.minimumRPM })
        }
    }
}
