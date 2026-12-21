/// ProviderLoop -- inference request handling.
///
/// Decrypts an inbound request, admits/loads its model, spins up the
/// per-request detached streaming task, and relays encrypted SSE frames back
/// through the coordinator. Includes the update-draining admission gates.

import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXLMServer
import MLXVLM
#if canImport(os)
import os
#endif

extension ProviderLoop {
    // MARK: - Inference Request Handling

    /// Shared update/lifecycle admission boundary. Once draining, refuse
    /// new work. 503 is the documented no-fault reroute signal (the coordinator
    /// routes elsewhere); local requests get a 503-equivalent queue-full. We
    /// only drain AFTER the new bundle is staged and verified (`.installing`
    /// still serves, and staging never touches the live layout), so this never
    /// costs capacity for a failed update.
    ///
    /// Both admission paths call this twice: a fast-path reject up front, and an
    /// authoritative re-check right before the request is registered/reserved —
    /// the early gate is stale across the `await` between them. Each helper is
    /// synchronous + actor-isolated, so the authoritative call is atomic with the
    /// registration that follows (no suspension in between).
    internal var isDraining: Bool { servingDrain.refusing || sleepTeardownState.isSleepInitiated }

    /// Coordinator admission: sends the 503 reroute and returns true if the
    /// request must be dropped because we're draining — for the update
    /// hot-swap, or across the post-retirement reconnect (the socket is
    /// about to close; admitting now would only hand the request to the
    /// `.disconnected` cancel) — or because the owner pause holds Darkbloom
    /// work while the owner uses this Mac (local admission stays open).
    internal func rejectIfDraining(
        requestId: String,
        send: SendHandle,
        lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer
    ) -> Bool {
        guard isDraining || isShuttingDown || isReconnectingAfterRetirement || ownerPausesPublic else { return false }
        lookupReceiptFinalizer.sendTerminal(
            .inferenceError(
                requestId: requestId,
                failure: Self.drainRefusal(modelId: nil, published: state.publishedCapacity),
                profile: inflightProfiles[requestId]),
            fallbackFailure: .capacity,
            send: send)
        return true
    }

    /// The typed drain refusal, `capacity / 503 / draining`: coordinators
    /// serve the request on another Mac, or answer a retryable 429 when none
    /// can take it, with no retry charge or health strike. A dispatch refused
    /// at admission above gets it, and so does a queued Darkbloom request that
    /// gave way to the owner (`giveWayToOwner`).
    static func drainRefusal(modelId: String?, published: BackendCapacity?) -> InferenceFailure {
        CapacityRejectionEnrichment.enrich(
            InferenceFailure(code: .capacity, statusCode: 503, errorReason: .draining),
            modelId: modelId, published: published, fallbackReason: .slotState)
    }

    /// Preserve the retryable capacity/status compatibility contract while
    /// carrying the typed deadline reason to coordinators that understand it.
    private static func inferenceFailure(
        for failure: PreContentDeadlineFailure
    ) -> InferenceFailure {
        // A deadline refusal is never a capacity one (`.deadlineUnreachable`).
        sanitizedInferenceFailure(from: failure, phase: .streamStart, qwen4MoE: false)
    }

