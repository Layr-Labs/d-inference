import MLXLLM
import MLXLMCommon
import Testing
@testable import ProviderCore

/// `DARKBLOOM_GEMMA4_MTP_COUPLED` turns coupled drafting
/// (`CBv2MTPConfig.coupledProposals`) on for Gemma 4's MTP drafter
/// (`Gemma4MTPCoupledPolicy.coupledProposals`). Off by default; never on for
/// another drafter. Output is unchanged either way (the SDK's exact
/// acceptance); only acceptance can move.
@Suite("Gemma 4 MTP coupled drafting switch")
struct Gemma4MTPCoupledSwitchTests {
    private let key = Gemma4MTPCoupledPolicy.coupledKey

    @Test func offByDefaultAndOnlyForGemma4sDrafter() {
        #expect(key == "DARKBLOOM_GEMMA4_MTP_COUPLED")
        #expect(!Gemma4MTPCoupledPolicy.coupledByDefault)
        // The pinned SDK's Gemma 4 drafter takes the coupled step.
        #expect((Gemma4CBv2MTPDrafter.self as Any.Type) is any CBv2MTPCoupledStepDrafter.Type)
        // No Gemma 4 drafter, no coupling, whatever the key says.
        #expect(!Gemma4MTPCoupledPolicy.coupledProposals(drafter: nil, environment: [key: "1"]))
    }

    @Test func theSwitchReachesABackgroundProvider() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }
}
