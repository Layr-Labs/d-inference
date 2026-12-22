import DarkbloomClusterProtocol
// Tokenization, cache staging, and engine submission.

import Foundation
import MLXLMCommon
import ProviderCoreFoundation

extension EngineV2Bridge {
    // MARK: - Submit

    /// Tokenize local role/content messages, stripping Harmony framing from
    /// assistant history. Authenticated remote requests use submitTokenized.
    public func submit(
        request: ChatCompletionRequest,
        requestId: String? = nil,
        cacheEnabled: Bool = true,
        measurementPurpose: EngineMeasurementPurpose = .serving
    ) async -> AsyncStream<GenerationEvent> {
        let messages: [[String: any Sendable]] = request.messages.map { msg in
            [
                "role": msg.role,
                "content": msg.role == "assistant"
                    ? stripHarmonyChannelFraming(fromAssistantContent: msg.content)
                    : msg.content,
            ]
        }
        let promptTokens: [Int]
        do {
            promptTokens = try tokenizer.inner.applyChatTemplate(
                messages: messages, tools: nil, additionalContext: nil
            )
        } catch {
            let (stream, continuation) = AsyncStream<GenerationEvent>.makeStream()
            continuation.yield(.error("Failed to tokenize: \(error.localizedDescription)"))
            continuation.finish()
            return stream
        }
        return await submitTokenized(
            promptTokens: promptTokens, request: request, requestId: requestId,
            cacheScope: "", cacheEnabled: cacheEnabled, measurementPurpose: measurementPurpose,
            loopGuard: GenerationLoopGuardPolicy.exempt(.directSubmit)
        )
    }

    /// Submit a prompt already tokenized by MultiModelBatchSchedulerEngine,
    /// using the same sampling, stop, and token-limit translation as submit.
    /// Remote cacheScope values come from authenticated coordinator metadata;
    /// local callers remain unscoped and cacheEnabled=false forces cold serving.
    /// usageSignal carries per-request usage metadata; logprobs travel in stream order.
    /// Multimodal embeddings must already be evaluated; mediaKind is telemetry.
    public func submitTokenized(
        promptTokens: [Int],
        request: ChatCompletionRequest,
        requestId: String? = nil,
        cacheScope: String = "",
        cacheEnabled: Bool = true,
        cachePolicy: RequestCachePolicy = .default,
        usageSignal: EngineV2RequestUsageSignal? = nil,
        multimodal: CBv2MultimodalInput? = nil,
        mimoClusterImages: Data? = nil,
        clusterStillImages: Data? = nil,
        positionState: CBv2PositionState? = nil,
        hybridPrefixIdentity: CBv2HybridPrefixIdentity? = nil,
        mediaKind: EngineV2MediaKind? = nil,
        tokenConstraint: (any CBv2TokenConstraint)? = nil,
        stopStringScope: CBv2StopStringScope? = nil,
        donationDemand: SSDCheckpointDonationDemand? = nil,
        promptWork: PromptWork? = nil,
        measurementPurpose: EngineMeasurementPurpose = .serving,
        loopGuard: GenerationLoopGuard? = nil
    ) async -> AsyncStream<GenerationEvent> {
        do {
            return try await submitTokenized(
                promptTokens: promptTokens,
                request: request,
                requestId: requestId,
                cacheScope: cacheScope,
                cacheEnabled: cacheEnabled,
                cachePolicy: cachePolicy,
                usageSignal: usageSignal,
                multimodal: multimodal,
                mimoClusterImages: mimoClusterImages,
                clusterStillImages: clusterStillImages,
                positionState: positionState,
                hybridPrefixIdentity: hybridPrefixIdentity,
                mediaKind: mediaKind,
                tokenConstraint: tokenConstraint,
                stopStringScope: stopStringScope,
                donationDemand: donationDemand,
                firstContentDeadline: nil, promptWork: promptWork,
                measurementPurpose: measurementPurpose, loopGuard: loopGuard)
        } catch MultiModelBatchSchedulerEngineError.advertisedContextExceeded {
            // Preserve the typed client rejection across the nonthrowing stream
            // API using only its fixed, content-free scheduler marker.
            let (stream, continuation) = AsyncStream<GenerationEvent>.makeStream()
            continuation.yield(.error(Qwen4SupportPolicy.contextRejectionMessage))
            continuation.finish()
            return stream
        } catch MultiModelBatchSchedulerEngineError.promptExceedsContext(let message) {
            // The model window's refusal keeps its marker and its words (the
            // window, never request content), which callers map back.
            let (stream, continuation) = AsyncStream<GenerationEvent>.makeStream()
            continuation.yield(.error(
                MultiModelBatchSchedulerEngineError.promptExceedsContext(message).errorDescription ?? message))
            continuation.finish()
            return stream
        } catch MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(let message),
            MultiModelBatchSchedulerEngineError.unsupportedOutputControl(let message) {
            // Capacity and output-control refusals already finalized their
            // lookup; keep their content-free markers in-band for nonthrowing
            // callers, which map them back to the same typed errors.
            let (stream, continuation) = AsyncStream<GenerationEvent>.makeStream()
            continuation.yield(.error(message))
            continuation.finish()
            return stream
        } catch MultiModelBatchSchedulerEngineError.distributedRequestRefused(let refusal, let message) {
            // A pair's refusal finalized its lookup too; it keeps its marker
            // and its words (the rule and the model's limits) in-band.
            let (stream, continuation) = AsyncStream<GenerationEvent>.makeStream()
            continuation.yield(.error(EngineV2Translation.distributedRefusalMessage(refusal, text: message)))
            continuation.finish()
            return stream
        } catch {
            // Unknown admission failures remain bounded for nonthrowing callers.
            let (stream, continuation) = AsyncStream<GenerationEvent>.makeStream()
            usageSignal?.finalizeLookup(
                failure: .policy,
                fallbackTier: prefixCacheFallbackTier)
            continuation.yield(.error("request rejected before engine submission"))
            continuation.finish()
            return stream
        }
    }

    /// Deadline-aware remote submission. The absolute deadline was derived
    /// once at coordinator-frame receipt and converted to a remaining
    /// monotonic duration only at atomic engine admission. Existing local/test
    /// callers use the non-throwing overload.
    ///
    /// Whose request this is is resolved here, once (`ServingRoute.current`),
    /// and every limit that depends on it reads `RoutePolicy`. The owner's
    /// request on the local API waits for the memory requests already running
    /// hold instead of a refusal at once (`submittingOwnerRequest`), and on a
    /// pair for its first token, with no first-token allowance
    /// (`OwnerMemoryWait.waitsForFirstToken`); every other request is
    /// submitted once, with the pair's allowance.
    public func submitTokenized(
        promptTokens: [Int],
        request: ChatCompletionRequest,
        requestId: String? = nil,
        cacheScope: String = "",
        cacheEnabled: Bool = true,
        cachePolicy: RequestCachePolicy = .default,
        usageSignal: EngineV2RequestUsageSignal? = nil,
        multimodal: CBv2MultimodalInput? = nil,
        mimoClusterImages: Data? = nil,
        clusterStillImages: Data? = nil,
        clusterGLMMedia: Data? = nil,
        clusterQwenMedia: Data? = nil,
        qwenMediaLifetime: DistributedQwenMediaLifetime? = nil,
        positionState: CBv2PositionState? = nil,
        hybridPrefixIdentity: CBv2HybridPrefixIdentity? = nil,
        mediaKind: EngineV2MediaKind? = nil,
        tokenConstraint: (any CBv2TokenConstraint)? = nil,
        stopStringScope: CBv2StopStringScope? = nil,
        donationDemand: SSDCheckpointDonationDemand? = nil,
        firstContentDeadline: FirstContentDeadline?,
        profile: RequestProfileBuilder? = nil,
        serviceReservationID: String? = nil,
        serviceReservation: ServiceReservationLifetime? = nil,
        promptWork: PromptWork? = nil,
        distributedDeadlineContext: DistributedRequestDeadlineContext? = nil,
        distributedRequestOrigin: ContinuousClock.Instant? = nil,
        measurementPurpose: EngineMeasurementPurpose = .serving,
        loopGuard: GenerationLoopGuard? = nil
    ) async throws -> AsyncStream<GenerationEvent> {
        let route = ServingRoute.current(firstContentDeadline: firstContentDeadline)
        var earlierAttempt = false
        func attempt(_ origin: ContinuousClock.Instant?, _ waitEnd: ContinuousClock.Instant?) async throws
            -> AsyncStream<GenerationEvent> {
            if earlierAttempt {
                // The earlier attempt, ended before admission, reuses this request id and usage signal: its pump
                // finishes, its task's cleanup included, before this one starts.
                if let earlier = pumpTasks[Self.normalizedRequestId(requestId)] { await earlier.value }
                await usageSignal?.awaitEarlierAttempt()
            }
            earlierAttempt = true
            return try await submitTokenizedAttempt(
                promptTokens: promptTokens, request: request, requestId: requestId, cacheScope: cacheScope,
                cacheEnabled: cacheEnabled, cachePolicy: cachePolicy, usageSignal: usageSignal, multimodal: multimodal,
                mimoClusterImages: mimoClusterImages, clusterStillImages: clusterStillImages,
                clusterGLMMedia: clusterGLMMedia, clusterQwenMedia: clusterQwenMedia,
                qwenMediaLifetime: qwenMediaLifetime, positionState: positionState,
                hybridPrefixIdentity: hybridPrefixIdentity, mediaKind: mediaKind, tokenConstraint: tokenConstraint,
                stopStringScope: stopStringScope, donationDemand: donationDemand,
                route: route, profile: profile,
                serviceReservationID: serviceReservationID, serviceReservation: serviceReservation,
                promptWork: promptWork, distributedDeadlineContext: distributedDeadlineContext,
                distributedRequestOrigin: origin, ownerWaitEnd: waitEnd,
                measurementPurpose: measurementPurpose, loopGuard: loopGuard)
        }
        // Only the owner's request has a wait to wait with; every other route is submitted once.
        guard case .waitsWithinOwnersBound = RoutePolicy.limits(for: route, at: servingFrontEnd).memory,
              case .owner(let wait) = route else { return try await attempt(distributedRequestOrigin, nil) }
        let (worstCaseTokens, overflow) = promptTokens.count.addingReportingOverflow(
            outputTokens(requested: request.max_tokens, promptTokens: promptTokens.count, route: route))
        return try await submittingOwnerRequest(
            wait, model: request.model, worstCaseTokens: overflow ? Int.max : worstCaseTokens,
            origin: distributedRequestOrigin, attempt: attempt)
    }

