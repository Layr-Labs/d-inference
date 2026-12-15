// Copyright © 2026 Eigen Labs.

import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXVLM

/// Unregistered assembly over the actual installed Super language and image towers.
/// The existing owner still performs identity verification, slot publication, LOAD
/// admission and atomic request acquisition. This builder does none of those jobs.
enum NemotronSuperLocalBridgeBuilder {
    enum Failure: Error {
        case unloaded, loadAdmissionLost, unsupportedSizing, retirementIncomplete
        /// `maxConcurrentKey` is malformed or above the owner's limit.
        case invalidConcurrency
        /// `NemotronSuperVideoFeatures.pruningKey` is not a rate in [0, 1).
        case invalidVideoPruning
    }

    /// Must be retained by the slot owner while its bridge is reachable. Transfer
    /// the installation here; callers must not keep mutable model aliases or close
    /// the installation independently. An abandoned owner never refunds residency.
    final class Owner: @unchecked Sendable {
        let bridge: EngineV2Bridge
        /// The one model id every route of this owner serves.
        let modelID: String
        private let lock = NSLock()
        private var installed: NemotronSuperInstallation.Installed?
        private var closing: Task<Void, Error>?
        private let tokenizer: TokenizerHandle
        private let budget: GlobalKVCacheBudget
        private let contextLength: Int
        private var imageBinding: NemotronSuperLocalImageBinding?
        private var textBinding: NemotronSuperLocalBinding?
        private var imageFaults: [(NativeConstructionScope, WholeMacUnboundedActivity)] = []
        /// Video arrays a failed fence left in flight; the SDK scope keeps its
        /// own arrays, these stay with the owner until restart.
        private var videoFaultArrays: [MLXArray] = []
        private var quarantine: Owner?
        private var localRequestsAdmitted = 0
        /// Admitted requests whose answer has ended (`noteLocalAnswerEnded`).
        private var localAnswersEnded = 0
        /// Admitted media requests streaming their answer: first chunk sent,
        /// answer not ended (`noteLocalFirstChunk`).
        private var localMediaStreaming = 0
        /// The one request waiting for an admission, if any; a free admission
        /// goes to it first.
        private var localWaiter: UUID?
        /// Recent media admission-to-first-chunk times, newest last.
        private var mediaFirstChunks: [Duration] = []
        /// Every admission so far: a request ran alone while none followed its own.
        private var localAdmissions = 0
        private var firstContentPace = NemotronSuperFirstContentPace()
        /// `firstContentRefusalKey`: refuse at once a request the pace says
        /// cannot reach first content before its forwarded deadline.
        let refusesUnreachableFirstContent: Bool
        let speculates: Bool
        /// Requests the bridge serves at once; one unless batched decode is on.
        let maximumLocalRequests: Int
        /// Opt-in image rows, bounded below the owner's width to leave room for text.
        let maximumConcurrentImages: Int
        /// Whether a request with one video takes one of those rows
        /// (`concurrentVideoKey`); otherwise a video runs alone.
        let videoSharesMediaRows: Bool
        let prefill: NemotronSuperLocalPrefill.Policy
        /// The owner's prefill activation reservation in the shared budget,
        /// held from before the first request until native retirement.
        let prefillLaneBytes: Int
        private let prefillLaneID: String
        /// The engine's resident checkpoint bank budget, reserved in the shared
        /// budget like the lane; zero without prefix reuse.
        let prefixBankBytes: Int
        private let prefixBankID: String?
        /// Every request's decode-row workspace, reserved in the shared budget
        /// like the lane (the paged bridge reserves no request bytes); zero
        /// without a row quote.
        let decodeRowsBytes: Int
        private let decodeRowsID: String?
        /// Speculating owners: the assistant's round work and the captured
        /// verify windows, sized once per engine (`ownerBytes` of the engine's
        /// MTP admission) and reserved in the shared budget like the lane.
        let mtpRoundBytes: Int
        private let mtpRoundID: String?
        /// The shared-budget bytes reserved beside the KV grant: the lane, the
        /// decode rows and any round. The bank is carved from the grant.
        var reservedBesideGrantBytes: Int { prefillLaneBytes + decodeRowsBytes + mtpRoundBytes }
        /// EVS pruning rate of video requests (`NemotronSuperVideoFeatures.pruningKey`).
        let videoPruningRate: Double

        fileprivate init(bridge: EngineV2Bridge, modelID: String, installed: NemotronSuperInstallation.Installed,
                         tokenizer: TokenizerHandle, budget: GlobalKVCacheBudget, contextLength: Int,
                         speculates: Bool, maximumLocalRequests: Int, maximumConcurrentImages: Int,
                         videoSharesMediaRows: Bool,
                         prefill: NemotronSuperLocalPrefill.Policy, prefillLaneID: String,
                         prefillLaneBytes: Int, prefixBankID: String?, prefixBankBytes: Int,
                         decodeRowsID: String?, decodeRowsBytes: Int,
                         mtpRoundID: String?, mtpRoundBytes: Int, videoPruningRate: Double,
                         refusesUnreachableFirstContent: Bool) {
            self.bridge = bridge
            self.modelID = modelID
            self.installed = installed
            self.tokenizer = tokenizer; self.budget = budget; self.contextLength = contextLength
            self.speculates = speculates
            self.maximumLocalRequests = maximumLocalRequests
            self.maximumConcurrentImages = maximumConcurrentImages
            self.videoSharesMediaRows = videoSharesMediaRows
            self.prefill = prefill
            self.prefillLaneID = prefillLaneID; self.prefillLaneBytes = prefillLaneBytes
            self.prefixBankID = prefixBankID; self.prefixBankBytes = prefixBankBytes
            self.decodeRowsID = decodeRowsID; self.decodeRowsBytes = decodeRowsBytes
            self.mtpRoundID = mtpRoundID; self.mtpRoundBytes = mtpRoundBytes
            self.videoPruningRate = videoPruningRate
            self.refusesUnreachableFirstContent = refusesUnreachableFirstContent
        }

