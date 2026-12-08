// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// `InklingRepeatCallGuard`: an Inkling 2 call identical to the one just
/// before it in the same response is dropped (consumed, never exposed or
/// returned); every other call, and every non-tool output, is untouched.
@Suite("Inkling 2 repeat-call guard")
struct InklingRepeatCallGuardTests {
    typealias R = Inkling2ToolStreamRouterTests

    static func call(_ json: String, header: String = "") throws -> ToolCall {
        try Inkling2OutputChannels.parseCall(body: Array(json.utf8), header: Array(header.utf8)).get()
    }

    static func frame(_ name: String, _ args: String) -> String {
        #"<|message_model|>\#(name)<|content_invoke_tool_json|>{"name":"\#(name)","args":\#(args)}<|end_message|>"#
    }

    static let answer = "<|message_model|><|content_text|>Checking.<|end_message|>"

    // MARK: - Equality: canonical JSON as parsed

    @Test func theSameNameAndArgumentsRepeat() throws {
        let a = try Self.call(#"{"name":"get_weather","args":{"location":"Paris","days":2}}"#)
        #expect(InklingRepeatCallGuard.isRepeat(a, of: a))
        #expect(!InklingRepeatCallGuard.isRepeat(a, of: nil))
    }

    @Test func keyOrderDoesNotMatterAtAnyDepth() throws {
        let a = try Self.call(#"{"name":"f","args":{"a":1,"b":{"x":1,"y":[1,{"p":1,"q":2}]}}}"#)
        let b = try Self.call(#"{"name":"f","args":{"b":{"y":[1,{"q":2,"p":1}],"x":1},"a":1}}"#)
        #expect(InklingRepeatCallGuard.isRepeat(b, of: a))
    }

    @Test func arrayOrderStringsBooleansAndNullsDecide() throws {
        let base = try Self.call(#"{"name":"f","args":{"v":[1,2],"s":"Paris","t":true,"n":null}}"#)
        for other in [
            #"{"name":"f","args":{"v":[2,1],"s":"Paris","t":true,"n":null}}"#,   // array order
            #"{"name":"f","args":{"v":[1,2],"s":"paris","t":true,"n":null}}"#,   // string case
            #"{"name":"f","args":{"v":[1,2],"s":"Paris ","t":true,"n":null}}"#,  // trailing space
            #"{"name":"f","args":{"v":[1,2],"s":"Paris","t":1,"n":null}}"#,      // true is not 1
            #"{"name":"f","args":{"v":[1,2],"s":"Paris","t":true}}"#,            // null is not missing
            #"{"name":"g","args":{"v":[1,2],"s":"Paris","t":true,"n":null}}"#,   // another function
        ] {
            #expect(!InklingRepeatCallGuard.isRepeat(try Self.call(other), of: base), "\(other)")
        }
    }

    /// Numbers compare as parsed values: `JSONValue.from` reads 1.0 as the integer 1.
    @Test func numbersCompareAsParsedValues() throws {
        let one = try Self.call(#"{"name":"f","args":{"n":1}}"#)
        let onePointZero = try Self.call(#"{"name":"f","args":{"n":1.0}}"#)
        let onePointFive = try Self.call(#"{"name":"f","args":{"n":1.5}}"#)
        #expect(InklingRepeatCallGuard.isRepeat(onePointZero, of: one))
        #expect(!InklingRepeatCallGuard.isRepeat(onePointFive, of: one))
    }

    /// On by default: unset, each on word and any other value leave it on;
    /// only an off word turns it off, and that word reaches the daemon.
    @Test func theSwitchIsOnUnlessAnOffWord() {
        for value in [nil, "", "1", "on", "true", "yes", " ON ", "maybe", "of"] as [String?] {
            #expect(InklingRepeatCallGuard.isEnabledByDefault(value), "\(String(describing: value))")
        }
        for value in ["0", "off", "false", "no", " OFF ", "No"] {
            #expect(!InklingRepeatCallGuard.isEnabledByDefault(value), "\(value)")
        }
        let key = InklingRepeatCallGuard.environmentKey
        #expect(key == "DARKBLOOM_INKLING_REPEAT_CALL_GUARD")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
    }

    /// The same-tool switches (grounding, cap) keep the strict parse: off
    /// unless an on word, whatever this guard's default.
    @Test func theSameToolSwitchesStayOffUnlessAnOnWord() {
        for value in [nil, "", "0", "off", "false", "no", "maybe"] as [String?] {
            #expect(!InklingRepeatCallGuard.isEnabled(value), "\(String(describing: value))")
        }
        for value in ["1", "on", "true", "yes", " ON "] {
            #expect(InklingRepeatCallGuard.isEnabled(value), "\(value)")
        }
    }

    // MARK: - The router, both paths

    static func held(_ output: String, guardOn: Bool, width: Int) throws -> [ToolCall] {
        let (_, prepared) = try R.prepared(clientStreams: false)
        var router = R.router(prepared, streams: false)
        router.repeatCallGuard = guardOn
        _ = try R.feed(&router, output, width: width)
        return try router.finishCompleteCalls(truncated: false).calls
    }

    static func streamed(_ output: String, guardOn: Bool, width: Int) throws -> ([ToolCall], [Int]) {
        let (_, prepared) = try R.prepared()
        var router = R.router(prepared, streams: true)
        router.repeatCallGuard = guardOn
        let events = try R.feed(&router, output, width: width)
        let indexes = events.compactMap { event -> Int? in
            if case .toolCallDelta(let delta) = event { return delta.index }
            return nil
        }
        _ = try router.finishToolCalls(truncated: false)
        return (router.completedToolCalls, Array(Set(indexes)).sorted())
    }

    @Test func aBackToBackRepeatEndsTheResponseOnBothPaths() throws {
        let paris = Self.frame("get_weather", #"{"location":"Paris"}"#)
        let output = R.thought + paris + paris + paris
        for width in [1, 7, 4096] {
            let before = InklingRepeatCallGuard.stoppedCount
            #expect(try Self.held(output, guardOn: true, width: width).count == 1, "\(width)")
            #expect(InklingRepeatCallGuard.stoppedCount >= before + 1)
            let (calls, indexes) = try Self.streamed(output, guardOn: true, width: width)
            #expect(calls.count == 1, "\(width)")
            #expect(indexes == [0], "\(width)")
        }
    }

    @Test func theSwitchOffKeepsTodaysCalls() throws {
        let paris = Self.frame("get_weather", #"{"location":"Paris"}"#)
        let output = R.thought + paris + paris
        #expect(try Self.held(output, guardOn: false, width: 5).count == 2)
        #expect(try Self.streamed(output, guardOn: false, width: 5).0.count == 2)
    }

    @Test func onlyABackToBackRepeatEndsTheResponse() throws {
        let a = Self.frame("get_weather", #"{"location":"Paris"}"#)
        let b = Self.frame("write_file", #"{"path":"a.txt","content":"hi"}"#)
        let a2 = Self.frame("get_weather", #"{"location":"Lyon"}"#)
        let cases: [(String, [String])] = [
            (a + b + a, ["get_weather", "write_file", "get_weather"]),   // A, B, A: all kept
            (a + a2, ["get_weather", "get_weather"]),                     // different arguments: both kept
            (a + a + b + b, ["get_weather"]),                             // A, A, …: ends at the second A
            (a + Self.answer + a, ["get_weather"]),                       // text between does not separate
        ]
        for (body, names) in cases {
            for width in [3, 4096] {
                #expect(try Self.held(R.thought + body, guardOn: true, width: width).map(\.function.name) == names, "\(names)")
                #expect(try Self.streamed(R.thought + body, guardOn: true, width: width).0.map(\.function.name) == names, "\(names)")
            }
        }
    }

    @Test func outputWithoutRepeatsIsUntouched() throws {
        let a = Self.frame("get_weather", #"{"location":"Paris"}"#)
        let b = Self.frame("write_file", #"{"path":"a.txt","content":"hi"}"#)
        for body in [Self.answer, a, a + b, a + Self.answer] {
            let (_, prepared) = try R.prepared(clientStreams: false)
            var on = R.router(prepared, streams: false), off = R.router(prepared, streams: false)
            on.repeatCallGuard = true; off.repeatCallGuard = false
            let routedOn = R.Routed(try R.feed(&on, R.thought + body, width: 5))
            let routedOff = R.Routed(try R.feed(&off, R.thought + body, width: 5))
            #expect(routedOn.content == routedOff.content && routedOn.reasoning == routedOff.reasoning)
            #expect(try on.finishCompleteCalls(truncated: false).calls == off.finishCompleteCalls(truncated: false).calls)
        }
    }

    @Test func nothingAfterTheStopLeaves() throws {
        let a = Self.frame("get_weather", #"{"location":"Paris"}"#)
        for width in [3, 4096] {
            let (_, prepared) = try R.prepared(clientStreams: false)
            var on = R.router(prepared, streams: false), off = R.router(prepared, streams: false)
            on.repeatCallGuard = true; off.repeatCallGuard = false
            let routedOn = R.Routed(try R.feed(&on, R.thought + a + a + Self.answer, width: width))
            let routedOff = R.Routed(try R.feed(&off, R.thought + a + a + Self.answer, width: width))
            #expect(on.stoppedAtRepeat && !off.stoppedAtRepeat, "\(width)")
            #expect(!routedOn.content.contains("Checking.") && routedOff.content.contains("Checking."), "\(width)")
            let later = try on.process(Self.answer)
            let flushed = try on.finishText()
            #expect(later.isEmpty && flushed.isEmpty, "\(width)")
            #expect(try on.finishCompleteCalls(truncated: false).calls.count == 1, "\(width)")
        }
    }

    /// The stop reaches the client, the coordinator and the profile as a normal
    /// `stop`: the bridge maps the row's cancelled terminal, as it does for its
    /// loop guard's `length`.
    @Test func aStopFinishesAsStopNeverACancel() {
        #expect(EngineV2Bridge.reportedFinish(.cancelled, loopStopped: false, stoppedAtRepeat: true) == .stop)
        #expect(EngineV2Bridge.reportedFinish(.cancelled, loopStopped: true, stoppedAtRepeat: false) == .length)
        #expect(EngineV2Bridge.reportedFinish(.cancelled, loopStopped: false, stoppedAtRepeat: false) == .cancelled)
        #expect(EngineV2Bridge.reportedFinish(.length, loopStopped: false, stoppedAtRepeat: true) == .length)
        #expect(EngineV2Bridge.reportedFinish(.stop, loopStopped: false, stoppedAtRepeat: true) == .stop)
        let signal = EngineV2RequestUsageSignal()
        #expect(!signal.stoppedAtRepeat)
        signal.markStoppedAtRepeat()
        #expect(signal.stoppedAtRepeat)
    }

    /// A stop logs one fixed public notice line: nothing of the call, no count.
    @Test func aStopLogsOneFixedPublicNoticeLine() {
        let lines = RepeatGuardLines()
        let logger = ProviderLogger(subsystem: "test", category: "inkling-repeat-call-guard",
                                    sink: { level, visibility, text in lines.append(level, visibility, text) })
        let before = InklingRepeatCallGuard.stoppedCount
        InklingRepeatCallGuard.recordStop(to: logger)
        InklingRepeatCallGuard.recordStop(to: logger)
        let entries = lines.snapshot()
        #expect(entries.count == 2)
        #expect(entries.allSatisfy { $0.level == .notice && $0.visibility == .public })
        #expect(entries.allSatisfy { $0.text == ProviderOperationalMessage.inklingRepeatCallStopped.text })
        #expect(InklingRepeatCallGuard.stoppedCount >= before + 2)
    }
}

/// The lines a test logger's sink received.
private final class RepeatGuardLines: @unchecked Sendable {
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