    /// Reject before `inference_accepted` while the request still owns only its
    /// receipt finalizer. The finalizer settles lookup exactly once.
    private func rejectIfFirstContentDeadlineExpired(
        _ deadline: FirstContentDeadline?,
        requestId: String,
        send: SendHandle,
        lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer
    ) -> Bool {
        guard let deadline else { return false }
        do {
            try deadline.check()
            return false
        } catch let failure as PreContentDeadlineFailure {
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(
                    requestId: requestId,
                    failure: CapacityRejectionEnrichment.enrich(
                        Self.inferenceFailure(for: failure),
                        modelId: nil,
                        published: state.publishedCapacity,
                        fallbackReason: .deadline),
                    profile: inflightProfiles[requestId]),
                fallbackFailure: .capacity,
                send: send)
            return true
        } catch {
            return false
        }
    }

    /// Reject after acceptance and unwind every provider-owned reservation.
    private func rejectAcceptedRequestIfFirstContentDeadlineExpired(
        _ deadline: FirstContentDeadline?,
        requestId: String,
        send: SendHandle,
        lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer
    ) async -> Bool {
        guard rejectIfFirstContentDeadlineExpired(
            deadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        else {
            return false
        }
        await finishAcceptedRequestWithoutTask(requestId: requestId)
        return true
    }

    /// Provider readiness includes any hold, before sealing, queueing and transport.
    internal static func firstContentTiming(
        dispatchReceivedAt: ContinuousClock.Instant,
        contentReadyAt: ContinuousClock.Instant,
        firstWithheldOutputAt: ContinuousClock.Instant?
    ) -> (readyElapsedMs: Double, withheldMs: Double) {
        func durationMs(_ duration: Duration) -> Double {
            max(
                0,
                Double(duration.components.seconds) * 1000.0
                    + Double(duration.components.attoseconds) / 1e15)
        }
        let readyElapsedMs = durationMs(contentReadyAt - dispatchReceivedAt)
        let withheldMs: Double
        if let firstWithheldOutputAt, contentReadyAt > firstWithheldOutputAt {
            withheldMs = durationMs(contentReadyAt - firstWithheldOutputAt)
        } else {
            withheldMs = 0
        }
        return (readyElapsedMs, withheldMs)
    }

    /// Admission owns the model pin and cancellation registration until the
    /// streaming task takes over. Early exits unwind them in the same order.
    private func finishAcceptedRequestWithoutTask(requestId: String) async {
        if requestToModel.removeValue(forKey: requestId) != nil {
            powerAssertion.release()
            syncWarmModelState()
            await updateAggregateCapacity()
        }
        cancellationRegistry.finish(requestId: requestId)
    }

    /// Local-endpoint admission: throws a 503-equivalent when new local work
    /// must be refused — during the update drain (hot-swap restart imminent)
    /// or once the provider is shutting down. The shutdown drain waits on
    /// `localReservations`; without the shutdown gate a steady local client
    /// could keep reservations non-empty and hold `run()` open for the full
    /// shutdown drain timeout, then have its models unloaded mid-stream.
    internal func throwIfRefusingNewLocalWork(modelId: String? = nil) throws {
        // A model a regrow is unloading takes no new local request.
        if let modelId, regrowPendingUnload.contains(modelId) {
            throw MultiModelBatchSchedulerEngineError.requestRejected(EngineV2KVSizing.regrowUnloadingRefusal)
        }
        if let modelId, !autopilotServesModel(modelId) {
            throw MultiModelBatchSchedulerEngineError.requestRejected("model_not_selected")
        }
        if autopilotCommand != nil {
            throw MultiModelBatchSchedulerEngineError.queueFull("model autopilot placement in progress")
        }
        // A boot-settings refusal found before connecting ends serving as a stop does, from the moment it is found.
        if isShuttingDown || registrationRefused {
            throw MultiModelBatchSchedulerEngineError.queueFull("provider shutting down")
        }
        if isDraining {
            throw MultiModelBatchSchedulerEngineError.queueFull(providerDrainingForUpdateReason)
        }
        if let modelId, mtpAdmissionDrains.contains(modelId) {
            throw MultiModelBatchSchedulerEngineError.requestRejected("model preparing assistant swap")
        }
    }

    /// Coordinator prefetch/load control messages are not user requests, but
    /// starting new model work during the final update drain is pointless and
    /// can briefly make the coordinator believe a soon-to-restart provider has
    /// warmed a model. Reject them explicitly with the well-known draining
    /// reason — the coordinator treats that load failure as transient (short
    /// backoff) instead of a real load-failure cooldown. The post-restart
    /// registration receives fresh `desired_models` and demand-driven
    /// `load_model` can retry.
    internal func sendDrainingLoadModelFailure(modelId: String, send: SendHandle) {
        send.send(.loadModelStatus(
            modelId: modelId,
            status: .failed,
            error: providerDrainingForUpdateReason
        ))
    }

    internal func sendDrainingPrefetchFailure(modelId: String, send: SendHandle) {
        send.send(.prefetchModelStatus(
            modelId: modelId,
            status: .failed,
            bytesDone: 0,
            bytesTotal: 0,
            error: providerDrainingForUpdateReason
        ))
    }

    internal func handleInferenceRequest(
        requestId: String,
        ciphertext: Data,
        senderPublicKey: Data?,
        cacheReceiptNonce: String?,
        authenticatedCacheScope: String?,
        authenticatedVisionCacheScope: String? = nil,
        prefixCacheProtocol: Int? = nil,
        cacheReceiptBoundaryMode: String? = nil,
        cacheRepeatedPrefixTokens: Int? = nil,
        cacheFirstSightTokens: Int? = nil,
        toolSchemaMetadataProtocol: Int? = nil,
        firstContentDeadline: FirstContentDeadline? = nil,
        receivedAt: ContinuousClock.Instant = .now,
        profile requestProfile: RequestProfileBuilder? = nil,
        serviceReservationID: String? = nil,
        promptWork: PromptWork? = nil,
        gemmaPromptContract: Int? = nil,
        responsePadding: Int? = nil,
        frameCachePolicy: RequestCachePolicy = .default,
        answerPrefill: Bool = false,
        blind: BlindFrame? = nil,
        wireV2Response: WireV2ResponseContext? = nil,
        coordinatorSignature: CoordinatorSignatureCheck = .notChecked,
        send coordinatorSend: SendHandle,
        workFIFOGate: WorkFIFOGate? = nil
    ) async {
        // A blind request's refusals that follow from its opened body leave as
        // one signed closed reason, from every site below (`BlindContentRefusal`).
        let blindContentRefusal = blind.map { _ in BlindContentRefusal(requestId: requestId, signer: signer) }
        let send = blindContentRefusal.map { refusal in
            coordinatorSend.mappingControlMessages { refusal.map($0) }
        } ?? coordinatorSend
        // A frame that names a held request's own id is a copy of the dead
        // coordinator's dispatch (request resume v1): it neither runs nor
        // touches the held request's bookkeeping, which is keyed by that id.
        if namesHeldRequest(requestId) {
            logger.warning("[\(requestId)] Ignoring a dispatch that names a held request")
            return
        }
        let serviceReservation = ServiceReservationLifetime(id: serviceReservationID) { id in
            send.send(.serviceReservationReleased(serviceReservationID: id))
        }
        // Profiler accumulator anchored at frame receipt (a fresh one for
        // direct/test callers). Registered so `handleCancellation` can stamp
        // cancel receipt; removed on every exit that does not hand it to the
        // detached task (see the `receiptTransferredToTask` defer below).
        let profile = requestProfile ?? RequestProfileBuilder()
        let statsForProfileHook = self.stats
        profile.update { f, now in
            f.mark(.dequeued, offsetUs: now)
            // `tokens_after_cancel_total` is bumped by the bridge at engine
            // finish. Partial cancellation waits for that finish, but error
            // and pre-output terminals can still precede it, so the detached
            // task's defer cannot own that add.
            // Captures ONLY the process-lifetime stats sink — never `self`,
            // the profile, or `inflightProfiles` — so the counter lands even
            // when `finishInflightRequest` already dropped the map entry.
            f.onTokensAfterCancel = { tokens in
                statsForProfileHook.addTokensAfterCancel(UInt64(max(0, tokens)))
            }
        }
        inflightProfiles[requestId] = profile
        logger.info("Processing inference request: \(requestId)")

        // Cache receipt ownership begins before any admission/decrypt/load work.
        // A valid nonce must settle exactly once even when the request never
        // reaches EngineV2Bridge.submitTokenized.
        let frameCache = RemotePrefixCacheContext(
            cacheScope: authenticatedCacheScope,
            cacheReceiptNonce: cacheReceiptNonce,
            repeatedPrefixTokens: cacheRepeatedPrefixTokens,
            firstSightTokens: cacheFirstSightTokens)
        var receiptCallbacks: PrefixCacheReceiptEmitter.Callbacks = (nil, nil)
        // A blind request's cache plan is the signed scope alone: no receipt
        // is bound to a nonce from its clear frame.
        if prefixCacheProtocol != 2 && blind == nil {
            receiptCallbacks = PrefixCacheReceiptEmitter.callbacks(
                requestID: requestId,
                nonce: frameCache.receiptNonce,
                send: send)
        }
        let lookupReceiptFinalizer = PrefixCacheLookupReceiptFinalizer(
            callback: receiptCallbacks.lookup)
        // Each refusal before the inference task logs its fixed reason publicly,
        // so `darkbloom logs` accounts for it, and sends it on its frame.
        func reject(_ failure: InferenceFailure, refusal: InferenceRefusalReason) {
            var failure = failure
            failure.refusal = refusal
            InferenceFailureLogger(logger: logger).record(requestId: requestId, failure: failure)
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(requestId: requestId, failure: failure, profile: profile),
                fallbackFailure: .policy,
                send: send)
        }
        func rejectInvalidRequest(_ refusal: InferenceRefusalReason) {
            reject(InferenceFailure(code: .invalidRequest, statusCode: 400), refusal: refusal)
        }
        // A blind request's refusals, signed by this Mac (`blindRefusalFailure`),
        // from here and from its inference task.
        let blindSigner = signer
        let blindLog = logger
        let refuseBlind: @Sendable (BlindRefusal) -> Void = { refusal in
            let failure = Self.blindRefusalFailure(refusal, requestId: requestId, signer: blindSigner)
            InferenceFailureLogger(logger: blindLog).record(requestId: requestId, failure: failure)
            blindLog.info("[\(requestId)] blind request refused: \(refusal.reason.rawValue)")
            // The reason alone: no profile beside it.
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(requestId: requestId, failure: failure, profile: nil),
                fallbackFailure: .policy,
                send: send)
        }
        // The decrypted body, held until this function's last message (the
        // settling in the `defer` below included) has gone to `send`; the
        // inference task holds its own reference.
        var heldBody: Data?
        defer { withExtendedLifetime(heldBody) {} }
        var receiptTransferredToTask = false
        // Qwen4's network ceiling: the ticket taken at admission below, released
        // synchronously on EVERY exit (here before the task, else in its defer).
        var qwen4Ticket: Qwen4NetworkPolicy.Ticket?
        defer {
            if !receiptTransferredToTask {
                qwen4Ticket?.release()
                acceptedLifecycleRequests.remove(requestId)
                coordinatorCancelledAt.removeValue(forKey: requestId)
                serviceReservation?.finishPipeline()
                lookupReceiptFinalizer.finalize(failure: .policy)
                inflightProfiles.removeValue(forKey: requestId)
            }
        }

        // A member answers only through its published pair slot (S09). The
        // slot can retire after the dispatcher let this request through, so
        // the refusal runs after the reservation and receipt owners exist:
        // the defer above releases the reservation and settles the receipt.
        // A cluster member or pair never serves a blind request.
        if blind != nil && isClusterMember {
            refuseBlind(BlindRefusal(.posture))
            return
        }
        if isClusterMember && clusterPairSlot == nil {
            lookupReceiptFinalizer.sendTerminal(
                Self.clusterMemberInferenceRefusal(requestId),
                fallbackFailure: .capacity, send: send)
            return
        }

        if rejectIfFirstContentDeadlineExpired(
            firstContentDeadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        if isShuttingDown {
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(
                    requestId: requestId,
                    failure: CapacityRejectionEnrichment.enrich(
                        InferenceFailure(code: .capacity, statusCode: 503),
                        modelId: nil,
                        published: state.publishedCapacity,
                        fallbackReason: .slotState),
                    profile: profile),
                fallbackFailure: .capacity,
                send: send)
            return
        }

        // Fast-path drain reject (skips decrypt/parse work). Re-checked
        // authoritatively at step 4. See `rejectIfDraining`.
        if rejectIfDraining(
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }
        if rejectIfPressureShedding(
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }
        // W2-56 OOM containment (default on; `DARKBLOOM_PROVIDER_OOM_CONTAINMENT=0` disables): one additive gate; the helper
        // returns false before touching state when the controller is absent.
        if rejectIfOOMContainment(
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        // Fast-path Autopilot swap reject: skip NaCl decrypt + JSON decode
        // while an Autopilot placement owns residency. Re-checked
        // authoritatively at step 4.
        if autopilotCommand != nil {
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(
                    requestId: requestId,
                    failure: CapacityRejectionEnrichment.enrich(
                        InferenceFailure(code: .capacity, statusCode: 503),
                        modelId: nil,
                        published: state.publishedCapacity,
                        fallbackReason: .slotState),
                    profile: profile),
                fallbackFailure: .capacity,
                send: send)
            return
        }

        // 1. Decrypt the request body. Both `ciphertext` and
        // `senderPublicKey` are already base64-decoded by CoordinatorClient,
        // so we hand the raw bytes straight to NodeKeyPair.decrypt.
        guard let senderKey = senderPublicKey, senderKey.count == 32 else {
            rejectInvalidRequest(.missingSenderKey)
            return
        }

        // A blind request: the client sealed the body to this Mac and the
        // coordinator relayed it unopened under the terms it signed. The
        // frame and this Mac's posture are checked before the body is opened.
        let blindFrame: VerifiedBlindFrame?
        if let blind {
            switch admitBlindFrame(blind, requestId: requestId, serviceReservationID: serviceReservationID,
                                   senderPublicKey: senderKey, ciphertext: ciphertext) {
            case .success(let verified):
                blindFrame = verified
                blindContentRefusal?.arm(verified)
            case .failure(let refusal):
                refuseBlind(refusal)
                return
            }
        } else {
            blindFrame = nil
        }
        // A blind request is served by the values the coordinator signed, an
        // absent one included, never by their clear copies in the frame.
        let servedToolSchemaMetadataProtocol: Int? = blindFrame.map { $0.signature.payload.toolSchemaMetadataProtocol }
            ?? toolSchemaMetadataProtocol
        let servedGemmaPromptContract: Int? = blindFrame.map { $0.signature.payload.gemmaPromptContract }
            ?? gemmaPromptContract
        let servedPromptWork: PromptWork? = blindFrame.map { $0.signature.payload.promptWork } ?? promptWork
        // The coordinator signs no answer_prefill: a blind request's is absent, so it never asks.
        let servedAnswerPrefill = blindFrame == nil && answerPrefill
        // Refuses the body; a blind request's refusal names `blindReason`
        // instead, signed.
        func rejectInvalidBody(_ refusal: InferenceRefusalReason, blind blindReason: BlindRefusalReason) {
            if let blindFrame {
                refuseBlind(blindFrame.refusal(blindReason))
            } else {
                rejectInvalidRequest(refusal)
            }
        }

        // A release build opens no request once another process has modified
        // this one or a debugger traces it, and stops serving.
        if let problem = ServingTripwire.check() {
            rejectInvalidBody(.undecryptableRequest, blind: .sealUnopenable)
            ServingTripwire.stopServing(problem)
        }

        // Compute the X25519 `beforenm` shared secret ONCE and reuse it for
        // both inbound decryption and outbound response chunk sealing,
        // eliminating the second Curve25519 scalar multiply per request.
        let decryptedData: Data
        let precomputedSharedKey: Data
        do {
            (decryptedData, precomputedSharedKey) = try keyPair.decryptAndPrecomputeSharedKey(
                senderPublicKey: senderKey,
                ciphertext: ciphertext
            )
        } catch {
            rejectInvalidBody(.undecryptableRequest, blind: .sealUnopenable)
            return
        }
        heldBody = decryptedData
        profile.mark(.decrypted)

        if rejectIfFirstContentDeadlineExpired(
            firstContentDeadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        // Every parse below recurses per JSON level on this task's stack.
        if JSONNestingLimit.refuses(decryptedData) {
            rejectInvalidBody(.malformedBody, blind: .bindingMissing)
            return
        }

        if servedToolSchemaMetadataProtocol != ToolSchemaNormalization.metadataProtocolVersion,
            ToolSchemaNormalization.containsReservedMetadata(in: decryptedData)
        {
            rejectInvalidBody(.reservedToolSchemaMetadata, blind: .contentUnsupported)
            return
        }

        if rejectIfFirstContentDeadlineExpired(
            firstContentDeadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        // 2. Parse the chat completion request into the upstream
        // `OpenAIChatCompletionRequest` shape. `decodeOpenAIRequest`
        // strict-decodes on the fast path and, on failure, normalises a
        // few valid-but-strictly-rejected OpenAI shapes (hosted/custom
        // tools, content-less messages, the `developer` role) before
        // retrying — surfacing the real decoder error on failure rather
        // than a masked one (#252). See ProviderLoop+InboundDecode.swift.
        // `decodeInboundChatRequest` runs that decode and also reads the
        // body extensions below, in the same parse when the tool and
        // function-call repairs leave the body unchanged.
        let inbound: InboundChatRequest
        do {
            // `JSONNestingLimit.refuses(decryptedData)` already passed above;
            // skip the duplicate full-body scan inside `decodeInboundChatRequest`.
            inbound = try Self.decodeInboundChatRequest(decryptedData, nestingAlreadyChecked: true)
        } catch {
            // Privacy: reports collect this subsystem, so never log the raw decode
            // error, which on a malformed body can carry a fragment of the (now
            // decrypted) request, i.e. user prompt content. Log only its fixed
            // reason. The requester-facing frame is likewise generic: it transits
            // the coordinator in plaintext and is logged server-side, so interpolating
            // the raw error could resurface a prompt fragment in coordinator logs
            // (defense-in-depth for the "coordinator never sees plaintext" invariant).
            rejectInvalidBody(InferenceRefusalReason(chatDecodeFailure: error), blind: .bindingMissing)
            return
        }
        let chatRequest = inbound.request
        // A blind body is held to its signed terms; a body sealed as one is
        // served only as one.
        let blindTerms: BlindServingTerms?
        if let blindFrame {
            switch checkBlindBody(inbound, frame: blindFrame) {
            case .success(let terms): blindTerms = terms
            case .failure(let refusal):
                refuseBlind(refusal)
                return
            }
        } else {
            guard inbound.extensions.blindBinding == .absent else {
                rejectInvalidRequest(.sealedForBlindRequest)
                return
            }
            blindTerms = nil
        }
        // The coordinator's plan. It selects the template controls below; the
        // cache context the request is served with is settled once the slot's
        // model type is known (`ToolCallHistoryNullCache`). A blind request's
        // scope is the signed account scope, narrowed by the client's salt;
        // sealed prefix-cache metadata cannot change that scope.
        let plannedCache = blindFrame.map {
            RemotePrefixCacheContext(
                cacheScope: BlindBodyCheck.cacheScope(
                    signed: $0.signature.payload.cacheScope, salt: blindTerms?.cacheSalt),
                cacheReceiptNonce: nil, repeatedPrefixTokens: nil)
        } ?? frameCache.applying(sealed: inbound.extensions.sealedPrefixCache)
        // Honor the sealed cache policy on every request. The frame hint can
        // only narrow that policy.
        let cachePolicy = inbound.extensions.cachePolicy.narrowed(by: frameCachePolicy)
        RequestCachePolicyCounters.shared.recordRequest(cachePolicy)
        profile.mark(.parsed)

        // A member serves only its pair's model, and only while that slot is
        // live. Refuse anything else here, before any local admission sample.
        if isClusterMember && !clusterPairSlotServes(chatRequest.model) {
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(requestId: requestId,
                    failure: InferenceFailure(code: .modelUnavailable, statusCode: 503), profile: profile),
                fallbackFailure: .capacity, send: send)
            return
        }

        // Request resume v1 (`ProviderLoop+RequestResume.swift`): a body with
        // a resume id may take the output of the request held under it. Only
        // its SHA-256 is kept, never a second copy of the body. Pair and
        // cluster requests are never resumed.
        let resumeIdentity: RequestResume.Identity? = isClusterMember || blind != nil || wireV2Response != nil || responsePadding != nil || !RequestResume.enabled || coordinatorSignature == .unsigned ? nil : inbound.extensions.resumeID.map {
            RequestResume.Identity(
                resumeID: $0, body: decryptedData, sessionKey: senderKey,
                outer: .init(
                    model: chatRequest.model, cacheScope: authenticatedCacheScope,
                    prefixCacheProtocol: prefixCacheProtocol, cacheReceiptBoundaryMode: cacheReceiptBoundaryMode,
                    cacheRepeatedPrefixTokens: cacheRepeatedPrefixTokens,
                    toolSchemaMetadataProtocol: toolSchemaMetadataProtocol,
                    gemmaPromptContract: gemmaPromptContract))
        }
        if let resumeIdentity, attachHeldRequest(
            requestId: requestId, candidate: resumeIdentity, cacheReceiptNonce: frameCache.receiptNonce,
            signature: coordinatorSignature, send: send)
        {
            // The held generation answers it; this frame's reservation and
            // bookkeeping end here (the defer above).
            return
        }

        // A content part type no engine serves is refused before acceptance,
        // as the shared request preparation refuses it on the local API
        // (`OpenAIRequestValidationError.unsupportedContentPart`), on one Mac
        // and on a pair alike: never answered from the text that is left.
        if chatRequest.unsupportedContentPartType != nil {
            rejectInvalidRequest(.invalidMessages)
            return
        }

        // A stop string longer than the sealed usage carries is refused before
        // acceptance: one that ended the response could not be named in it.
        if let stops = chatRequest.stop,
            stops.contains(where: { $0.utf8.count > SealedTerminalFields.maxStopSequenceBytes })
        {
            rejectInvalidRequest(.invalidRequestField)
            return
        }

        // A temperature outside [0, 2] or a json_schema that is not a JSON
        // Schema is refused before acceptance (F26). The coordinator refuses
        // an empty conversation itself.
        if let refusal = RequestValidation.refusal(for: chatRequest, requiresMessages: false) {
            rejectInvalidRequest(refusal)
            return
        }

        // Reject unknown/non-native audio before acceptance or cold loading.
        // Only provider-owned architecture metadata selects MiMo dispatch;
        // actual loaded slot/profile validation remains mandatory below.
        // This handler still owns lookup and service-reservation settlement.
        do {
            try MediaIngest.rejectUnsupportedAudio(chatRequest,
                modelType: localModelTypeForAudioAdmission(chatRequest.model))
        } catch {
            reject(Self.sanitizedInferenceFailure(from: error, phase: .request,
                qwen4MoE: ExceedsNodeReason.applies(toModelType: localModelTypeForAudioAdmission(chatRequest.model))),
                refusal: .unsupportedAudio)
            return
        }

        if rejectIfFirstContentDeadlineExpired(
            firstContentDeadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        // Recover the one out-of-band template-control value once from the
        // authenticated plaintext body. The same value is used by text,
        // vision, and both prompt-token recount paths. A request planned for
        // the coordinator's prompt cache renders the prompt of its plan, in
        // the Gemma 4 prompt contract the coordinator planned and counted it with.
        // The frame's answer-at-once hint reaches the controls only here.
        let templateControls = inbound.extensions.templateControls.servingCoordinatorRequest(
            planned: plannedCache.scope != nil || plannedCache.receiptNonce != nil,
            gemmaPromptContract: servedGemmaPromptContract, counted: servedPromptWork?.source == "exact_contract", answerPrefill: servedAnswerPrefill)
        // OpenAI `logprobs` / `top_logprobs` (also absent from the upstream
        // request shape). Non-nil only when the request asked for logprobs;
        // honored by the EngineV2 path (see EngineV2Logprobs.swift).
        let logprobsSpec = inbound.extensions.logprobsSpec
        // OpenAI `logit_bias` / `seed` (also absent from the upstream request
        // shape). Overlaid onto the EngineV2 translation.
        let samplingOverrides = inbound.extensions.samplingOverrides

        if rejectIfFirstContentDeadlineExpired(
            firstContentDeadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        // 3. Fast pre-accept admission check. The coordinator accepts fast and
        // then waits for the first chunk with the full inference timeout, so we
        // must REJECT (status 503) any request we are *certain* we cannot serve
        // — letting the coordinator reroute — rather than accept-then-fail,
        // which it counts as a provider fault (reputation penalty). This mirrors
        // the real load-failure conditions WITHOUT loading anything and is
        // deliberately conservative: when in doubt it admits and lets the
        // post-accept load path below make the final call.
        let modelId = chatRequest.model
        // This metadata is provider-authored, never a caller model_type/name
        // heuristic. Revalidate against the actual acquired slot below.
        let advertisedType = modelSlots[modelId]?.modelType ?? advertisedModels[modelId]?.modelType
        if let refusal = InboundChatRequest.inklingPropertyRefusal(
            body: decryptedData, request: chatRequest, modelType: advertisedType)
            ?? ProviderPromptContractPipeline.nativeControlsRefusal(templateControls, modelType: advertisedType)
        {
            rejectInvalidRequest(refusal)
            return
        }
        // Refuse blind v1 requests up front before acceptance or cold loading
        // when the model, slot, or resolved parser can emit reasoning.
        if let blindFrame {
            let knownModelType = modelSlots[modelId]?.modelType ?? advertisedModels[modelId]?.modelType
            let knownSuperOwner = modelSlots[modelId]?.modelContainer.nemotronSuper != nil
                || (modelSlots[modelId] == nil && knownModelType == NemotronSuperRequestPlan.modelType)
            if Self.blindReasoningUnsupported(
                modelID: modelId, modelType: knownModelType, superOwner: knownSuperOwner,
                reasoningParser: chatRequest.reasoningParser, decryptedBody: decryptedData
            ) {
                refuseBlind(blindFrame.refusal(.contentUnsupported))
                return
            }
        }
        if rejectIfDrainingForMTP(modelId: modelId, requestId: requestId, send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer) { return }
        // A model Autopilot keeps off this Mac (`ProviderLoop+AutopilotExclusions`) is not loaded for a
        // network request while its exclusion lasts: refused before acceptance as busy, so the coordinator
        // tries another Mac. A resident copy still serves; local use never reaches here.
        if modelSlots[modelId] == nil, autopilotExcludes(modelId) {
            logger.warning("[\(requestId)] Pre-accept reject: Autopilot keeps this model off this Mac for now")
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(
                    requestId: requestId,
                    failure: CapacityRejectionEnrichment.enrich(
                        InferenceFailure(code: .capacity, statusCode: 503, errorReason: .capacityBusy), modelId: modelId,
                        published: state.publishedCapacity, fallbackReason: .slotState),
                    profile: profile),
                fallbackFailure: .capacity, send: send)
            return
        }
        // Qwen4-35B-A3B on the network (`Qwen4NetworkPolicy`), by the provider-authored model type:
        // a Mac that does not qualify refuses it; past the ceiling, the request is refused at this
        // Mac's coordinator edge, before any load or forwarding. Local use never reaches here.
        if Qwen4NetworkPolicy.governs(modelType: modelSlots[modelId]?.modelType ?? advertisedModels[modelId]?.modelType) {
            guard Qwen4NetworkPolicy.qualifiesHere, let ceiling = Qwen4NetworkPolicy.ceilingHere else {
                logger.warning("[\(requestId)] Pre-accept reject: Qwen4 is not served to the network on this Mac")
                lookupReceiptFinalizer.sendTerminal(
                    .inferenceError(
                        requestId: requestId,
                        failure: CapacityRejectionEnrichment.enrich(
                            InferenceFailure(code: .capacity, statusCode: 503), modelId: modelId,
                            published: state.publishedCapacity, fallbackReason: .capability),
                        profile: profile),
                    fallbackFailure: .capacity, send: send)
                return
            }
            if ceiling.counterOn {
                guard let ticket = Qwen4NetworkPolicy.edgeHere.tryAcquire(model: modelId, limit: ceiling.limit) else {
                    logger.warning("[\(requestId)] Pre-accept reject: Qwen4 network ceiling reached")
                    lookupReceiptFinalizer.sendTerminal(
                        .inferenceError(
                            requestId: requestId,
                            failure: CapacityRejectionEnrichment.enrich(
                                InferenceFailure(code: .capacity, statusCode: 503), modelId: modelId,
                                published: state.publishedCapacity, fallbackReason: .slotState),
                            profile: profile),
                        fallbackFailure: .capacity, send: send)
                    return
                }
                qwen4Ticket = ticket
            }
        }
        // Warm/cold classification for the TTFT tracker, captured BEFORE the
        // load step: a cold sample includes model-load latency and must never
        // calibrate warm quotes.
        let modelWasResidentAtDispatch = modelSlots[modelId] != nil
        // A cold model is sized only after released loads of other models
        // have taken their capacity, and a rejection while a released load of
        // the same model runs is checked again after it
        // (`ProviderLoop+WorkFIFO.swift`).
        if !modelWasResidentAtDispatch { await awaitReleasedLoads(otherThan: modelId) }
        var fastAdmissionRejected = await fastAdmissionReject(modelId: modelId)
        if fastAdmissionRejected, await awaitReleasedLoads(of: modelId) {
            fastAdmissionRejected = await fastAdmissionReject(modelId: modelId)
        }
        profile.mark(.admission)
        if rejectIfFirstContentDeadlineExpired(
            firstContentDeadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }
        if fastAdmissionRejected {
            // modelId comes from decrypted request JSON. Never reflect it into
            // persistent diagnostics, even though normal callers use catalog IDs.
            logger.warning("[\(requestId)] Pre-accept reject: insufficient capacity to load requested model")
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(
                    requestId: requestId,
                    failure: CapacityRejectionEnrichment.enrich(
                        InferenceFailure(code: .capacity, statusCode: 503),
                        modelId: modelId,
                        published: state.publishedCapacity,
                        fallbackReason: isRefusedByRetirement(modelId) ? .slotState : .memoryCap),
                    profile: profile),
                fallbackFailure: .capacity,
                send: send)
            return
        }

        // 4. Authoritative drain re-check. `await fastAdmissionReject` above is a
        // suspension point, so draining could have begun (and the drain snapshot
        // taken) while this request was parked — letting it slip past the early
        // gate. There is NO `await` between this check and the `requestToModel`
        // registration below, so on the actor it is atomic: either we reject now,
        // or the request is counted in `hasInflightWork` before any drain
        // snapshot can miss it.
        if rejectIfDraining(
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }
        if rejectIfPressureShedding(
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }
        // W2-56 OOM containment (default on; `DARKBLOOM_PROVIDER_OOM_CONTAINMENT=0` disables): one additive gate; the helper
        // returns false before touching state when the controller is absent.
        if rejectIfOOMContainment(
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        if rejectIfFirstContentDeadlineExpired(
            firstContentDeadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        // Authoritative model drain re-check: no suspension before acceptance
        // and requestToModel registration, so the drain sees every old owner.
        if rejectIfDrainingForMTP(modelId: modelId, requestId: requestId, send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer) { return }
        // A model a regrow is unloading takes no new request: still no
        // suspension before the requestToModel registration below.
        if rejectIfRegrowUnloading(modelId: modelId, requestId: requestId, send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer) { return }

        // Authoritative autopilot check after all admission suspensions and
        // before request ownership is registered. Managed network work may use
        // warm models only; owner-local work retains its own load path.
        if !autopilotServesModel(modelId) || autopilotCommand != nil || (autopilotManagesResidency && modelSlots[modelId] == nil) {
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(requestId: requestId,
                    failure: InferenceFailure(code: .capacity, statusCode: 503), profile: profile),
                fallbackFailure: .capacity, send: send)
            return
        }

        // 5. Send inference_accepted
        acceptedLifecycleRequests.insert(requestId)
        send.send(.inferenceAccepted(requestId: requestId))
        profile.mark(.acceptedSent)

        // 6. Mark the request before loading so concurrent preloads cannot
        // evict the model this accepted request is waiting for.
        // `ProviderLoop.serve()` already holds process-lifetime
        // `ProcessInfo.beginActivity(.idleSystemSleepDisabled)` +
        // `networkAssertion`, so avoid a synchronous per-request
        // `IOPMAssertionCreateWithName` Mach IPC on the TTFT critical path.
        requestToModel[requestId] = modelId
        powerAssertion.acquireCoveredByProcessActivity()
        syncWarmModelState()
        let token = cancellationRegistry.register(requestId: requestId)
        if let afterTokenRegistered = afterTokenRegisteredForTesting { await afterTokenRegistered(requestId) }
        // Me first: a request that gave way to the owner (`giveWayToOwner`)
        // ends with this one terminal, before or after its stream started.
        let sendGaveWayRefusal: @Sendable (SendHandle) -> Void = { [state] send in
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(
                    requestId: requestId,
                    failure: Self.drainRefusal(modelId: modelId, published: state.publishedCapacity),
                    profile: profile),
                fallbackFailure: .capacity,
                send: send)
        }
        guard requestToModel[requestId] == modelId else {
            cancellationRegistry.finish(requestId: requestId)
            logger.info("[\(requestId)] Request cancelled during admission")
            if token.gaveWay { sendGaveWayRefusal(send) }
            return
        }
        if await rejectAcceptedRequestIfFirstContentDeadlineExpired(
            firstContentDeadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        // 6. Ensure model is loaded. The fast check above only rules out
        // certain failures; this stays authoritative for races (e.g. another
        // request consuming the last slot or free memory between accept and
        // load). Map the failure to a status code so capacity errors reroute
        // (503) and missing models 404 instead of always counting as a fault.
        // Profiler: these two reads are, with no `await` in between, exactly
        // the first checks `ensureModelLoaded` performs — the warm return
        // (resident slot) and the park behind another request's in-flight
        // load — so the flags are read here without changing its signature.
        let loadWasWarm = modelSlots[modelId] != nil
        let loadParked = !loadWasWarm && modelsLoading.contains(modelId)
        profile.update { f, now in
            f.mark(.loadWaitStart, offsetUs: now)
            f.set(.loadCold, !loadWasWarm)
            f.set(.loadParked, loadParked)
        }
        // Accepted and registered: later events need not queue behind a cold
        // load or another load's wait. Native MiMo keeps serial admission.
        if !loadWasWarm, advertisedModels[modelId]?.modelType != "mimo_v2" {
            releaseWorkFIFO(workFIFOGate, requestId: requestId, modelId: modelId)
        }
        do {
            try await ensureModelLoaded(modelId: modelId)
        } catch {
            // Captured BEFORE the awaits below: a retirement completing
            // during them clears its tombstone, and the reject would then
            // be misfiled as memory_cap instead of slot_state.
            let rejectedByRetirement = isRefusedByRetirement(modelId)
            profile.mark(.loadWaitEnd)
            await finishAcceptedRequestWithoutTask(requestId: requestId)
            logger.error("[\(requestId)] model load failed")
            GLM5NextWiredLimitNotice.report(error, modelID: modelId)
            let failure = CapacityRejectionEnrichment.enrich(
                Self.loadInferenceFailure(for: error),
                modelId: modelId,
                published: state.publishedCapacity,
                fallbackReason: rejectedByRetirement ? .slotState : .memoryCap)
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(
                    requestId: requestId,
                    failure: failure,
                    profile: profile),
                fallbackFailure: failure.code == .capacity ? .capacity : .policy,
                send: send)
            return
        }
        profile.mark(.loadWaitEnd)

        // Model loading mutates slot/Metal state and is not safely cancellable.
        // Reject immediately after the authoritative load returns.
        if await rejectAcceptedRequestIfFirstContentDeadlineExpired(
            firstContentDeadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        guard requestToModel[requestId] == modelId else {
            cancellationRegistry.finish(requestId: requestId)
            logger.info("[\(requestId)] Request cancelled during model load")
            if token.gaveWay { sendGaveWayRefusal(send) }
            return
        }

        guard let slot = modelSlots[modelId] else {
            await finishAcceptedRequestWithoutTask(requestId: requestId)
            logger.error("[\(requestId)] requested model disappeared after load")
            lookupReceiptFinalizer.sendTerminal(
                .inferenceError(
                    requestId: requestId,
                    failure: InferenceFailure(code: .modelUnavailable, statusCode: 503),
                    profile: profile),
                fallbackFailure: .policy,
                send: send)
            return
        }

        modelSlots[modelId]?.lastInferenceAt = .now
        syncWarmModelState()

        // 7. Capture values for the spawned task
        let sharedKey: Data = precomputedSharedKey
        let kp = self.keyPair
        let providerStats = self.stats
        let registry = self.cancellationRegistry
        let signingIdentity = self.signer
        let log = self.logger
        // TTFT tracking inputs (routing v2): the tracker feeds capacity-quote
        // quantiles from completed real requests. `receivedAt` was anchored by
        // the CoordinatorClient's receive callback, so the recorded duration
        // is genuinely dispatch-received → first content token, end to end.
        // Batch occupancy comes from the latest capacity rebuild — a cheap
        // lock read that intentionally avoids an engine-actor hop; it can lag
        // one rebuild behind the engine's row count, which shifts a sample by
        // at most one batch bucket.
        let ttftTracker = state.ttftTracker
        let dispatchReceivedAt = receivedAt
        let activeRequestsAtDispatch = Int(
            state.backendCapacity?.slots.first { $0.model == modelId }?.numRunning ?? 0)
        let tokenizer = slot.tokenizer
        // Read modelType from the loaded SLOT, not advertisedModels: the latter
        // goes nil in the hard-swap drop window while the slot is still resident,
        // which would silently fall the reasoning parser back to qwen3 and leak
        // <think> tokens for a Gemma build. The slot carries the type captured at
        // load, so it is correct for startup, prefetched, AND dropped-resident.
        let modelType = slot.modelType
        // Only a newly identified Inkling slot needs the raw declaration check here.
        let propertyRefusal = modelType == advertisedType ? nil : InboundChatRequest.inklingPropertyRefusal(
            body: decryptedData, request: chatRequest, modelType: modelType)
        if let refusal = propertyRefusal
            ?? ProviderPromptContractPipeline.nativeControlsRefusal(templateControls, modelType: modelType)
        {
            await finishAcceptedRequestWithoutTask(requestId: requestId)
            rejectInvalidRequest(refusal)
            return
        }
        let compatiblePlan = templateControls.compatiblePlan(plannedCache, for: chatRequest, modelType: modelType,
            maxCompletionTokens: inbound.extensions.maxCompletionTokens)
        let (historyNullContext, historyNullServedCold) = ToolCallHistoryNullCache.servingContext(
            compatiblePlan, for: chatRequest, modelType: modelType,
            managedSuper: slot.modelContainer.nemotronSuper != nil)
        if historyNullServedCold {
            stats.incrementPromptCacheSkippedToolCallNull()
            logger.info(.promptCacheSkippedToolCallNull)
        }
        let (unionTypeContext, unionTypeServedCold) = GemmaToolUnionTypeCache.servingContext(
            historyNullContext, for: chatRequest, modelType: modelType,
            declared: templateControls.declaredTools)
        if unionTypeServedCold {
            stats.incrementPromptCacheSkippedToolUnionType()
            logger.info(.promptCacheSkippedToolUnionType)
        }
        let (rawToolSchemaContext, rawToolSchemaServedCold) = GPTOSSToolSchemaCache.servingContext(
            unionTypeContext, for: chatRequest, declared: templateControls.declaredTools, modelType: modelType)
        if rawToolSchemaServedCold {
            stats.incrementPromptCacheSkippedToolRawSchema()
            logger.info(.promptCacheSkippedToolRawSchema)
        }
        // A blind request's scope is sealed when the client's sealed salt
        // narrows it; any other request's when the sealed copy set it.
        let (remoteCache, unsealedScopeServedCold) = SealedCacheScopeRequirement.servingContext(
            rawToolSchemaContext,
            scopeSealed: blindFrame == nil
                ? frameCache.takesScope(from: inbound.extensions.sealedPrefixCache)
                : blindTerms?.cacheSalt != nil)
        if unsealedScopeServedCold {
            stats.incrementPromptCacheSkippedUnsealedScope()
            logger.info(.promptCacheSkippedUnsealedScope)
        }
        // Cache identity is coordinator-authored: the sealed copy bound to this
        // attempt's receipt nonce, else (in local and test builds only) the
        // frame's scope. Never trust caller-controlled prompt_cache_key/user
        // for remote cache partitioning. Without a scope, requests still
        // serve, but with caching disabled.
        let cacheScope = remoteCache.scope ?? ""
        // `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES` (off by default): a
        // fleet-novel prompt that declares tools or continues a conversation
        // still writes its complete checkpoints, so its next turn can restore
        // them (`FollowUpCheckpointAdmission`).
        let donationDemand = remoteCache.gatedDonationDemand(
            expectsFollowUp: FollowUpCheckpointAdmission.expectsFollowUp(chatRequest))
        let slotContainer = slot.container
        let slotDiffusionContainer = slot.modelContainer.diffusion
        let slotIsVLM = slot.isVLM
        // ONE ENGINE (v0.7.5): the slot's v2 bridge serves every request;
        // the scheduler-free vision gate covers media decode and generation
        // memory reservations.
        let slotEngineV2 = slot.engineV2
        // A carried prompt token array serves only when the switch is on, the
        // request is not blind, the loaded model's prompt contract is the one
        // that produced it (the sidecar plan's contract), and any signed
        // prompt-work contract agrees. Otherwise the provider tokenizes locally.
        let servedPromptTokenCarry: SealedPromptTokenCarry? = {
            guard PromptTokenCarryPolicy.enabledInProcess, blindFrame == nil,
                let carry = inbound.extensions.promptTokenCarry,
                let identity = slotEngineV2.promptWorkIdentity,
                carry.matchesPromptContractID(identity.promptContractID),
                servedPromptWork?.promptContractID == nil
                    || servedPromptWork?.promptContractID == carry.promptContractID
            else { return nil }
            return carry
        }()
        if slotEngineV2.ssdHybridCheckpointStore != nil {
            PrefixCacheReceiptEmitter.suppressLegacyCheckpointReceipts(
                protocolVersion: prefixCacheProtocol, callbacks: &receiptCallbacks,
                finalizer: lookupReceiptFinalizer)
        }
        if prefixCacheProtocol == 2,
            let nonce = remoteCache.receiptNonce,
            let callbacks = slotEngineV2.prefixCacheEvidenceCallbacks(
                requestID: requestId,
                nonce: nonce,
                send: send,
                readyBoundaryMode: cacheReceiptBoundaryMode,
                durable: cachePolicy.permitsSSDTier)
        {
            receiptCallbacks = (callbacks.lookup, callbacks.ready)
            lookupReceiptFinalizer.configureV2(
                lookup: callbacks.lookup,
                terminal: callbacks.terminal)
        }
        let slotVisionGate = slot.visionGate(kvBudget: kvBudget)
        // The managed Super owner renders, parses and validates through its
        // pinned prompt contract and output parsers, never the generic engine.
        let superOwner = slot.modelContainer.nemotronSuper
        if let blindFrame, Self.blindReasoningUnsupported(
            modelID: modelId, modelType: modelType, superOwner: superOwner != nil,
            reasoningParser: chatRequest.reasoningParser, decryptedBody: decryptedData
        ) {
            await finishAcceptedRequestWithoutTask(requestId: requestId)
            refuseBlind(blindFrame.refusal(.contentUnsupported))
            return
        }
        // Logprobs relay: a model whose entries also ride the reasoning frames
        // that carry their tokens (GLM5-Next, Nemotron Super) gets a per-request
        // channel the frames loop below splices; the scheduler (or the Super
        // owner) appends to it before the text each entry precedes. Every other
        // model's entries travel in stream order and the SDK's encoder attaches
        // them to content chunks. Withheld reasoning never reaches either: the
        // scheduler drops its entries (`WithheldReasoningLogprobsFilter`).
        let logprobsCoverReasoning = Self.logprobsCoverReasoning(
            modelType: modelType, nemotronSuper: superOwner != nil)
        let logprobsChannel: EngineV2LogprobsChannel? =
            logprobsSpec != nil && logprobsCoverReasoning ? EngineV2LogprobsChannel() : nil

        if await rejectAcceptedRequestIfFirstContentDeadlineExpired(
            firstContentDeadline,
            requestId: requestId,
            send: send,
            lookupReceiptFinalizer: lookupReceiptFinalizer)
        {
            return
        }

        // Me first: a request that gave way to the owner during the awaits
        // above never starts its stream. No await separates this check from
        // the task's registration below, so one that gives way later finds
        // the task to cancel, and the task ends with the same refusal.
        if token.gaveWay {
            cancellationRegistry.finish(requestId: requestId)
            logger.info("[\(requestId)] Request gave way to the owner before its stream started")
            sendGaveWayRefusal(send)
            return
        }

        // 8. Spawn inference task. The streaming pipeline now flows through
        // the upstream `MLXLMServer` library:
        //   - `MultiModelBatchSchedulerEngine` adapts the selected slot's
        //     EngineV2 bridge to the `MLXServerEngine` contract.
        //   - `MLXOpenAIService.streamChatCompletionFrames` formats SSE
        //     frames (matching the wire shape the coordinator already parses).
        // We encrypt each frame and forward it via `inferenceChunk` exactly
        // as before. The response hash for SE attestation is computed over
        // the assembled assistant text, extracted by parsing each emitted
        // chunk back from its JSON delta.
        let me = self
        let terminalMemory = terminalMemoryForTesting
        let clusterMemberRequest = isClusterMember
        let localUsageHistory = usageHistory
        let sessionStartedAt = startedAtEpoch
        let needsNativeMiMoLease = slot.modelContainer.clusterPair == nil
            && (modelType == "mimo_v2" || Self.nativeMiMoLoad(in: slot.modelContainer) != nil)
        let nativeLeaseProvider: (@Sendable (String, MultiModelBatchSchedulerEngine.ModelRegistryEntry) async throws -> NativeLocalConsumerLease?)?
        if needsNativeMiMoLease {
            nativeLeaseProvider = { [weak me] modelID, entry in
                guard let me else { throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelID) }
                return try await me.nativeMiMoConsumerLease(modelID: modelID, entry: entry)
            }
        } else {
            nativeLeaseProvider = nil
        }
        #if DEBUG
        let usageSealFails = usageSealFailsForTesting
        let blindUsageSigningFails = blindUsageSigningFailsForTesting
        #endif
        // A blind request's signed bounds, which every engine submission of it
        // is held to (`BlindRequestBounds`).
        let blindBounds = blindTerms.map(BlindRequestBounds.init)
        receiptTransferredToTask = true
        profile.mark(.taskSpawned)
        let taskQwen4Ticket = qwen4Ticket
        // A request with a resume id and no receipt to bind is resumable: its
        // response goes through `ResumableResponse`, which keeps it for a
        // dispatch from a surviving coordinator. The receipt of a request
        // with a nonce cannot be bound to another dispatch's nonce, so such a
        // request is cancelled at a disconnect, as every request was before.
        let resumable: ResumableResponse? = frameCache.receiptNonce != nil ? nil : resumeIdentity.flatMap {
            registerResumableRequest(requestId: requestId, identity: $0, send: send)
        }
        let taskSend = resumable?.controlHandle() ?? send
        // Detached requests do not inherit the caller's task-local guard.
        // Preserve the per-request setting across stream creation so the
        // scripted coordinator relay can exercise both delivery policies.
        let schemaGuard = ToolCallSchemaGuard.isEnabled
        let task = Task.detached {
            // Runs last: the decrypted body is released, and its zeroing
            // queued, only after this request's response (every chunk and the
            // terminal message) has gone to `send`.
            defer { withExtendedLifetime(decryptedData) {} }
            defer {
                // Every end of the request (completion, cancellation, a gone
                // client, an error, a timeout) releases its Qwen4 network ticket.
                taskQwen4Ticket?.release()
                // Stream construction awaited bridge admission before returning;
                // remaining inner tasks consume events and cannot acquire anew.
                serviceReservation?.finishPipeline()
                lookupReceiptFinalizer.finalize(failure: .policy)
                // Profiler cancel-abort latency: only meaningful when a cancel
                // was received AND this task actually aborted (both stamps
                // set). `tokens_after_cancel_total` is NOT added here — the
                // bridge fires the builder's hook at engine finish, which may
                // be after this defer.
                if let abortNs = profile.cancelSummary().abortNs {
                    providerStats.addCancelAbortNs(UInt64(abortNs))
                }
                registry.finish(requestId: requestId)
                Task {
                    await me.finishInflightRequest(requestId: requestId)
                }
            }

            /// Terminal-time posture shared by EVERY terminal this task emits
            /// (complete and error): ONE lock for the frame counters, the
            /// thermal/power/MLX posture, the optional SE-sign duration, and
            /// the `terminal_built` stamp.
            let finalizeProfile: @Sendable (Int, Int, Bool, Duration?) -> Void = {
                framesEmitted, bytesEmitted, usageRecovered, seSign in
                let thermal = ProfileThermalState(ProcessInfo.processInfo.thermalState)
                let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                let (mlxActive, mlxPeak) = terminalMemory?()
                    ?? (Int64(max(0, MLX.Memory.activeMemory)), Int64(max(0, MLX.Memory.peakMemory)))
                profile.update { f, now in
                    f.set(.framesEmitted, Int64(framesEmitted))
                    f.set(.bytesEmitted, Int64(bytesEmitted))
                    f.set(.usageRecovered, usageRecovered)
                    f.thermalState = thermal
                    f.set(.lowPowerMode, lowPower)
                    f.set(.mlxActiveBytesAtFinish, mlxActive)
                    f.set(.mlxPeakBytes, mlxPeak)
                    if let seSign {
                        f.add(.seSign, us: RequestProfileBuilder.microseconds(seSign))
                    }
                    f.mark(.terminalBuilt, offsetUs: now)
                }
            }

            let rejectExpiredDeadline: @Sendable () -> Bool = {
                guard let firstContentDeadline else { return false }
                do {
                    try firstContentDeadline.check()
                    return false
                } catch let failure as PreContentDeadlineFailure {
                    finalizeProfile(0, 0, false, nil)
                    lookupReceiptFinalizer.sendTerminal(
                        .inferenceError(
                            requestId: requestId,
                            failure: CapacityRejectionEnrichment.enrich(
                                Self.inferenceFailure(for: failure),
                                modelId: modelId,
                                published: me.state.publishedCapacity,
                                fallbackReason: .deadline),
                            profile: profile),
                        fallbackFailure: .capacity,
                        send: taskSend)
                    return true
                } catch {
                    return false
                }
            }

            /// Me first: this request gave way to the owner while it was still
            /// queued (`giveWayToOwner`), so it ends with the re-route refusal.
            let endAfterGivingWay: @Sendable (Int, Int) -> Void = { framesEmitted, bytesEmitted in
                log.info("[\(requestId)] Gave way to the owner while queued; the coordinator re-routes it")
                finalizeProfile(framesEmitted, bytesEmitted, false, nil)
                sendGaveWayRefusal(taskSend)
            }

            if rejectExpiredDeadline() { return }

            // Reuses either the wire v2 session-derived response key or the
            // single X25519 `beforenm` shared key computed during request
            // decryption above, avoiding a redundant ~150 µs Curve25519 scalar
            // multiply before per-chunk XSalsa20-Poly1305 sealing (~1-2 µs).
            let responseSharedKey = wireV2Response?.sharedKey ?? sharedKey
            // Frames are padded only for a coordinator that asked to strip
            // the padding, and never for a blind request, whose frames the
            // client opens (`ResponseFramePadding`). On wire v2 the sealer
            // uses the session's derived per-request key and nonce prefix.
            let responseSealer = ResponseFrameSealer(
                keyPair: kp, sharedKey: responseSharedKey,
                prefix: wireV2Response?.prefix ?? ResponseFrameSealer.randomPrefix(),
                digestsFrames: blindFrame != nil,
                padsFrames: blindFrame == nil && responsePadding == ResponseFramePadding.protocolVersion,
                fastPath: ProviderWireFastPath.isEnabled())
            resumable?.start(sealer: responseSealer)

            let failChunkEncryption: @Sendable () -> Bool = {
                log.error("[\(requestId)] response-chunk encryption failed")
                providerStats.incrementChunkEncryptionErrors()
                finalizeProfile(0, 0, false, nil)
                lookupReceiptFinalizer.sendTerminal(
                    .inferenceError(
                        requestId: requestId,
                        failure: InferenceFailure(
                            code: .encryptionFailure, statusCode: 502),
                        profile: profile),
                    fallbackFailure: .policy,
                    send: taskSend)
                return false
            }

            /// Encrypts and emits an SSE frame string. Returns `false` if
            /// encryption failed — callers must abort the inference task
            /// immediately.  Uses the precomputed DH shared key so each
            /// call is ~1-2 us (symmetric-only), not ~150 us. Pass
            /// `flushImmediately: true` for a request's first content frame so
            /// Token-1 leaves immediately even under concurrent decode bursts.
            let emitSSE: @Sendable (String, Bool) -> Bool = { sseData, flushImmediately in
                // A resumable request's chunk goes through its response path,
                // which seals it to the dispatch now bound and keeps it for a
                // later one. `dropped`: nothing will take this output, so the
                // generation stops.
                if let resumable {
                    switch resumable.emit(sseData) {
                    case .sent: return true
                    case .dropped: return false
                    case .sealFailed: return failChunkEncryption()
                    }
                }
                if wireV2Response != nil {
                    let raw: Data
                    do {
                        raw = try responseSealer.sealFrameRaw(sseData.utf8)
                    } catch {
                        log.error("[\(requestId)] response-chunk encryption failed")
                        providerStats.incrementChunkEncryptionErrors()
                        finalizeProfile(0, 0, false, nil)
                        lookupReceiptFinalizer.sendTerminal(
                            .inferenceError(
                                requestId: requestId,
                                failure: InferenceFailure(
                                    code: .encryptionFailure, statusCode: 502),
                                profile: profile),
                            fallbackFailure: .policy,
                            send: send)
                        return false
                    }
                    send.sendChunk(.inferenceChunkRaw(
                        requestId: requestId,
                        ciphertext: raw,
                        publicKeyBase64: kp.publicKeyBase64
                    ), flushImmediately: flushImmediately)
                    return true
                }
                let encryptedPayload: EncryptedPayload
                do {
                    encryptedPayload = try responseSealer.sealFrame(sseData.utf8)
                } catch {
                    return failChunkEncryption()
                }

                // Direct send: bypass the OutboundRouter → AsyncStream →
                // for-await control path (whose cooperative-pool consumer is
                // starved ~30-40 ms per turn by CPU-bound MLX decode) and write
                // the chunk straight to the live NWConnection off a dedicated
                // serial queue. Ordering vs the terminal inference_complete is
                // preserved by SendHandle.send's flush barrier. Falls back to the
                // control path automatically if no direct sender is wired.
                send.sendChunk(.inferenceChunk(
                    requestId: requestId,
                    data: "",
                    encryptedData: encryptedPayload
                ), flushImmediately: flushImmediately)
                return true
            }

            // Per-request v2 usage-detail signal (matched + saved prefix tokens):
            // written by the bridge pump at the engine terminal, read below
            // when the trailing usage chunk arrives so cached_tokens can be
            // spliced into it. Every slot serves through v2 (v0.7.5), so
            // the signal always exists.
            // Best-effort detached delivery: callbacks never hold a cache lock
            // or delay inference terminal messages.
            let v2UsageSignal = EngineV2RequestUsageSignal(
                onLookupResolved: lookupReceiptFinalizer.resolve,
                onCacheReady: receiptCallbacks.ready)

            // Build a single-model engine view bound to the scheduler we
            // already resolved. This keeps the engine constructor's
            // "model not loaded" path unreachable on this code path while
            // still going through the upstream library for SSE encoding.
            let providerEngine: any MLXServerEngine
            if let superOwner {
                // Text prefix reuse is partitioned by the authenticated scope
                // and off without one. Its outcome reaches this request's
                // signal, hence its receipts and cache usage, and the repeat
                // hint gates a durable checkpoint write, as on the generic
                // engine. Schema metadata passed the protocol check above, so
                // it is trusted as on the generic engine. Logprobs leave on
                // the same channel the frames loop splices.
                providerEngine = superOwner.chatEngine(body: decryptedData,
                    hasMedia: MediaIngest.hasMedia(chatRequest), cacheScope: remoteCache.scope,
                    trustsSchemaMetadata: true, logprobs: logprobsChannel, usageSignal: v2UsageSignal,
                    donationDemand: donationDemand, cachePolicy: cachePolicy,
                    firstContentDeadline: firstContentDeadline, cancelCause: { token.endCause })
            } else {
                providerEngine = MultiModelBatchSchedulerEngine(
                registryProvider: { @Sendable in
                    [chatRequest.model: .init(
                        tokenizer: tokenizer, modelType: modelType,
                        container: slotContainer, diffusionContainer: slotDiffusionContainer, isVLM: slotIsVLM,
                        engineV2Bridge: slotEngineV2,
                        visionGate: slotVisionGate)]
                },
                ensureLoaded: { _ in },
                reserveModel: { _ in },
                releaseModel: { _ in },
                defaultMaxTokens: Self.schedulerDefaultMaxTokens,
                templateControls: templateControls,
                cacheScope: cacheScope,
                visionCacheScope: remoteCache.cacheEnabled && cachePolicy == .default && !cacheScope.isEmpty
                    && VisionFeatureCache.isEligible(scope: authenticatedVisionCacheScope)
                    ? authenticatedVisionCacheScope.map { "\(cacheScope.utf8.count):\(cacheScope)\($0)" } : nil,
                cacheEnabled: remoteCache.cacheEnabled,
                donationDemand: donationDemand,
                cachePolicy: cachePolicy,
                engineV2Logprobs: logprobsSpec.map {
                    EngineV2LogprobsPlumbing(topLogprobs: $0.topLogprobs, relay: logprobsChannel)
                },
                engineV2Sampling: samplingOverrides,
                engineV2Usage: v2UsageSignal,
                firstContentDeadline: firstContentDeadline,
                profile: profile,
                serviceReservationID: serviceReservationID,
                serviceReservation: serviceReservation,
                nativeConsumerLeaseProvider: nativeLeaseProvider,
                promptWork: servedPromptWork,
                promptTokenCarry: servedPromptTokenCarry
            )
            }

            // Force-stream so we get SSE frames even if the original request
            // had `stream: false`. The coordinator always uses streaming
            // chunks on the wire today; non-streaming consumers reassemble
            // on their end.
            //
            // Also force `streamOptions.includeUsage = true`. Without it,
            // upstream's `MLXOpenAIService.streamChatCompletionFrames` will
            // not emit the trailing usage chunk (see
            // `libs/mlx-swift-lm/Libraries/MLXLMServer/Runtime/MLXOpenAIService.swift`
            // line 88: `let includeUsage = request.streamOptions?.includeUsage == true`).
            // Missing usage means `parseStreamChunk` never extracts
            // `promptTokens`/`completionTokens`, and the coordinator bills
            // $0 for the request. This is the C1 fix.
            var streamingRequest = chatRequest
            streamingRequest.stream = true
            if let blindTerms { streamingRequest.maxTokens = blindTerms.maxTokens }
            var forcedStreamOptions = streamingRequest.streamOptions
                ?? OpenAIStreamOptions()
            forcedStreamOptions.includeUsage = true
            streamingRequest.streamOptions = forcedStreamOptions

            // Auto-select reasoning parser based on model type if the
            // consumer didn't specify one. This ensures model-specific
            // reasoning tokens (Harmony channels, Gemma4 channels,
            // Qwen3/DeepSeek <think> tags) are parsed into
            // reasoning_content rather than leaking as raw content.
            // Super's owner already splits its reference reasoning channel.
            if streamingRequest.reasoningParser == nil, superOwner == nil {
                streamingRequest.reasoningParser = Self.inferReasoningParser(for: modelType)
            }
            let floorRequest = streamingRequest
            let promptFloor: @Sendable () -> Int = {
                if let superOwner {
                    return superOwner.promptTokenCount(body: decryptedData, trustsSchemaMetadata: true)
                }
                return Self.promptTokenFloor(request: floorRequest, tokenizer: tokenizer,
                                             modelType: modelType, templateControls: templateControls)
            }

            let service = MLXOpenAIService(engine: providerEngine)
            // Only the original client stream commits deltas before validation.
            let reportFormatMiss: (@Sendable (ResponseFormatFailureRule) -> Void)?
            if chatRequest.stream == true {
                reportFormatMiss = { rule in
                    switch rule {
                    case .syntax: log.notice(.formatMissSyntax)
                    case .fence: log.notice(.formatMissFence)
                    case .type: log.notice(.formatMissType)
                    case .required: log.notice(.formatMissRequired)
                    case .length: log.notice(.formatMissLength)
                    case .enum: log.notice(.formatMissEnum)
                    case .other: log.notice(.formatMissOther)
                    }
                }
            } else {
                reportFormatMiss = nil
            }
            let frames: AsyncThrowingStream<String, Error>
            do {
                if rejectExpiredDeadline() { return }
                // Me first: the engine records the coordinator id, so a waiting
                // owner's request can tell whether the engine has admitted this
                // one (`giveWayToOwner`).
                frames = try await MeFirstDarkbloomRequest.$id.withValue(requestId) {
                    try await InklingWithheldReasoningHeartbeat.$enabled.withValue(true) {
                        try await BlindRequestBounds.$current.withValue(blindBounds) {
                            try await ToolCallSchemaGuard.$enabled.withValue(schemaGuard) {
                                try await service.streamChatCompletionFrames(
                                    request: streamingRequest, frameGenerationErrors: false,
                                    onCommittedFormatFailure: reportFormatMiss)
                            }
                        }
                    }
                }
                if rejectExpiredDeadline() { return }
            } catch {
                // A blind prompt over its signed bound is refused before generation.
                if let blindFrame, blindBounds?.promptBoundExceeded == true {
                    finalizeProfile(0, 0, false, nil)
                    refuseBlind(blindFrame.refusal(.promptBoundExceeded))
                    return
                }
                // A cancel that lands while the stream is STARTING — the
                // consumer cancelled during prompt templating or the v0.7.5
                // vision-feature construction (`handleCancellation` cancels
                // this detached task, and the vision seam rethrows
                // CancellationError instead of falling back to legacy) — is
                // not a provider fault. Report it exactly like the
                // established "cancelled with nothing delivered" terminal
                // below (499 + "request cancelled", cancellations-before-
                // output stat), never a mapped 500 .inferenceError, which
                // would count as a provider error and trip the
                // (provider, model) 5xx routing cooldown for a client's own
                // cancel.
                if error is CancellationError || token.isCancelled {
                    if token.gaveWay {
                        endAfterGivingWay(0, 0)
                        return
                    }
                    log.info("[\(requestId)] Request cancelled while starting the stream")
                    providerStats.incrementCancellationsBeforeOutput()
                    profile.mark(.cancelAborted)
                    finalizeProfile(0, 0, false, nil)
                    lookupReceiptFinalizer.sendTerminal(
                        .inferenceError(
                            requestId: requestId,
                            failure: InferenceFailure(
                                code: .cancelled,
                                statusCode: 499,
                                // Pre-output client cancellation — tag it so the
                                // coordinator classifies this health-neutral (never
                                // a provider fault). Nothing was delivered, so no
                                // attempt usage rides along (the coordinator refunds).
                                terminalCause: .cancelled),
                            profile: profile),
                        fallbackFailure: .policy,
                        send: taskSend)
                    return
                }
                if let failure = error as? PreContentDeadlineFailure {
                    log.info("[\(requestId)] Refusing pre-content request: \(failure.rawValue)")
                    finalizeProfile(0, 0, false, nil)
                    lookupReceiptFinalizer.sendTerminal(
                        .inferenceError(
                            requestId: requestId,
                            failure: CapacityRejectionEnrichment.enrich(
                                Self.inferenceFailure(for: failure),
                                modelId: modelId,
                                published: me.state.publishedCapacity,
                                fallbackReason: .deadline),
                            profile: profile),
                        fallbackFailure: .capacity,
                        send: taskSend)
                    return
                }
                let reason = classifyInferenceErrorReason(error)
                let failure = Self.sanitizedInferenceFailure(
                    from: error,
                    phase: .streamStart,
                    errorReason: reason,
                    qwen4MoE: ExceedsNodeReason.applies(toModelType: modelType))
                InferenceFailureLogger(logger: log).record(requestId: requestId, failure: failure)
                GLM5NextWiredLimitNotice.report(error, modelID: modelId)
                // Classify HERE, where the real `Error` (and its rich
                // `String(describing:)` text) is in scope. For a Harmony
                // TemplateException `error.localizedDescription` collapses to the
                // lossy "(Jinja.TemplateException error 1.)", so the only place we
                // can tell channel-tags from null-bridge from a generic template
                // failure is at this catch (DAR-341). We send ONLY the normalized
                // reason on the wire — never the rich text, which can carry prompt
                // content (E2E privacy).
                if let reason,
                    reason == .jinjaChannelTags || reason == .jinjaNullBridge
                {
                    // Privacy-safe diagnostic: log the OFFENDING message's index +
                    // role only — never its content. `templateMessageDict()` yields
                    // the same dict shape handed to the chat template.
                    if let location = offendingHarmonyMessageLocation(
                        in: streamingRequest.messages.map { $0.templateMessageDict() }
                    ) {
                        log.error(
                            "[\(requestId)] Harmony template render failed reason=\(reason.rawValue); "
                            + "offending message index=\(location.index) role=\(location.role) "
                            + "(content omitted for privacy)"
                        )
                    } else {
                        log.error(
                            "[\(requestId)] Harmony template render failed reason=\(reason.rawValue); "
                            + "offending message not located (content omitted for privacy)"
                        )
                    }
                }
                finalizeProfile(0, 0, false, nil)
                lookupReceiptFinalizer.sendTerminal(
                    .inferenceError(
                        requestId: requestId,
                        // Enrich the capacity-shaped engine rejections (queue
                        // full, token budget, KV headroom — the live gate's
                        // fast rejects) with the published snapshot; non-
                        // capacity failures pass through unchanged. The token
                        // envelope (evaluated lazily, token_budget shape only)
                        // lets the enrichment stamp a real feasible_after_ms
                        // busy-wait forecast.
                        failure: CapacityRejectionEnrichment.enrich(
                            failure,
                            modelId: modelId,
                            published: me.state.publishedCapacity,
                            fallbackReason: .tokenBudget,
                            neededTokens: Self.admissionTokenEnvelope(
                                request: streamingRequest,
                                tokenizer: tokenizer,
                                modelType: modelType,
                                templateControls: templateControls)),
                        profile: profile),
                    fallbackFailure: failure.statusCode == 503 ? .capacity : .policy,
                    send: taskSend)
                return
            }

            await me.refreshAdmittedCapacity()
            if rejectExpiredDeadline() { return }

            // The output the response hash covers. This and the two text
            // buffers below hold the response in storage that is zeroed when
            // the request ends (`ResponseTextBuffer`).
            let hashedOutput = ResponseTextBuffer()
            // Visible output only (content, reasoning, tool names and argument
            // text): the cancelled-stream billing floor. Streamed calls add one
            // hash marker per fragment to `hashedOutput`, which would
            // otherwise inflate that floor.
            let deliveredText = ResponseTextBuffer()
            var promptTokens = 0
            var completionTokens = 0
            // Profiler frame counters (locals; written to the profile once at
            // the terminal — never a per-frame lock).
            var framesEmitted = 0
            var bytesEmitted = 0
            var usageRecovered = false
            // Defense-in-depth for the billing-zero leak: count SSE frames that
            // carried visible output. If the usage chunk is lost entirely
            // (parser drift / upstream regression), this is a conservative
            // lower-bound floor for completion tokens so a request that clearly
            // produced output never settles at 0 (which the coordinator would
            // fully refund). MLX streams ~1 token per frame, so this slightly
            // under-counts vs. true tokenization but never bills $0 for work.
            var contentFrameCount = 0
            // Record first content readiness only after clean completion.
            var firstContentElapsedMs: Double?
            var firstContentWithheldMs: Double = 0
            // Accumulated `reasoning_content` deltas (gpt-oss analysis
            // channel, Qwen3/DeepSeek <think>, Gemma4 channels). Re-tokenized
            // at completion to report an accurate `reasoning_tokens` count —
            // upstream's usage block only carries the total completion count.
            let reasoningText = ResponseTextBuffer()
            var reasoningTokens = 0
            // Reasoning the client declined to receive (`reasoning.exclude`) is
            // never framed, but it is still generated: count it with the visible
            // reasoning. A thought written with thinking turned off (Inkling 2)
            // is not recorded as reasoning, so it counts only in completion
            // tokens (`MultiModelBatchSchedulerEngine.recordWithheldReasoning`).
            func tokenCount(_ text: ResponseTextBuffer) -> Int {
                text.withText { tokenizer.inner.encode(text: $0, addSpecialTokens: false).count }
            }
            func hasGeneratedReasoning() -> Bool {
                !reasoningText.isEmpty || v2UsageSignal.hasWithheldReasoning
            }
            func generatedReasoningTokenCount() -> Int {
                // Qwen4: the thought's generated token ids, as the bridge
                // counted them (`ReasoningTokensFromIDs`, TESTAUDIT UD-1).
                if let counted = ReasoningTokensFromIDs.count(modelType: modelType, signal: v2UsageSignal) {
                    return counted
                }
                let generated = ResponseTextBuffer()
                generated.append(contentsOf: reasoningText)
                v2UsageSignal.appendWithheldReasoning(to: generated)
                return tokenCount(generated)
            }

            // A cancelled request that already streamed output settles through
            // the completion path below with real usage, not a bare 499 ($0).
            var cancelledMidStream = false
            // The last finish reason a streamed frame named (`SealedTerminalFields`).
            var streamedFinishReason: String?
            // Relay entries drained from the channel but not yet attached to
            // a frame. Entries attach to the NEXT content-bearing chunk (role
            // preambles / usage chunks are skipped), or reasoning chunk, the
            // channel exists only where `logprobsCoverReasoning`; consumers
            // accumulate `logprobs.content` across chunks, so chunk-boundary
            // alignment is not load-bearing — order and exactly-once are.
            //
            // BOUNDED (round-3 PR#499 P2): a long tool-only prefix drains the
            // capped channel here every frame without ever clearing, so this
            // buffer is re-capped after each drain with the SAME drop-oldest
            // policy as the channel (`EngineV2LogprobsChannel.capPending`); the
            // freshest window — the entries nearest the text that eventually
            // renders — is kept and the dropped count is logged (never token text).
            var pendingLogprobs: [SSETokenLogprob] = []
            var pendingLogprobsDropped = 0
            // An Inkling 2 tool request's heartbeat waits for its first call
            // or answer byte, so a call refused before then can still go to
            // another Mac; the hold ends before the first-content deadline
            // (`InklingToolHeartbeatHold`).
            let holdsToolHeartbeat = InklingToolHeartbeatHold.applies(
                to: streamingRequest, modelType: modelType)
            var heartbeatGate = InklingToolHeartbeatHold.Gate(holds: holdsToolHeartbeat)
            let streamFrames = holdsToolHeartbeat
                ? InklingToolHeartbeatHold.addingRelease(
                    to: frames,
                    at: InklingToolHeartbeatHold.releaseAt(start: .now, deadline: firstContentDeadline))
                : frames
            do {
                var sentWithheldReasoningHeartbeat = false
                for try await streamed in streamFrames {
                    // Inkling 2's one empty answer delta while it withholds its
                    // reasoning (`InklingWithheldReasoningHeartbeat`).
                    // It is output the coordinator commits to, so it claims
                    // output first (me first), as a first content frame does.
                    var frame = streamed
                    if streamed == InklingToolHeartbeatHold.releaseFrame {
                        // The hold ended: send the held heartbeat unless output
                        // already went out.
                        guard let held = heartbeatGate.release(outputSent: contentFrameCount > 0) else {
                            continue
                        }
                        guard token.claimOutput() else {
                            endAfterGivingWay(framesEmitted, bytesEmitted)
                            return
                        }
                        frame = held
                    } else if !sentWithheldReasoningHeartbeat,
                        let heartbeat = InklingWithheldReasoningHeartbeat.frame(rewriting: streamed)
                    {
                        sentWithheldReasoningHeartbeat = true
                        guard let now = heartbeatGate.heartbeat(heartbeat) else {
                            continue
                        }
                        guard token.claimOutput() else {
                            endAfterGivingWay(framesEmitted, bytesEmitted)
                            return
                        }
                        frame = now
                    }
                    // The iterator suspension is the final pre-content await.
                    // Role/usage boilerplate is not content, so keep enforcing
                    // the same absolute deadline until a real content,
                    // reasoning, or tool delta has been observed. Withheld
                    // reasoning or answer text is generated output too, though
                    // not framed (yet).
                    if contentFrameCount == 0, v2UsageSignal.firstWithheldOutputAt == nil,
                        rejectExpiredDeadline()
                    {
                        return
                    }
                    if token.isCancelled {
                        log.info("[\(requestId)] Cancelled during generation")
                        cancelledMidStream = true
                        profile.mark(.cancelAborted)
                        break  // exiting propagates the abort via onTermination
                    }
                    // Aggregate the assistant text + usage by parsing each
                    // chunk back from its JSON delta. This is the cost of
                    // routing through `streamChatCompletionFrames` instead
                    // of the raw engine event stream — but the alternative
                    // is duplicating SSE encoding logic.
                    //
                    // TB-007: hash domain = content + reasoning_content + tool_calls (canonicalized).
                    // - `content` and `reasoning_content` are concatenated
                    //   verbatim so the hash matches the engine's emitted
                    //   bytes (and what the consumer reassembles after SSE
                    //   parsing). When `reasoning_parser` is set, upstream
                    //   splits `<think>...</think>` blocks into the
                    //   `reasoning_content` delta field, so hashing only
                    //   the visible `content` would commit to a different
                    //   set of bytes than what the engine produced.
                    // - `tool_calls` are folded in via
                    //   `encodeToolCallsForHash(_:)` (P2 #2). Tool-calling
                    //   responses often carry empty `content` with the
                    //   real assistant output on `delta.tool_calls`; a
                    //   hash that ignored them would commit to (near-)
                    //   empty bytes instead of the actual output.
                    // - Reasoning withheld at the request's direction is never
                    //   framed, so the hash commits to exactly what is emitted.
                    var frameToEmit = frame
                    var isFirstContentFrame = false
                    if let parsed = Self.parseStreamChunk(frame) {
                        if let reason = parsed.finishReason { streamedFinishReason = reason }
                        var frameHadContent = false
                        if let content = parsed.contentDelta {
                            hashedOutput.append(content)
                            deliveredText.append(content)
                            // Count only NON-empty content toward the billing
                            // floor: parseStreamChunk returns a non-nil but empty
                            // contentDelta for SSE frames carrying "content":""
                            // (role/terminal deltas), which produce no visible
                            // output and must not be billed.
                            if !content.isEmpty {
                                frameHadContent = true
                            }
                        }
                        if let reasoning = parsed.reasoningDelta, !reasoning.isEmpty {
                            hashedOutput.append(reasoning)
                            deliveredText.append(reasoning)
                            frameHadContent = true
                            reasoningText.append(reasoning)
                        }
                        if let toolCalls = parsed.toolCallsDelta, !toolCalls.isEmpty {
                            hashedOutput.append(Self.encodeToolCallsForHash(toolCalls))
                            for call in toolCalls {
                                deliveredText.append(call.function?.name ?? "")
                                deliveredText.append(call.function?.arguments ?? "")
                            }
                            // A streamed call's first fragment is content: the
                            // pre-content deadline no longer applies once a
                            // call is visible, so it is never discarded late.
                            frameHadContent = true
                        }
                        if frameHadContent {
                            // First content frame (both counters flip here,
                            // so one check suffices).
                            if contentFrameCount == 0 {
                                // A blind request is served only on an engine
                                // path that held it to its bounds: anything else
                                // ends before its first output leaves.
                                if let blindFrame, let blindBounds, !blindBounds.wereApplied {
                                    log.error("[\(requestId)] blind request reached no bounded engine path")
                                    finalizeProfile(framesEmitted, bytesEmitted, false, nil)
                                    refuseBlind(blindFrame.refusal(.posture))
                                    return
                                }
                                // Me first: claimed before the first output
                                // frame goes out, once per request, so one
                                // that gave way to the owner sends none and
                                // one that streams never gives way.
                                guard token.claimOutput() else {
                                    endAfterGivingWay(framesEmitted, bytesEmitted)
                                    return
                                }
                                let timing = Self.firstContentTiming(
                                    dispatchReceivedAt: dispatchReceivedAt,
                                    contentReadyAt: .now,
                                    firstWithheldOutputAt: v2UsageSignal.firstWithheldOutputAt)
                                firstContentElapsedMs = timing.readyElapsedMs
                                firstContentWithheldMs = timing.withheldMs
                            }
                            contentFrameCount += 1
                            if contentFrameCount == 1 {
                                isFirstContentFrame = true
                                // First content-bearing frame seen by the
                                // provider loop (once per request).
                                profile.mark(.firstFrame)
                            }
                        }
                        if let usage = parsed.usage {
                            promptTokens = usage.promptTokens
                            completionTokens = usage.completionTokens
                            // The usage block rides the final chunk, after all
                            // reasoning deltas, so `reasoningText` is complete
                            // here. Re-tokenize it for an accurate count and
                            // surface it to chat-completions consumers via
                            // `usage.completion_tokens_details.reasoning_tokens`
                            // (OpenAI shape). The coordinator forwards this
                            // chunk verbatim, so no coordinator change is
                            // needed for the streaming path.
                            if hasGeneratedReasoning() {
                                // Re-tokenizing detokenized text isn't a perfect
                                // identity (whitespace/special-token merges), so
                                // clamp to the engine's completion count — a
                                // reasoning subset can never exceed the total.
                                reasoningTokens = min(generatedReasoningTokenCount(), max(0, completionTokens))
                            }
                            // Present even when no reasoning was generated (0, F23).
                            frameToEmit = Self.injectReasoningTokens(
                                into: frame, reasoningTokens: reasoningTokens
                            )
                            // v2 prefix cache (T-041): splice OpenAI-standard
                            // `prompt_tokens_details.cached_tokens` into the
                            // trailing usage chunk. The bridge pump recorded
                            // the signal BEFORE yielding its terminal, which
                            // happens-before this usage frame was encoded, so
                            // the read is never racy. Operates on frameToEmit
                            // (composes with the reasoning splice above);
                            // absent/zero hits leave the frame untouched.
                            // Billing is unaffected — the coordinator settles
                            // from inference_complete, not from this field.
                            if let hits = v2UsageSignal.prefixCacheHitTokens, hits > 0 {
                                frameToEmit = Self.injectCachedTokens(
                                    into: frameToEmit, cachedTokens: hits
                                )
                            }
                        }
                    }
                    // Logprobs relay: splice pending entries into this frame if
                    // it carries content or reasoning; otherwise keep them
                    // pending. Runs AFTER the hash/usage bookkeeping above,
                    // which reads the original `frame` — logprobs never alter
                    // `delta.content`, so the response hash and billing
                    // extraction are unaffected.
                    if let logprobsChannel {
                        pendingLogprobs += logprobsChannel.drain()
                        // Re-cap after every drain: without a text-bearing
                        // frame this buffer would grow unbounded past the
                        // channel's own cap (see the declaration comment).
                        let dropped = EngineV2LogprobsChannel.capPending(&pendingLogprobs)
                        if dropped > 0 {
                            if pendingLogprobsDropped == 0 {
                                log.warning(
                                    "[\(requestId)] pending logprobs hit the "
                                    + "\(EngineV2LogprobsChannel.maxEntries)-entry cap before a "
                                    + "text-bearing frame; dropping oldest entries (count only)"
                                )
                            }
                            pendingLogprobsDropped += dropped
                        }
                        if !pendingLogprobs.isEmpty,
                            let injected = Self.injectLogprobs(
                                into: frameToEmit, entries: pendingLogprobs,
                                includingReasoning: logprobsCoverReasoning)
                        {
                            frameToEmit = injected
                            pendingLogprobs = []
                        }
                    }
                    if !emitSSE(frameToEmit, isFirstContentFrame) { return }
                    framesEmitted += 1
                    bytesEmitted += frameToEmit.utf8.count
                }
            } catch {
                // Cancellation can throw here or end the stream as a clean
                // nil-end (caught after the loop); both settle as a cancel.
                if error is CancellationError || token.isCancelled {
                    log.info("[\(requestId)] Cancelled while waiting on next frame")
                    cancelledMidStream = true
                    profile.mark(.cancelAborted)
                } else if let blindFrame, blindBounds?.promptBoundExceeded == true {
                    // An engine path that reports its refusal in the stream.
                    finalizeProfile(framesEmitted, bytesEmitted, false, nil)
                    refuseBlind(blindFrame.refusal(.promptBoundExceeded))
                    return
                } else {
                    let failure = Self.sanitizedInferenceFailure(
                        from: error,
                        phase: .generation,
                        qwen4MoE: ExceedsNodeReason.applies(toModelType: modelType))
                    InferenceFailureLogger(logger: log).record(requestId: requestId, failure: failure)
                    GLM5NextWiredLimitNotice.report(error, modelID: modelId)
                    if Self.hasVisibleStreamOutput(
                        contentFrameCount: contentFrameCount,
                        hasResponseText: !hashedOutput.isEmpty
                    ) {
                        providerStats.incrementGenerationErrorsAfterOutput()
                    }
                    if Self.isStreamClosedWithoutTerminal(error) {
                        providerStats.incrementStreamClosedWithoutTerminal()
                    }
                    // Mid-stream generation errors use typed classification only:
                    // tool-choice violations are request/model-output faults, while
                    // string-based Jinja classification remains confined to stream
                    // startup. Finalize the lookup receipt first so the cache attempt
                    // cannot survive this terminal path.
                    finalizeProfile(framesEmitted, bytesEmitted, false, nil)
                    lookupReceiptFinalizer.sendTerminal(
                        .inferenceError(
                            requestId: requestId,
                            failure: failure,
                            profile: profile),
                        fallbackFailure: failure.statusCode == 503 ? .capacity : .policy,
                        send: taskSend)
                    return
                }
            }
            if token.isCancelled {
                cancelledMidStream = true
                profile.mark(.cancelAborted)
            }

            if pendingLogprobsDropped > 0 {
                // Surface the request's TOTAL evicted-entry count once at
                // stream end (the in-loop WARN fires only on the first drop).
                log.warning(
                    "[\(requestId)] dropped \(pendingLogprobsDropped) pending logprob "
                    + "entries in total (buffer cap \(EngineV2LogprobsChannel.maxEntries))"
                )
            }

            if cancelledMidStream, token.gaveWay {
                // It gave way before its first output, so it sent none.
                endAfterGivingWay(framesEmitted, bytesEmitted)
                return
            }
            // Preserve the delivered stream totals before partial settlement can supply floors.
            let reportedPromptTokens = promptTokens
            let reportedCompletionTokens = completionTokens
            if cancelledMidStream {
                if reasoningTokens == 0 && hasGeneratedReasoning() {
                    let completionFloor = completionTokens > 0 ? completionTokens : contentFrameCount
                    if completionFloor > 0 {
                        reasoningTokens = min(generatedReasoningTokenCount(), completionFloor)
                    }
                }

                let partialUsage = StreamedGenerationUsage(
                    promptTokens: promptTokens,
                    completionTokens: completionTokens,
                    reasoningTokens: reasoningTokens,
                    contentFrameCount: contentFrameCount,
                    deliveredCompletionTokenFloor: tokenCount(deliveredText),
                    hasVisibleOutput: Self.hasVisibleStreamOutput(
                        contentFrameCount: contentFrameCount,
                        hasResponseText: !hashedOutput.isEmpty
                    )
                )
                let terminal = partialUsage.cancelledTerminal(promptTokenFloor: promptFloor())
                guard case .complete(let settledUsage) = terminal else {
                    // Cancelled with nothing delivered: 499 so the coordinator refunds.
                    providerStats.incrementCancellationsBeforeOutput()
                    finalizeProfile(framesEmitted, bytesEmitted, false, nil)
                    lookupReceiptFinalizer.sendTerminal(
                        .inferenceError(
                            requestId: requestId,
                            failure: InferenceFailure(
                                code: .cancelled,
                                statusCode: 499,
                                // Pre-output client cancellation — tag it so the
                                // coordinator classifies this health-neutral (never
                                // a provider fault). Nothing was delivered, so no
                                // attempt usage rides along (the coordinator refunds).
                                terminalCause: .cancelled),
                            profile: profile),
                        fallbackFailure: .policy,
                        send: taskSend)
                    return
                }
                if blindBounds == nil {
                    if completionTokens == 0 {
                        log.warning(
                            "[\(requestId)] usage chunk missing/zero completion tokens (cancelled mid-stream); "
                            + "billing \(settledUsage.completionTokens) delivered completion tokens as a floor."
                        )
                    }
                    if promptTokens == 0 && settledUsage.promptTokens > 0 {
                        log.warning(
                            "[\(requestId)] usage chunk missing/zero prompt tokens (cancelled mid-stream); "
                            + "billing \(settledUsage.promptTokens) re-templated prompt tokens as a floor."
                        )
                    }
                }
                promptTokens = Int(clamping: settledUsage.promptTokens)
                completionTokens = Int(clamping: settledUsage.completionTokens)
                reasoningTokens = Int(clamping: settledUsage.reasoningTokens)

                // Partial billing stays tied to delivered output. Cache usage
                // needs the native terminal that proves adoption; cancellation
                // can end this frame loop before the bridge records it. Super's
                // stream termination cancels and joins its native request; its
                // cache usage counts only if that terminal was already recorded.
                if superOwner == nil {
                    await slotEngineV2.settleCancelledStream(
                        profile: profile, usageSignal: v2UsageSignal)
                }
            }

            var cacheResult: PrefixCacheLookupResult?
            if let blindBounds {
                cacheResult = remoteCache.scope == nil ? nil : v2UsageSignal.lookupResult
                guard blindBounds.canSignUsage(
                    prompt: reportedPromptTokens, completion: reportedCompletionTokens,
                    hasReasoning: hasGeneratedReasoning(), cached: cacheResult?.cachedTokens ?? 0,
                    engineCached: v2UsageSignal.resolvedPrefixCacheHitTokens) else {
                    // The caller may already have content. Finish once, without a billable statement.
                    finalizeProfile(framesEmitted, bytesEmitted, false, nil)
                    if cancelledMidStream {
                        // Mid-stream client/coordinator cancel without measurable native counts:
                        // tag health-neutral `.cancelled` so cancellations never strike provider health.
                        log.info("[\(requestId)] blind request cancelled without measurable native usage; ending nonbillable")
                        lookupReceiptFinalizer.sendTerminal(
                            .inferenceError(
                                requestId: requestId,
                                failure: InferenceFailure(
                                    code: .cancelled, statusCode: 499, terminalCause: .cancelled),
                                profile: nil),
                            fallbackFailure: .policy, send: send)
                    } else {
                        log.error("[\(requestId)] blind request ended without signable native usage; refusing nonbillable")
                        lookupReceiptFinalizer.sendTerminal(
                            .inferenceError(requestId: requestId,
                                failure: InferenceFailure(code: .internalFailure, statusCode: 502), profile: nil),
                            fallbackFailure: .policy, send: send)
                    }
                    return
                }
            }

            // No usage chunk on a clean finish means an upstream regression.
            // Recover a billing floor: completion = content-frame count (~1
            // token/frame); prompt = re-template via the engine's exact
            // applyChatTemplate path. VLM prompts under-count (no image tokens) —
            // a floor, never an overcharge.
            if !cancelledMidStream && (promptTokens == 0 || completionTokens == 0) {
                if completionTokens == 0 && contentFrameCount > 0 {
                    completionTokens = contentFrameCount
                    log.warning(
                        "[\(requestId)] usage chunk missing/zero completion tokens"
                        + "; "
                        + "billing \(contentFrameCount) observed content frames as a floor."
                    )
                }
                if promptTokens == 0 {
                    promptTokens = promptFloor()
                    if promptTokens > 0 {
                        log.warning(
                            "[\(requestId)] usage chunk missing/zero prompt tokens"
                            + "; "
                            + "billing \(promptTokens) re-templated prompt tokens as a floor."
                        )
                    }
                }
                // Re-tokenize reasoning here too when the usage frame is missing.
                if reasoningTokens == 0 && completionTokens > 0 && hasGeneratedReasoning() {
                    reasoningTokens = min(generatedReasoningTokenCount(), completionTokens)
                }
                if promptTokens == 0 || completionTokens == 0 {
                    log.warning(
                        "[\(requestId)] CRITICAL: usage missing after recovery "
                        + "(promptTokens=\(promptTokens), "
                        + "completionTokens=\(completionTokens), "
                        + "contentFrames=\(contentFrameCount)). "
                        + "Billing will be undercounted. Check upstream "
                        + "MLXOpenAIService.streamChatCompletionFrames behavior."
                    )
                }
                // Surface to `doctor` — but not for a cancel, where a missing
                // final chunk is expected, not an upstream anomaly.
                providerStats.incrementUsageGaps()
                usageRecovered = true
            }

            // A paid stop that landed after the engine finished the answer on
            // its own is not counted: it is paid as delivered. An unpaid stop
            // counts whenever it lands: a finished engine is not a delivered
            // answer, and the coordinator pays nothing for it.
            let endCause = token.endCause ?? .coordinatorCancel(nil)
            if cancelledMidStream && !(v2UsageSignal.answerFinished && endCause.isPaid) {
                providerStats.recordEndedEarly(endCause)
            }

            if blindBounds == nil {
                cacheResult = remoteCache.scope == nil ? nil : v2UsageSignal.lookupResult
            }

            // Commit the TTFT sample (routing v2): completed real requests
            // only — a cancelled stream's first-token timing is still real,
            // but the plan calibrates quotes on clean completions so partial
            // settles cannot skew the distribution during incident churn.
            // Partition by cache tier (cold vs RAM hit vs SSD hit) so warm hits
            // and cold prefills never pollute each other's quantiles.
            if !cancelledMidStream, let ttftMs = firstContentElapsedMs {
                let observedCachedTokens = cacheResult?.cachedTokens
                    ?? max(0, v2UsageSignal.prefixCacheHitTokens ?? 0)
                let cacheTier = TTFTQuantileTracker.cacheTier(
                    for: cacheResult,
                    fallbackCachedTokens: observedCachedTokens)
                ttftTracker.record(
                    model: modelId,
                    warm: modelWasResidentAtDispatch,
                    promptTokens: promptTokens,
                    cachedTokens: cacheResult?.prefillTokensSaved ?? v2UsageSignal.prefixCachePrefillTokensSaved ?? 0,
                    activeRequestsAtDispatch: activeRequestsAtDispatch,
                    cacheTier: cacheTier,
                    ttftMs: ttftMs)
            }

            // Single-Mac requests refresh capacity once in `finishInflightRequest`
            // (after `sendTerminal` and task removal) to avoid pre-terminal
            // actor-hop latency and double-refresh throttle contention.
            if clusterMemberRequest {
                await me.updateAggregateCapacity()
            }

            // Send completion. A resumable request's terminal is built where it
            // goes (`ResumableResponse.complete`): its response hash and sealed
            // usage bind the dispatch that receives it.
            let seSignStart = SuspendingClock.now
            let attestation = resumable != nil ? nil : computeResponseAttestation(
                identity: signingIdentity,
                requestId: requestId,
                completionTokens: UInt64(max(completionTokens, 0)),
                response: hashedOutput
            )
            let seSignDuration = SuspendingClock.now - seSignStart
            let usageInfo = UsageInfo(
                promptTokens: UInt64(max(0, promptTokens)),
                completionTokens: UInt64(max(0, completionTokens)),
                reasoningTokens: UInt64(max(0, reasoningTokens)),
                cacheOutcome: cacheResult?.outcome,
                cacheTier: cacheResult?.tier,
                cachedTokens: cacheResult.map { UInt64(max(0, $0.cachedTokens)) },
                prefillTokensSaved: cacheResult.map { UInt64(max(0, $0.prefillTokensSaved)) },
                cacheStageMs: cacheResult?.stageMs
            )
            if let toolCalls = v2UsageSignal.toolCalls {
                profile.update { f, _ in
                    f.set(.toolCalls, Int64(toolCalls.returned))
                    f.set(.toolCallsBreakingDeclaration, Int64(toolCalls.breakingDeclaration))
                }
            }
            if let resumable {
                finalizeProfile(framesEmitted, bytesEmitted, usageRecovered, nil)
                // Such a request carries no receipt nonce: nothing to send.
                lookupReceiptFinalizer.finalize(failure: .policy)
                resumable.complete(ResumableResponse.Completion(
                    usage: usageInfo,
                    stopSequence: v2UsageSignal.matchedStopSequence,
                    completionTokens: UInt64(max(completionTokens, 0)),
                    response: hashedOutput,
                    profile: profile,
                    signer: signingIdentity, finishReason: SealedTerminalFields.finishReason(
                        streamed: streamedFinishReason, cancelled: cancelledMidStream)))
                return
            }
            guard let attestation else { return }
            // The terminal fields leave only inside the sealed usage.
            let terminalFields = SealedTerminalFields(
                finishReason: SealedTerminalFields.finishReason(
                    streamed: streamedFinishReason, cancelled: cancelledMidStream),
                stopSequence: v2UsageSignal.matchedStopSequence,
                responseHash: attestation.hash, seSignature: attestation.signature)
            let encryptedUsage: EncryptedPayload
            // A blind request's usage, signed by this Mac over the frames and
            // sealed usage it sent (`BlindStatement.usage`).
            var blindUsage: SignedBlindStatement?
            do {
                #if DEBUG
                if usageSealFails { throw CryptoError.encryptionFailed }
                #endif
                let chunkCount = responseSealer.framesSealed
                encryptedUsage = try responseSealer.sealUsage(usageInfo, terminal: terminalFields)
                if let blindFrame {
                    #if DEBUG
                    if blindUsageSigningFails { throw CryptoError.encryptionFailed }
                    #endif
                    blindUsage = try Self.signedBlindUsage(
                        blindFrame, requestId: requestId, usage: usageInfo, finishReason: terminalFields.finishReason,
                        chunkCount: chunkCount, framesSHA256: responseSealer.framesSHA256,
                        encryptedUsage: encryptedUsage, signer: signingIdentity)
                }
            } catch {
                // No clear copy goes out instead: the request ends as one whose
                // frame cannot be sealed does. A blind request's usage that
                // cannot be signed ends it the same way.
                log.error("[\(requestId)] usage encryption failed")
                providerStats.incrementChunkEncryptionErrors()
                finalizeProfile(framesEmitted, bytesEmitted, usageRecovered, seSignDuration)
                lookupReceiptFinalizer.sendTerminal(
                    .inferenceError(
                        requestId: requestId,
                        failure: InferenceFailure(code: .encryptionFailure, statusCode: 502),
                        profile: profile),
                    fallbackFailure: .policy,
                    send: send)
                return
            }
            // Counted only once the usage is sealed: a request that fails the
            // seal above ends as an error and is never counted as served.
            providerStats.incrementRequestsServed()
            providerStats.addTokensGenerated(UInt64(max(completionTokens, 0)))
            providerStats.addPromptTokensProcessed(UInt64(max(promptTokens, 0)))
            let localCachedTokens = min(usageInfo.promptTokens, usageInfo.cachedTokens ?? UInt64(max(0, v2UsageSignal.prefixCacheHitTokens ?? 0)))
            providerStats.addCachedInputTokens(localCachedTokens)
            providerStats.addReasoningTokens(min(usageInfo.reasoningTokens, usageInfo.completionTokens))
            finalizeProfile(framesEmitted, bytesEmitted, usageRecovered, seSignDuration)
            lookupReceiptFinalizer.sendTerminal(
                .inferenceComplete(
                    requestId: requestId,
                    usage: usageInfo,
                    // Live builder: SendHandle.send stamps flush/terminal_sent,
                    // the codec materializes the wire object at encode time.
                    profile: profile,
                    encryptedUsage: encryptedUsage,
                    blindUsage: blindUsage),
                fallbackFailure: .policy,
                send: send)
            // Fire-and-forget onto the thread-safe journal queue: never hop
            // onto the ProviderLoop actor or block terminal wire delivery.
            localUsageHistory.enqueue(ProviderUsageRecord(
                id: requestId, sessionStartedAt: sessionStartedAt, model: modelId,
                inputTokens: usageInfo.promptTokens, outputTokens: usageInfo.completionTokens,
                cachedInputTokens: localCachedTokens, reasoningTokens: usageInfo.reasoningTokens,
                exact: !usageRecovered))

            let withheldSummary = firstContentWithheldMs > 0
                ? String(format: ", withheld=%.1fms", firstContentWithheldMs)
                : ""
            log.info(
                "[\(requestId)] Complete\(cancelledMidStream ? " (cancelled mid-stream, partial settle)" : ""): "
                + "\(promptTokens) prompt + \(completionTokens) completion tokens\(withheldSummary)")
        }

        inflightTasks[requestId] = task
        if completedBeforeTaskRegistration.remove(requestId) != nil {
            inflightTasks.removeValue(forKey: requestId)
        }
        modelSlots[modelId]?.lastInferenceAt = .now
    }

}