        var imageServiceBudget: WholeMacServiceBudget { budget.serviceBudget }
        var hasRetainedImageFault: Bool { lock.withLock { !imageFaults.isEmpty } }

        /// Dedicated local owner only; no external acquisition closure can bind
        /// another slot's installation, tokenizer, lease or bridge by model name.
        func localImageBinding() throws -> NemotronSuperLocalImageBinding {
            return try lock.withLock {
                guard closing == nil, imageFaults.isEmpty, installed != nil else {
                    throw Failure.retirementIncomplete
                }
                if let imageBinding { return imageBinding }
                let binding = NemotronSuperLocalImageBinding(owner: self,
                    budget: budget, contextLength: contextLength)
                imageBinding = binding
                return binding
            }
        }

        /// The owner's single text binding on its own bridge and tokenizer. No
        /// registry lease or slot is manufactured; acquisition refuses once the
        /// owner closes or retains a fault. `closeAfterDrain` drains it first.
        func localTextBinding() throws -> NemotronSuperLocalBinding {
            try lock.withLock {
                guard closing == nil, imageFaults.isEmpty, installed != nil else {
                    throw Failure.retirementIncomplete
                }
                if let textBinding { return textBinding }
                let bridge = self.bridge, tokenizer = self.tokenizer
                let binding = NemotronSuperLocalBinding(modelID: modelID, acquire: { [weak self] model in
                    guard let self, self.acceptsLocalWork else { throw Failure.retirementIncomplete }
                    return .init(tokenizer: tokenizer,
                        releaseToken: OneShotRelease(release: { _ in }, modelId: model),
                        modelType: "nemotron_h_omni", engineV2Bridge: bridge)
                }, reusesTextPrefixes: prefixBankBytes > 0 || bridge.ssdHybridCheckpointStore != nil)
                textBinding = binding
                return binding
            }
        }

        /// One admitted local request's progress, as the owner's admission
        /// waits read it. Its flags change only under the owner's lock.
        final class LocalRequestProgress: @unchecked Sendable {
            let isMedia: Bool
            fileprivate var streaming = false
            fileprivate var answerEnded = false
            fileprivate var finished = false
            /// First-content evidence (`beginLocalRequest`): when the owner
            /// admitted the request, whether nothing else was admitted then,
            /// the admission count at that moment, the coordinator's deadline,
            /// and the prompt's tokens and kind once rendered.
            fileprivate var admittedAt: ContinuousClock.Instant?
            fileprivate var admittedAlone = false
            fileprivate var admissionsAtStart = 0
            fileprivate var firstContentDeadline: ContinuousClock.Instant?
            fileprivate var promptTokens = 0
            fileprivate var kind = NemotronSuperFirstContentPace.Kind.text

            init(isMedia: Bool) { self.isMedia = isMedia }
        }

        private enum LocalAdmission { case admitted, waiting, refused }

        /// Admits a local HTTP request, text or image, while fewer than
        /// `maximumLocalRequests` are admitted and no request waits for an
        /// admission. Each admission is returned once by `finishLocalRequest`,
        /// only after its work returned, which follows native retirement.
        func admitLocalRequest() -> Bool {
            lock.withLock {
                guard localRequestsAdmitted < maximumLocalRequests, localWaiter == nil else { return false }
                noteAdmission()
                return true
            }
        }

        /// As `admitLocalRequest()`, but a full owner may hold this request,
        /// one at a time, instead of refusing it at once:
        /// - for up to `finishing` while every admitted request's answer has
        ///   ended and only settlement is left;
        /// - until `stackedUntil` while every admitted request is a media
        ///   request already streaming its answer, or has ended, on an owner
        ///   serving one request at a time. A wider owner leaves stacked waits
        ///   to the image binding, which keeps a slot free for text; at the
        ///   owner they would end in a refusal there.
        /// A free admission goes to the waiting request before any newcomer;
        /// a request that finds another waiting is refused at once. `cancelled`
        /// (or task cancellation) ends the wait without an admission.
        func admitLocalRequest(waitingUpTo finishing: Duration,
                               stackedUntil: ContinuousClock.Instant? = nil,
                               cancelled: @escaping @Sendable () -> Bool = { false }) async -> Bool {
            let finishingEnd = ContinuousClock.now + finishing
            let id = UUID()
            defer { lock.withLock { if localWaiter == id { localWaiter = nil } } }
            while true {
                let now = ContinuousClock.now
                let verdict: LocalAdmission = lock.withLock {
                    let next = localWaiter == nil || localWaiter == id
                    if next, localRequestsAdmitted < maximumLocalRequests {
                        noteAdmission()
                        if localWaiter == id { localWaiter = nil }
                        return .admitted
                    }
                    guard next else { return .refused }
                    let settling = now < finishingEnd && localAnswersEnded >= localRequestsAdmitted
                    let stacked = maximumLocalRequests == 1 && stackedUntil.map { now < $0 } == true
                        && localAnswersEnded + localMediaStreaming >= localRequestsAdmitted
                    guard settling || stacked else { return .refused }
                    localWaiter = id
                    return .waiting
                }
                switch verdict {
                case .admitted: return true
                case .refused: return false
                case .waiting:
                    try? await Task.sleep(for: .milliseconds(5))
                    if Task.isCancelled || cancelled() { return false }
                }
            }
        }

        /// Fewer than `maximumLocalRequests` are admitted: a request arriving
        /// now, text included, would be admitted.
        var hasFreeLocalAdmission: Bool {
            lock.withLock { localRequestsAdmitted < maximumLocalRequests }
        }

