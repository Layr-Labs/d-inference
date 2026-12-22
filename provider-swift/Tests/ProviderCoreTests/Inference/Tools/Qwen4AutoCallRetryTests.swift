// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// The same-Mac retry of a Qwen4-35B-A3B `auto` request whose call is refused
/// before anything left (`Qwen4AutoCallRetry`): served once more as a
/// `required` call through Inkling 2's retry machinery (`InklingAutoCallRetry`).
@Suite("Qwen4 auto call retry on the same Mac")
struct Qwen4AutoCallRetryTests {
    typealias Events = AsyncThrowingStream<MLXServerGenerationEvent, Error>
    static let key = "DARKBLOOM_QWEN4_AUTO_CALL_RETRY"
    static let refusal = MultiModelBatchSchedulerEngineError.toolChoiceViolation("tool call arguments violate the schema")

    static func events(_ events: [MLXServerGenerationEvent], failing error: Error? = nil) -> Events {
        Events { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish(throwing: error)
        }
    }

    @Test func onlyQwen4WithItsAutoCallCheckOn() {
        #expect(Qwen4AutoCallRetry.environmentKey == Self.key)
        for modelType in ["qwen4_moe", "qwen4_moe_text"] {
            #expect(Qwen4AutoCallRetry.applies(modelType: modelType, enabled: true, checked: true), "\(modelType)")
            #expect(!Qwen4AutoCallRetry.applies(modelType: modelType, enabled: false, checked: true), "\(modelType)")
            #expect(!Qwen4AutoCallRetry.applies(modelType: modelType, enabled: true, checked: false), "\(modelType)")
        }
        for other in ["qwen4_exp", "qwen3_5", "gemma4", Inkling2ModelIdentity.modelType] {
            #expect(!Qwen4AutoCallRetry.applies(modelType: other, enabled: true, checked: true), "\(other)")
        }
        #expect(!Qwen4AutoCallRetry.applies(modelType: nil, enabled: true, checked: true))
        if ProcessInfo.processInfo.environment[Self.key] == nil { #expect(Qwen4AutoCallRetry.enabled) }
    }

    @Test func aCheckedQwen4AutoRequestIsAdmittedAndServedAsRequired() throws {
        let request = try Qwen4AutoCallCheckTests.request()
        let prepared = try Qwen4AutoCallCheckTests.prepared(request, checked: true)
        #expect(Qwen4AutoCallRetry.admits(prepared: prepared, request: request, modelType: "qwen4_moe",
            logprobs: false, enabled: true, checked: true))
        #expect(!Qwen4AutoCallRetry.admits(prepared: prepared, request: request, modelType: "qwen4_moe",
            logprobs: true, enabled: true, checked: true))
        #expect(!Qwen4AutoCallRetry.admits(prepared: prepared, request: request, modelType: "qwen4_moe",
            logprobs: false, enabled: false, checked: true))
        // The retry is the same prompt as `required` over the declared tools.
        let forced = try #require(InklingAutoCallRetry.forced(prepared))
        #expect(forced.mode == .required)
        #expect(forced.compiledTools?.isEmpty == false)
        #expect(forced.messages.count == prepared.messages.count)
        // A forced choice is never retried this way.
        let required = try Qwen4AutoCallCheckTests.request(choice: "required")
        let forcedPrepared = try Qwen4AutoCallCheckTests.prepared(required, checked: true)
        #expect(!Qwen4AutoCallRetry.admits(prepared: forcedPrepared, request: required, modelType: "qwen4_moe",
            logprobs: false, enabled: true, checked: true))
    }

    /// A refusal with nothing sent is served once more; the response is the retry's.
    @Test func aRefusedCallIsServedByTheRetry() async {
        let call = MLXServerGenerationEvent.content("framed call")
        let spliced = InklingAutoCallRetry.splice(first: Self.events([], failing: Self.refusal),
            retryable: InklingAutoCallRetry.isRetryable) { Self.events([call]) }
        var received: [MLXServerGenerationEvent] = []
        var failure: Error?
        do {
            for try await event in spliced { received.append(event) }
        } catch {
            failure = error
        }
        #expect(failure == nil)
        #expect(received == [call])
    }

    /// A retry that cannot start ends with the FIRST refusal; a retry runs at
    /// most once; once anything left, there is no retry.
    @Test func aRetryRunsAtMostOnceAndOnlyBeforeAnythingLeft() async {
        final class Count: @unchecked Sendable { var value = 0 }
        let cannotStart = Count()
        let spliced = InklingAutoCallRetry.splice(first: Self.events([], failing: Self.refusal),
            retryable: InklingAutoCallRetry.isRetryable) {
            cannotStart.value += 1
            throw InklingAutoCallRetry.NotRetried()
        }
        var failure: Error?
        do { for try await _ in spliced {} } catch { failure = error }
        #expect(cannotStart.value == 1)
        guard case .toolChoiceViolation? = failure as? MultiModelBatchSchedulerEngineError else {
            Issue.record("expected the first refusal, got \(String(describing: failure))"); return
        }
        let started = Count()
        let afterOutput = InklingAutoCallRetry.splice(
            first: Self.events([.content("Checking.")], failing: Self.refusal),
            retryable: InklingAutoCallRetry.isRetryable) {
            started.value += 1
            return Self.events([.content("framed call")])
        }
        var received: [MLXServerGenerationEvent] = []
        var later: Error?
        do { for try await event in afterOutput { received.append(event) } } catch { later = error }
        #expect(started.value == 0)
        #expect(received == [.content("Checking.")])
        #expect(later != nil)
    }
}
