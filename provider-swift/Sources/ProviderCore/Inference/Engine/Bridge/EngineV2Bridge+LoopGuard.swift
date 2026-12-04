// Stopping a row whose answer repeats one block verbatim (`GenerationLoopGuard`).

import Foundation
import MLXLMCommon
import ProviderCoreFoundation
#if canImport(os)
import os
#endif

extension EngineV2Bridge {
    #if canImport(os)
    private static let loopGuardLogger = Logger(
        subsystem: BuildEnvironment.current.logSubsystem, category: "engine_v2_loop_guard")
    #endif

    /// The public unified-log line for one stop: the model, its type, the
    /// period and span (or an Inkling 2 thought budget). A debug build also
    /// names the request and its tokens so far; a release build names neither,
    /// as the Mac's owner can read the line.
    static func loopGuardLine(id: String, model: String, modelType: String?,
                              detection: GenerationLoopDetector.Detection, endsThought: Bool, release: Bool) -> String {
        let row = release ? "a row" : id
        let progress = release ? "" : " at \(detection.generatedTokens)"
        let typedModel = "\(model) (\(modelType ?? "?"))"
        if let budget = detection.thoughtBudget {
            return "thought budget stopped \(row): \(typedModel) budget \(budget)\(progress); "
                + "it asks to end the thought and continue the answer"
        }
        return "loop guard stopped \(row): \(typedModel) period \(detection.period) span \(detection.span)\(progress)"
            + (endsThought ? "; it asks to end the thought and continue the answer" : "")
    }

    /// Stop the row in the engine, as a cancel does, but not as the caller's
    /// cancel: the pump turns the engine's cancelled terminal into a `length`
    /// finish with the tokens produced, so no `tokens_after_cancel` is taken.
    /// `endsThought`: the loop was inside the reasoning channel and the
    /// scheduler continues the answer after the thought
    /// (`LoopExitThinkingContinuation`); the row itself ends the same way.
    func stopRepeatingRow(
        id: String, modelType: String?, detection: GenerationLoopDetector.Detection, endsThought: Bool = false
    ) {
        if let cbv2Id = idMap[id] {
            ownedEngine?.cancel(cbv2Id)
        }
        #if canImport(os)
        let line = Self.loopGuardLine(id: id, model: modelId, modelType: modelType, detection: detection,
                                      endsThought: endsThought, release: ServiceLaunchCheck.enforcedInThisBuild)
        Self.loopGuardLogger.notice("\(line, privacy: .public)")
        #endif
        let message: String
        if detection.thoughtBudget != nil {
            message = "engine_v2: thought budget ended a thought and asks to continue the answer"
        } else if endsThought {
            message = "engine_v2: loop guard stopped a repeating thought and asks to continue the answer"
        } else {
            message = "engine_v2: loop guard ended a repeating answer as length"
        }
        var fields: [String: AnyCodableValue] = [
            "component": .string("engine"),
            // A budget's stop has its own operation, so a count of loop stops never includes it.
            "operation": .string(detection.thoughtBudget == nil ? "engine_v2_loop_guard" : "engine_v2_thought_budget"),
            "backend": .string("engine_v2"),
            "model": .string(modelId),
            "model_type": .string(modelType ?? ""),
            "period_tokens": .int(detection.period),
            "span_tokens": .int(detection.span),
            "generated_tokens": .int(detection.generatedTokens),
            "ends_thought": .bool(endsThought),
        ]
        if let budget = detection.thoughtBudget { fields["thought_budget_tokens"] = .int(budget) }
        var event = TelemetryEvent(
            source: .provider,
            severity: .info,
            kind: .engineHealth,
            message: message
        ).withFields(fields)
        event.requestId = id
        emit(event)
    }

    /// Waits until the row `requestId` has released its serving slot: its pump
    /// ran its retirement cleanup (service allowance, KV reservation) and the
    /// whole-Mac budget no longer charges it, as model calibration waits
    /// (`runModelCalibrationCell`). A row with a retirement handle (atomic
    /// deadline admission, the coordinator's path) ends its client stream
    /// before that, so a continuation submitted at once would still count the
    /// stopped row and, on a full Mac, be refused
    /// (`LoopExitThinkingContinuation`). False when `bound` passes first: a
    /// wedged row may never retire.
    func waitForRowRelease(requestId: String, within bound: Duration) async -> Bool {
        let pump = pumpTasks[requestId]
        let budget = serviceBudget
        let ownerID = serviceOwnerPrefix + ":" + requestId
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = ResumeOnce(continuation)
            Task {
                await pump?.value
                await budget?.waitForRelease(ownerID: ownerID)
                once.resume(true)
            }
            Task {
                try? await Task.sleep(for: bound)
                once.resume(false)
            }
        }
    }
}

/// Resumes a continuation with the first of several racing results.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

    func resume(_ value: Bool) {
        let pending = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }
}