        /// An admitted request sent its first chunk: a media request's answer
        /// is streaming and ends soon.
        func noteLocalFirstChunk(_ progress: LocalRequestProgress, now: ContinuousClock.Instant = .now) {
            lock.withLock {
                guard !progress.streaming, !progress.answerEnded, !progress.finished else { return }
                progress.streaming = true
                if progress.isMedia { localMediaStreaming += 1 }
                // Only coordinator requests (a forwarded deadline) are evidence.
                if let admittedAt = progress.admittedAt, progress.firstContentDeadline != nil, ranAlone(progress) {
                    firstContentPace.recordAnswer(promptTokens: progress.promptTokens, kind: progress.kind,
                                                  firstChunkAfter: now - admittedAt, at: now)
                }
            }
        }

        /// An admitted request's answer has ended (its terminal reached the
        /// HTTP relay); its settlement and `finishLocalRequest` follow.
        func noteLocalAnswerEnded(_ progress: LocalRequestProgress) {
            lock.withLock {
                guard !progress.answerEnded, !progress.finished else { return }
                if progress.isMedia, progress.streaming { localMediaStreaming -= 1 }
                progress.answerEnded = true
                localAnswersEnded += 1
            }
        }

        /// Returns one admission. `progress` is the request's progress, if any
        /// was noted for it; `firstContentTimedOut` says the coordinator
        /// cancelled it for its first-content timeout
        /// (`InferenceEarlyEndCause.isFirstContentTimeout`).
        func finishLocalRequest(_ progress: LocalRequestProgress? = nil, firstContentTimedOut: Bool = false,
                                now: ContinuousClock.Instant = .now) {
            lock.withLock {
                localRequestsAdmitted -= 1
                guard let progress, !progress.finished else { return }
                progress.finished = true
                // The coordinator gave up on it with no first chunk: a miss, if
                // it ran alone. Any other end is not.
                if firstContentTimedOut, !progress.streaming, !progress.answerEnded,
                   let admittedAt = progress.admittedAt, let deadline = progress.firstContentDeadline,
                   ranAlone(progress) {
                    firstContentPace.recordMiss(promptTokens: progress.promptTokens, kind: progress.kind,
                                                budget: deadline - admittedAt, at: now)
                }
                if progress.answerEnded {
                    localAnswersEnded -= 1
                } else if progress.isMedia, progress.streaming {
                    localMediaStreaming -= 1
                }
            }
        }

        /// Records one media request's time from its image-binding admission
        /// to its first chunk.
        func recordMediaFirstChunk(_ elapsed: Duration) {
            lock.withLock {
                mediaFirstChunks.append(elapsed)
                if mediaFirstChunks.count > NemotronSuperServingPolicy.mediaFirstChunkSamples {
                    mediaFirstChunks.removeFirst()
                }
            }
        }

        /// The longest of the owner's recent media first-chunk times, never
        /// below `NemotronSuperServingPolicy.minimumExpectedMediaFirstChunk`.
        var expectedMediaFirstChunk: Duration {
            let floor = NemotronSuperServingPolicy.minimumExpectedMediaFirstChunk
            return lock.withLock { max(mediaFirstChunks.max() ?? floor, floor) }
        }

        /// Starts an admitted request's first-content evidence: `deadline` is
        /// the coordinator's forwarded one, nil for a request that carries none
        /// (local, own-machine), which `admitFirstContent` never refuses.
        func beginLocalRequest(_ progress: LocalRequestProgress, firstContentDeadline deadline: ContinuousClock.Instant?,
                               now: ContinuousClock.Instant = .now) {
            lock.withLock {
                progress.admittedAt = now
                progress.admittedAlone = localRequestsAdmitted == 1
                progress.admissionsAtStart = localAdmissions
                progress.firstContentDeadline = deadline
            }
        }

        /// The media request started waiting for another media row's
        /// preparation: its first content, or its miss if it is cancelled in
        /// the wait, is no evidence of the owner's pace alone.
        func noteMediaLaneWait(_ progress: LocalRequestProgress) {
            lock.withLock { progress.admittedAlone = false }
        }

        /// The request's prompt is rendered, before its media reservation, tower
        /// or prefill: throws `deadline_unreachable` when the owner's pace for
        /// its kind says its first content cannot arrive before its forwarded
        /// deadline.
        func admitFirstContent(_ progress: LocalRequestProgress, kind: NemotronSuperFirstContentPace.Kind,
                               promptTokens: Int, now: ContinuousClock.Instant = .now) throws {
            let refused = lock.withLock { () -> Bool in
                progress.kind = kind
                progress.promptTokens = promptTokens
                guard refusesUnreachableFirstContent, let deadline = progress.firstContentDeadline else { return false }
                return firstContentPace.refuses(promptTokens: promptTokens, kind: kind, remaining: deadline - now, now: now)
            }
            if refused { throw PreContentDeadlineFailure.deadlineUnreachable }
        }

        /// The owner's first-content evidence, for tests and diagnostics.
        var firstContentEvidence: NemotronSuperFirstContentPace { lock.withLock { firstContentPace } }

        /// One admission, live and ever-counted; callers hold `lock`. The two
        /// counters move together, so `beginLocalRequest` and `ranAlone` can
        /// tell whether a request ran with no other request admitted.
        private func noteAdmission() {
            localRequestsAdmitted += 1
            localAdmissions += 1
        }

        /// Admitted with nothing else admitted, and nothing admitted since. Caller holds `lock`.
        private func ranAlone(_ progress: LocalRequestProgress) -> Bool {
            progress.admittedAlone && progress.admissionsAtStart == localAdmissions
        }

        private var acceptsLocalWork: Bool {
            lock.withLock { closing == nil && imageFaults.isEmpty && installed != nil }
        }

