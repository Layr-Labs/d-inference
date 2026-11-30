import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Inkling 2's thought budget (`InklingThoughtBudget`): off unless the Mac's
/// key sets a positive number; the request may only lower it; it ends a row's
/// thought at the budget through the loop exit's own continuation, inside the
/// thought only; and with no key the guard behaves exactly as before.
@Suite("Inkling 2 thought budget")
struct InklingThoughtBudgetTests {
    static let type = "inkling2_loop"
    static let open = 200008  // <|content_thinking|>
    static let close = 200010  // <|end_message|>

    static func inklingExit() -> GenerationLoopExitThinking {
        GenerationLoopExitThinking(
            openMarker: GenerationLoopExitThinkingPolicy.inklingThought.open,
            closeMarker: GenerationLoopExitThinkingPolicy.inklingThought.close,
            exitTokens: [close, 200001, 200004], exitText: "<|end_message|><|message_model|><|content_text|>",
            startsInside: false, record: GenerationLoopExitRecord())
    }

    static func guardWith(
        budget: Int?, exit: GenerationLoopExitThinking? = InklingThoughtBudgetTests.inklingExit(), detectsLoops: Bool = false,
        loopExits: Bool = false, thresholds: GenerationLoopDetector.Thresholds = .init()
    ) -> GenerationLoopGuard {
        GenerationLoopGuard(
            modelType: type, toolCallMarkers: Inkling2PromptContract.toolCallMarkers, thresholds: thresholds,
            exitThinking: exit, detectsLoops: detectsLoops, loopExits: loopExits, thoughtBudget: budget)
    }

    static func prepared(choice: Any? = nil) throws -> (OpenAIChatCompletionRequest, ToolChoicePromptPolicy.Prepared) {
        var body: [String: Any] = [
            "model": "thinkingmachines/Inkling-2-Mini", "messages": [["role": "user", "content": "Solve it."]],
        ]
        if let choice {
            body["tools"] = [["type": "function", "function": ["name": "f", "parameters": ["type": "object"]]]]
            body["tool_choice"] = choice
        }
        let request = try ProviderLoop.decodeOpenAIRequest(JSONSerialization.data(withJSONObject: body), modelType: type)
        return (request, try ToolChoicePromptPolicy.prepare(request, modelType: type))
    }

    @Test func theKeyIsOffUnlessAPositiveNumber() {
        let key = InklingThoughtBudget.environmentKey
        #expect(key == "DARKBLOOM_INKLING_THOUGHT_BUDGET")
        #expect(InklingThoughtBudget.macBudget(environment: [:]) == nil)
        for raw in ["", " ", "0", "off", "OFF", "no", "false", "-5", "1.5", "16k", "abc"] {
            #expect(InklingThoughtBudget.macBudget(environment: [key: raw]) == nil, "\(raw)")
        }
        #expect(InklingThoughtBudget.macBudget(environment: [key: "16384"]) == 16_384)
        #expect(InklingThoughtBudget.macBudget(environment: [key: " 512 "]) == 512)
    }