    /// One submission of `submitTokenized`.
    private func submitTokenizedAttempt(
        promptTokens: [Int],
        request: ChatCompletionRequest,
        requestId: String? = nil,
        cacheScope: String = "",
        cacheEnabled: Bool = true,
        cachePolicy: RequestCachePolicy = .default,
        usageSignal: EngineV2RequestUsageSignal? = nil,
        multimodal: CBv2MultimodalInput? = nil,
        mimoClusterImages: Data? = nil,
        clusterStillImages: Data? = nil,
        clusterGLMMedia: Data? = nil,
        clusterQwenMedia: Data? = nil,
        qwenMediaLifetime: DistributedQwenMediaLifetime? = nil,
        positionState: CBv2PositionState? = nil,
        hybridPrefixIdentity: CBv2HybridPrefixIdentity? = nil,
        mediaKind: EngineV2MediaKind? = nil,
        tokenConstraint: (any CBv2TokenConstraint)? = nil,
        /// Where this request's stop strings apply (`ReasoningStopScope`); nil
        /// keeps the model's scope (`ModelEOSPolicy.stopStringScope`).
        stopStringScope: CBv2StopStringScope? = nil,
        /// Coordinator repeat-demand hint for the complete-checkpoint write
        /// gate; nil keeps the legacy write-every-checkpoint behaviour.
        donationDemand: SSDCheckpointDonationDemand? = nil,
        /// Whose request this is, with a coordinator's first-content budget: what every limit below that differs
        /// by route reads, through `RoutePolicy`. No default: a caller that omits it cannot compile.
        route: ServingRoute,
        profile: RequestProfileBuilder? = nil,
        serviceReservationID: String? = nil,
        serviceReservation: ServiceReservationLifetime? = nil,
        promptWork: PromptWork? = nil,
        distributedDeadlineContext: DistributedRequestDeadlineContext? = nil,
        distributedRequestOrigin: ContinuousClock.Instant? = nil,
        /// The owner's wait's end (`submittingOwnerRequest`): still queued then, it leaves as busy; nil, no end.
        ownerWaitEnd: ContinuousClock.Instant?,
        measurementPurpose: EngineMeasurementPurpose = .serving,
        /// Stops the row as `length` once its answer repeats verbatim
        /// (`GenerationLoopGuardPolicy`); nil leaves it unguarded.
        loopGuard: GenerationLoopGuard?
    ) async throws -> AsyncStream<GenerationEvent> {
        // Before anything narrows an id or builds an index array from it.
        do { try CBv2TokenIDBounds.validate(promptTokens, limit: tokenIDLimit) } catch {
            usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
            throw error
        }
        if let bounds = BlindRequestBounds.current, !bounds.admit(promptTokens: promptTokens.count) {
            usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
            throw BlindRequestBounds.PromptBoundExceeded()
        }
        let firstContentDeadline = route.firstContentDeadline
        let reasoningBudget: CBv2ReasoningBudget?
        do {
            if let budget = request.nativeReasoningBudget {
                guard supportsNativeReasoningBudgets, tokenConstraint == nil, loopGuard?.exitThinking == nil else {
                    throw NativeReasoningBudget.refusal("this engine route cannot preserve a reasoning budget")
                }
                reasoningBudget = try budget.resolved(tokenizer: tokenizer.inner)
            } else { reasoningBudget = nil }
        } catch {
            usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
            throw error
        }
        let tokenConstraint = Self.admittedConstraint(tokenConstraint, servesDistributedPair: servesDistributedPair,
            tracksNativeShutdown: tracksNativeShutdown)
        if let clusterStillImages {
            guard mimoClusterImages == nil, multimodal == nil,
                  let binding = try clusterGLMImageIngress() else { throw DistributedEngineError.refused(.mediaUnsupported) }
            let media = try ClusterStillImages.decodeBounded(clusterStillImages), c = binding.ingress.configuration
            guard media.configurationSHA256 == binding.ingress.configurationSHA256 else {
                throw DistributedEngineError.refused(.mediaUnsupported)
            }
            try media.validate(prompt: promptTokens, imageToken: c.imageTokenId,
                startToken: c.imageStartTokenId, endToken: c.imageEndTokenId, videoToken: c.videoTokenId)
        }
        if let clusterGLMMedia {
            // The tensor-parallel pair's media: only on a bridge bound to it,
            // never beside another media form, every span bound to the prompt.
            guard mimoClusterImages == nil, clusterStillImages == nil, multimodal == nil,
                  let ingress = clusterGLMMediaIngress else { throw DistributedEngineError.refused(.mediaUnsupported) }
            let media = try ClusterGLMMedia.decodeBounded(clusterGLMMedia), c = ingress.configuration
            guard media.configurationSHA256 == ingress.configurationSHA256 else {
                throw DistributedEngineError.refused(.mediaUnsupported)
            }
            try media.validate(prompt: promptTokens, imageToken: c.imageTokenId,
                startToken: c.imageStartTokenId, endToken: c.imageEndTokenId, videoToken: c.videoTokenId)
        }
        if let clusterQwenMedia {
            guard mimoClusterImages == nil, clusterStillImages == nil, clusterGLMMedia == nil,
                multimodal == nil, positionState == nil, tokenConstraint == nil,
                qwenMediaLifetime != nil, let ingress = clusterQwenMediaIngress else {
                throw DistributedEngineError.refused(.mediaUnsupported)
            }
            let media = try ClusterQwenMedia.decodeBounded(clusterQwenMedia), c = ingress.configuration
            guard media.artifactSHA256 == ingress.artifactSHA256,
                media.configurationSHA256 == ingress.configurationSHA256,
                media.processorSHA256 == ingress.processorSHA256, media.carriesEncodedBytes else {
                throw DistributedEngineError.refused(.mediaUnsupported)
            }
            try media.validate(prompt: promptTokens, imageToken: c.imageTokenIndex,
                videoToken: c.videoTokenIndex, startToken: c.visionStartTokenId,
                endToken: c.visionEndTokenId, maximumPromptTokens: ingress.maximumPromptTokens)
        } else if qwenMediaLifetime != nil { throw DistributedEngineError.refused(.mediaUnsupported) }
        let imageBoundCacheScope: String
        if let mimoClusterImages {
            let media = try ClusterMiMoImages.decodeBounded(mimoClusterImages)
            try media.validate(prompt:promptTokens)
            imageBoundCacheScope = cacheScope.isEmpty ? "" : cacheScope + "|mimo=" + media.fingerprint
        } else { imageBoundCacheScope = cacheScope }
        let submissionPolicy = PrefixCacheSubmissionPolicy(
            cachePolicy: cachePolicy,
            memoryOnlyTierAvailable: ssdHybridCheckpointStore?.memoryOnlyTier?.isAvailable == true && multimodal == nil
                && !servesDistributedPair && ownedEngine is EngineV2)
        // Never manufacture an authenticated scope from an image digest.
        let imageCacheEnabled = submissionPolicy.cacheEnabled(
            cacheEnabled && clusterStillImages == nil && clusterGLMMedia == nil && clusterQwenMedia == nil
                && (mimoClusterImages == nil || !cacheScope.isEmpty))
        // This is our frame-receipt clock when available, never an upstream wall
        // timestamp. Local engines are unaffected by the distributed-only context.
        let httpResponse = DistributedHTTPResponseScope.current
        // A streamed local request's prompt progress: what the engine reports of
        // its prompt, from acceptance to the first token. Only the local API's
        // streamed requests bind it; nil on every other request, the coordinator's
        // included.
        let prefillProgress = LocalPrefillProgress.current
        let distributedOrigin = DistributedRequestOrigin.earliest(
            handler: distributedRequestOrigin, profile: profile?.continuousAnchor,
            now: ContinuousClock.now)
        // Validate the caller-supplied id before it becomes a dictionary key /
        // cancel-correlation handle: a nil / empty / over-long / non-printable
        // id is replaced with a fresh generated one (it could never correlate
        // a cancel reliably anyway, and an unbounded/control-char key is a
        // hardening risk). See `normalizedRequestId`.
        let id = Self.normalizedRequestId(requestId)
        let qwenMediaKey = try qwenMediaLifetime.map {
            try $0.submissionKey(requestID: id, matching: clusterQwenMedia!)
        }
        let (stream, continuation) = AsyncStream<GenerationEvent>.makeStream()
        guard canSubmitWithNativeOwner() else {
            usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
            continuation.yield(.error("request queue full: engine is shutting down"))
            continuation.finish()
            return stream
        }
        if let refusal = nativeOutputControlRefusal(request: request, tokenConstraint: tokenConstraint) {
            usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
            continuation.finish()
            throw MultiModelBatchSchedulerEngineError.unsupportedOutputControl(refusal)
        }

        // Duplicate request-id guard (legacy: the planner's
        // `duplicateRequestID` rejection). Without it a second submit under
        // the same id would overwrite the first request's bookkeeping and
        // the two pumps would corrupt each other's teardown. Same canonical
        // message → `.requestRejected` (a deterministic client fault).
        guard active[id] == nil, !pendingSubmissionIDs.contains(id),
              !schedulingFairnessWaitingIDs.contains(id),
              !schedulingFairnessPromotedIDs.contains(id) else {
            usageSignal?.finalizeLookup(
                failure: .policy,
                fallbackTier: prefixCacheFallbackTier)
            continuation.yield(.error("token_budget_exhausted: duplicate request ID"))
            continuation.finish()
            return stream
        }
        var fairnessPermitHeld = false
        var fairnessStagedPendingProfile = false
        defer {
            if fairnessPermitHeld {
                schedulingFairnessPromotedIDs.remove(id)
                completeSchedulingFairnessPrefill(id: id)
            }
            if fairnessStagedPendingProfile {
                pendingProfiles.removeValue(forKey: id)
                if !pendingSubmissionIDs.contains(id) { pendingCancellationIDs.remove(id) }
            }
        }
        if schedulingFairnessApplies(ownerRequest: route.isOwnerRequest, id: id) {
            let acquisition = try await acquireSchedulingFairnessAdmission(
                id: id, promptTokens: promptTokens.count, profile: profile,
                deadline: firstContentDeadline, usageSignal: usageSignal)
            fairnessPermitHeld = acquisition.holdsLongPrefillPermit
            fairnessStagedPendingProfile = acquisition.stagedPendingProfile
        }
        #if DEBUG
        if let gate = _testAfterSchedulingFairnessAdmission {
            _testAfterSchedulingFairnessAdmission = nil
            await gate()
        }
        #endif
        if fairnessPermitHeld || schedulingFairnessPromotedIDs.contains(id) {
            try consumeSchedulingFairnessLateCancellation(
                id: id, deadline: firstContentDeadline, profile: profile, usageSignal: usageSignal)
        }
        // Foreground work on any model preempts the shared idle calibration.
        // The original deadline keeps running while native retirement completes.
        // The wait ends with this request's cancellation, and at its bound with
        // a capacity refusal: a probe whose engine stopped stepping never retires.
        // Either way the cancellation and deadline checks below run first, so
        // their verdicts and diagnostics are the ones a completed wait records.
        var foreground: IdleCalibrationForegroundLease?
        if modelCalibration.requests[id] == nil, let serviceBudget {
            switch await serviceBudget.idleCalibration.admitForeground() {
            case .admitted(let lease):
                foreground = lease
            case .cancelled:
                continuation.finish()
                try checkBeforeServiceAdmission(firstContentDeadline, profile: profile, usageSignal: usageSignal)
                usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
                throw CancellationError()
            case .retirementOverdue:
                continuation.finish()
                try checkBeforeServiceAdmission(firstContentDeadline, profile: profile, usageSignal: usageSignal)
                usageSignal?.finalizeLookup(failure: .capacity, fallbackTier: prefixCacheFallbackTier)
                throw MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(Self.idleCalibrationRetirementOverdue)
            }
        }
        defer { foreground?.finish() }
        if fairnessPermitHeld || schedulingFairnessPromotedIDs.contains(id) {
            try consumeSchedulingFairnessLateCancellation(
                id: id, deadline: firstContentDeadline, profile: profile, usageSignal: usageSignal)
        }
        // Waiting for a probe is an actor suspension: revalidate request and
        // engine ownership before creating any service/KV reservations.
        guard canSubmitWithNativeOwner(), active[id] == nil, !pendingSubmissionIDs.contains(id) else {
            continuation.yield(.error("token_budget_exhausted: request ownership changed during calibration retirement"))
            continuation.finish()
            return stream
        }
        try checkBeforeServiceAdmission(firstContentDeadline, profile: profile, usageSignal: usageSignal)
        let retirementTransfer = EngineV2RetirementTransfer()
        let maxOutputTokens = outputTokens(requested: request.max_tokens, promptTokens: promptTokens.count,
                                           route: route)
        func acquireAllowance() -> Bool {
            acquireServiceAllowance(requestID: id, serviceReservationID: serviceReservationID,
                serviceReservation: serviceReservation, promptTokens: promptTokens.count,
                maxOutputTokens: max(0, maxOutputTokens),
                qualifiedTextWork: multimodal == nil && mediaKind == nil,
                recoverPrefillEvidence: canRecoverPrefillEvidence(
                    promptTokens: promptTokens.count, maxOutputTokens: maxOutputTokens,
                    deadline: firstContentDeadline,
                    isMultimodal: multimodal != nil || mediaKind != nil),
                takesStoppedRowPlace: EngineAdmissionPriority.current > 0)
        }
        var allowed = acquireAllowance()
        // A cancelled or finished row still holds the slot this request needs
        // until the engine retires it: wait for its release, then ask once more.
        if !allowed, await waitForRetiringRowRelease() {
            // The wait is an actor suspension: revalidate as after the calibration wait.
            guard canSubmitWithNativeOwner(), active[id] == nil, !pendingSubmissionIDs.contains(id) else {
                continuation.yield(.error("token_budget_exhausted: request ownership changed while another row retired"))
                continuation.finish()
                return stream
            }
            try checkBeforeServiceAdmission(firstContentDeadline, profile: profile, usageSignal: usageSignal)
            if fairnessPermitHeld || schedulingFairnessPromotedIDs.contains(id) {
                try consumeSchedulingFairnessLateCancellation(
                    id: id, deadline: firstContentDeadline, profile: profile, usageSignal: usageSignal)
            }
            allowed = acquireAllowance()
        }
        guard allowed else {
            // A full Mac refuses as capacity before any stream exists, so
            // routing moves on and a local client gets 503, not a 200 stream
            // that fails at once.
            usageSignal?.finalizeLookup(failure: .capacity, fallbackTier: prefixCacheFallbackTier)
            continuation.finish()
            throw MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(
                Self.serviceAllowanceExhausted)
        }
        defer {
            if active[id] == nil && !retirementTransfer.isClaimed {
                releaseServiceAllowance(requestID: id)
            }
        }
        if let lifetime = qwenMediaLifetime, let key = qwenMediaKey {
            try lifetime.requireNativeRetirement(key)
            qwenMediaHostResources[id] = (lifetime, key)
        }
        pendingSubmissionIDs.insert(id)
        if fairnessPermitHeld { schedulingFairnessPromotedIDs.remove(id) }
        if let profile { pendingProfiles[id] = profile }
        // Profiler: this prompt is "queued for prefill" for exactly the span
        // of this call (every exit path, admitted or rejected).
        queuedPrefillTokens += promptTokens.count
        defer { queuedPrefillTokens = max(0, queuedPrefillTokens - promptTokens.count) }
        defer {
            if !retirementTransfer.isClaimed {
                pendingSubmissionIDs.remove(id)
                pendingCancellationIDs.remove(id)
                pendingProfiles.removeValue(forKey: id)
            }
        }
        #if DEBUG
        if let gate = _testPreSubmitGate {
            _testPreSubmitGate = nil
            await gate()
        }
        #endif
        try await checkFirstContentDeadline(
            firstContentDeadline,
            requestID: id,
            sharedKVReserved: false,
            prefixCacheReceiptID: nil,
            ssdStaged: false,
            readyReceiptRegistered: false,
            usageSignal: usageSignal)

        // Translate with a PLACEHOLDER engine id — the real id is minted
        // below, AFTER the shared-budget await, in the same synchronous
        // stretch as `engine.submit` and the `idMap` registration. Validate
        // total token arithmetic before minting cache tickets or staging.
        var cbv2Request = EngineV2Translation.cbv2Request(
            id: CBv2RequestID(0),
            promptTokens: promptTokens,
            request: request,
            defaultMaxTokens: defaultMaxTokens,
            stopTokenIds: stopTokenIds,
            cacheScope: imageBoundCacheScope,
            cacheEnabled: imageCacheEnabled,
            memoryOnly: submissionPolicy.memoryOnly,
            multimodal: multimodal,
            tokenConstraint: tokenConstraint,
            samplingDefaults: samplingDefaults,
            // The same coordinator hint that gates the write also tells the
            // engine which fork boundary is worth staging.
            prefixCheckpointTargetTokens: donationDemand?.repeatedPrefixTokens,
            // The native block engine (diffusion Gemma) honors the request's
            // scope too (`NativeBlockStopScope`): client stops skip its thought
            // and tool-call frames. Switched off it matches stops over the whole
            // output, with no scope, so the reported stop agrees with the one
            // that matched.
            stopStringScope: Self.engineStopScope(
                nativeBlock: ownedEngine is CBv2NativeBlockEngine,
                requested: stopStringScope, slotDefault: self.stopStringScope)
        )
        // The engine is asked for the output resolved above, which the service
        // allowance was sized for, not the translation's `max_tokens ?? default`.
        cbv2Request.maxTokens = maxOutputTokens
        // 0, but for a loop exit's continuation (`EngineAdmissionPriority`).
        cbv2Request.priority = EngineAdmissionPriority.current
        cbv2Request.mimoClusterImages = mimoClusterImages
        cbv2Request.clusterStillImages = clusterStillImages
        cbv2Request.clusterGLMMedia = clusterGLMMedia
        cbv2Request.clusterQwenMedia = clusterQwenMedia
        cbv2Request.positionState = positionState ?? multimodal?.positionState
        cbv2Request.hybridPrefixIdentity = hybridPrefixIdentity
        cbv2Request.reasoningBudget = reasoningBudget
        if let minP = request.min_p { cbv2Request.sampling.minP = minP }
        // A seeded request may keep the ordinary terminal order (below), where a
        // speculative write would extend its response: it gets none.
        let eligibleFirstSight = cbv2Request.sampling.seed == nil && multimodal == nil
            && (ownedEngine as? EngineV2)?.nativeShutdownExecutionContractID == nil
            && !(ownedEngine is CBv2NativeBlockEngine)
            && ProcessInfo.processInfo.environment["DARKBLOOM_SSD_FIRST_SIGHT"] != "0"
        let writeDemand = eligibleFirstSight ? donationDemand : donationDemand.map {
            SSDCheckpointDonationDemand(repeatedPrefixTokens: $0.repeatedPrefixTokens, expectsFollowUp: $0.expectsFollowUp)
        }
        let checkpointScope = cbv2Request.checkpointCacheSalt ?? ""
        try await checkFirstContentDeadline(
            firstContentDeadline,
            requestID: id,
            sharedKVReserved: false,
            prefixCacheReceiptID: nil,
            ssdStaged: false,
            readyReceiptRegistered: false,
            usageSignal: usageSignal)
        // A single Mac slot refuses a prompt that fills its window, naming the
        // window: no output fits after it. Any other prompt's output is already
        // cut to what it leaves (`outputTokens(requested:promptTokens:)`). A
        // pair's engine refuses the same prompt in the same words.
        if let window = modelWindowTokens, promptTokens.count >= window {
            usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
            continuation.finish()
            throw MultiModelBatchSchedulerEngineError.promptExceedsContext(
                DistributedRequestRefusal.contextLengthExceededMessage(contextTokens: window))
        }
        let (worstCaseTokens, tokenCountOverflow) = promptTokens.count.addingReportingOverflow(
            cbv2Request.maxTokens)
        // The advertised context's own guard: with the output cut above, only a
        // negative output reaches it on a single Mac.
        if let cap = advertisedContextTokens,
            cbv2Request.maxTokens < 0 || tokenCountOverflow || worstCaseTokens > cap
        {
            usageSignal?.finalizeLookup(
                failure: .policy,
                fallbackTier: prefixCacheFallbackTier)
            continuation.finish()
            throw MultiModelBatchSchedulerEngineError.advertisedContextExceeded
        }
        guard !tokenCountOverflow else {
            usageSignal?.finalizeLookup(
                failure: .capacity,
                fallbackTier: prefixCacheFallbackTier)
            continuation.yield(.error(
                "token_budget_exhausted: request token count overflow"))
            continuation.finish()
            return stream
        }
        // GLM prices each request by its reserved tokens beside one step's
        // setup. Refuse as capacity before any stream exists, so routing moves
        // on, a request that can never fit or that would leave a step no room
        // once all held requests run; the engine charges step scratch from
        // the same ledger.
        if glm5NextNativeOwner != nil {
            let decision = Self.glm5NextSlotAdmission(
                requestBytes: requestReservationBytes(tokenCount: worstCaseTokens),
                committedBytes: glm5NextCommittedBytes(),
                admissibleBytes: admissionCapacityBytes())
            guard case .admit(let bytes) = decision else {
                usageSignal?.finalizeLookup(failure: .capacity, fallbackTier: prefixCacheFallbackTier)
                continuation.finish()
                throw Self.glm5NextSlotRefusal(
                    neverFits: decision == .neverFits, reservedTokens: worstCaseTokens)
            }
            glm5NextGateReservations[id] = bytes
        }
        defer { glm5NextGateReservations.removeValue(forKey: id) }

        // Prefer resident pages when they save at least as much prefill as
        // the durable tier. A shorter memory hit must not hide a longer SSD
        // prefix. Both probes are advisory; staging authenticates disk bytes
        // and the engine revalidates page generations before adoption.
        let nativeRequestBytes: Int?
        do {
            nativeRequestBytes = try (ownedEngine as? CBv2NativeBlockEngine)?.estimatedRequestBytes(cbv2Request)
            cbv2Request.nativeReservationBytes = nativeRequestBytes
        } catch CBv2NativeBlockError.unsupportedRequest {
            usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
            continuation.finish()
            throw MultiModelBatchSchedulerEngineError.requestRejected("Unsupported native block request controls or capacity")
        } catch {
            usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
            continuation.finish()
            throw MultiModelBatchSchedulerEngineError.generationFailed("Native block engine configuration is invalid")
        }
        let residentPrefixCandidate: CBv2ResidentPrefixCandidate? =
            imageCacheEnabled && submissionPolicy.usesSSDTier && multimodal == nil
            && (ssdHybridCheckpointStore == nil || residentPrefixCacheEvidence != nil)
            ? ownedEngine?.residentPrefixCandidate(for: cbv2Request) : nil
        if residentPrefixCandidate != nil {
            usageSignal?.recordResidentPrefixCandidate()
        }

        // Sampling IDs may repeat for seeded requests; publication tickets
        // identify this concrete submission across both resident and SSD tiers.
        let prefixCacheReceiptID: CBv2RequestID?
        var readyReceiptRegistered = false
        var precomputedHybridChainHashes: [Data]?
        let qwen4MediaCacheEligible = Qwen4SupportPolicy.isOwnedModelID(modelId)
            && multimodal != nil && hybridPrefixIdentity != nil
            && cbv2Request.positionState != nil && ssdHybridCheckpointStore != nil
        let nativeMediaCacheEligible = ownedEngine is CBv2NativeBlockEngine
            && multimodal != nil && hybridPrefixIdentity != nil
            && cbv2Request.positionState == nil && ssdHybridCheckpointStore != nil
        let mediaHybridCacheEligible = qwen4MediaCacheEligible || nativeMediaCacheEligible
        if imageCacheEnabled, (multimodal == nil || mediaHybridCacheEligible),
            ssdPrefixCache != nil || ssdHybridCheckpointStore != nil || residentPrefixCacheEvidence != nil
        {
            let receiptID = mintPrefixCacheReceiptID(memoryOnly: !submissionPolicy.usesSSDTier)
            prefixCacheReceiptID = receiptID
            if submissionPolicy.usesSSDTier, let store = ssdHybridCheckpointStore {
                // Compute the block-chain SHA-256 hashes once per submit and
                // share them across ready-receipt registration, resident proof,
                // L1-vs-L2 depth comparison, and SSD staging.
                precomputedHybridChainHashes = store.hashes(tokens: promptTokens, scope: checkpointScope)
            }
            if submissionPolicy.usesSSDTier, let ssd = ssdPrefixCache, let callback = usageSignal?.onCacheReady {
                ssd.registerReadyReceipt(requestID: receiptID, callback: callback)
                readyReceiptRegistered = true
            }
            // Native media keys address exact encoder boundaries, not the
            // coordinator's fixed-block hash contract. Do not advertise a
            // fabricated aligned holder; actual engine reuse still reports usage.
            if submissionPolicy.usesSSDTier, !nativeMediaCacheEligible, let store = ssdHybridCheckpointStore,
                let callback = usageSignal?.onCacheReady {
                store.registerReadyReceipt(requestID: receiptID, promptTokens: promptTokens,
                                           cacheScope: checkpointScope,
                                           precomputedChainHashes: precomputedHybridChainHashes,
                                           callback: callback)
                readyReceiptRegistered = true
            }
            // The donate contract has no slot for coordinator metadata, so the
            // demand hint rides the receipt ID. It survives an abandoned stage
            // (the same receipt retries cold) and clears at retirement or when
            // the request ends in error below.
            if submissionPolicy.usesSSDTier, let writeDemand, let store = ssdHybridCheckpointStore {
                store.registerDonationDemand(writeDemand, requestID: receiptID)
            }
            if submissionPolicy.usesSSDTier, multimodal == nil, let evidence = residentPrefixCacheEvidence, let usageSignal {
                let reusableChain: [Data]? = if let chain = precomputedHybridChainHashes,
                    let store = ssdHybridCheckpointStore,
                    store.config.backendLayout != CBv2CompleteCheckpointManifest.diffusionBlockLayout,
                    store.identity.promptContractID == evidence.capability()?.promptContractId,
                    checkpointScope == imageBoundCacheScope
                {
                    chain
                } else {
                    nil
                }
                if let proof = evidence.promptProof(
                    tokens: promptTokens, scope: imageBoundCacheScope,
                    precomputedChainHashes: reusableChain)
                {
                    // Only reuse an anchor when contract, scope and block geometry match.
                    usageSignal.recordResidentPrompt(proof,
                        skippedSSDPrompt: reusableChain == nil ? nil : proof.anchors.last)
                    evidence.register(receiptID: receiptID, signal: usageSignal)
                }
            }
        } else {
            prefixCacheReceiptID = nil
        }

        var pumpOwnsPrefixResources = false
        defer {
            if !pumpOwnsPrefixResources, !retirementTransfer.isClaimed, let prefixCacheReceiptID {
                residentPrefixCacheEvidence?.discard(receiptID: prefixCacheReceiptID)
                ssdHybridCheckpointStore?.completeStaging(requestID: prefixCacheReceiptID)
                ssdHybridCheckpointStore?.discardReadyReceipt(requestID: prefixCacheReceiptID)
            }
        }

        // After a resident miss or a longer durable match, rehydrate eligible
        // SSD blocks off the engine queue so synchronous lookup can adopt them.
        // The engine balances successful staging via
        // endAdoption; rejection and terminal paths provide an idempotent
        // backstop. Media stages only with a trusted feature identity and a
        // model-native planner; the AR media and native block layouts stay distinct.
        var ssdStaged = false
        var ssdStagedTokens = 0
        var ssdReuseAttempted = false
        var completeCheckpointStageMillis: Double?
        cbv2Request.prefixCacheReceiptID = prefixCacheReceiptID
        if !imageCacheEnabled {
            usageSignal?.recordCacheDisabled(tier: prefixCacheFallbackTier)
        } else if multimodal != nil, !mediaHybridCacheEligible {
            usageSignal?.finalizeLookup(
                failure: .policy,
                fallbackTier: prefixCacheFallbackTier)
        } else if submissionPolicy.usesMemoryOnlyTier, let tier = ssdHybridCheckpointStore?.memoryOnlyTier,
            let prefixCacheReceiptID, let liveEngine = ownedEngine as? EngineV2
        {
            let importRequest = cbv2Request
            let stageResult = await tier.stage(requestID: prefixCacheReceiptID, request: importRequest,
                reserveReadScratch: { try liveEngine.reserveCompleteCheckpointReadScratch() }) {
                try liveEngine.planCompleteCheckpointImport(manifest: $0, request: importRequest)
            }
            ssdStaged = stageResult.staged
            ssdReuseAttempted = stageResult.staged
            usageSignal?.record(stageResult: stageResult)
            if case .skippedCapacity = stageResult.disposition {
                emitPrefixCacheColdFallback(requestId: id, reason: "stage_capacity", capacityRefusal: true)
            }
        } else if !submissionPolicy.usesSSDTier {
            // No SSD stage: the engine's RAM-tier lookup settles the receipt.
        } else if let store = ssdHybridCheckpointStore, let prefixCacheReceiptID,
            let liveEngine = ownedEngine as? EngineV2,
            residentPrefixCandidate == nil
                || store.estimatedPrefillTokensSaved(
                    promptTokens: promptTokens, cacheScope: checkpointScope,
                    chainHashes: precomputedHybridChainHashes)
                    > (residentPrefixCandidate?.prefillTokensSaved ?? 0)
        {
            let stageStart = SuspendingClock.now
            let importRequest = cbv2Request
            let stageResult = await store.stage(requestID: prefixCacheReceiptID, request: importRequest,
                precomputedChainHashes: precomputedHybridChainHashes,
                reserveReadScratch: { try liveEngine.reserveCompleteCheckpointReadScratch() }) {
                try liveEngine.planCompleteCheckpointImport(manifest: $0, request: importRequest)
            }
            profile?.markDuration(.ssdStage, start: stageStart)
            ssdStaged = stageResult.staged
            ssdStagedTokens = stageResult.stagedTokens
            ssdReuseAttempted = stageResult.staged
            completeCheckpointStageMillis = stageResult.stageMs
            usageSignal?.record(stageResult: stageResult)
            if case .skippedCapacity = stageResult.disposition {
                emitPrefixCacheColdFallback(requestId: id, reason: "stage_capacity", capacityRefusal: true)
            }
        } else if let store = ssdHybridCheckpointStore, let prefixCacheReceiptID,
            let nativeEngine = ownedEngine as? CBv2NativeBlockEngine {
            let stageStart = SuspendingClock.now
            let importRequest = cbv2Request
            let stageResult = await store.stageNativeBlock(requestID: prefixCacheReceiptID, request: importRequest,
                precomputedChainHashes: precomputedHybridChainHashes,
                reserveReadScratch: { try nativeEngine.reserveNativeCheckpointReadScratch() }) {
                try nativeEngine.planNativeCheckpointImport(manifest: $0, request: importRequest)
            }
            profile?.markDuration(.ssdStage, start: stageStart)
            ssdStaged = stageResult.staged
            ssdStagedTokens = stageResult.stagedTokens
            ssdReuseAttempted = stageResult.staged
            completeCheckpointStageMillis = stageResult.stageMs
            usageSignal?.record(stageResult: stageResult)
            if case .skippedCapacity = stageResult.disposition {
                emitPrefixCacheColdFallback(requestId: id, reason: "stage_capacity", capacityRefusal: true)
            }
        } else if let ssd = ssdPrefixCache, let prefixCacheReceiptID,
            residentPrefixCandidate == nil
                || ssd.estimatedPrefillTokensSaved(
                    promptTokens: promptTokens, cacheScope: imageBoundCacheScope)
                    > (residentPrefixCandidate?.prefillTokensSaved ?? 0)
        {
            let stageStart = SuspendingClock.now
            let stageResult = await ssd.stage(
                requestID: prefixCacheReceiptID,
                promptTokens: promptTokens,
                cacheScope: imageBoundCacheScope)
            profile?.markDuration(.ssdStage, start: stageStart)
            ssdStaged = stageResult.staged
            ssdStagedTokens = stageResult.stagedTokens
            ssdReuseAttempted = stageResult.staged
            usageSignal?.record(stageResult: stageResult)
            if case .skippedCapacity = stageResult.disposition {
                emitPrefixCacheColdFallback(
                    requestId: id,
                    reason: "stage_capacity",
                    capacityRefusal: true)
            }
        }
        try await checkFirstContentDeadline(
            firstContentDeadline,
            requestID: id,
            sharedKVReserved: false,
            prefixCacheReceiptID: prefixCacheReceiptID,
            ssdStaged: ssdStaged,
            readyReceiptRegistered: readyReceiptRegistered,
            usageSignal: usageSignal)

        // A turn continuation extends what its turn left in the complete-
        // checkpoint store. One whose tiers restore less would prefill that
        // turn's own prompt again and write it, and the next request waits
        // for that write. It is refused here the way a request cancelled
        // before submission is: nothing reaches the engine.
        if let cell = modelCalibration.requests[id], cell.continuation {
            let restored = max(ssdStagedTokens, residentPrefixCandidate?.matchedTokens ?? 0)
            if restored < cell.restoreFloor {
                modelCalibration.unrestoredContinuations[id] = restored
                await releasePreSubmitResources(
                    requestID: id,
                    sharedKVReserved: false,
                    prefixCacheReceiptID: prefixCacheReceiptID,
                    ssdStaged: ssdStaged,
                    readyReceiptRegistered: readyReceiptRegistered,
                    usageSignal: usageSignal,
                    failure: .policy)
                throw CancellationError()
            }
        }

        // Reserve worst-case contiguous request memory atomically across all
        // resident models. Release on rejection, retirement, or pump terminal.
        // Paged requests use the engine's page ledger: the whole pool becomes
        // MLX-active at first admission, so reserving each row here would count
        // those bytes twice. Until then its grant is logical, as for idle
        // contiguous slots; every reservation rechecks live headroom.
        var sharedKVReserved = false
        // Only the genuine native MiMo TX's SAME engine, bridge and global
        // budget can replace this R claim. A generic owner's marker is not
        // enough, and all other contiguous paths retain their existing claim.
        let completePrefixOwnsRequestCharge: Bool
        if let actual = ownedEngine as? EngineV2, let kvBudget,
           let transaction = nativeTransaction, nativeTransactionID == transaction.id {
            completePrefixOwnsRequestCharge = transaction.ownsNativeCompletePrefixRequestCharge(
                engine: actual, bridge: self, budget: kvBudget)
        } else { completePrefixOwnsRequestCharge = false }
        let nativePagedOwnsRequestCharge: Bool
        // GLM's separate operation owner validates its actual process owner at
        // both admission checks. It must not masquerade as a MiMo transaction.
        if let actual = ownedEngine as? EngineV2, let kvBudget,
           let transaction = nativeTransaction, nativeTransactionID == transaction.id {
            nativePagedOwnsRequestCharge = transaction.ownsNativePagedRequestCharge(
                engine: actual, bridge: self, budget: kvBudget)
        } else { nativePagedOwnsRequestCharge = false }
        if kvBackendKind == .paged, nativeTransactionID != nil, !nativePagedOwnsRequestCharge {
            await releasePreSubmitResources(requestID: id, sharedKVReserved: false,
                prefixCacheReceiptID: prefixCacheReceiptID, ssdStaged: ssdStaged,
                readyReceiptRegistered: readyReceiptRegistered, usageSignal: usageSignal, failure: .policy)
            continuation.yield(.error("native_paged_process_owner_mismatch"))
            continuation.finish()
            return stream // no native submission or foreign-budget coverage inference
        }
        if kvBackendKind == .contiguous, let kvBudget,
            !completePrefixOwnsRequestCharge,
            (ownedEngine as? CBv2NativeBlockEngine)?.usesProcessMemoryOwner != true,
            (kvBytesPerToken > 0 || fixedRequestBytes > 0 || nativeRequestBytes != nil), cbv2Request.maxTokens > 0
        {
            sharedKVReserved = await reserveSharedRequestBytes(
                budget: kvBudget, requestID: id, tokenCount: worstCaseTokens, nativeBytes: nativeRequestBytes,
                profile: profile)
            try await checkFirstContentDeadline(
                firstContentDeadline,
                requestID: id,
                sharedKVReserved: sharedKVReserved,
                prefixCacheReceiptID: prefixCacheReceiptID,
                ssdStaged: ssdStaged,
                readyReceiptRegistered: readyReceiptRegistered,
                usageSignal: usageSignal)
            if !sharedKVReserved, ssdStaged, let prefixCacheReceiptID {
                // Optional adoption may be the only reason R no longer fits:
                // retire S synchronously, then retry the full cold request R.
                await abandonPrefixStaging(requestID: prefixCacheReceiptID)
                ssdStaged = false
                try await checkFirstContentDeadline(
                    firstContentDeadline,
                    requestID: id,
                    sharedKVReserved: false,
                    prefixCacheReceiptID: prefixCacheReceiptID,
                    ssdStaged: false,
                    readyReceiptRegistered: readyReceiptRegistered,
                    usageSignal: usageSignal)
                sharedKVReserved = await reserveSharedRequestBytes(
                    budget: kvBudget, requestID: id, tokenCount: worstCaseTokens, nativeBytes: nativeRequestBytes,
                profile: profile)
                try await checkFirstContentDeadline(
                    firstContentDeadline,
                    requestID: id,
                    sharedKVReserved: sharedKVReserved,
                    prefixCacheReceiptID: prefixCacheReceiptID,
                    ssdStaged: false,
                    readyReceiptRegistered: readyReceiptRegistered,
                    usageSignal: usageSignal)
                if sharedKVReserved {
                    emitPrefixCacheColdFallback(
                        requestId: id,
                        reason: "shared_kv_capacity",
                        capacityRefusal: true)
                }
            }
            guard sharedKVReserved else {
                if ssdReuseAttempted {
                    emitPrefixCacheColdFallback(
                        requestId: id,
                        reason: "shared_kv_capacity",
                        capacityRefusal: true)
                }
                if let prefixCacheReceiptID {
                    if ssdStaged {
                        await abandonPrefixStaging(requestID: prefixCacheReceiptID)
                    }
                    if readyReceiptRegistered {
                        discardPrefixReadyReceipt(requestID: prefixCacheReceiptID)
                    }
                    // The request ends here, so its demand hint is no longer
                    // needed (abandoning staging alone keeps it for a cold retry).
                    ssdHybridCheckpointStore?.discardDonationDemand(requestID: prefixCacheReceiptID)
                }
                usageSignal?.finalizeLookup(
                    failure: .capacity,
                    fallbackTier: prefixCacheFallbackTier)
                // As the service allowance above: refused before any stream
                // exists, so a streamed local request gets 503, not a 200 SSE
                // stream that fails at once. Nonthrowing callers still get the
                // message in-band.
                continuation.finish()
                OwnerMemoryAttempt.current?.sharedKVRefusedBytes =
                    nativeRequestBytes ?? requestReservationBytes(tokenCount: worstCaseTokens)
                throw MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(
                    "token_budget_exhausted: request requires \(worstCaseTokens) tokens " + Self.sharedKVNoHeadroom)
            }
        }

        // Expiry is authoritative even when projection policy will fail open.
        // This is the final check after every provider-owned suspension.
        try await checkFirstContentDeadline(
            firstContentDeadline,
            requestID: id,
            sharedKVReserved: sharedKVReserved,
            prefixCacheReceiptID: prefixCacheReceiptID,
            ssdStaged: ssdStaged,
            readyReceiptRegistered: readyReceiptRegistered,
            usageSignal: usageSignal)

        let isNativeTrackedEngine =
            (ownedEngine as? EngineV2)?.nativeShutdownExecutionContractID != nil
            || ownedEngine is CBv2NativeBlockEngine
        // An engine ID stays fenced until the request's checkpoint is published.
        // Where the terminal comes first, a seeded request names its random
        // stream instead of reusing an engine ID, so an identical one sent
        // right after the answer still draws the same tokens. A Mac pair's
        // workers draw from the engine ID, so its engine keeps the stable one.
        if terminalBeforeCheckpointPublication, !isNativeTrackedEngine,
            !(ownedEngine is DistributedCBv2Engine),
            let seed = cbv2Request.sampling.seed {
            cbv2Request.sampling.randomStream = Self.stableSeededRawId(
                seed: seed, promptTokens: promptTokens)
        }
        // Reserve the deterministic or monotonic ID before any admission
        // suspension. EngineV2Bridge+Identity defines collision handling.
        let cbv2Id = mintEngineRequestId(
            seed: cbv2Request.sampling.randomStream == nil ? cbv2Request.sampling.seed : nil,
            promptTokens: promptTokens)
        cbv2Request.id = cbv2Id
        // Own staging/reclamation can invalidate guards during preparation.
        // Bind the measurement interval only after every such suspension,
        // while the original exclusive lease still owns the whole Mac.
        if prefillEvidenceRecovery.owner == id {
            prefillEvidenceRecovery.bindEvidenceGuard(
                serviceBudget?.exclusiveEvidenceGuard(ownerID: serviceOwnerPrefix + ":" + id), ownerID: id)
        }
        let calibrationGuard: CBv2FirstContentEvidenceGuard?
        if modelCalibration.requests[id]?.width == 1 {
            if let captured = serviceBudget?.calibrationEvidenceGuard(ownerID: serviceOwnerPrefix + ":" + id) {
                calibrationGuard = captured
            } else {
                let invalid = CBv2FirstContentEvidenceGuard()
                invalid.invalidate()
                calibrationGuard = invalid
            }
        } else { calibrationGuard = nil }
        let nativeCausalMedia = nativeMediaMeasurementEligible(multimodal)
        let nativeMediaEvidence = nativeCausalMedia ? captureNativeMediaRateEvidence(requestID: id) : nil
        let prefillReceipt = EnginePrefillReceipt(activity: measurementActivity, model: modelId,
            deadlineRateEvidence: deadlineProfile == nil ? nil : serviceBudget?.captureDeadlineRateEvidence(),
            isolationGuard: prefillEvidenceRecovery.owner == id ? prefillEvidenceRecovery.evidenceGuard : calibrationGuard,
            measurementPurpose: measurementPurpose,
            calibrationCell: modelCalibration.requests[id],
            nativeCausalMedia: nativeCausalMedia,
            nativeRateEvidence: nativeMediaEvidence)
        let lookupFallbackTier = prefixCacheFallbackTier
        // A fresh cold cell in the same prompt domain supplies the counterfactual
        // cost. The synchronous engine callback proves real adoption, before a
        // terminal/cancellation actor hop can retire the authenticated receipt.
        let retentionReceipt: SSDCheckpointRetentionReceipt?
        if ssdStaged, let store = ssdHybridCheckpointStore, store.utilityRetentionEnabled,
            let receiptID = prefixCacheReceiptID, let stageMillis = completeCheckpointStageMillis,
            let rate = performanceMeasurements.freshIsolatedPrefillRate(promptTokens: promptTokens.count) {
            retentionReceipt = store.makeRetentionReceipt(
                requestID: receiptID, stageMillis: stageMillis, prefillTokensPerSecond: rate)
        } else {
            retentionReceipt = nil
        }
        cbv2Request.onPrefillCompleted = { [weak self, prefillReceipt, usageSignal, retentionReceipt] usage in
            retentionReceipt?.complete(usage)
            prefillReceipt.complete(usage)
            prefillProgress?.advance(to: usage.promptTokens)
            usageSignal?.recordPrefillCompletion(usage: usage, fallbackTier: lookupFallbackTier)
            Task { await self?.consumePrefillReceipt(id: id, receipt: prefillReceipt) }
        }
        // Accepted requests transfer interval ownership to active state or its
        // retirement owner. Rejected submissions release in this defer; a
        // transferred receipt ignores it until actual engine retirement.
        defer {
            if active[id]?.prefillReceipt !== prefillReceipt { prefillReceipt.end() }
        }
        // Native-tracked engines enforce their own retirement fencing, and a
        // seeded request without its own random stream reuses its engine ID:
        // neither takes the early terminal.
        cbv2Request.terminalPrecedesCheckpointPublication =
            (terminalBeforeCheckpointPublication || (writeDemand?.firstSightTokens ?? 0) > 0)
            && !isNativeTrackedEngine
            && (cbv2Request.sampling.seed == nil || cbv2Request.sampling.randomStream != nil)
        let engineRequest = cbv2Request
        pendingEngineIDs.insert(cbv2Id)
        idMap[id] = cbv2Id
        defer {
            if !retirementTransfer.isClaimed {
                pendingEngineIDs.remove(cbv2Id)
                if active[id] == nil, idMap[id] == cbv2Id {
                    idMap.removeValue(forKey: id)
                }
            }
        }

        // Hoisted so the profiler can name the deadline mode; pure function of
        // bridge state, no suspension between here and the submit below.
        let deadlineAdmission: CBv2FirstTokenDeadlineAdmission?
        var deadlinePrefillRateSource: DeadlinePrefillRateSource?
        do {
            deadlineAdmission = try firstTokenDeadlineAdmission(
                deadline: firstContentDeadline, multimodal: multimodal,
                requestID: id, promptTokens: promptTokens.count, promptWork: promptWork,
                nativeMediaEvidence: nativeMediaEvidence, prefillRateSource: &deadlinePrefillRateSource)
        } catch {
            // The capability check is after shared-KV/prefix preparation.
            // Preserve the existing cold-refusal unwind before returning.
            await releasePreSubmitResources(
                requestID: id,
                sharedKVReserved: sharedKVReserved,
                prefixCacheReceiptID: prefixCacheReceiptID,
                ssdStaged: ssdStaged,
                readyReceiptRegistered: readyReceiptRegistered,
                usageSignal: usageSignal,
                failure: .policy)
            continuation.yield(.error(EngineV2Translation.admissionErrorMessage(for: error)))
            continuation.finish()
            return stream
        }
        if let profile {
            // Profiler engine-submit snapshot: ONE lock for the stamp and the
            // whole occupancy posture at the submit boundary.
            let snapshot = capacitySnapshot()
            let queuedOthers = max(0, queuedPrefillTokens - promptTokens.count)
            let deadlineMode: DeadlineMode
            if firstContentDeadline == nil {
                deadlineMode = .none
            } else if deadlineAdmission != nil {
                deadlineMode = .projected
            } else {
                deadlineMode = .legacy
            }
            let mtpActive = mtpActivationStatus.active
            let cap = partialPrefillCap
            profile.update { f, now in
                f.mark(.engineSubmit, offsetUs: now)
                f.set(.runningAtAdmit, Int64(snapshot.activeRequests))
                f.set(.waitingAtAdmit, Int64(snapshot.waitingRequests))
                f.set(.kvBytesInUseAtAdmit, Int64(snapshot.kvBytesInUse))
                f.set(.kvBytesCapacity, Int64(snapshot.kvBytesCapacity))
                f.set(.stepsAtSubmit, Int64(snapshot.stepsExecuted))
                f.set(.queuedPrefillTokensAtAdmit, Int64(queuedOthers))
                f.set(.mtpActive, mtpActive)
                if let cap { f.set(.partialPrefillCap, Int64(cap)) }
                f.deadlineMode = deadlineMode
            }
        }

        let events: AsyncStream<CBv2Event>
        var nativeRetirement: CBv2RequestRetirement?
        // Ordinary submission registers synchronously; atomic submission
        // replaces this with the engine-queue commit instant returned by the
        // admission transaction.
        var engineAdmittedAt = ContinuousClock.now
        // A pair's first-token allowance as its engine arms it, also for a
        // request without a coordinator budget (the wedge monitor's backstop).
        // The owner's local request has none (`RouteLimits.FirstToken`):
        // its request deadline bounds it, and the pair's collective progress
        // limit still ends a stalled rank.
        var distributedFirstTokenAllowance: ContinuousClock.Instant?
        guard canSubmitWithNativeOwner(), let engine = ownedEngine else {
            await releasePreSubmitResources(
                requestID: id,
                sharedKVReserved: sharedKVReserved,
                prefixCacheReceiptID: prefixCacheReceiptID,
                ssdStaged: ssdStaged,
                readyReceiptRegistered: readyReceiptRegistered,
                usageSignal: usageSignal,
                failure: .policy)
            continuation.yield(.error("request queue full: engine is shutting down"))
            continuation.finish()
            return stream
        }
        profile?.beginDeadlineDecision(
            deadline: firstContentDeadline, admission: deadlineAdmission,
            bypassReason: deadlineAdmission == nil
                ? deadlineProjectionBypassReason(
                    deadline: firstContentDeadline, isMultimodal: multimodal != nil)
                : nil,
            prefillRateSource: deadlinePrefillRateSource)
        let distributed = engine as? DistributedCBv2Engine
        // What this route gets from the engine the request is submitted to, decided in one place.
        let limits = RoutePolicy.limits(for: route, at: distributed == nil ? .oneMac : .pair)
        // The owner's request on a pair runs for the worker protocol's hour, not the setup's request timeout.
        let distributedRequestTimeout: Duration? = switch limits.requestDeadline {
        case .protocolHour: DistributedCBv2Engine.ownerRequestTimeout
        case .setupRequestTimeout, .enginesOwn: nil
        }
        let originContext = distributed?.deadlineContext(receivedAt: distributedOrigin,
                                                         firstTokenDeadline: firstContentDeadline?.instant,
                                                         requestTimeout: distributedRequestTimeout,
                                                         ownerRequest: limits.context.servesOwner)
        let firstTokenPolicy: DistributedFirstTokenBudgetPolicy? = switch limits.firstToken {
        case .pairAllowance: distributedFirstTokenBudgetPolicy
        case .noAllowance: nil
        }
        do {
            let selectedContext = try originContext.map { original in
                let bounded = distributedDeadlineContext.map { original.restricted(to: $0) } ?? original
                return try firstTokenPolicy.map { policy in
                    try policy.restricting(bounded, receivedAt: distributedOrigin,
                                           inputTokenCount: promptTokens.count)
                } ?? bounded
            }
            distributedFirstTokenAllowance = selectedContext.map { context in
                context.firstTokenDeadline.map { min($0, context.generationDeadline) } ?? context.generationDeadline
            }
            if let distributed, let selectedContext, let httpResponse {
                // Actual token count and trusted origin have selected this
                // absolute deadline. Bind before reserve/start; no fresh budget.
                try httpResponse.bind(deadline: selectedContext.firstTokenDeadline) { [weak distributed] in
                    // Never block a writer/timer on a synchronous engine queue.
                    distributed?.queue.async { [weak distributed] in distributed?.cancel(cbv2Id) }
                }
            }
            if let admission = deadlineAdmission {
                // The engine's serialized closure compares projection against
                // this same absolute deadline. A second task-group race would
                // cancel after commit and hide the generation-bound retirement
                // handle needed to transfer resource ownership safely.
                let result: CBv2FirstTokenDeadlineResult
                if let distributed, let selectedContext {
                    result = try await distributed.submit(engineRequest, firstTokenDeadline: admission,
                                                          deadlineContext: selectedContext)
                } else {
                    result = try await engine.submit(
                        engineRequest,
                        firstTokenDeadline: admission)
                }
                switch result {
                case .admitted(let stream, let projectedWork, let admittedAt, let retirement):
                    prefillEvidenceRecovery.admit(id)
                    deadlineRefusalStreak.recordAdmission()
                    profile?.observeDeadlineDecision(
                        .accepted, work: projectedWork, deadline: firstContentDeadline)
                    if Task.isCancelled || pendingCancellationIDs.contains(id) {
                        profile?.stopDeadlineContinuation(.cancelled)
                        engine.cancel(cbv2Id)
                        // Admitted, then torn down: an in-flight engine step
                        // may already have produced a token before the cancel
                        // was processed, so `tokens_after_cancel` is OMITTED
                        // here (never a fabricated 0 — see
                        // `recordCancelledBeforeGeneration`).
                        transferPreSubmitRetirement(
                            retirementTransfer,
                            requestID: id,
                            engineID: cbv2Id,
                            stream: stream,
                            retirement: retirement,
                            prefillReceipt: prefillReceipt,
                            sharedKVReserved: sharedKVReserved,
                            prefixCacheReceiptID: prefixCacheReceiptID,
                            ssdStaged: ssdStaged,
                            readyReceiptRegistered: readyReceiptRegistered,
                            usageSignal: usageSignal,
                            failure: .policy)
                        throw CancellationError()
                    }
                    do {
                        try firstContentDeadline?.check()
                    } catch {
                        profile?.stopDeadlineContinuation(.expired)
                        engine.cancel(cbv2Id)
                        // Admission committed at the deadline boundary. Keep
                        // provider-global reservations until the generation-
                        // bound engine acknowledgement proves the row and KV
                        // ownership are gone. A watchdog terminal alone is not
                        // that acknowledgement.
                        transferPreSubmitRetirement(
                            retirementTransfer,
                            requestID: id,
                            engineID: cbv2Id,
                            stream: stream,
                            retirement: retirement,
                            prefillReceipt: prefillReceipt,
                            sharedKVReserved: sharedKVReserved,
                            prefixCacheReceiptID: prefixCacheReceiptID,
                            ssdStaged: ssdStaged,
                            readyReceiptRegistered: readyReceiptRegistered,
                            usageSignal: usageSignal,
                            failure: .capacity)
                        throw error
                    }
                    events = stream
                    // Atomic admission transfers a generation-bound retirement
                    // handle even for non-native engines. The pump must retain
                    // shared service/KV ownership after an early terminal.
                    nativeRetirement = retirement
                    engineAdmittedAt = admittedAt
                    if let profile {
                        // The engine's commit instant is on the deadline
                        // (continuous) clock: convert into the suspending
                        // anchor's domain (µs window, no sleep possible) and
                        // clamp ≥ engine_submit for the wire order invariant.
                        let admittedOffset = profile.offsetUs(
                            of: profile.suspendingInstant(fromContinuous: admittedAt))
                        let remainingUs = firstContentDeadline.map {
                            RequestProfileBuilder.budgetRemainingUs(
                                $0.remainingDuration(now: admittedAt))
                        }
                        profile.update { f, _ in
                            f.mark(.engineAdmitted,
                                   offsetUs: max(admittedOffset, f.offset(.engineSubmit) ?? 0))
                            if case .bounded(let work, let serviceDuration) = projectedWork {
                                f.set(.projectedPrefillTokens, Int64(work.prefillTokens))
                                f.set(.projectedDecodeTokens, Int64(work.decodeTokens))
                                f.set(.projectedServiceUs,
                                      RequestProfileBuilder.microseconds(serviceDuration))
                            }
                            if let remainingUs { f.set(.budgetRemainingAtAdmitUs, remainingUs) }
                        }
                    }
                case .deadlineUnreachable(let projectedWork):
                    profile?.observeDeadlineDecision(
                        .deadlineUnreachable, work: projectedWork, deadline: firstContentDeadline)
                    recordDeadlineRefusal(requestID: id, promptTokens: promptTokens.count,
                        deadline: firstContentDeadline, policy: admission, work: projectedWork)
                    if Task.isCancelled || pendingCancellationIDs.contains(id) {
                        profile?.stopDeadlineContinuation(.cancelled)
                        // Refused at admission after a latched cancel: nothing
                        // was generated, record the explicit 0 (see the
                        // `.admitted` teardown above).
                        recordCancelledBeforeGeneration(profile)
                        throw CancellationError()
                    }
                    throw PreContentDeadlineFailure.deadlineUnreachable
                }
            } else {
                // Projection fails open when mode is off, no isolated rate has
                // been measured, or media makes token projection incomplete.
                // Absolute expiry does not: it was checked immediately above.
                if prefillEvidenceRecovery.owner == id {
                    let submitted = try submitPrefillEvidenceRecovery(
                        engineRequest, requestID: id, deadline: firstContentDeadline)
                    events = submitted.events
                    nativeRetirement = submitted.retirement
                } else if let native = engine as? CBv2NativeBlockEngine {
                    let submitted = try native.submitWithRetirement(engineRequest)
                    events = submitted.events
                    nativeRetirement = submitted.retirement
                } else if modelCalibration.requests[id]?.continuation == true {
                    // Prefill only, at the lowest priority. The engine admits it
                    // only while it holds no other stream and cancels it on any
                    // arrival; a refusal here unwinds like a cancelled submit.
                    guard distributed == nil, let autoregressive = engine as? EngineV2,
                        autoregressive.nativeShutdownExecutionContractID == nil,
                        let submitted = try autoregressive.submitContinuation(engineRequest)
                    else { throw CancellationError() }
                    events = submitted
                } else if let autoregressive = engine as? EngineV2,
                    autoregressive.nativeShutdownExecutionContractID != nil || modelCalibration.requests[id] != nil
                        || engineRequest.terminalPrecedesCheckpointPublication {
                    // An early terminal leaves rows owned: release capacity at retirement.
                    let submitted = try autoregressive.submitWithRetirement(engineRequest)
                    events = submitted.events
                    nativeRetirement = submitted.retirement
                } else if let distributed, let selectedContext {
                    // Without a projected admission the engine still enforces
                    // the origin-anchored deadlines selected above. A bare
                    // submit would start a fresh budget with no first-token limit.
                    // Awaited, never waited for on this actor: the pair's
                    // reservations run one after another, each for up to 30 s,
                    // and cancels and capacity reads need this actor meanwhile.
                    let submitted = try await distributed.submitAwaitingQueue(
                        engineRequest, deadlineContext: selectedContext, requestTimeout: distributedRequestTimeout)
                    events = submitted.events
                    if clusterQwenMedia != nil { nativeRetirement = submitted.retirement }
                } else {
                    events = try engine.submit(engineRequest)
                }
                deadlineRefusalStreak.recordAdmission()
                profile?.observeDeadlineDecision(.accepted, deadline: firstContentDeadline)
                if prefillEvidenceRecovery.owner == id {
                    do {
                        try Task.checkCancellation()
                        if pendingCancellationIDs.contains(id) { throw CancellationError() }
                        try firstContentDeadline?.check()
                    } catch {
                        let continuation: DeadlineContinuation = error is CancellationError ? .cancelled : .expired
                        profile?.stopDeadlineContinuation(continuation)
                        engine.cancel(cbv2Id)
                        transferPreSubmitRetirement(
                            retirementTransfer, requestID: id, engineID: cbv2Id,
                            stream: events, retirement: nativeRetirement ?? .acknowledged,
                            prefillReceipt: prefillReceipt, sharedKVReserved: sharedKVReserved,
                            prefixCacheReceiptID: prefixCacheReceiptID, ssdStaged: ssdStaged,
                            readyReceiptRegistered: readyReceiptRegistered,
                            usageSignal: usageSignal, failure: Self.prefixCacheFailureClass(for: error))
                        throw error
                    }
                }
                if let profile {
                    // Evaluated AFTER the submit returned: the deadline may
                    // have expired meanwhile, hence the zero clamp.
                    let remainingUs = firstContentDeadline.map {
                        RequestProfileBuilder.budgetRemainingUs($0.remainingDuration())
                    }
                    profile.update { f, now in
                        f.mark(.engineAdmitted, offsetUs: max(now, f.offset(.engineSubmit) ?? 0))
                        if let remainingUs { f.set(.budgetRemainingAtAdmitUs, remainingUs) }
                    }
                }
            }
            httpResponse?.applyPendingCancellation()
        } catch let cancellation as CBv2FirstTokenAdmissionCancellation {
            prefillEvidenceRecovery.admit(id)
            deadlineRefusalStreak.recordAdmission()
            // This exception proves acceptance but carries no projected work.
            profile?.observeDeadlineDecision(
                .accepted, deadline: firstContentDeadline, continuation: .cancelled)
            engine.cancel(cbv2Id)
            // Post-admission cancellation: same rule as the `.admitted`
            // teardown above — the field stays absent.
            transferPreSubmitRetirement(
                retirementTransfer,
                requestID: id,
                engineID: cbv2Id,
                stream: cancellation.stream,
                retirement: cancellation.retirement,
                prefillReceipt: prefillReceipt,
                sharedKVReserved: sharedKVReserved,
                prefixCacheReceiptID: prefixCacheReceiptID,
                ssdStaged: ssdStaged,
                readyReceiptRegistered: readyReceiptRegistered,
                usageSignal: usageSignal,
                failure: .policy)
            throw CancellationError()
        } catch {
            if error is CancellationError {
                profile?.observeDeadlineDecision(
                    .cancelled, deadline: firstContentDeadline, continuation: .cancelled)
            }
            // No event pump owns rejected submissions. Release once here unless
            // a committed generation transferred ownership to retirement.
            if !retirementTransfer.isClaimed {
                await releasePreSubmitResources(
                    requestID: id,
                    sharedKVReserved: sharedKVReserved,
                    prefixCacheReceiptID: prefixCacheReceiptID,
                    ssdStaged: ssdStaged,
                    readyReceiptRegistered: readyReceiptRegistered,
                    usageSignal: usageSignal,
                    failure: Self.prefixCacheFailureClass(for: error))
            }
            // A distributed first-token budget spent before admission is the
            // same pre-content refusal as an unreachable coordinator deadline.
            if error as? DistributedRequestDeadlineError == .firstTokenExpired {
                throw PreContentDeadlineFailure.deadlineUnreachable
            }
            if let failure = error as? PreContentDeadlineFailure { throw failure }
            if error is CancellationError { throw CancellationError() }
            // Admission failure. The message keeps the canonical
            // `token_budget_exhausted:` prefix contract so
            // `fromSchedulerMessage` classifies it as a retryable capacity
            // error (429/503) exactly as the legacy engine's rejections.
            let message = EngineV2Translation.admissionErrorMessage(for: error, distributedProfile: distributed?.profile,
                                                                    route: route)
            let typed = MultiModelBatchSchedulerEngineError.fromSchedulerMessage(message)
            // Refusals are typed, as on one Mac: thrown before any stream
            // exists, so a streamed request gets its status rather than a 200
            // that fails at once ("Response generation failed": a long prompt
            // to a Gemma 4 pair on the leader's local API, a DevNet pair, 2026-11-08).
            // - Memory: the 503, on this Mac (a paged slot's only memory gate,
            //   a request that can never fit its grant) and on a pair (both
            //   Macs' memory now).
            // - A pair's refusal of this request by its limits: its typed 400.
            // - Anything else a pair refuses on its own API, whose HTTP writer
            //   has no native terminal to report.
            // Nonthrowing callers still get the message in-band.
            let refusedBeforeStream = switch typed {
            case .tokenBudgetExhausted: true
            case .distributedRequestRefused: distributed != nil
            default: distributed != nil && httpResponse != nil
            }
            if refusedBeforeStream, !retirementTransfer.isClaimed {
                continuation.finish()
                throw typed
            }
            continuation.yield(.error(message))
            continuation.finish()
            return stream
        }

        active[id] = ActiveRequestState(
            promptTokens: promptTokens.count,
            maxTokens: cbv2Request.maxTokens,
            submittedAt: engineAdmittedAt,
            profile: profile,
            prefillReceipt: prefillReceipt,
            darkbloomRequestId: MeFirstDarkbloomRequest.id,
            isLocalRequest: EngineV2RequestUsageSignal.localRequest != nil && MeFirstDarkbloomRequest.id == nil,
            priority: cbv2Request.priority
        )
        if fairnessPermitHeld { schedulingFairnessPromotedIDs.remove(id) }
        fairnessPermitHeld = false
        consumePrefillReceipt(id: id, receipt: prefillReceipt)
        // Me first: while the owner's request waits in the queue, Darkbloom work still queued gives way.
        if let makeRoom = MeFirstOwnerRequest.makeRoom { watchOwnerWait(id: id, makeRoom: makeRoom) }
        // Wedge instrumentation: the request is now in the engine's hands.
        wedgeMonitor.recordAdmit(
            now: .now, id: id, firstTokenDeadline: distributedFirstTokenAllowance ?? firstContentDeadline?.instant)

        // Emit one engagement event for an accepted media request.
        if multimodal != nil {
            emitVisionSubmitTelemetry(requestId: id, mediaKind: mediaKind)
        }

        // A streamed request on this Mac's API, and the owner's streamed or not, returns (and sends its response
        // head) only once the engine admits it, so an end before admission for this Mac's memory is answered with
        // the memory 503, or, for the owner's, waits and is submitted again (`holdHeadUntilAdmitted`,
        // `submittingOwnerRequest`). Its prompt progress starts there too. A pair's API, whose queue is before its
        // engine, says its prompt now.
        // Held before the pump starts, so the pump's terminal finds it (`recordHeadHoldRefusal`).
        let holdsOwnerHead = switch limits.engineQueue {
        case .heldAndSubmittedAgain: true
        case .endsWithTheEnginesLease, .noQueue: false
        }
        let holdsHead = (prefillProgress != nil || holdsOwnerHead) && distributed == nil && LocalHeadHold.enabled
        if holdsHead {
            heldHeads[id] = .waiting
        } else {
            prefillProgress?.accept(promptTokens: promptTokens.count)
        }

        // The pump owns these resources through engine terminal; each cache
        // manages pending durable publication and receipt retention.
        // Returning from submit is not retirement.
        pumpOwnsPrefixResources = true
        runPump(
            id: id, events: events, continuation: continuation,
            holdsSharedReservation: sharedKVReserved,
            stopSequences: cbv2Request.stopStrings,
            stopStringScope: cbv2Request.stopStringScope,
            usageSignal: usageSignal,
            prefixCacheReceiptID: prefixCacheReceiptID,
            readyReceiptRegistered: readyReceiptRegistered,
            profile: profile,
            nativeRetirement: nativeRetirement,
            terminalPrecedesPublication: engineRequest.terminalPrecedesCheckpointPublication,
            httpResponse: distributed == nil ? nil : httpResponse,
            prefillProgress: prefillProgress,
            loopGuard: loopGuard,
            reasoningSpan: usageSignal == nil ? nil
                : ReasoningSpanCounter(tokenizer: tokenizer.inner, promptTokens: promptTokens)
        )

        let bridge = self
        continuation.onTermination = { @Sendable termination in
            if case .cancelled = termination {
                Task { await bridge.cancel(requestId: id) }
            }
        }
        if holdsHead {
            do {
                try await holdHeadUntilAdmitted(id: id, until: ownerWaitEnd)
            } catch {
                // The hold's own end (the engine's, its bound, or the client leaving) already settled the request: the
                // dropped stream's termination must not cancel a later attempt under the same id.
                continuation.onTermination = nil
                throw error
            }
            LocalTTFTTrace.current?.markHeadReleased()
            // The engine has admitted the prompt: it says so until its first token.
            prefillProgress?.accept(promptTokens: promptTokens.count)
        }
        return stream
    }

