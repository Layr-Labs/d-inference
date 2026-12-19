import Foundation
import HummingbirdTesting
import NIOCore
import Testing

@testable import ProviderCore

private func expectPrometheusLines(_ body: String) {
    let shape =
        #/^(?:# (?:TYPE|HELP) .+|[a-zA-Z_:][a-zA-Z0-9_:]*(?:\{[^}]*\})? -?(?:[0-9][0-9eE+\-.]*|Inf|NaN))$/#
    for line in body.split(separator: "\n", omittingEmptySubsequences: false) where !line.isEmpty {
        #expect(line.wholeMatch(of: shape) != nil, "malformed line: \(line.debugDescription)")
    }
}

private func metricsApplication(
    hardwareMetrics: (@Sendable () async -> String)? = nil
) -> LocalInferenceApplication {
    makeLocalInferenceApplication(
        config: .init(host: "127.0.0.1", port: 0, authToken: nil),
        defaultMaxTokens: 128,
        acquire: { modelId in
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        },
        tokenizerProvider: { _ in
            throw MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization
        },
        availableModels: { [] },
        mtpSlots: { [] },
        hardwareMetrics: hardwareMetrics)
}

@Suite("/metrics: opt-in hardware telemetry block")
struct HardwareTelemetryMetricsTests {
    private static let hardwareBlock =
        "# TYPE darkbloom_hardware_thermal_state gauge\n"
        + "darkbloom_hardware_thermal_state{chip_family=\"m4\",state=\"nominal\"} 1\n"

    @Test func metricsEndpointAppendsHardwareBlockWhenProvided() async throws {
        let app = metricsApplication(hardwareMetrics: { Self.hardwareBlock })
        try await app.test(.router) { client in
            try await client.execute(uri: "/metrics", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "text/plain; charset=utf-8")
                let body = String(buffer: response.body)
                #expect(body.contains("mlx_server_requests_total"))
                #expect(body.contains(#"darkbloom_hardware_thermal_state{chip_family="m4",state="nominal"} 1"#))
                expectPrometheusLines(body)
                #expect(body.hasSuffix("\n") && !body.hasSuffix("\n\n"))
            }
        }
    }

    @Test func metricsEndpointWithoutHardwareBlockHasNoHardwareLines() async throws {
        let app = metricsApplication()
        try await app.test(.router) { client in
            try await client.execute(uri: "/metrics", method: .get) { response in
                #expect(response.status == .ok)
                let body = String(buffer: response.body)
                #expect(body.contains("mlx_server_requests_total"))
                #expect(!body.contains("darkbloom_hardware_"))
                expectPrometheusLines(body)
            }
        }
    }

    @Test func hardwareTelemetrySwitchIsForwardedToInstalledService() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains("DARKBLOOM_HARDWARE_TELEMETRY"))
        let forwarded = LaunchAgent.passthroughEnvironment(
            from: ["DARKBLOOM_HARDWARE_TELEMETRY": "1"], injected: [],
            qwen4ResidencyProjected: false)
        #expect(forwarded["DARKBLOOM_HARDWARE_TELEMETRY"] == "1")
    }
}
