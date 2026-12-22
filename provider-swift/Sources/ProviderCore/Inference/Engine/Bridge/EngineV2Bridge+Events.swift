// Engine event translation, terminal framing, and request resource release.

import Foundation
import MLXLMCommon

extension EngineV2Bridge {
    // MARK: - Event pump (CBv2Event → GenerationEvent)

    func runPump(
        id: String,
        events: AsyncStream<CBv2Event>,
        continuation: AsyncStream<GenerationEvent>.Continuation,
        holdsSharedReservation: Bool,
        stopSequences: [String] = [],
        stopStringScope: CBv2StopStringScope? = nil,
        usageSignal: EngineV2RequestUsageSignal? = nil,
        prefixCacheReceiptID: CBv2RequestID? = nil,
        readyReceiptRegistered: Bool = false,
        profile: RequestProfileBuilder? = nil,
        nativeRetirement: CBv2RequestRetirement? = nil,
        terminalPrecedesPublication: Bool = false,
        httpResponse: DistributedHTTPResponse? = nil,
        prefillProgress: LocalPrefillProgress? = nil,
        loopGuard: GenerationLoopGuard? = nil,
        reasoningSpan: ReasoningSpanCounter? = nil
    ) {
        let bridge = self
        let retirementReceipt = nativeRetirement == nil ? nil : active[id]?.prefillReceipt
        retirementReceipt?.retainUntilRetirement()
        usageSignal?.beginTerminalObservation()
        // The pump submits nothing; it must not carry a continuation's admission priority (a task local).
        let task = Task { await EngineAdmissionPriority.$current.withValue(0) {
            await bridge.pump(
                id: id, events: events, continuation: continuation,
                holdsSharedReservation: holdsSharedReservation,
                stopSequences: stopSequences,
                stopStringScope: stopStringScope,
                usageSignal: usageSignal,
                prefixCacheReceiptID: prefixCacheReceiptID,
                readyReceiptRegistered: readyReceiptRegistered,
                profile: profile,
                nativeRetirement: nativeRetirement,
                terminalPrecedesPublication: terminalPrecedesPublication,
                httpResponse: httpResponse,
                prefillProgress: prefillProgress,
                loopGuard: loopGuard,
                reasoningSpan: reasoningSpan
            )
            retirementReceipt?.endAfterRetirement()
            await bridge.clearPumpTask(id: id, releaseNativeIdentity: nativeRetirement != nil)
        } }
        pumpTasks[id] = task
        if nativeShutdownClosed { nativeShutdownTasks.append(task) }
    }

    /// Remove a completed pump's task handle (called from the pump task after
    /// `pump` returns, on every exit path).
    func clearPumpTask(id: String, releaseNativeIdentity: Bool = false) {
        pumpTasks.removeValue(forKey: id)
        rowsAwaitingRelease.remove(id)
        if releaseNativeIdentity {
            let removed = pendingSubmissionIDs.remove(id) != nil
            pendingCancellationIDs.remove(id)
            pendingProfiles.removeValue(forKey: id)
            // Native retirement holds `pendingSubmissionIDs` and service/KV
            // reservations past client terminal delivery. Notify the capacity
            // refresh monitor as soon as retirement clears so native slots
            // report idle immediately instead of staying ghost-busy until the
            // next periodic capacity tick (up to 2,000 ms).
            if removed || pendingSubmissionIDs.isEmpty {
                performanceUpdates?.notify()
            }
        }
        resumeRequestReleaseWaitersIfReleased()
    }

    /// No request is admitted, pending or still being released by its pump.
    var requestsReleased: Bool {
        active.isEmpty && pendingSubmissionIDs.isEmpty && pumpTasks.isEmpty && schedulingFairnessWaitingIDs.isEmpty
            && schedulingFairnessPromotedIDs.isEmpty
    }