        /// The installation, while this owner accepts media work. The lock
        /// covers only this check: rendering, decoding and the tower run
        /// without it, so text admission and fault checks never wait on an
        /// image or a video. The installation cannot close meanwhile: media
        /// steps run only inside the image binding's tracked media tasks,
        /// which `closeAfterDrain` awaits before `closeAfterRetirement`.
        private func mediaInstallation() throws -> NemotronSuperInstallation.Installed {
            try lock.withLock {
                guard closing == nil, imageFaults.isEmpty, let installed else {
                    throw Failure.retirementIncomplete
                }
                return installed
            }
        }

        /// The plan's prompt, as the text route renders it (messages with the
        /// tool-choice and response-format instructions, declared tools and
        /// controls), with this loaded owner's tokenizer and the pinned literal
        /// template. Input counts come from the admitted image processor, in
        /// message order.
        func localImagePrompt(plan: NemotronSuperRequestPlan, body: Data, templateBytes: Data,
                              featureCounts: [Int]) throws -> [Int] {
            _ = try mediaInstallation()
            guard !featureCounts.isEmpty, featureCounts.allSatisfy({ $0 > 0 && $0 <= contextLength })
            else { throw NemotronSuperLocalImageBinding.Failure.invalidInput }
            var imageCount = 0
            for message in plan.request.messages {
                if case .parts(let parts) = message.content {
                    for part in parts {
                        if case .imageURL = part { imageCount += 1 }
                    }
                }
            }
            guard imageCount == featureCounts.count else {
                throw NemotronSuperLocalImageBinding.Failure.invalidInput
            }
            return try Self.mediaPromptRefusals {
                try plan.imagePromptTokens(body: body, templateBytes: templateBytes, tokenizer: tokenizer.inner,
                                           featureCounts: featureCounts, contextLength: contextLength)
            }
        }

        /// A prompt beyond the context is the request's own fault, not
        /// capacity; rendered text that names a media placeholder leaves the
        /// slots ambiguous. Both are request faults of the media route.
        private static func mediaPromptRefusals<Prompt>(_ render: () throws -> Prompt) throws -> Prompt {
            do {
                return try render()
            } catch NemotronSuperPromptContract.Failure.contextExceeded {
                throw NemotronSuperLocalImageBinding.Failure.contextExceeded
            } catch NemotronSuperPromptContract.Failure.unsupportedMedia {
                throw NemotronSuperLocalImageBinding.Failure.placeholderText
            }
        }

        func makeLocalImageInput(promptTokens: [Int], pixels: [[Float]], widths: [Int], heights: [Int],
            construction: NativeConstructionScope
        ) throws -> NemotronSuperLocalImageBinding.Input {
            let installation = try mediaInstallation()
            return .init(promptTokens: promptTokens,
                normalizedImages: try NemotronSuperVisionPreparation.makeNormalizedImages(
                    installed: installation, pixels: pixels, widths: widths, heights: heights,
                    construction: construction))
        }

        func prepareLocalImage(_ input: NemotronSuperLocalImageBinding.Input,
            maximumFeatureBytes: Int, construction: NativeConstructionScope
        ) throws -> EngineV2VisionPrefill.PreparedSubmission {
            let installation = try mediaInstallation()
            let prepared = try NemotronSuperVisionPreparation.prepare(
                installed: installation, prompt: input.promptTokens.map(Int32.init),
                normalizedImages: input.normalizedImages, maximumFeatureBytes: maximumFeatureBytes,
                construction: construction)
            // The features are evaluated; a non-finite value would decode as
            // garbage, so the request fails instead of streaming it. A refused
            // check evaluation throws its recorded fault instead of exiting.
            try MLX.withError { (errors: MLX.ErrorBox) in
                for feature in prepared.features {
                    let finite = all(isFinite(feature)).item(Bool.self)
                    try EngineV2VisionPrefill.throwIfMLXFaulted(errors)
                    guard finite else { throw NemotronSuperLocalImageBinding.Failure.invalidFeatures }
                }
            }
            return NemotronSuperVisionSubmission.make(prepared)
        }

        /// The pinned template around the plan's one video, as the text
        /// route renders its messages, tools and controls, with this owner's
        /// tokenizer, and the video's tubelet `labels` tokenized.
        func localVideoPrompt(plan: NemotronSuperRequestPlan, body: Data, templateBytes: Data,
                              labels: [String]) throws -> NemotronSuperPromptContract.VideoPrompt {
            // The lock covers only the admission check; rendering reads
            // immutable state, so text admission never waits on it.
            _ = try mediaInstallation()
            guard !labels.isEmpty, labels.count <= contextLength
            else { throw NemotronSuperLocalImageBinding.Failure.invalidInput }
            return try Self.mediaPromptRefusals {
                try plan.videoPrompt(body: body, templateBytes: templateBytes, tokenizer: tokenizer.inner,
                                     labels: labels)
            }
        }

        /// Decodes `frames` into the installed tower in bounded tubelet
        /// batches, prunes the projected rows at `videoPruningRate` and
        /// expands `prompt` with the kept rows. A failed fence keeps the
        /// arrays it left in flight with this owner. Frames decode and the
        /// tower runs outside the owner lock (`mediaInstallation()`).
        func prepareLocalVideo(_ frames: NemotronSuperVideoDecode.Frames,
            prompt: NemotronSuperPromptContract.VideoPrompt, maximumFeatureBytes: Int,
            construction: NativeConstructionScope
        ) throws -> EngineV2VisionPrefill.PreparedSubmission {
            let installation = try mediaInstallation()
            var live: [MLXArray] = []
            do {
                return try NemotronSuperVideoFeatures.prepare(installed: installation, frames: frames,
                    prompt: prompt, pruningRate: videoPruningRate, contextLength: contextLength,
                    maximumFeatureBytes: maximumFeatureBytes, construction: construction, live: &live)
            } catch {
                if construction.snapshot.isRetainedFault {
                    lock.withLock { videoFaultArrays.append(contentsOf: live) }
                }
                throw error
            }
        }

