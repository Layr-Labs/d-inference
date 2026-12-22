// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// `InklingSameToolGuard`: from the 4th call in a row to one function, the
/// first ungrounded call ends the response (grounding), and the 11th ends it
/// (the cap), on the repeat-call guard's stop path. The predicates are the A/B
/// kit's (`orrule.v1d`); its selftest's cases are repeated here.
@Suite("Inkling 2 same-tool guard")
struct InklingSameToolGuardTests {
    typealias R = Inkling2ToolStreamRouterTests
    typealias G = InklingSameToolGuard

    static let tools = """
        [{"type":"function","function":{"name":"get_weather","parameters":{"type":"object",
          "properties":{"city":{"type":"string"}},"required":["city"]}}},
         {"type":"function","function":{"name":"get_order","parameters":{"type":"object",
          "properties":{"order_id":{"type":"integer"}},"required":["order_id"]}}},
         {"type":"function","function":{"name":"list_offices","parameters":{"type":"object","properties":{}}}}]
        """

    static func call(_ name: String, _ args: String) throws -> ToolCall {
        try Inkling2OutputChannels.parseCall(body: Array(#"{"name":"\#(name)","args":\#(args)}"#.utf8),
            header: []).get()
    }

    static func weather(_ city: String) throws -> ToolCall { try call("get_weather", #"{"city":"\#(city)"}"#) }

    static func frame(_ name: String, _ args: String) -> String {
        #"<|message_model|>\#(name)<|content_invoke_tool_json|>{"name":"\#(name)","args":\#(args)}<|end_message|>"#
    }

    static func weatherFrames(_ cities: [String]) -> String {
        cities.map { frame("get_weather", #"{"city":"\#($0)"}"#) }.joined()
    }

    // MARK: - Switches and lines

    @Test func theSwitchesAreOffUnlessAnOnWord() {
        #expect(G.groundingEnvironmentKey == "DARKBLOOM_INKLING_SAME_TOOL_GROUNDING")
        #expect(G.capEnvironmentKey == "DARKBLOOM_INKLING_SAME_TOOL_CAP")
        #expect(G.groundedRun == 3 && G.cap == 10)
    }

    /// Each stop logs one fixed public notice line with its reason word.
    @Test func aStopLogsOneFixedPublicNoticeLineWithItsReason() {
        let lines = SameToolLines()
        let logger = ProviderLogger(subsystem: "test", category: "inkling-same-tool-guard",
                                    sink: { level, visibility, text in lines.append(level, visibility, text) })
        let before = G.stoppedCount
        G.recordStop(.ungrounded, to: logger)
        G.recordStop(.cap, to: logger)
        let entries = lines.snapshot()
        #expect(entries.map(\.text) == [ProviderOperationalMessage.inklingSameToolUngroundedStopped.text,
                                        ProviderOperationalMessage.inklingSameToolCapStopped.text])
        #expect(entries.allSatisfy { $0.level == .notice && $0.visibility == .public })
        #expect(ProviderOperationalMessage.inklingSameToolUngroundedStopped.rawValue
            == "Inkling 2 same-tool guard: ended the response at a call (ungrounded)")
        #expect(ProviderOperationalMessage.inklingSameToolCapStopped.rawValue
            == "Inkling 2 same-tool guard: ended the response at a call (cap)")
        #expect(G.stoppedCount >= before + 2)
    }

    // MARK: - The kit's predicates (orrule.v1d selftest)

    static let text = G.conversationText([
        .init(role: .user, content: .text("Weather in  PARIS, lyon,\tMarseille and NICE")),
        .init(role: .tool, content: .text("Offices: Nantes, Lille")),
    ])

    @Test func theConversationTextIsLowerCaseWithWhitespaceRunsAsOneSpace() {
        #expect(Self.text == "weather in paris, lyon, marseille and nice offices: nantes, lille")
        #expect(G.normalized("  A\u{1F}b\u{00A0}\u{3000}C \n") == "a b c")
        // Python's lower(): a capital sigma ends a word as a final sigma.
        #expect(G.normalized("\u{039F}\u{0394}\u{039F}\u{03A3} \u{03A3}\u{0391}") == "\u{03BF}\u{03B4}\u{03BF}\u{03C2} \u{03C3}\u{03B1}")
        #expect(G.conversationText([.init(role: .user, content: .parts([.text("One"), .imageURL("x"), .text("Two")]))])
            == "one two")
    }

