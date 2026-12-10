// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer
import Testing

@testable import ProviderCore

/// Qwen4's visible thought held until its first call or answer byte
/// (`InklingToolReasoningHold.appliesToQwen4`), an opt-in off by default.
@Suite("Qwen4 tool reasoning hold")
struct Qwen4ToolReasoningHoldTests {
    typealias Hold = InklingToolReasoningHold
    static let key = "DARKBLOOM_TOOL_REASONING_HOLD_QWEN4"

    @Test func theSwitchIsOffUnlessSetOn() {
        #expect(Hold.qwen4EnvironmentKey == Self.key)
        for (raw, on) in [(nil, false), ("", false), ("0", false), ("off", false), ("1", true), (" On ", true),
                          ("YES", true)] as [(String?, Bool)] {
            #expect(InklingAutoCallRetry.isEnabled(raw) == on, "\(raw ?? "unset")")
        }
        if ProcessInfo.processInfo.environment[Self.key] == nil { #expect(!Hold.qwen4Enabled) }
    }

    @Test func onlyACheckedQwen4AutoRequestWithToolsOnTheCoordinatorPathHolds() throws {
        let request = try Qwen4AutoCallCheckTests.request()
        let checked = try Qwen4AutoCallCheckTests.prepared(request, checked: true)
        let unchecked = try Qwen4AutoCallCheckTests.prepared(request, checked: false)
        func holds(_ prepared: ToolChoicePromptPolicy.Prepared, qwen4: Bool = true, coordinator: Bool = true,
                   withholds: Bool = false, logprobs: Bool = false, enabled: Bool = true) -> Bool {
            Hold.appliesToQwen4(prepared: prepared, qwen4Reasoning: qwen4, servesCoordinator: coordinator,
                withholdsReasoning: withholds, logprobs: logprobs, enabled: enabled)
        }
        #expect(holds(checked))
        #expect(!holds(checked, enabled: false))
        #expect(!holds(unchecked))
        #expect(!holds(checked, qwen4: false))
        #expect(!holds(checked, coordinator: false))
        #expect(!holds(checked, withholds: true))
        #expect(!holds(checked, logprobs: true))
        let required = try Qwen4AutoCallCheckTests.prepared(Qwen4AutoCallCheckTests.request(choice: "required"),
            checked: true)
        #expect(!holds(required))
        #expect(Hold.writesQwen4Reasoning(modelType: "qwen4_moe"))
        #expect(!Hold.writesQwen4Reasoning(modelType: "gemma4"))
    }

    /// The gate's reasoning-delta mode holds Qwen4's thought and lets it leave
    /// in one piece before what follows.
    @Test func aHeldThoughtLeavesInOnePieceBeforeTheCall() {
        var gate = Hold.Gate(releaseAt: .now + .seconds(8), mode: .inklingReasoning)
        let first = MLXServerGenerationEvent.parsed(.init(content: "", reasoningContent: "Need the "))
        let second = MLXServerGenerationEvent.parsed(.init(content: "", reasoningContent: "weather."))
        let heldFirst = gate.holds(first)
        let heldSecond = gate.holds(second)
        let heldCall = gate.holds(.content("call"))
        #expect(heldFirst)
        #expect(heldSecond)
        #expect(!heldCall)
        #expect(gate.release() == [.parsed(.init(content: "", reasoningContent: "Need the weather."))])
        #expect(!gate.holding)
    }
}
