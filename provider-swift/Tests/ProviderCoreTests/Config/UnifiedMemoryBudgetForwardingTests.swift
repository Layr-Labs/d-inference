import Testing

@testable import ProviderCore

@Suite("Unified memory budget switch forwarding")
struct UnifiedMemoryBudgetForwardingTests {
    @Test func switchIsDefaultOff() {
        let key = UnifiedMemoryBudgetSwitch.environmentKey
        #expect(!UnifiedMemoryBudgetSwitch.isEnabled(environment: [:]))
        #expect(!UnifiedMemoryBudgetSwitch.isEnabled(environment: [key: "0"]))
        #expect(!UnifiedMemoryBudgetSwitch.isEnabled(environment: [key: "off"]))
        #expect(UnifiedMemoryBudgetSwitch.isEnabled(environment: [key: "1"]))
        #expect(UnifiedMemoryBudgetSwitch.isEnabled(environment: [key: "on"]))
    }

    @Test func installedServiceForwardsExactSwitchValues() {
        let key = UnifiedMemoryBudgetSwitch.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(
            from: [key: "1"], injected: [], qwen4ResidencyProjected: false)[key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(
            from: [key: "0"], injected: [], qwen4ResidencyProjected: false)[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(
            from: [key: "off"], injected: [], qwen4ResidencyProjected: false)[key] == "off")
        #expect(LaunchAgent.passthroughEnvironment(
            from: [:], injected: [], qwen4ResidencyProjected: false)[key] == nil)
    }
}
