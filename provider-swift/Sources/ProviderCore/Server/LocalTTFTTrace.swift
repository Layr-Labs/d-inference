// One diagnostic line per streamed local chat completion: where its first token's time went.

import Foundation
import Logging

/// `DARKBLOOM_TTFT_TRACE`: off by default. On (`1`, `on`, `true` or `yes`, any case), each streamed chat completion on
/// this Mac's local API logs one `darkbloom.ttft.trace` line when its body ends, in milliseconds on the monotonic clock
/// from the request's arrival at the handler:
/// - the provider's stamps, the ones the coordinator path's profile already takes (`RequestProfileBuilder`): prompt
///   preparation start and end, engine submit, the engine's acceptance (its commit instant), the first token at the
///   bridge's pump, the last token;
/// - the local API's own: the held head's release (`EngineV2Bridge.holdHeadUntilAdmitted`), the first SSE frame handed
///   to the response body, and the first and last body writes returning;
/// - the engine's request timing (`CBv2RequestTiming`, as `EngineProfile` carries it to the coordinator), in ms from
///   the scheduler taking the request: admitted (the first step that planned the row), first prefill launch, prompt computed, first
///   token confirmed, its detokenization delay, the slowest step;
/// - the engine queue's backlog from the engine's enqueue call to its scheduler taking the request (local only, not in
///   the coordinator's profile).
///
/// Diagnostic only: integers and fixed names, no request content. The trace's profile is handed to the request's
/// engine view and bridge only while this is on (`current`), where the coordinator's profile is handed today; their
/// stamps don't change what a request does. Read once per process.
final class LocalTTFTTrace: @unchecked Sendable {
    static let environmentKey = "DARKBLOOM_TTFT_TRACE"
    private static let onWords: Set<String> = ["1", "on", "true", "yes"]

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[environmentKey] else { return false }
        return onWords.contains(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    static let enabledInProcess = isEnabled()
    @TaskLocal static var override: Bool?
    static var enabled: Bool { override ?? enabledInProcess }

    /// The trace of the request this task serves, bound by `LocalChatUploadResponder` around the request's engine
    /// call; nil when off and on every other request.
    @TaskLocal static var current: LocalTTFTTrace?

    /// A new trace anchored now, or nil when off.
    static func begin() -> LocalTTFTTrace? { enabled ? LocalTTFTTrace() : nil }

    static let logger = Logger(label: "darkbloom.ttft.trace")

    /// Anchored at construction: the request's arrival at the handler.
    let profile = RequestProfileBuilder()
    private let lock = NSLock()
    private var headReleasedUs: Int64?
    private var firstFrameHandedUs: Int64?
    private var firstWriteUs: Int64?
    private var lastWriteUs: Int64?
    private var writes: Int64 = 0
    private var finished = false

    private func nowUs() -> Int64 { profile.offsetUs(of: .now) }

    /// The held head is released (first call wins).
    func markHeadReleased() {
        let now = nowUs()
        lock.withLock { if headReleasedUs == nil { headReleasedUs = now } }
    }

    /// The first SSE frame is handed to the response body (first call wins).
    func markFirstFrameHanded() {
        let now = nowUs()
        lock.withLock { if firstFrameHandedUs == nil { firstFrameHandedUs = now } }
    }

    /// A body write returned.
    func markWrite() {
        let now = nowUs()
        lock.withLock {
            writes += 1
            if firstWriteUs == nil { firstWriteUs = now }
            lastWriteUs = now
        }
    }

    /// The line's fields; nil values are left out.
    func metadata() -> Logger.Metadata {
        let wire = profile.wireObject()
        let (head, handed, firstWrite, lastWrite, writes) = lock.withLock {
            (headReleasedUs, firstFrameHandedUs, firstWriteUs, lastWriteUs, self.writes)
        }
        var fields: Logger.Metadata = [:]
        func ms(_ name: String, us: Int64?) {
            if let us { fields[name] = .string(String(format: "%.2f", Double(us) / 1000)) }
        }
        func msFromNs(_ name: String, ns: Int64?) {
            if let ns, ns > 0 { fields[name] = .string(String(format: "%.2f", Double(ns) / 1_000_000)) }
        }
        // The arrival's wall clock (epoch ms), to match a line with a client's send time.
        if let wall = wire.wallMs { fields["arrival_wall_ms"] = .stringConvertible(wall) }
        ms("parsed_ms", us: wire.parsedUs)
        ms("prep_start_ms", us: wire.promptPrepStartUs)
        ms("prep_end_ms", us: wire.promptPrepEndUs)
        ms("submit_ms", us: wire.engineSubmitUs)
        ms("accepted_ms", us: wire.engineAdmittedUs)
        ms("head_released_ms", us: head)
        ms("first_token_pump_ms", us: wire.firstDeltaUs)
        ms("first_frame_handed_ms", us: handed)
        ms("first_write_ms", us: firstWrite)
        ms("last_token_pump_ms", us: wire.lastDeltaUs)
        ms("last_write_ms", us: lastWrite)
        fields["writes"] = .stringConvertible(writes)
        if let prompt = wire.promptTokens { fields["prompt_tokens"] = .stringConvertible(prompt) }
        if let engine = wire.engine {
            msFromNs("engine_enqueue_backlog_ms", ns: profile.engineEnqueueBacklogNs)
            msFromNs("engine_admitted_ms", ns: engine.admittedNs)
            msFromNs("engine_prefill_launch_ms", ns: engine.prefillFirstLaunchNs)
            msFromNs("engine_prompt_computed_ms", ns: engine.promptComputedNs)
            msFromNs("engine_first_token_ms", ns: engine.firstTokenNs)
            msFromNs("engine_detok_first_ms", ns: engine.detokDelayFirstNs)
            msFromNs("engine_step_max_ms", ns: engine.stepLatencyNsMax)
            if let steps = engine.decodeSteps { fields["engine_decode_steps"] = .stringConvertible(steps) }
            if let chained = engine.chainedDecodeSteps {
                fields["engine_chained_steps"] = .stringConvertible(chained)
            }
        }
        return fields
    }

    /// Logs the line once; later calls do nothing.
    func finish() {
        let first = lock.withLock { () -> Bool in
            guard !finished else { return false }
            finished = true
            return true
        }
        guard first else { return }
        Self.logger.info("ttft trace", metadata: metadata())
    }
}
