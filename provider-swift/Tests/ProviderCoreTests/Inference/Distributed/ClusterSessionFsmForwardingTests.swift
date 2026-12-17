import Foundation
import Testing
@testable import ProviderCore

@Suite("Two-Mac session FSM LaunchAgent forwarding")
struct ClusterSessionFsmForwardingTests {
    @Test("Only explicit opt-in values are parsed as enabled; the switch is forwarded by LaunchAgent")
    func forwarding() {
        let key = ClusterSessionFsmSwitch.environmentKey
        #expect(key == "DARKBLOOM_CLUSTER_SESSION_FSM")
        #expect(LaunchAgent.passthroughEnvKeys.contains(key))
        let forwarded = LaunchAgent.passthroughEnvironment(from: [key: "1"], qwen4ResidencyProjected: false)
        #expect(forwarded[key] == "1")
        let off = LaunchAgent.passthroughEnvironment(from: [key: "0"], qwen4ResidencyProjected: false)
        #expect(off[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:], qwen4ResidencyProjected: false)[key] == nil)
    }
}
