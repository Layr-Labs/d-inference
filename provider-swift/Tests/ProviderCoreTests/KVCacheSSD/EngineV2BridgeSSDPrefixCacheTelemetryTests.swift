import Foundation
import Testing
@testable import ProviderCore

@Suite("EngineV2BridgeSSDPrefixCacheTelemetryTests")
struct EngineV2BridgeSSDPrefixCacheTelemetryTests {
    @Test("prefixCacheTelemetryIntervalSecs defaults to 15s and honors overrides / 0 disable")
    func telemetryRefreshIntervalResolution() {
        let flag = PrefixCachePolicy.statsIntervalEnvironmentFlag
        for value in ["0", "15", "120"] {
            #expect(LaunchAgent.passthroughEnvironment(from: [flag: value])[flag] == value)
        }
        #expect(EngineV2Bridge.defaultPrefixCacheTelemetryRefreshIntervalSecs == 15)
        #expect(EngineV2Bridge.prefixCacheTelemetryIntervalSecs(environment: [:]) == 15)
        #expect(EngineV2Bridge.prefixCacheTelemetryIntervalSecs(
            environment: [PrefixCachePolicy.statsIntervalEnvironmentFlag: "0"]) == 0)
        #expect(EngineV2Bridge.prefixCacheTelemetryIntervalSecs(
            environment: [PrefixCachePolicy.statsIntervalEnvironmentFlag: "30"]) == 30)
        for malformed in ["", "-5", "abc"] {
            #expect(EngineV2Bridge.prefixCacheTelemetryIntervalSecs(
                environment: [PrefixCachePolicy.statsIntervalEnvironmentFlag: malformed]) == 15)
        }
    }
}