    @Test func groundedMeansAStringValueInTheConversation() throws {
        // Case, spaces and tool results.
        for city in ["Paris", "  lyon ", "nantes"] {
            #expect(G.isGrounded(try Self.weather(city).function.arguments, in: Self.text), "\(city)")
        }
        // A model-added city, and 'NYC' for 'New York' (the named risk).
        #expect(!G.isGrounded(try Self.weather("Toulouse").function.arguments, in: Self.text))
        #expect(!G.isGrounded(try Self.weather("New York").function.arguments,
            in: G.conversationText([.init(role: .user, content: .text("NYC"))])))
        // Numbers, booleans and nulls only: never stopped.
        #expect(G.isGrounded(try Self.call("o", #"{"id":2003,"on":true,"n":null}"#).function.arguments, in: Self.text))
        // Any one string value grounds the call, at any depth; empty ones are not values.
        #expect(G.isGrounded(try Self.call("f", #"{"a":"Toulouse","b":[{"c":"Lille"}]}"#).function.arguments,
            in: Self.text))
        #expect(!G.isGrounded(try Self.call("f", #"{"a":"Toulouse","b":"  "}"#).function.arguments, in: Self.text))
    }

    @Test func theRulesStopWhereTheKitsShadowDoes() throws {
        let named = try ["Paris", "Lyon", "Marseille", "Nice"].map(Self.weather)
        func stops(_ calls: [ToolCall], grounding: Bool = true, capping: Bool = true) -> (Int, G.Stop)? {
            var run = 0, previous: String?
            for (index, call) in calls.enumerated() {
                run = call.function.name == previous ? run + 1 : 1
                previous = call.function.name
                if let stop = G.stop(call, run: run, text: Self.text, grounding: grounding, capping: capping) {
                    return (index, stop)
                }
            }
            return nil
        }
        // A mixed list: the stop lands on the model-added 5th.
        let mixed = stops(named + [try Self.weather("Toulouse")])
        #expect(mixed?.0 == 4 && mixed?.1 == .ungrounded)
        // Grounding only from the 4th of a run.
        #expect(stops(Array(repeating: try Self.weather("Toulouse"), count: 3)) == nil)
        // The cap at the 11th, numbers never ungrounded.
        let orders = try (0..<12).map { try Self.call("o", #"{"id":\#($0)}"#) }
        let capped = stops(orders)
        #expect(capped?.0 == 10 && capped?.1 == .cap)
        #expect(stops(orders, capping: false) == nil)
        // The cap is checked first; another function starts a new run.
        let eleven = Array(repeating: try Self.weather("Toulouse"), count: 11)
        #expect(stops(eleven, grounding: false)?.0 == 10)
        #expect(stops(eleven)?.1 == .ungrounded && stops(eleven)?.0 == 3)
        let other = try Self.call("list_offices", "{}")
        let split = named.prefix(3) + [other] + [try Self.weather("Toulouse")] + named.prefix(2)
        #expect(stops(Array(split)) == nil)
    }

    // MARK: - The router, both paths

    static func prepared(_ messages: [OpenAIChatMessage], clientStreams: Bool) throws
        -> ToolChoicePromptPolicy.Prepared
    {
        var request = OpenAIChatCompletionRequest(
            model: "thinkingmachines/Inkling-2-Mini", messages: messages,
            tools: try JSONDecoder().decode([OpenAITool].self, from: Data(tools.utf8)),
            stream: clientStreams, streamOptions: clientStreams ? .init(includeUsage: true) : nil)
        request.streamToolCallDeltas = clientStreams
        return try ToolChoicePromptPolicy.prepare(request, modelType: R.type)
    }

    /// The calls kept, held to the end and streamed, with each rule's switch.
    static func kept(_ output: String, _ messages: [OpenAIChatMessage], grounding: Bool, capping: Bool,
                     width: Int = 5) throws -> (held: [String], streamed: [String], stopped: Bool)
    {
        var held = R.router(try prepared(messages, clientStreams: false), streams: false)
        held.sameToolGrounding = grounding
        held.sameToolCap = capping
        _ = try R.feed(&held, output, width: width)
        let heldCalls = try held.finishCompleteCalls(truncated: false).calls
        var streamed = R.router(try prepared(messages, clientStreams: true), streams: true)
        streamed.sameToolGrounding = grounding
        streamed.sameToolCap = capping
        _ = try R.feed(&streamed, output, width: width)
        _ = try streamed.finishToolCalls(truncated: false)
        func cities(_ calls: [ToolCall]) -> [String] {
            calls.map { if case .string(let city)? = $0.function.arguments["city"] { city } else { $0.function.name } }
        }
        #expect(held.stoppedAtRepeat == streamed.stoppedAtRepeat)
        return (cities(heldCalls), cities(streamed.completedToolCalls), held.stoppedAtRepeat)
    }

    static let named: [OpenAIChatMessage] = [.init(role: .user, content: .text(
        "Weather in Paris, Lyon, Marseille and Nice, plus one more large French city of your choice."))]

    @Test func aMixedListEndsAtTheModelAddedCall() throws {
        let output = R.thought + Self.weatherFrames(["Paris", "Lyon", "Marseille", "Nice", "Toulouse"])
        for width in [3, 4096] {
            let on = try Self.kept(output, Self.named, grounding: true, capping: false, width: width)
            #expect(on.held == ["Paris", "Lyon", "Marseille", "Nice"] && on.streamed == on.held && on.stopped)
            let off = try Self.kept(output, Self.named, grounding: false, capping: false, width: width)
            #expect(off.held.count == 5 && off.streamed.count == 5 && !off.stopped)
        }
    }

    @Test func groundedFanOutsAndShortRunsAreKept() throws {
        let six = ["PARIS", "lyon", "Marseille", "Nice", "Nantes", "Lille"]
        let user: [OpenAIChatMessage] = [.init(role: .user, content: .text(
            "Weather in Paris, Lyon,  Marseille, Nice, Nantes and Lille, please."))]
        let kept = try Self.kept(R.thought + Self.weatherFrames(six), user, grounding: true, capping: true)
        #expect(kept.held == six && kept.streamed == six && !kept.stopped)
        // Three ungrounded calls: a run is checked only from its 4th.
        let three = try Self.kept(R.thought + Self.weatherFrames(["Tokyo", "Osaka", "Kyoto"]), Self.named,
            grounding: true, capping: true)
        #expect(three.held.count == 3 && !three.stopped)
    }

    /// Cities named only in an earlier tool result are grounded.
    @Test func toolResultsGround() throws {
        let history: [OpenAIChatMessage] = [
            .init(role: .user, content: .text("Which cities are our offices in?")),
            .init(role: .tool, content: .text("Offices: Bordeaux, Lille, Nantes, Rennes, Strasbourg"), toolCallID: "call_o1"),
            .init(role: .user, content: .text("Now get the weather for each office.")),
        ]
        let offices = ["Bordeaux", "Lille", "Nantes", "Rennes", "Strasbourg"]
        let kept = try Self.kept(R.thought + Self.weatherFrames(offices), history, grounding: true, capping: true)
        #expect(kept.held == offices && kept.streamed == offices && !kept.stopped)
    }

    /// Numbers only are never ungrounded; the cap keeps the first 10.
    @Test func theCapEndsTheEleventhAndNumbersAreNeverUngrounded() throws {
        let output = R.thought + (1...12).map { Self.frame("get_order", #"{"order_id":\#(2000 + $0)}"#) }.joined()
        let user: [OpenAIChatMessage] = [.init(role: .user, content: .text("Check my last twelve orders."))]
        let grounding = try Self.kept(output, user, grounding: true, capping: false)
        #expect(grounding.held.count == 12 && grounding.streamed.count == 12 && !grounding.stopped)
        let capped = try Self.kept(output, user, grounding: true, capping: true)
        #expect(capped.held.count == 10 && capped.streamed.count == 10 && capped.stopped)
    }

    /// Another function's call starts a new run; text between calls does not.
    @Test func anotherFunctionStartsANewRun() throws {
        let three = Self.weatherFrames(["Tokyo", "Osaka", "Kyoto"])
        let offices = Self.frame("list_offices", "{}")
        let split = try Self.kept(R.thought + three + offices + three, Self.named, grounding: true, capping: false)
        #expect(split.held.count == 7 && !split.stopped)
        let answer = "<|message_model|><|content_text|>Checking.<|end_message|>"
        let joined = try Self.kept(R.thought + three + answer + Self.weatherFrames(["Sapporo"]), Self.named,
            grounding: true, capping: false)
        #expect(joined.held == ["Tokyo", "Osaka", "Kyoto"] && joined.stopped)
    }
}

/// The lines a test logger's sink received.
private final class SameToolLines: @unchecked Sendable {
    struct Entry {
        let level: ProviderLogLevel
        let visibility: ProviderLogVisibility
        let text: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func append(_ level: ProviderLogLevel, _ visibility: ProviderLogVisibility, _ text: String) {
        lock.lock(); defer { lock.unlock() }
        entries.append(Entry(level: level, visibility: visibility, text: text))
    }

    func snapshot() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }
}
