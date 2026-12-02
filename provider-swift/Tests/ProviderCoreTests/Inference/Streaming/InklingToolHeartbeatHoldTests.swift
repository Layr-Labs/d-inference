// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// An Inkling 2 tool request holds its withheld-reasoning heartbeat until its
/// first call or answer byte, bounded by the first-content deadline
/// (`InklingToolHeartbeatHold`).
@Suite("Inkling tool request: heartbeat held until the first call or answer")
struct InklingToolHeartbeatHoldTests {
    static let inkling = Inkling2ModelIdentity.modelType
    static let heartbeat = #"data: {"choices":[{"delta":{"content":""},"index":0}]}"#

    static func request(_ extra: String) throws -> OpenAIChatCompletionRequest {
        let json = #"{"model":"m","messages":[{"role":"user","content":"Weather in Paris?"}]"# + extra + "}"
        return try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
    }

    static let tools = #","tools":[{"type":"function","function":{"name":"get_weather","parameters":{"type":"object","properties":{"location":{"type":"string"}}}}}]"#

    @Test func theSwitchIsOnUnlessSetOff() {
        #expect(InklingToolHeartbeatHold.isEnabled(nil))
        for raw in ["1", "on", "yes", "2", ""] { #expect(InklingToolHeartbeatHold.isEnabled(raw), "\(raw)") }
        for raw in ["0", " OFF ", "false", "No"] { #expect(!InklingToolHeartbeatHold.isEnabled(raw), "\(raw)") }
        #expect(InklingToolHeartbeatHold.environmentKey == "DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(InklingToolHeartbeatHold.environmentKey))
    }

    @Test func onlyAnInklingRequestWithUsableToolsHolds() throws {
        let auto = try Self.request(Self.tools)
        #expect(InklingToolHeartbeatHold.applies(to: auto, modelType: Self.inkling, enabled: true))
        #expect(InklingToolHeartbeatHold.applies(
            to: try Self.request(Self.tools + #","tool_choice":"required""#), modelType: Self.inkling, enabled: true))
        #expect(!InklingToolHeartbeatHold.applies(
            to: try Self.request(Self.tools + #","tool_choice":"none""#), modelType: Self.inkling, enabled: true))
        #expect(!InklingToolHeartbeatHold.applies(to: try Self.request(""), modelType: Self.inkling, enabled: true))
        #expect(!InklingToolHeartbeatHold.applies(to: auto, modelType: "qwen3_5", enabled: true))
        #expect(!InklingToolHeartbeatHold.applies(to: auto, modelType: Self.inkling, enabled: false))
    }

    @Test func theHoldEndsBeforeTheDeadlineOrAfterTheFallback() {
        let start = ContinuousClock.now
        #expect(InklingToolHeartbeatHold.releaseAt(start: start, deadline: nil) == start + .seconds(8))
        let far = FirstContentDeadline(relativeBudgetMilliseconds: 60_000, receivedAt: start)
        #expect(InklingToolHeartbeatHold.releaseAt(start: start, deadline: far) == start + .seconds(8))
        let near = FirstContentDeadline(relativeBudgetMilliseconds: 5_000, receivedAt: start)
        #expect(InklingToolHeartbeatHold.releaseAt(start: start, deadline: near) == start + .seconds(3))
    }

    @Test func theGateHoldsDropsOrReleasesTheHeartbeat() {
        var unheld = InklingToolHeartbeatHold.Gate(holds: false)
        #expect(unheld.heartbeat(Self.heartbeat) == Self.heartbeat)

        // Output went out first: the held heartbeat is dropped.
        var answered = InklingToolHeartbeatHold.Gate(holds: true)
        #expect(answered.heartbeat(Self.heartbeat) == nil)
        #expect(answered.release(outputSent: true) == nil)

        // Nothing went out by the hold's end: the heartbeat goes out then.
        var thinking = InklingToolHeartbeatHold.Gate(holds: true)
        #expect(thinking.heartbeat(Self.heartbeat) == nil)
        #expect(thinking.release(outputSent: false) == Self.heartbeat)
        #expect(thinking.release(outputSent: false) == nil)

        // A heartbeat after the hold ended goes out at once.
        var late = InklingToolHeartbeatHold.Gate(holds: true)
        #expect(late.release(outputSent: false) == nil)
        #expect(late.heartbeat(Self.heartbeat) == Self.heartbeat)
    }

    @Test func theReleaseJoinsTheStreamOnceAndInOrder() async throws {
        // Due at once: the release frame comes before frames sent later.
        let (upstream, feed) = AsyncThrowingStream<String, Error>.makeStream()
        let held = InklingToolHeartbeatHold.addingRelease(to: upstream, at: .now)
        var iterator = held.makeAsyncIterator()
        #expect(try await iterator.next() == InklingToolHeartbeatHold.releaseFrame)
        feed.yield("a"); feed.yield("b"); feed.finish()
        #expect(try await iterator.next() == "a")
        #expect(try await iterator.next() == "b")
        #expect(try await iterator.next() == nil)

        // A stream that ends before the release carries none.
        let (short, end) = AsyncThrowingStream<String, Error>.makeStream()
        end.yield("x"); end.finish()
        var frames: [String] = []
        for try await frame in InklingToolHeartbeatHold.addingRelease(to: short, at: .now + .seconds(60)) {
            frames.append(frame)
        }
        #expect(frames == ["x"])
    }
}