    /// Waits until no request holds this slot, at most `requestReleaseWaitBound`;
    /// true when it was released. A request's stream can end before its pump
    /// releases its service charge (a native retirement), and calibration starts
    /// only on an idle Mac, so the startup self-test waits for this before the
    /// driver schedules calibration.
    func awaitRequestsReleased() async -> Bool {
        if requestsReleased { return true }
        let id = UUID(), bound = requestReleaseWaitBound
        return await withCheckedContinuation { continuation in
            requestReleaseWaiters[id] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: bound)
                await self?.resumeRequestReleaseWaiter(id, released: false)
            }
        }
    }

    private func resumeRequestReleaseWaiter(_ id: UUID, released: Bool) {
        requestReleaseWaiters.removeValue(forKey: id)?.resume(returning: released)
    }

    private func resumeRequestReleaseWaitersIfReleased() {
        guard requestsReleased, !requestReleaseWaiters.isEmpty else { return }
        let waiters = requestReleaseWaiters
        requestReleaseWaiters.removeAll()
        for waiter in waiters.values { waiter.resume(returning: true) }
    }

    private func pump(
        id: String,
        events: AsyncStream<CBv2Event>,
        continuation: AsyncStream<GenerationEvent>.Continuation,
        holdsSharedReservation: Bool,
        stopSequences: [String] = [],
        stopStringScope: CBv2StopStringScope? = nil,
        usageSignal: EngineV2RequestUsageSignal? = nil,
        prefixCacheReceiptID: CBv2RequestID? = nil,
        readyReceiptRegistered: Bool = false,
        profile: RequestProfileBuilder? = nil,
        nativeRetirement: CBv2RequestRetirement? = nil,
        terminalPrecedesPublication: Bool = false,
        httpResponse: DistributedHTTPResponse? = nil,
        prefillProgress: LocalPrefillProgress? = nil,
        loopGuard: GenerationLoopGuard? = nil,
        reasoningSpan: ReasoningSpanCounter? = nil
    ) async {
        // Resolve only after record(usage:) has delivered the lookup callback
        // or teardown has finalized its failure, and owned resources retire.
        defer { usageSignal?.completeTerminalObservation() }
        // A request that ends without a first token says no more of its prompt either.
        defer { prefillProgress?.end() }
        // NOTE: the shared-budget KV reservation is taken in `submitTokenized`
        // (the pre-engine admission gate), NOT here — the pump only RELEASES
        // it on the terminal/teardown paths below, and ONLY when THIS request
        // took one (`holdsSharedReservation`): an unconditional release could
        // drop a same-keyed reservation owned by a different submission in
        // the pathological duplicate-id corner.
        var sawFirstToken = false
        var sawTerminal = false
        var loopGuard = loopGuard
        // The thought's generated tokens, by id (`ReasoningTokensFromIDs`).
        var reasoningSpan = reasoningSpan
        // Set once the guard stopped this row: its cancel then ends as `length`.
        var loopStop: GenerationLoopDetector.Detection?
        // Replay is only needed when a caller consumes matched-stop metadata.
        let trackStopTokens = usageSignal != nil && !stopSequences.isEmpty
        var generatedTokens: [Int] = []
        // Profiler: pump-LOCAL last-delta instant (one clock read per delta,
        // no lock), written to the profile exactly once at finish.
        var lastDeltaAt: SuspendingClock.Instant?
        // When the client's terminal was yielded: an early terminal is
        // measured against it once the request retires.
        var terminalAt: ContinuousClock.Instant?
        eventLoop: for await event in events {
            switch event {
            case .delta(let text, let tokens, let logprobs):
                #if DEBUG
                _testNativeTextObserver?(id, text)
                #endif
                if profile != nil, !tokens.isEmpty {
                    lastDeltaAt = .now
                }
                // Key first-token on TOKEN count, not text: some tokens
                // (BPE intermediates, specials) detokenize to "" and would
                // otherwise leave the first-token bookkeeping unset.
                if !sawFirstToken, !tokens.isEmpty {
                    sawFirstToken = true
                    ImagePromptTurns.process.sawFirstToken(of: id)
                    recordFirstToken(
                        id: id, emissionTokens: tokens.count, profileNow: lastDeltaAt)
                    // A distributed response's first-content budget is met by
                    // the first committed token, visible yet or not.
                    httpResponse?.firstTokenCommitted()
                    // The prompt is done: its progress comments end here, before
                    // the first token's text is yielded. Once, not per token.
                    prefillProgress?.end()
                }
                recordProgress(id: id, newTokens: tokens.count)
                if reasoningSpan != nil, !tokens.isEmpty {
                    reasoningSpan?.observe(tokens, stopTokenIds: stopTokenIds) { [inner = tokenizer.inner] token in
                        ToolChoiceEnforcementPolicy.isFramingWhitespace(
                            inner.decode(tokenIds: [token], skipSpecialTokens: false))
                    }
                    if let count = reasoningSpan?.count { usageSignal?.record(reasoningSpanTokens: count) }
                }
                if trackStopTokens {
                    // EngineLoopV2 suppresses stop-token text before the
                    // stop-string holdback sees it. Exclude those raw tokens
                    // from replay too, or an EOS token whose debug rendering
                    // equals a caller sequence would become a false match.
                    for token in tokens where !stopTokenIds.contains(token) {
                        generatedTokens.append(token)
                    }
                }
                // Keep captured metadata in the same ordered stream as its
                // delta. A producer may run ahead of the HTTP consumer.
                if let logprobs, !logprobs.isEmpty {
                    continuation.yield(.logprobs(
                        EngineV2Translation.sseTokenLogprobs(
                            logprobs,
                            decodeToken: { [inner = tokenizer.inner] id in
                                inner.decode(tokenIds: [id], skipSpecialTokens: false)
                            },
                            rawPiece: LogprobRawBytes.enabled ? { [inner = tokenizer.inner] id in
                                EngineV2Translation.vocabularyPiece(
                                    inner, id, byteFallback: LogprobRawBytes.byteFallbackEnabled)
                            } : nil
                        )
                    ))
                }
                if !text.isEmpty {
                    continuation.yield(.chunk(text))
                }
                // The guard sees every delta, the in-flight ones after its stop
                // included (a thought it ends resumes after all of them).
                if let detection = loopGuard?.observe(text: text, tokens: tokens), loopStop == nil {
                    loopStop = detection
                    stopRepeatingRow(
                        id: id, modelType: loopGuard?.modelType, detection: detection,
                        endsThought: loopGuard?.endsThought == true)
                }
            case .finished(let engineReason, let usage):
                // The loop guard's own stop is a complete answer cut at its
                // length, and the repeat-call guard's a complete answer, each
                // paid as one; any other terminal keeps its reason.
                let reason = Self.reportedFinish(engineReason, loopStopped: loopStop != nil,
                                                 stoppedAtRepeat: usageSignal?.stoppedAtRepeat == true)
                // Only hold the pre-submit identity after active work ends:
                // marking it pending during decode would divert ordinary cancel
                // into the pre-admission cancellation path instead of the engine.
                if nativeRetirement != nil {
                    pendingSubmissionIDs.insert(id)
                    // The client may send its next request on this terminal,
                    // before the retirement below frees the slot. A terminal
                    // ahead of its checkpoint holds the slot for the whole
                    // save, too long to wait for.
                    if !terminalPrecedesPublication { rowsAwaitingRelease.insert(id) }
                }
                #if DEBUG
                if let gate = _testBeforeNativeTerminal {
                    _testBeforeNativeTerminal = nil
                    await gate(usage)
                }
                if let gate = _testPersistentBeforeNativeTerminal { await gate(usage) }
                #endif
                sawTerminal = true
                BlindRequestBounds.current?.recordTerminal(prompt: usage.promptTokens, completion: usage.completionTokens)
                // The distributed engine emits a clean .finished only after
                // its lease retired, and a failure as soon as it is known; the
                // retirement wait below keeps ownership either way. An engine
                // teardown or a cancelled pump never reaches this line, so
                // neither can fill the HTTP terminal.
                httpResponse?.recordTerminal(.init(
                    promptTokens: usage.promptTokens,
                    completionTokens: usage.completionTokens,
                    cause: Self.httpTerminalCause(reason),
                    memoryRefused: Self.isPairMemoryAbort(reason)))
                if reason == .stop || reason == .length {
                    usageSignal?.recordAnswerFinished()
                    usageSignal?.record(matchedStopSequence: matchedStopSequence(
                        candidates: stopSequences,
                        generatedTokens: generatedTokens,
                        scope: stopStringScope
                    ))
                }
                // Out-of-band usage detail: the
                // engine's prefix-cache detail has no seat in the shared
                // `GenerationEvent.info` shape, so the frames loop reads it
                // from this per-request signal and splices
                // `usage.prompt_tokens_details.cached_tokens` into the
                // trailing SSE usage chunk. Recorded BEFORE the terminal
                // events are yielded, so it is set by the time any
                // downstream consumer sees the usage frame.
                usageSignal?.record(
                    usage: usage,
                    fallbackTier: prefixCacheFallbackTier)
                // A turn continuation serves no client: what it reuses is
                // counted when the follow-up it prepared arrives.
                if modelCalibration.requests[id]?.continuation != true {
                    ssdPrefixCache?.recordPrefillTokensSaved(
                        usage.prefixCachePrefillTokensSaved)
                    emitPrefixReuseTelemetry(requestId: id, usage: usage)
                }
                finishAndEmit(
                    id: id, reason: reason, usage: usage,
                    sawFirstToken: sawFirstToken, continuation: continuation,
                    lastDeltaAt: lastDeltaAt
                )
                terminalAt = .now
                break eventLoop
            }
        }
        // Closing without a terminal is a teardown error, including task
        // cancellation while waiting for the engine's next event.
        if !sawTerminal {
            if nativeRetirement != nil { pendingSubmissionIDs.insert(id) }
            continuation.yield(.error("request stream closed by engine teardown"))
            if !sawFirstToken {
                wedgeMonitor.recordTerminalWithoutFirstToken(id: id)
            }
            dropRequest(id: id)
        }
        var holdsPendingPublicationRetirement = false
        defer {
            if holdsPendingPublicationRetirement {
                pendingPublicationRetirements.end()
            }
        }
        if let nativeRetirement {
            pendingPublicationRetirements.begin()
            holdsPendingPublicationRetirement = true
            // Return the terminal to the client without claiming device cleanup.
            // This uncancellable retirement wait retains KV, staged imports and
            // receipt IDs until actual engine-queue release, even on a wedge.
            continuation.finish()
            let earlyTerminalAt = terminalPrecedesPublication ? terminalAt : nil
            if let earlyTerminalAt { answeredUnretired[id] = earlyTerminalAt }
            await nativeRetirement.wait()
            if let earlyTerminalAt {
                answeredUnretired.removeValue(forKey: id)
                noteRetirementAfterTerminal(requestId: id, held: earlyTerminalAt.duration(to: .now))
            }
        }
        #if DEBUG
        if let hook = _testBeforeServiceRelease {
            _testBeforeServiceRelease = nil
            await hook()
        }
        #endif
        releaseServiceAllowance(requestID: id)
        #if DEBUG
        if let hook = _testAfterServiceRelease {
            _testAfterServiceRelease = nil
            await hook()
        }
        #endif
        // Every exit releases only the resources owned by this submission.
        // Staging completion is an idempotent backstop for lookup misses.
        if holdsSharedReservation {
            await kvBudget?.release(requestID: id)
        }
        noteOwnerMemoryReleased()
        if let prefixCacheReceiptID {
            ssdPrefixCache?.completeStaging(requestID: prefixCacheReceiptID)
            ssdHybridCheckpointStore?.completeStaging(requestID: prefixCacheReceiptID)
            residentPrefixCacheEvidence?.discard(receiptID: prefixCacheReceiptID)
        }
        if !sawTerminal {
            usageSignal?.finalizeLookup(
                failure: .policy,
                fallbackTier: prefixCacheFallbackTier)
        }
        if readyReceiptRegistered, let prefixCacheReceiptID {
            ssdPrefixCache?.markReadyReceiptTerminal(requestID: prefixCacheReceiptID)
            ssdHybridCheckpointStore?.markReadyReceiptTerminal(requestID: prefixCacheReceiptID)
        }
        continuation.finish()
    }

    /// The finish a row reports. The engine ends a stopped row as cancelled;
    /// a stop this bridge's loop guard made is a `length` finish, and one the
    /// scheduler's repeat-call guard asked for (`EngineV2RequestUsageSignal
    /// .stoppedAtRepeat`) a `stop`, so neither reaches the client, the
    /// coordinator or the profile as a cancel. Any other terminal keeps the
    /// engine's reason.
    static func reportedFinish(
        _ engineReason: CBv2FinishReason, loopStopped: Bool, stoppedAtRepeat: Bool
    ) -> CBv2FinishReason {
        guard engineReason == .cancelled else { return engineReason }
        if loopStopped { return .length }
        if stoppedAtRepeat { return .stop }
        return .cancelled
    }

    /// Preserve finish reasons, billable usage on cancellation, and typed errors.
    private func finishAndEmit(
        id: String,
        reason: CBv2FinishReason,
        usage: CBv2Usage,
        sawFirstToken: Bool,
        continuation: AsyncStream<GenerationEvent>.Continuation,
        lastDeltaAt: SuspendingClock.Instant? = nil
    ) {
        // A held request that ends here for memory before admission is answered
        // by its hold, not this stream: the memory 503, or, for the owner's, a wait
        // and a new submission (`holdHeadUntilAdmitted`).
        recordHeadHoldRefusal(id: id, reason: reason)
        let final = recordFinish(
            id: id, usage: usage,
            lastDeltaAt: lastDeltaAt, finishReason: reason)
        switch reason {
        case .stop, .length:
            // Preserve the v2 engine's truncation signal: `.length` must
            // reach the client as finish_reason "length", not be flattened
            // to "stop" (max_tokens truncation was invisible on v2).
            continuation.yield(.info(
                promptTokens: final.prompt,
                completionTokens: final.completion,
                tokensPerSecond: final.tps,
                finishReason: reason == .length ? "length" : "stop"
            ))
        case .cancelled:
            // A cancel that did real work emits its usage BEFORE the error
            // so a listener can still bill delivered tokens (legacy abort
            // framing).
            if final.prompt > 0 || final.completion > 0 {
                continuation.yield(.info(
                    promptTokens: final.prompt,
                    completionTokens: final.completion,
                    tokensPerSecond: final.tps,
                    finishReason: nil
                ))
            }
            continuation.yield(.error("request cancelled"))
        case .terminal(let cbCause, let message):
            // Typed platform/engine terminal (a monotonic deadline lease or
            // the step watchdog). Reconcile usage the same way as any other
            // non-natural finish, then carry BOTH the machine-readable cause
            // AND that usage through — instead of flattening the deadline into
            // a generic string with zero usage (the incident behavior).
            emitInferenceErrorTelemetry(requestId: id)
            if let wireCause = Self.wireTerminalCause(cbCause) {
                continuation.yield(.terminal(
                    cause: wireCause,
                    message: message,
                    promptTokens: final.prompt,
                    completionTokens: final.completion))
            } else {
                // No wire mapping (the `.legacyRequestTimeout` kill-switch, or
                // any future engine cause): fall back to the legacy string
                // shape byte-for-byte — never guess a typed cause.
                continuation.yield(.error(message))
            }
        case .error(let message):
            emitInferenceErrorTelemetry(requestId: id)
            if message.hasPrefix(CBv2KVError.capacityExhaustedFinishPrefix) {
                // Engine-side TERMINAL capacity exhaustion (the paged pool
                // stayed full through the whole requeue budget). Retryable
                // by definition — the backend is full of other tenants'
                // KV, not broken — so surface the canonical capacity
                // marker (429-class, the OpenRouter never-serve-5xx
                // posture), never an in-band server error.
                continuation.yield(.error(
                    "token_budget_exhausted: KV capacity exhausted after "
                        + "requeues (\(message))"))
            } else {
                continuation.yield(.error(message))
            }
        }
        if !sawFirstToken {
            wedgeMonitor.recordTerminalWithoutFirstToken(id: id)
        }
    }

    /// The cause a distributed HTTP response reports for an engine finish: nil
    /// for a natural stop/length, and `.engineError` for a failure that has no
    /// wire cause of its own.
    private static func httpTerminalCause(_ reason: CBv2FinishReason) -> InferenceTerminalCause? {
        switch reason {
        case .stop, .length: return nil
        case .cancelled: return .cancelled
        case .terminal(let cause, _): return wireTerminalCause(cause) ?? .engineError
        case .error: return .engineError
        }
    }

    /// A pair's request both Macs ended alone for one Mac's memory (D6).
    private static func isPairMemoryAbort(_ reason: CBv2FinishReason) -> Bool {
        if case .error(let message) = reason { return DistributedMemoryAbort.matches(message) }
        return false
    }

    /// Map an engine terminal cause to its wire vocabulary, or nil when there
    /// is no mapping (the request then falls back to the legacy `.error(String)`
    /// shape — NEVER guess a cause). Only the six lease/watchdog causes have a
    /// wire mapping; `.legacyRequestTimeout` (the rollback kill-switch) and any
    /// future engine case stay untyped, matching the pre-fix behavior exactly.
    private static func wireTerminalCause(
        _ cause: CBv2TerminalCause
    ) -> InferenceTerminalCause? {
        switch cause {
        case .admissionTimeout: return .admissionTimeout
        case .prefillStall: return .prefillStall
        case .decodeStall: return .decodeStall
        case .safetyDeadline: return .safetyDeadline
        case .backpressureTimeout: return .backpressureTimeout
        case .watchdog: return .watchdog
        case .legacyRequestTimeout: return nil
        @unknown default: return nil
        }
    }

    /// Media-through-v2 engagement (v0.7.5; media-kind tagged since
    /// v0.7.5): INFO per engine-accepted image/video request. PRIVACY:
    /// fixed operational keys only — the request's media/prompt
    /// content never rides telemetry; `multimodal` is a bare boolean tag
    /// and `media_kind` is one of image/video/mixed.
    func emitVisionSubmitTelemetry(requestId: String, mediaKind: EngineV2MediaKind?) {
        var event = TelemetryEvent(
            source: .provider,
            severity: .info,
            kind: .engineHealth,
            message: "engine_v2: media request served via ContinuousBatchingV2"
        )
        var fields: [String: AnyCodableValue] = [
            "component": .string("engine"),
            "operation": .string("engine_v2_vision"),
            "backend": .string("engine_v2"),
            "model": .string(modelId),
            "multimodal": .bool(true),
        ]
        if let mediaKind {
            fields["media_kind"] = .string(mediaKind.rawValue)
        }
        event.fields = fields
        event.requestId = requestId
        emit(event)
    }

    /// PRIVACY: engine-error telemetry carries only fixed operational
    /// keys — never the error message (defense in depth against any
    /// engine string that could embed request-adjacent detail).
    func emitInferenceErrorTelemetry(requestId: String) {
        var event = TelemetryEvent(
            source: .provider,
            severity: .error,
            kind: .inferenceError,
            message: "engine_v2: generation failed"
        ).withFields([
            "component": .string("engine"),
            "operation": .string("engine_v2_error"),
            "backend": .string("engine_v2"),
            "model": .string(modelId),
            "error_class": .string("cbv2_engine_error"),
        ])
        event.requestId = requestId
        emit(event)
    }

    /// Route telemetry through the injectable sink (tests) or the shared
    /// client (production). The rule itself lives in `emitEngineHealth` so the
    /// static builders in `EngineV2Config` / `EngineV2SlotFactory`, which have
    /// no bridge to call, cannot drift from it.
    func emit(_ event: TelemetryEvent) {
        emitEngineHealth(event, sink: emitTelemetry)
    }
}