        /// Publishes a retained preparation fault. The bridge's submission
        /// fence closes in the same step, so no row commits once the fault is
        /// visible; the caller then cancels the committed ones
        /// (`EngineV2Bridge.fenceAfterRetainedFault`).
        func quarantineLocalImage(construction: NativeConstructionScope, activity: WholeMacUnboundedActivity) {
            lock.withLock {
                bridge.retainedFaultFence.close()
                imageFaults.append((construction, activity))
                quarantine = self
            }
        }

        /// Slot owner must first close acquisition. This drains the owner's text
        /// and image bindings; a retained native engine is a fault, never
        /// evidence permitting a refund.
        func closeAfterDrain() async throws {
            let closing = lock.withLock { () -> Task<Void, Error> in
                if let closing = self.closing { return closing }
                let images = imageBinding
                let text = textBinding
                let task = Task { [self] in
                    await text?.drain()
                    try await images?.drain()
                    guard !hasRetainedImageFault else { throw Failure.retirementIncomplete }
                    await bridge.shutdown()
                    guard await bridge.superLocalEngineRetired else { throw Failure.retirementIncomplete }
                    // Every prefill and checkpoint copy has retired with the
                    // engine; a retained engine above keeps both charged.
                    await budget.release(requestID: prefillLaneID)
                    if let prefixBankID { await budget.release(requestID: prefixBankID) }
                    if let decodeRowsID { await budget.release(requestID: decodeRowsID) }
                    if let mtpRoundID { await budget.release(requestID: mtpRoundID) }
                    lock.withLock {
                        installed?.closeAfterRetirement()
                        installed = nil
                        imageBinding = nil
                        textBinding = nil
                    }
                }
                self.closing = task
                return task
            }
            try await closing.value
        }
    }

    /// The owner-level reservations a pinned load's LOAD claim also holds, so
    /// one claim before allocation covers everything the loaded owner keeps:
    /// the prefill lane at the measured whole-chunk bound, a speculating
    /// owner's round work (`NemotronSuperServingPolicy.speculativeOwnerBoundBytes`)
    /// and the default (or operator) prefix bank.
    struct OwnerShares: Equatable, Sendable {
        let lane: Int
        var round = 0
        let bank: Int

        /// Every share; nil when they overflow.
        var total: Int? {
            let (partial, first) = lane.addingReportingOverflow(round)
            let (sum, second) = partial.addingReportingOverflow(bank)
            return first || second ? nil : sum
        }
    }

    /// `OwnerShares` of the pinned checkpoint's owner under this grant and
    /// runtime policy at `contextTokens`, computed as `make` computes the lane
    /// and the bank and as the serving policy bounds the round. A chunk key
    /// outside 1...`maximumContextTokens` counts no lane share (the builder
    /// refuses the key itself).
    static func pinnedOwnerShares(environment: [String: String], kvBytesCapacity: Int, speculates: Bool,
                                  contextTokens: Int = NemotronSuperServingPolicy.contextTokens,
                                  physicalBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) throws
        -> OwnerShares {
        let lane = NemotronSuperLocalPrefill.requestedChunkTokens(environment: environment)
            .map(NemotronSuperLocalPrefill.pinnedLaneBytes) ?? 0
        let requests = try concurrentRequests(environment: environment, speculates: speculates)
        let bank = NemotronSuperLocalPrefixCache.config(environment: environment,
            kvBytesCapacity: kvBytesCapacity, requests: requests, speculates: speculates,
            physicalBytes: physicalBytes)?.maximumBytes ?? 0
        let round = speculates
            ? NemotronSuperServingPolicy.speculativeOwnerBoundBytes(requests: requests,
                environment: environment, contextTokens: contextTokens)
            : 0
        guard round < Int.max else { throw Failure.unsupportedSizing }
        return OwnerShares(lane: lane, round: round, bank: bank)
    }

