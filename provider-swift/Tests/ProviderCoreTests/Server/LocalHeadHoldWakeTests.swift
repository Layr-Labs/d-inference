import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import MLXLMCommon
import NIOCore
import Testing
@testable import ProviderCore

/// `DARKBLOOM_LOCAL_HEAD_HOLD_WAKE`: a streamed request's held response head goes out with its first token instead of
/// at the hold's next look, and `DARKBLOOM_TTFT_TRACE` assembles its line. The engine here is one queue the test
/// answers (`HeadHoldEngine`) and counts the request as waiting until then, so only the first token or the next look
/// can release the head.
@Suite("A held local head goes out at its first token with the wake", .serialized, .timeLimit(.minutes(1)))
struct LocalHeadHoldWakeTests {
    private static let model = "head-hold-wake/model"
    private static let key = "synthetic-head-hold-wake-token"
    private static let headers: HTTPFields = [.contentType: "application/json", .authorization: "Bearer \(key)"]
    private static let chat = ByteBuffer(
        string: #"{"model":"\#(model)","messages":[{"role":"user","content":"hi"}],"stream":true}"#)

    /// This Mac's local API over a bridge on `engine` whose hold looks at most every 10 s.
    private static func app(_ engine: HeadHoldEngine, wakes: Bool) async -> LocalInferenceApplication {
        let tokenizer = TokenizerHandle(WakeTokenizer())
        let bridge = EngineV2Bridge(engine: engine, modelId: model, tokenizer: tokenizer, eosTokenIds: [],
            defaultMaxTokens: 32_768, defaultMaxTokensContextLimit: 262_144, maxConcurrentRequests: 4,
            kvBudget: GlobalKVCacheBudget(memorySnapshot: {
                .init(total: 256 << 30, active: 0, cache: 0, systemAvailable: 256 << 30)
            }))
        await bridge.setQueuePollIntervalForTesting(.seconds(10))
        await bridge.setHeadHoldWakeForTesting(wakes)
        return makeLocalInferenceApplication(
            config: .init(host: "127.0.0.1", port: 0, authToken: key),
            defaultMaxTokens: StandaloneServer.slotDefaultMaxTokens,
            acquire: { id in
                .init(tokenizer: tokenizer, releaseToken: OneShotRelease(release: { _ in }, modelId: id),
                      modelType: nil, container: nil, isVLM: false, engineV2Bridge: bridge,
                      visionGate: VisionMemoryGate(kvBudget: nil, fp16KVBytesPerToken: 0, contextLength: 0))
            },
            tokenizerProvider: { _ in .init(tokenizer: tokenizer, modelType: nil) },
            availableModels: { [model] }, mtpSlots: { [] },
            prefillTicker: PrefillTestClock().ticker, memoryWaitLimit: nil)
    }

    @Test func theWakeIsOnUnlessAnOffWordAndIsForwarded() {
        let key = LocalHeadHoldWake.environmentKey
        #expect(key == "DARKBLOOM_LOCAL_HEAD_HOLD_WAKE")
        #expect(LocalHeadHoldWake.isEnabled(environment: [:]))
        for on in ["", "1", " TRUE ", "2"] { #expect(LocalHeadHoldWake.isEnabled(environment: [key: on]), "\(on)") }
        for off in ["0", " OFF ", "false", "No"] {
            #expect(!LocalHeadHoldWake.isEnabled(environment: [key: off]), "\(off)")
            #expect(KillSwitchForwardingTests.forwarded(key, off) == off, "\(off)")
        }
    }

    /// The submit's looks are ~1 s apart when the first token comes (at 1,023 and 2,047 ms). With the wake the head and
    /// the token go out at once; without it they wait for the 2,047 ms look, ~0.9 s later.
    @Test(arguments: [true, false])
    func aHeldHeadGoesOutWithItsFirstTokenOnlyWithTheWake(wakes: Bool) async throws {
        let engine = HeadHoldEngine()
        let elapsed = try await Self.app(engine, wakes: wakes).test(.router) { client in
            async let answer = client.execute(uri: "/v1/chat/completions", method: .post, headers: Self.headers,
                                              body: Self.chat)
            let deadline = ContinuousClock.now + .seconds(5)
            while engine.submitted < 1, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(engine.submitted == 1)
            try await Task.sleep(for: .milliseconds(1_100))
            let answeredAt = ContinuousClock.now
            // The first token without an admission: the engine still counts the request as waiting.
            engine.answer()
            let response = try await answer
            #expect(response.status == .ok)
            #expect(String(buffer: response.body).contains(#""content":"Hi""#))
            return ContinuousClock.now - answeredAt
        }
        if wakes {
            #expect(elapsed < .milliseconds(400), "the head waited \(elapsed) past the first token")
        } else {
            #expect(elapsed > .milliseconds(500), "the head went out \(elapsed) after the first token, before its look")
        }
    }

    @Test func theTraceIsOffUnlessAnOnWordAndIsForwarded() {
        let key = LocalTTFTTrace.environmentKey
        #expect(key == "DARKBLOOM_TTFT_TRACE")
        #expect(!LocalTTFTTrace.isEnabled(environment: [:]))
        for on in ["1", "on", " TRUE ", "Yes"] { #expect(LocalTTFTTrace.isEnabled(environment: [key: on]), "\(on)") }
        for off in ["", "0", "off", "2"] { #expect(!LocalTTFTTrace.isEnabled(environment: [key: off]), "\(off)") }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        LocalTTFTTrace.$override.withValue(false) { #expect(LocalTTFTTrace.begin() == nil) }
        LocalTTFTTrace.$override.withValue(true) { #expect(LocalTTFTTrace.begin() != nil) }
    }

    /// The line carries the provider's stamps, the local API's, and the engine's timing in ms; what wasn't stamped is
    /// left out.
    @Test func theTraceLineCarriesEveryStampTaken() throws {
        let trace = try #require(LocalTTFTTrace.$override.withValue(true) { LocalTTFTTrace.begin() })
        let empty = trace.metadata()
        #expect(empty["submit_ms"] == nil && empty["engine_first_token_ms"] == nil)
        #expect(empty["writes"] == .stringConvertible(Int64(0)))
        trace.profile.mark(.engineSubmit)
        trace.markHeadReleased()
        trace.markFirstFrameHanded()
        trace.markWrite()
        trace.markWrite()
        var engine = EngineProfile()
        engine.admittedNs = 1_500_000
        engine.firstTokenNs = 45_250_000
        trace.profile.update { fields, _ in
            fields.engine = engine
            fields.engineEnqueueBacklogNs = 12_900_000
        }
        let line = trace.metadata()
        for name in ["arrival_wall_ms", "submit_ms", "head_released_ms", "first_frame_handed_ms", "first_write_ms",
                     "last_write_ms"] {
            #expect(line[name] != nil, "\(name)")
        }
        #expect(line["writes"] == .stringConvertible(Int64(2)))
        #expect(line["engine_admitted_ms"] == .string("1.50"))
        #expect(line["engine_first_token_ms"] == .string("45.25"))
        #expect(line["engine_enqueue_backlog_ms"] == .string("12.90"))
        #expect(line["engine_prompt_computed_ms"] == nil, "an engine field left at 0 or nil is left out")
    }
}

/// Renders every conversation to 8 tokens.
private struct WakeTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { Array(repeating: 1, count: 8) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }; var eosToken: String? { nil }; var unknownToken: String? { nil }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?) throws -> [Int] { Array(repeating: 1, count: 8) }
}
