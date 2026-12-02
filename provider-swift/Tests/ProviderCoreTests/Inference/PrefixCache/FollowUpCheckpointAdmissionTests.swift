import MLXLMServer
import Testing
@testable import ProviderCore

/// `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES` (on by default since 0.10.20): a fleet-novel
/// prompt whose next turn will very likely extend it (tools declared, or an
/// earlier assistant / tool turn) still writes its complete checkpoints.
@Suite("Follow-up checkpoint admission switch")
struct FollowUpCheckpointAdmissionTests {
    private let key = FollowUpCheckpointAdmission.environmentKey
    private let tool = OpenAITool(function: .init(name: "read_file"))

    private func request(_ roles: [OpenAIRole], tools: [OpenAITool]? = nil) -> OpenAIChatCompletionRequest {
        OpenAIChatCompletionRequest(
            model: "thinkingmachines/Inkling-2-Mini",
            messages: roles.map { OpenAIChatMessage(role: $0, content: .text("x")) },
            tools: tools)
    }

    @Test("only an off word turns it off; the key reaches an installed service")
    func switchWords() {
        #expect(key == "DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES")
        #expect(FollowUpCheckpointAdmission.isOn(environment: [:]))
        for value in ["", "1", "true", "yes", "on", " ON ", "True", "2", "enabled"] {
            #expect(FollowUpCheckpointAdmission.isOn(environment: [key: value]), "\(value)")
        }
        for value in ["0", "false", "no", "off", " OFF "] {
            #expect(!FollowUpCheckpointAdmission.isOn(environment: [key: value]), "\(value)")
        }
        #expect(LaunchAgent.passthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"], injected: [])[key] == "0")
    }

    @Test("on by default: a conversation expects a follow-up unless the switch is off")
    func onByDefault() {
        let agentic = request([.system, .user, .assistant, .tool], tools: [tool])
        #expect(FollowUpCheckpointAdmission.expectsFollowUp(agentic, environment: [:]))
        #expect(!FollowUpCheckpointAdmission.expectsFollowUp(agentic, environment: [key: "0"]))
    }

    @Test("on: tools or an earlier assistant / tool turn expect a follow-up; a first plain message does not")
    func conversations() {
        let on = [key: "1"]
        #expect(FollowUpCheckpointAdmission.expectsFollowUp(request([.system, .user], tools: [tool]), environment: on))
        #expect(FollowUpCheckpointAdmission.expectsFollowUp(request([.user, .assistant, .user]), environment: on))
        #expect(FollowUpCheckpointAdmission.expectsFollowUp(request([.user, .tool]), environment: on))
        #expect(!FollowUpCheckpointAdmission.expectsFollowUp(request([.system, .user]), environment: on))
        #expect(!FollowUpCheckpointAdmission.expectsFollowUp(request([.user], tools: []), environment: on))
    }

    @Test("the gated demand carries the verdict and is nil exactly when the plain demand is")
    func gatedDemand() {
        let planned = RemotePrefixCacheContext(cacheScope: "s", cacheReceiptNonce: "n", repeatedPrefixTokens: 0)
        #expect(planned.donationDemand == SSDCheckpointDonationDemand(repeatedPrefixTokens: 0))
        #expect(planned.donationDemand?.expectsFollowUp == false)
        #expect(planned.gatedDonationDemand(expectsFollowUp: false) == planned.donationDemand)
        let gated = planned.gatedDonationDemand(expectsFollowUp: true)
        #expect(gated?.repeatedPrefixTokens == 0)
        #expect(gated?.expectsFollowUp == true)
        // No scope, or an older coordinator without the field: no demand at
        // all, so the store keeps its legacy write either way.
        let unscoped = RemotePrefixCacheContext(cacheScope: nil, cacheReceiptNonce: "n", repeatedPrefixTokens: 0)
        #expect(unscoped.gatedDonationDemand(expectsFollowUp: true) == nil)
        let older = RemotePrefixCacheContext(cacheScope: "s", cacheReceiptNonce: "n")
        #expect(older.gatedDonationDemand(expectsFollowUp: true) == nil)
    }

    @Test("the LaunchAgent forwards the operator's value")
    func forwarded() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }
}