    /// `loadLease` is the real existing pending LOAD claim, never a new permit;
    /// it must hold at least `admissionKVBytes` (nil: the whole grant) of KV
    /// headroom. With `leaseShares` the caller has already handed the resident
    /// installation's share of the claim over to live usage and the lease holds
    /// exactly those owner shares beside its KV floor; each share is released
    /// right before its own reservation, so no byte is counted twice. Without
    /// them the lease must still cover the installation's payload, and the lane
    /// and bank are admitted on their own. KV grant/sizing must come from the existing slot re-slice and
    /// loaded sizing path. Native setup/probes run inside the SDK construction
    /// scope. Caller must retain a faulted scope and its charged installation
    /// until restart. `mtp` installs speculation for text requests; image
    /// requests on that owner stay target-only. nil keeps the target-only
    /// owner. Either owner may have `NemotronSuperLocalPrefixCache`'s exact
    /// prefix reuse; with a `routingIdentity` its bank also advertises and
    /// proves its checkpoints to the coordinator, and without a bank its
    /// checkpoints are complete SSD checkpoints bound to it, encoded at the
    /// effective profile of `NemotronSuperLocalPrefixCache.checkpointPrecision`:
    /// native unless the per-model table (`checkpointQuantizationConfigByModel`)
    /// or `DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION` selects a profile.
    /// `modelDirectory`, where `tokenizer` was loaded from, has its tokenizer
    /// ids checked against the loaded tables; nil checks only the tables and logits width.
    /// Test seam: `completeCheckpointIdentity` replaces the store's runtime
    /// disk identity (binary, metallib and numerics), which a test process
    /// cannot compute; `engineShutdownTimeout` replaces the engine's shutdown
    /// bound (nil keeps the default).
    static func make(
        installed: NemotronSuperInstallation.Installed,
        tokenizer: TokenizerHandle, eosTokenIDs: Set<Int>,
        sizing: SlotSizingSnapshot, kvBytesCapacity: Int, admissionKVBytes: Int? = nil,
        kvBudget: GlobalKVCacheBudget, loadLease: PendingModelLoadLease,
        construction: NativeConstructionScope, mtp: NemotronSuperLocalMTP.Head? = nil,
        modelID: String = NemotronSuperLocalBinding.modelID,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        physicalBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        leaseShares: OwnerShares? = nil,
        routingIdentity: NemotronSuperLocalPrefixCache.RoutingIdentity? = nil,
        checkpointQuantizationConfig: String = "balanced",
        checkpointQuantizationConfigByModel: [String: String] = [:],
        completeCheckpointIdentity: CBv2CompleteCheckpointIdentity? = nil,
        engineShutdownTimeout: TimeInterval? = nil,
        modelDirectory: URL? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> Owner {
        let leaseWeightBytes = leaseShares.map { $0.total ?? -1 } ?? installed.receipt.payloadBytes
        guard installed.receipt.payloadBytes > 0, leaseWeightBytes >= 0,
            await kvBudget.recheckPendingLoad(loadLease,
                minimumWeightBytes: UInt64(leaseWeightBytes),
                minimumKVBytes: UInt64(max(0, admissionKVBytes ?? kvBytesCapacity)))
        else { throw Failure.loadAdmissionLost }
        guard sizing.weightsBytes >= installed.receipt.payloadBytes,
              sizing.fp16KVBytesPerToken > 0, kvBytesCapacity > 0,
              sizing.maxContextLength > 0,
              sizing.maxContextLength <= NemotronSuperServingPolicy.maximumContextTokens,
              sizing.defaultMaxTokens > 0, sizing.defaultMaxTokens <= sizing.maxContextLength
        else { throw Failure.unsupportedSizing }
        let requests = try concurrentRequests(environment: environment, speculates: mtp != nil)
        if let mtp { try NemotronSuperLocalMTP.validate(mtp.setting, requests: requests) }
        let videoPruningRate = try NemotronSuperVideoFeatures.validatedPruningRate(environment: environment)
        let prefixCache = NemotronSuperLocalPrefixCache.config(environment: environment,
            kvBytesCapacity: kvBytesCapacity, requests: requests, speculates: mtp != nil,
            pinned: installed.isPinnedCheckpoint, physicalBytes: physicalBytes, modelID: modelID)
        // The resident bank and complete SSD checkpoints are alternatives: the
        // engine keeps a durable store's checkpoints, never the bank's.
        let durable = prefixCache == nil
            ? NemotronSuperLocalPrefixCache.durableIdentity(environment: environment, modelID: modelID,
                routingIdentity: routingIdentity)
            : nil
        let exactPrefixCheckpoints = prefixCache != nil || durable != nil
        let checkpointPrecision = try NemotronSuperLocalPrefixCache.checkpointPrecision(
            global: checkpointQuantizationConfig, byModel: checkpointQuantizationConfigByModel,
            modelID: modelID, environment: environment)
        let kvBackend = try NemotronSuperLocalKVBackend.resolve(environment: environment)
        try Task.checkCancellation()
        let assembly = try installed.withNativeSetup(construction: construction) { model in
            let language = model.languageModel
            guard let limit = language.calibratedPrefillTokenLimit, limit > 0 else {
                throw Failure.unsupportedSizing
            }
            let prefill = try NemotronSuperLocalPrefill.Policy.resolve(
                environment: environment, prefillLimit: limit)
            // The full-model bound is a measurement of the pinned checkpoint.
            let laneBytes = NemotronSuperLocalPrefill.laneBytes(language,
                chunkTokens: prefill.chunkTokens, measuredBound: installed.isPinnedCheckpoint)
            let workspace = try requestWorkspaceBytes(language)
            let speculation = try mtp.map {
                try NemotronSuperLocalMTP.engine(
                    for: model, head: $0, maximumSequenceLength: sizing.maxContextLength,
                    requests: requests, exactPrefixCheckpoints: exactPrefixCheckpoints)
            }
            // Several requests share one row-exact [B, 1] decode step (with
            // speculation, one captured [B, 1 + k] verify window); prompts and
            // media still prefill one request per forward. One row is serial.
            let target: any LanguageModel = try speculation?.model
                ?? NemotronSuperRecurrentAdapter(model, maximumDecodeRows: requests, decodeProducts: .rowExact,
                    exactPrefixCheckpoints: exactPrefixCheckpoints)
            let draftTokens = mtp?.setting.depth ?? 0
            // The assistant checkpoints its prompt history, so the bank
            // serves both owners (`makeProductionBuild` admits it the same way).
            let backend = try EngineV2Factory.prepareProductionBackend(
                model: target, modelID: modelID, kvBudget: kvBudget, kvBytesCapacity: kvBytesCapacity,
                maxConcurrentRequests: requests, kvBackend: kvBackend,
                maxContextLength: sizing.maxContextLength, environment: environment, physicalBytes: physicalBytes,
                hybridPrefixCache: prefixCache,
                schedulerPolicy: { prefill.apply(to: &$0, requests: requests, draftTokens: draftTokens) })
            return Assembly(target: target, speculation: speculation, backend: backend,
                            prefill: prefill, laneBytes: laneBytes, workspace: workspace)
        }
        // The effective profile codes only older attention rows; the Mamba
        // convolution and SSM state and the assistant's history stay exact.
        var complete: EngineV2SlotFactory.CompletePrefixCachePreparation?
        if let durable {
            complete = await prepareDurableStore(assembly, identity: durable, modelID: modelID,
                checkpointQuantization: checkpointPrecision.configuration,
                kvBudget: kvBudget, environment: environment, identityOverride: completeCheckpointIdentity)
        }
        let store = complete?.cache, storeQuantization = complete?.checkpointQuantization
        let bridge = try installed.withNativeSetup(construction: construction) { _ in
            let tokenTableRowCount = try EngineV2TokenIDBounds.validateLoadedModel(
                assembly.target, modelDirectory: modelDirectory)
            return try EngineV2Factory.makeBridge(
                modelId: modelID, tokenizer: tokenizer,
                eosTokenIds: eosTokenIDs, defaultMaxTokens: sizing.defaultMaxTokens,
                maxConcurrentRequests: requests,
                // The operator's explicit width; not the posture-gated M5 paged default.
                unqualifiedMaxConcurrentRequests: requests,
                advertisedContextTokens: sizing.maxContextLength,
                runtimePolicyEnvironment: environment,
                kvBytesPerToken: sizing.fp16KVBytesPerToken, kvBudget: kvBudget,
                // Closed by `makeBridge` if the engine is not built.
                ssdHybridCheckpointStore: store,
                // The bridge keeps it only when the engine built the bank.
                residentPrefixCacheEvidence: prefixCache == nil
                    ? nil : routingIdentity?.evidence(modelID: modelID),
                prefixCacheStatus: complete.map {
                    PrefixCacheModelStatus(modelId: modelID, backend: PrefixCacheStatusBackend(assembly.backend.kind),
                        replayStrategy: .direct, state: $0.status.state, reason: $0.status.reason,
                        detail: $0.status.failure)
                },
                prefixCacheConstructionFailure: complete?.status.failure,
                // Super's binding answers only after the request's cleanup
                // (`NemotronSuperLocalBinding`), which follows publication, so
                // an early terminal would end nothing sooner. It would leave a
                // wedged request's answer waiting on a retirement that may not come.
                terminalBeforeCheckpointPublication: false,
                tokenTableRowCount: tokenTableRowCount,
                makeEngine: {
                    try EngineV2Factory.assembleProductionBuild(
                        model: assembly.target, tokenizer: tokenizer.inner, prefixCache: nil,
                        completePrefixCache: store, checkpointQuantization: storeQuantization,
                        maxConcurrentRequests: requests,
                        mtpDrafter: assembly.speculation?.assistant,
                        mtpConfig: assembly.speculation?.config ?? CBv2MTPConfig(),
                        preparedBackend: assembly.backend, kvBudget: kvBudget,
                        engineShutdownTimeout: engineShutdownTimeout
                    ).addingSuperRequestWorkspace(assembly.workspace)
                })
        }
        let prefill = assembly.prefill, laneBytes = assembly.laneBytes, workspace = assembly.workspace
        // A policy veto can degrade even an explicit paged selection; Super
        // serves no other storage, so the load fails instead.
        guard await bridge.kvBackendKind == .paged else {
            try await retireUnpublished(bridge, budget: kvBudget, releasing: [])
            throw NemotronSuperLocalKVBackend.Failure.storageNotPaged
        }
        // Fixed request bytes and any checkpoint bank are carved from the KV
        // grant before this check; a grant that cannot serve every configured
        // request beside them fails the load.
        if let refusal = await bridge.superGrantRefusal(grantBytes: kvBytesCapacity, requests: requests) {
            try await retireUnpublished(bridge, budget: kvBudget, releasing: [])
            throw refusal
        }
        // One prompt chunk runs per step, so one lane covers every request's
        // prefill. It is reserved before the bridge can admit any request,
        // taking over the lease's lane share (any excess is admitted here).
        if let leaseShares {
            guard await kvBudget.reducePendingLoad(loadLease,
                remainingWeightBytes: UInt64(leaseShares.round + leaseShares.bank))
            else {
                try await retireUnpublished(bridge, budget: kvBudget, releasing: [])
                throw Failure.loadAdmissionLost
            }
        }
        let laneID = NemotronSuperLocalPrefill.laneReservationID()
        let laneReserved =
            laneBytes == 0 ? true : await kvBudget.reserveBytes(requestID: laneID, bytes: UInt64(laneBytes))
        guard laneReserved else {
            try await retireUnpublished(bridge, budget: kvBudget, releasing: [])
            throw NemotronSuperLocalPrefill.Failure.laneRefused
        }
        // Paged storage is charged by the engine's process-memory owner and
        // the bridge reserves no request bytes; reserve the decode rows here.
        let rowsBytes = try? NemotronSuperLocalKVBackend.decodeRowsBytes(requests: requests, rowBytes: workspace)
        var rows: (id: String, bytes: Int)?
        if rowsBytes != 0 {
            let id = NemotronSuperLocalKVBackend.decodeRowsReservationID()
            guard let rowsBytes,
                await kvBudget.reserveBytes(requestID: id, bytes: UInt64(rowsBytes))
            else {
                try await retireUnpublished(bridge, budget: kvBudget, releasing: [laneID])
                throw NemotronSuperLocalKVBackend.Failure.decodeRowsRefused
            }
            rows = (id, rowsBytes)
        }
        // A speculating engine sizes its round work and captured windows once,
        // whatever the number of requests; reserve them before any request,
        // taking over the lease's round share (any excess is admitted here).
        if let leaseShares {
            guard await kvBudget.reducePendingLoad(loadLease, remainingWeightBytes: UInt64(leaseShares.bank))
            else {
                try await retireUnpublished(bridge, budget: kvBudget,
                    releasing: [laneID] + (rows.map { [$0.id] } ?? []))
                throw Failure.loadAdmissionLost
            }
        }
        let roundBytes = await bridge.superMTPOwnerBytes
        var round: (id: String, bytes: Int)?
        if roundBytes > 0 {
            let id = NemotronSuperLocalMTP.roundReservationID()
            guard roundBytes < Int.max,
                await kvBudget.reserveBytes(requestID: id, bytes: UInt64(roundBytes))
            else {
                try await retireUnpublished(bridge, budget: kvBudget,
                    releasing: [laneID] + (rows.map { [$0.id] } ?? []))
                throw NemotronSuperLocalMTP.Failure.roundRefused
            }
            round = (id, roundBytes)
        }
        // The bank keeps checkpoints between requests, beyond any request's
        // charge: its whole budget is reserved before the first request and
        // held until native retirement, like the lane.
        var bank: (id: String, bytes: Int)?
        if let prefixCache {
            let bytes = await bridge.superPrefixBankBytes
            let reserved = [laneID] + (rows.map { [$0.id] } ?? []) + (round.map { [$0.id] } ?? [])
            guard bytes == prefixCache.maximumBytes else {
                try await retireUnpublished(bridge, budget: kvBudget, releasing: reserved)
                throw NemotronSuperLocalPrefixCache.Failure.unavailable
            }
            if leaseShares != nil {
                guard await kvBudget.reducePendingLoad(loadLease, remainingWeightBytes: 0) else {
                    try await retireUnpublished(bridge, budget: kvBudget, releasing: reserved)
                    throw Failure.loadAdmissionLost
                }
            }
            let id = NemotronSuperLocalPrefixCache.bankReservationID()
            guard await kvBudget.reserveBytes(requestID: id, bytes: UInt64(bytes)) else {
                try await retireUnpublished(bridge, budget: kvBudget, releasing: reserved)
                throw NemotronSuperLocalPrefixCache.Failure.bankRefused
            }
            bank = (id, bytes)
        }
        // The dedicated image binding uses causal embeddings and no checkpoint
        // identity; with speculation installed the engine runs each image
        // request target-only, with no draft state. Image prompts prefill on
        // the owner's paged storage.
        return Owner(bridge: bridge, modelID: modelID, installed: installed, tokenizer: tokenizer,
                     budget: kvBudget, contextLength: sizing.maxContextLength,
                     speculates: mtp != nil, maximumLocalRequests: requests,
                     maximumConcurrentImages: concurrentImagesEnabled(environment[concurrentImagesKey])
                        ? min(2, max(1, requests - 1)) : 1,
                     videoSharesMediaRows: concurrentVideoEnabled(environment[concurrentVideoKey]),
                     prefill: prefill, prefillLaneID: laneID, prefillLaneBytes: laneBytes,
                     prefixBankID: bank?.id, prefixBankBytes: bank?.bytes ?? 0,
                     decodeRowsID: rows?.id, decodeRowsBytes: rows?.bytes ?? 0,
                     mtpRoundID: round?.id, mtpRoundBytes: round?.bytes ?? 0,
                     videoPruningRate: videoPruningRate,
                     refusesUnreachableFirstContent: firstContentRefusalEnabled(environment[firstContentRefusalKey]))
    }

    /// What the first native setup prepares for the engine. It crosses to
    /// the durable store's preparation, which reads only its metadata, and
    /// the engine assembled in the second native setup then owns it.
    private struct Assembly: @unchecked Sendable {
        let target: any LanguageModel
        let speculation: NemotronSuperLocalMTP.Engine?
        let backend: EngineV2Factory.ProductionBackendPreparation
        let prefill: NemotronSuperLocalPrefill.Policy
        let laneBytes: Int
        let workspace: Int
    }

    /// The complete-checkpoint store for the prepared backend, built as for
    /// every other model (`EngineV2SlotFactory.prepareCompletePrefixCache`),
    /// including its effective checkpoint profile, but without the RAM-only
    /// tier: `memory_only` requests run with their prefix cache off here. Off
    /// the load transaction: the store scans and keys its directory.
    private static func prepareDurableStore(
        _ assembly: Assembly, identity: NemotronSuperLocalPrefixCache.RoutingIdentity, modelID: String,
        checkpointQuantization: PagedKVQuantizationConfig?,
        kvBudget: GlobalKVCacheBudget, environment: [String: String],
        identityOverride: CBv2CompleteCheckpointIdentity?
    ) async -> EngineV2SlotFactory.CompletePrefixCachePreparation? {
        await EngineV2SlotFactory.prepareCompletePrefixCache(
            modelId: modelID, model: assembly.target, preparedBackend: assembly.backend,
            checkpointQuantization: checkpointQuantization,
            weightHash: identity.modelAggregateHash, promptContractID: identity.promptContractID,
            mtpDrafter: assembly.speculation?.assistant,
            mtpConfig: assembly.speculation?.config ?? CBv2MTPConfig(),
            kvBudget: kvBudget, environment: environment, identityOverride: identityOverride,
            allowsMemoryOnlyTier: false)
    }

    /// A bridge that never reached an owner: shut it down and, only once the
    /// engine has retired, release the owner-level reservations already taken.
    private static func retireUnpublished(_ bridge: EngineV2Bridge, budget: GlobalKVCacheBudget,
                                          releasing ids: [String]) async throws {
        await bridge.shutdown()
        guard await bridge.superLocalEngineRetired else { throw Failure.retirementIncomplete }
        for id in ids { await budget.release(requestID: id) }
    }
}

private extension EngineV2Bridge {
    var superLocalEngineRetired: Bool { ownedEngine == nil }
    /// The engine's once-per-engine MTP bytes; zero without a speculating
    /// declaration that sizes them. `Int.max` when unresolved.
    var superMTPOwnerBytes: Int {
        guard let resolution = (ownedEngine as? EngineV2)?.resolvedMTPAdmission else { return 0 }
        guard case .bounded(let value) = resolution else { return Int.max }
        return value.ownerBytes
    }
    /// The constructed engine's checkpoint bank budget; zero without a bank.
    var superPrefixBankBytes: Int {
        (ownedEngine as? EngineV2)?.hybridPrefixCache?.config.maximumBytes ?? 0
    }
}