    /// The startup line: none with the key unset, so a Mac without it logs
    /// nothing new; the budget when set; 'invalid, ignored' otherwise.
    @Test func theStartupLineIsOnlyForASetKey() {
        let key = InklingThoughtBudget.environmentKey
        #expect(InklingThoughtBudget.startupLine(environment: [:]) == nil)
        #expect(InklingThoughtBudget.startupLine(environment: ["DARKBLOOM_INKLING_MAX_TOKENS_CAP": "512"]) == nil)
        #expect(
            InklingThoughtBudget.startupLine(environment: [key: "16384"]) == "DARKBLOOM_INKLING_THOUGHT_BUDGET=16384")
        #expect(InklingThoughtBudget.startupLine(environment: [key: " 512 "]) == "DARKBLOOM_INKLING_THOUGHT_BUDGET=512")
        for raw in ["", "0", "off", "-5", "16k"] {
            #expect(
                InklingThoughtBudget.startupLine(environment: [key: raw])
                    == "DARKBLOOM_INKLING_THOUGHT_BUDGET: invalid, ignored", "\(raw)")
        }
        // What `darkbloom start` logs and echoes (`InklingStartupNotices`): info when set, a warning when ignored.
        let none = InklingStartupNotices.messages(environment: [:])
        #expect(none.isEmpty)
        let applied = [InklingStartupNotices.Notice(warning: false, text: "DARKBLOOM_INKLING_THOUGHT_BUDGET=256")]
        let given = InklingStartupNotices.messages(environment: [key: "256"])
        #expect(given == applied)
        let ignored = [InklingStartupNotices.Notice(
            warning: true, text: "DARKBLOOM_INKLING_THOUGHT_BUDGET: invalid, ignored")]
        let off = InklingStartupNotices.messages(environment: [key: "off"])
        #expect(off == ignored)
    }

    @Test func theRequestMayOnlyLowerTheMacBudget() {
        func budget(_ type: String? = "inkling2_loop", requested: Int?, logprobs: Bool = false, pair: Bool = false,
                    mac: Int?) -> Int? {
            InklingThoughtBudget.resolve(
                modelType: type, requested: requested, logprobs: logprobs, servesPair: pair, macBudget: mac)
        }
        #expect(budget(requested: nil, mac: 16_384) == 16_384)
        #expect(budget(requested: 1_000, mac: 16_384) == 1_000)
        #expect(budget(requested: 50_000, mac: 16_384) == 16_384)
        #expect(budget(requested: 0, mac: 16_384) == 16_384)
        // The key is the switch: no Mac budget, no budget, whatever the request asks.
        #expect(budget(requested: 1_000, mac: nil) == nil)
        #expect(budget("gemma4", requested: nil, mac: 16_384) == nil)
        #expect(budget(nil, requested: nil, mac: 16_384) == nil)
        #expect(budget(requested: nil, logprobs: true, mac: 16_384) == nil)
        #expect(budget(requested: nil, pair: true, mac: 16_384) == nil)
    }

    /// Counting starts at the thought's opener; the budget's stop asks the
    /// scheduler to end the thought and continue the answer.
    @Test func theBudgetEndsTheThoughtAtItsSize() throws {
        var guardian = Self.guardWith(budget: 10)
        // Tokens before the thought (the prompt starts outside it) are not counted.
        #expect(guardian.observe(text: "Plan first.", tokens: Array(1...12)) == nil)
        #expect(guardian.thoughtTokens == 0)
        #expect(guardian.observe(text: "<|message_model|><|content_thinking|>", tokens: [200001, Self.open]) == nil)
        #expect(guardian.observe(text: "step one ", tokens: [21, 22, 23, 24, 25]) == nil)
        #expect(guardian.thoughtTokens == 7)
        // A mutating call can't be the whole argument of #require (it rewrites
        // the call over an immutable copy), so the stop is taken first.
        let stop = guardian.observe(text: "step two", tokens: [26, 27, 28])
        let detection = try #require(stop)
        #expect(detection.thoughtBudget == 10)
        #expect(detection.period == 0 && detection.span == 0)
        #expect(guardian.endsThought && guardian.disarmed)
        #expect(guardian.exitThinking?.record.requested == detection)
        // At most once.
        #expect(guardian.observe(text: "more", tokens: [29, 30, 31]) == nil)
    }

    @Test func aClosedThoughtStopsTheCount() {
        var guardian = Self.guardWith(budget: 10)
        _ = guardian.observe(text: "<|content_thinking|>", tokens: [Self.open])
        _ = guardian.observe(text: "short", tokens: [41, 42, 43])
        _ = guardian.observe(text: "<|end_message|>", tokens: [Self.close])
        for _ in 0..<20 { #expect(guardian.observe(text: "The answer. ", tokens: [51, 52, 53]) == nil) }
        #expect(!guardian.endsThought)
        #expect(guardian.exitThinking?.record.requested == nil)
    }

    /// A delta that already carries the close token ended the thought itself,
    /// and the count stops there even while the close's TEXT is held back.
    @Test func aCloseTokenEndsTheCountBeforeItsText() {
        var guardian = Self.guardWith(budget: 10)
        _ = guardian.observe(text: "<|content_thinking|>", tokens: [Self.open])
        #expect(guardian.observe(text: "done", tokens: [61, 62, 63, 64, 65, 66, 67, 68, Self.close]) == nil)
        // The detokenizer has not yet shown '<|end_message|>': the text still reads as inside.
        #expect(guardian.observe(text: "x", tokens: [71, 72, 73]) == nil)
        #expect(guardian.observe(text: "y", tokens: Array(80..<100)) == nil)
        #expect(guardian.exitThinking?.record.requested == nil)
    }

    /// The budget covers the row's FIRST thought: a later thought, after the
    /// first closed (its token and text in one delta), is not counted.
    @Test func aSecondThoughtIsNotCounted() {
        var guardian = Self.guardWith(budget: 10)
        _ = guardian.observe(text: "<|content_thinking|>", tokens: [Self.open])
        _ = guardian.observe(text: "short", tokens: [41, 42, 43])
        #expect(guardian.observe(text: "<|end_message|>", tokens: [Self.close]) == nil)
        #expect(guardian.thoughtTokens == 4)
        _ = guardian.observe(text: "<|message_model|><|content_thinking|>", tokens: [200001, Self.open])
        #expect(guardian.observe(text: "again", tokens: Array(90..<110)) == nil)
        #expect(guardian.thoughtTokens == 4)
        #expect(guardian.exitThinking?.record.requested == nil)
    }

    /// The continuation's guard keeps 'detects no loops' for a budget-only
    /// guard, so an operator's loop-guard off holds for the answer too.
    @Test func aBudgetOnlyGuardsContinuationDetectsNoLoops() {
        let thresholds = GenerationLoopDetector.Thresholds(
            minPeriod: 2, maxPeriod: 8, minRepeats: 4, minSpan: 16, checkEvery: 1, minTokens: 16)
        var budgetOnly = Self.guardWith(budget: 10, detectsLoops: false, thresholds: thresholds).withoutExit()
        #expect(!budgetOnly.detectsLoops && budgetOnly.thoughtBudget == nil && budgetOnly.exitThinking == nil)
        for _ in 0..<64 { #expect(budgetOnly.observe(text: "again ", tokens: [11, 12, 13]) == nil) }
        var guarded = Self.guardWith(budget: 10, detectsLoops: true, thresholds: thresholds).withoutExit()
        #expect(guarded.detectsLoops)
        var detection: GenerationLoopDetector.Detection?
        for _ in 0..<64 where detection == nil { detection = guarded.observe(text: "again ", tokens: [11, 12, 13]) }
        #expect(detection != nil)
    }

    /// Where only the budget built the exit, a loop in the thought still ends as `length`.
    @Test func aLoopStillEndsAsLengthWhenOnlyTheBudgetBuiltTheExit() throws {
        let thresholds = GenerationLoopDetector.Thresholds(
            minPeriod: 2, maxPeriod: 8, minRepeats: 4, minSpan: 16, checkEvery: 1, minTokens: 16)
        var guardian = Self.guardWith(budget: 10_000, detectsLoops: true, loopExits: false, thresholds: thresholds)
        _ = guardian.observe(text: "<|content_thinking|>", tokens: [Self.open])
        var detection: GenerationLoopDetector.Detection?
        for _ in 0..<64 where detection == nil { detection = guardian.observe(text: "again ", tokens: [11, 12, 13]) }
        let loop = try #require(detection)
        #expect(loop.thoughtBudget == nil)
        #expect(!guardian.endsThought)
        #expect(guardian.exitThinking?.record.requested == nil)
    }

    /// With the loop guard off for the family, the budget still gets a guard,
    /// one that detects no loops; constrained outputs and a missing exit get none.
    @Test func aBudgetOnlyGuardWhereTheLoopGuardIsOff() throws {
        let (request, prepared) = try Self.prepared()
        let guardian = try #require(GenerationLoopGuardPolicy.resolve(
            modelType: Self.type, request: request, prepared: prepared, tokenConstraint: nil, setting: .off,
            exitThinking: Self.inklingExit(), loopExits: false, thoughtBudget: 100))
        #expect(!guardian.detectsLoops)
        #expect(guardian.thoughtBudget == 100)
        #expect(GenerationLoopGuardPolicy.resolve(
            modelType: Self.type, request: request, prepared: prepared, tokenConstraint: nil, setting: .off,
            exitThinking: nil, thoughtBudget: 100) == nil)
        let (forced, forcedPrepared) = try Self.prepared(choice: "required")
        #expect(GenerationLoopGuardPolicy.resolve(
            modelType: Self.type, request: forced, prepared: forcedPrepared, tokenConstraint: nil,
            setting: .modelTypes([Self.type]), exitThinking: Self.inklingExit(), loopExits: false, thoughtBudget: 100) == nil)
    }

    /// No key, no change: the guard resolved with no budget is today's guard,
    /// observation for observation, so the row's token stream is unchanged.
    @Test func withNoKeyTheGuardIsTodaysExactly() throws {
        #expect(InklingThoughtBudget.resolve(
            modelType: Self.type, requested: 4_096, logprobs: false, servesPair: false, macBudget: nil) == nil)
        let (request, prepared) = try Self.prepared()
        let thresholds = GenerationLoopDetector.Thresholds(
            minPeriod: 2, maxPeriod: 8, minRepeats: 4, minSpan: 16, checkEvery: 1, minTokens: 16)
        for setting in [GenerationLoopGuardPolicy.Setting.modelTypes([Self.type]), .off] {
            for withExit in [true, false] {
                let exitA = withExit ? Self.inklingExit() : nil
                let exitB = withExit ? Self.inklingExit() : nil
                // Today's call, and the new call with the budget left out (as with no key).
                let todays = GenerationLoopGuardPolicy.resolve(
                    modelType: Self.type, request: request, prepared: prepared, tokenConstraint: nil,
                    setting: setting, thresholds: thresholds, exitThinking: exitA)
                let nows = GenerationLoopGuardPolicy.resolve(
                    modelType: Self.type, request: request, prepared: prepared, tokenConstraint: nil,
                    setting: setting, thresholds: thresholds, exitThinking: exitB,
                    loopExits: exitB != nil, thoughtBudget: nil)
                #expect((todays == nil) == (nows == nil))
                guard var today = todays, var now = nows else { continue }
                let deltas: [(String, [Int])] = [("Plan.", [1, 2]), ("<|content_thinking|>", [Self.open])]
                    + Array(repeating: ("again ", [11, 12, 13]), count: 40)
                for (text, tokens) in deltas {
                    let a = today.observe(text: text, tokens: tokens)
                    let b = now.observe(text: text, tokens: tokens)
                    #expect(a == b)
                    #expect(today.disarmed == now.disarmed && today.endsThought == now.endsThought)
                }
                #expect(exitA?.record.requested == exitB?.record.requested)
                #expect(exitA?.record.generatedTokens == exitB?.record.generatedTokens)
            }
        }
    }

    @Test func theKeyReachesTheLaunchAgent() {
        let key = InklingThoughtBudget.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "16384"])[key] == "16384")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }
}