    private static func prefixCacheFailureClass(
        for error: Error
    ) -> PrefixCacheLookupFailureClass {
        (error is CBv2KVError || error is PreContentDeadlineFailure) ? .capacity : .policy
    }

    /// A native-tracked engine refuses token constraints and logprob rows
    /// unless its contract qualifies them (`EngineV2.acceptsTokenConstraints`,
    /// `EngineV2.acceptsLogprobRows`: GLM5-Next, not MiMo), at submit
    /// (`EngineV2.validateRequest`) with an
    /// SDK-internal error this bridge could report only as a generation
    /// failure: an untyped 500 that strikes the coordinator's inference-error
    /// breaker for every request of the model's shape. Refuse those requests
    /// first, as a typed client error.
    func nativeOutputControlRefusal(
        request: ChatCompletionRequest, tokenConstraint: (any CBv2TokenConstraint)?
    ) -> String? {
        let engine = ownedEngine as? EngineV2
        return Self.nativeOutputControlRefusal(
            nativeTracked: engine?.nativeShutdownExecutionContractID != nil,
            capturesLogprobs: engine?.acceptsLogprobRows ?? true,
            runsConstraints: engine?.acceptsTokenConstraints ?? true,
            topLogprobs: EngineV2Translation.topLogprobs(
                logprobs: request.logprobs, topLogprobs: request.top_logprobs),
            constrained: tokenConstraint != nil)
    }

    static func nativeOutputControlRefusal(
        nativeTracked: Bool, capturesLogprobs: Bool, runsConstraints: Bool = false, topLogprobs: Int,
        constrained: Bool
    ) -> String? {
        guard nativeTracked else { return nil }
        let prefix = EngineV2Translation.unsupportedOutputControlPrefix
        if topLogprobs != 0 && !capturesLogprobs {
            return "\(prefix): this model's engine does not return logprobs"
        }
        if constrained && !runsConstraints {
            return "\(prefix): this model's engine does not run constrained decoding"
        }
        return nil
    }
}
