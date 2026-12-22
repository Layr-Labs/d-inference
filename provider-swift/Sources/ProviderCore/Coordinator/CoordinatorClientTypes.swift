// CoordinatorClient wire/value types: coordinator events, client config +
// runtime hashes, outbound message enum + attestation payload, and errors.

import Foundation
import ProviderAppAttest
import Network
#if canImport(os)
import os
#endif

/// Provider-local monotonic deadline derived once from the coordinator's
/// relative first-content budget. Carry this value unchanged through request
/// admission, model loading, and engine submission; wall-clock time must never
/// be re-read or the relative budget restarted at an intermediate layer.
public struct FirstContentDeadline: Sendable, Equatable {
    public let instant: ContinuousClock.Instant

    public init(
        relativeBudgetMilliseconds: Int64,
        receivedAt: ContinuousClock.Instant = .now
    ) {
        self.instant = receivedAt.advanced(
            by: .milliseconds(relativeBudgetMilliseconds))
    }

    /// Remaining monotonic budget at the current boundary.
    ///
    /// This is intentionally not clamped: the atomic engine API needs the real
    /// signed duration when the request is still live.
    @inline(__always)
    public func remainingDuration(
        now: ContinuousClock.Instant = .now
    ) -> Duration {
        instant - now
    }

    /// Reject an already-expired request at any pre-content boundary.
    ///
    /// Projection policy can fail open while its service rate is unmeasured;
    /// the absolute request deadline cannot. Every layer carries this same
    /// anchored instant rather than restarting a relative timer.
    @inline(__always)
    public func check(
        now: ContinuousClock.Instant = .now
    ) throws {
        guard now < instant else {
            throw PreContentDeadlineFailure.deadlineUnreachable
        }
    }

    /// Race a cancellation-safe asynchronous boundary against this deadline.
    ///
    /// The operation must cooperatively unwind when cancelled. Stateful work
    /// that cannot safely be cancelled must instead call `check()` immediately
    /// after it returns. Callers must also check immediately after a successful
    /// race so a same-instant operation win can release any produced resource.
    public func race<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try check()
        let deadline = instant
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                let clock = ContinuousClock()
                try await clock.sleep(until: deadline)
                throw PreContentDeadlineFailure.deadlineUnreachable
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            return first
        }
    }
}

/// Typed pre-content refusal returned only by atomic engine admission.
public enum PreContentDeadlineFailure: String, Error, LocalizedError, Sendable, Equatable {
    case deadlineUnreachable = "deadline_unreachable"

    public var errorDescription: String? { rawValue }
}

// MARK: - Event Types

public enum CoordinatorEvent: Sendable {
    /// Ordered behind earlier inference events so late arrivals are refused before the barrier completes.
    case drainAck(String)
    case connected
    case disconnected
    /// `ciphertext` is the **decoded** NaCl-box ciphertext (nonce ‖ tag ‖ body),
    /// i.e. base64 already stripped. `senderPublicKey` is the consumer's
    /// 32-byte X25519 ephemeral public key, also decoded.
    /// Consumers (ProviderLoop) feed both directly to NodeKeyPair.decrypt
    /// without further base64 manipulation.
    /// `receivedAt` is the monotonic instant the receive callback observed the
    /// frame — the anchor for both the first-content deadline and the
    /// provider's end-to-end TTFT samples (dispatch-received → first token).
    case inferenceRequest(
        requestId: String,
        ciphertext: Data,
        senderPublicKey: Data?,
        cacheReceiptNonce: String?,
        cacheScope: String?,
        visionCacheScope: String? = nil,
        prefixCacheProtocol: Int?,
        cacheReceiptBoundaryMode: String? = nil,
        /// Coordinator-observed fleet-wide repeat demand (token count); nil
        /// from an older coordinator. See `InferenceRequest.cacheRepeatedPrefixTokens`.
        cacheRepeatedPrefixTokens: Int? = nil,
        /// Speculative first-sight admission (token count); nil when absent.
        /// See `InferenceRequest.cacheFirstSightTokens`.
        cacheFirstSightTokens: Int? = nil,
        toolSchemaMetadataProtocol: Int?,
        firstContentDeadline: FirstContentDeadline?,
        receivedAt: ContinuousClock.Instant,
        /// Profiler accumulator anchored at frame receipt (created
        /// unconditionally, unlike the budget-derived deadline).
        profile: RequestProfileBuilder,
        serviceReservationID: String? = nil,
        promptWork: PromptWork? = nil,
        /// See `InferenceRequest.gemmaPromptContract`; nil keeps version 1.
        gemmaPromptContract: Int? = nil,
        /// See `InferenceRequest.responsePadding`; nil asks for no padding.
        responsePadding: Int? = nil,
        /// See `InferenceRequest.frameCachePolicy`; it can only narrow.
        frameCachePolicy: RequestCachePolicy = .default,
        /// See `InferenceRequest.answerPrefill`.
        answerPrefill: Bool = false,
        /// See `InferenceRequest.blind`; nil for an ordinary request.
        blind: BlindFrame? = nil,
        /// Set when this request arrived on an active wire v2 session; the
        /// provider seals chunks and usage under its per-request key and emits
        /// raw boxes through v2 chunk-batch records. Nil keeps the legacy path.
        wireV2: WireV2ResponseContext? = nil,
        /// The receive path's verdict on the coordinator signature; request
        /// resume reads it (`RequestResume.Refusal.unsigned`).
        coordinatorSignature: CoordinatorSignatureCheck = .notChecked
    )
    /// `reason` is nil from a coordinator that sends none.
    case cancel(requestId: String, reason: CoordinatorCancelReason? = nil)
    /// `modelArtifactProtocol` is the challenge's `model_artifact_protocol`:
    /// `ModelArtifactProtocol.v1` asks for the signed model artifact digests.
    case attestationChallenge(nonce: String, timestamp: String, signingProtocol: Int?, modelArtifactProtocol: Int? = nil)
    case codeAttestationResumeChallenge(EncryptedPayload)
    case appAttestShadow(AppAttestShadowPayload, reply: AppAttestShadowReply)
    case runtimeOutdated(mismatches: [RuntimeMismatch])
    /// Coordinator-driven preload. Provider should eagerly load the model
    /// (off-thread) and reply with a `loadModelStatus` outbound message
    /// when the load completes or fails.
    case loadModel(modelId: String)
    case modelAutopilotControl(ModelAutopilotControl)
    case modelAutopilot(ModelAutopilotCommand)
    /// Coordinator-driven background prefetch. Provider should download +
    /// verify the build on disk (off-thread, no GPU load) and reply with
    /// `prefetchModelStatus` outbound messages. `priority` orders concurrent
    /// prefetches (higher = sooner). Handler wired in Layer 3.
    case prefetchModel(modelId: String, priority: Int)
    /// Coordinator's declarative desired-build map. The provider reconciles each
    /// entry: prefetch the desired build if missing, then hard-swap (advertise
    /// new, drop the previous build) once verified. Sent after register and on
    /// every change. Replaces the old push-driven migration ramp.
    case desiredModels(entries: [CoordinatorMessage.DesiredModelEntry])
    /// Coordinator informs the provider of its current trust level and status.
    case trustStatus(trustLevel: String, status: String, reason: String,
                     authorization: ProviderAuthorizationStatus? = nil)
}


// MARK: - Configuration

public struct CoordinatorClientConfig: Sendable {
    public let url: String
    public let hardware: HardwareInfo
    public let models: [ModelInfo]
    public let autopilotInventory: [ModelInfo]
    public let backendName: String
    public let heartbeatInterval: TimeInterval
    public let publicKey: String?
    public let attestation: RawJSON?
    /// Called for every WebSocket registration, including reconnects. Production
    /// re-signs a fresh timestamp while preserving the same bound claims.
    public let registrationAttestation: @Sendable () -> RawJSON?
    public let authToken: String?
    public let runtimeHashes: RuntimeHashes?
    public let modelHashes: [String: String]
    public let privacyCapabilities: PrivacyCapabilities?
    public let runtimeCapabilities: Set<ProviderRuntimeCapability>
    /// When true, this machine registers as private-only: the coordinator
    /// serves it exclusively to its owner's self-route requests, never the
    /// public fleet.
    public let privateOnly: Bool
    /// APNs code-identity (v0.6.0): the device token to push the E_K(nonce)
    /// code-identity challenge to, and which APNs environment it belongs to.
    /// nil on headless/no-GUI boxes (no token) — those register un-attested.
    public let apnsDeviceToken: String?
    public let apnsEnvironment: String?
    /// Idle-memory policy reported in every heartbeat (`idle_unload_mins`):
    /// `[backend] idle_timeout_mins` — 0 keeps models resident, N unloads
    /// after N idle minutes. nil omits the field (test/legacy clients).
    public let idleUnloadMins: UInt64?
    /// Restrictive registration role. Default solo; the control-only cluster
    /// member role requires the caller to also drive the member control owner.
    public let executionRole: ProviderExecutionRole
    /// The saved cluster claim a member registers. Read only in member mode;
    /// nil registers none, which the coordinator accepts but never pairs.
    public let clusterMembership: ClusterMembership?
    /// Cluster member only: the models whose pair-serving grant this Mac's
    /// rank has passed (`ProviderLoopConfig.pairServingGrantedModelIDs`).
    /// Ignored in every other role.
    public let pairServingGrantedModelIDs: Set<String>
    /// Deadline for one connection to reach `.ready`
    /// (`CoordinatorConnectionHandshake`).
    public let handshakeTimeout: TimeInterval
    /// How long one member connection's acceptance may take after its
    /// registration (`ClusterMemberNegotiation.window` unless set).
    public let memberNegotiationWindow: Duration
    /// Which coordinator request signatures this provider requires
    /// (`CoordinatorRequestVerifier.pinned()` unless set).
    public let requestVerifier: CoordinatorRequestVerifier
    /// What a provider that serves blind requests registers: the protocol and
    /// the request-signing keys it pins (`ProviderLoop.blindRequestRegistration`),
    /// which also recognize a repeated blind frame on arrival. Nil for a
    /// provider that serves none.
    public let blindRequests: BlindRequestRegistration?
    /// Catalog model IDs marked `metadata["local_only"] == true`, excluded from
    /// coordinator advertisement, network switch, and Autopilot inventory.
    public let localOnlyModelIDs: Set<String>
    public let sepEphemeralKeyAgreement: @Sendable () -> SEPEphemeralKeyAdvertisement?

    public init(
        url: String,
        hardware: HardwareInfo,
        models: [ModelInfo],
        backendName: String,
        heartbeatInterval: TimeInterval = 30.0,
        publicKey: String? = nil,
        attestation: RawJSON? = nil,
        registrationAttestation: (@Sendable () -> RawJSON?)? = nil,
        authToken: String? = nil,
        runtimeHashes: RuntimeHashes? = nil,
        modelHashes: [String: String] = [:],
        privacyCapabilities: PrivacyCapabilities? = nil,
        runtimeCapabilities: Set<ProviderRuntimeCapability> = [],
        privateOnly: Bool = false,
        apnsDeviceToken: String? = nil,
        apnsEnvironment: String? = nil,
        idleUnloadMins: UInt64? = nil,
        autopilotInventory: [ModelInfo] = [],
        executionRole: ProviderExecutionRole = .solo,
        clusterMembership: ClusterMembership? = nil,
        pairServingGrantedModelIDs: Set<String> = [],
        handshakeTimeout: TimeInterval? = nil,
        memberNegotiationWindow: Duration? = nil,
        requestVerifier: CoordinatorRequestVerifier? = nil,
        blindRequests: BlindRequestRegistration? = nil,
        localOnlyModelIDs: Set<String> = [],
        sepEphemeralKeyAgreement: @escaping @Sendable () -> SEPEphemeralKeyAdvertisement? = { nil }
    ) {
        self.url = url
        self.hardware = hardware
        self.models = models
        self.autopilotInventory = autopilotInventory
        self.backendName = backendName
        self.heartbeatInterval = heartbeatInterval
        self.publicKey = publicKey
        self.attestation = attestation
        self.registrationAttestation = registrationAttestation ?? { attestation }
        self.authToken = authToken
        self.runtimeHashes = runtimeHashes
        self.modelHashes = modelHashes
        self.privacyCapabilities = privacyCapabilities
        self.runtimeCapabilities = runtimeCapabilities
        self.privateOnly = privateOnly
        self.apnsDeviceToken = apnsDeviceToken
        self.apnsEnvironment = apnsEnvironment
        self.idleUnloadMins = idleUnloadMins
        self.executionRole = executionRole
        self.clusterMembership = clusterMembership
        self.pairServingGrantedModelIDs = pairServingGrantedModelIDs
        self.handshakeTimeout = handshakeTimeout ?? CoordinatorConnectionHandshake.defaultTimeout
        self.memberNegotiationWindow = memberNegotiationWindow ?? ClusterMemberNegotiation.window
        self.requestVerifier = requestVerifier ?? .pinned()
        self.blindRequests = blindRequests
        self.localOnlyModelIDs = localOnlyModelIDs
        self.sepEphemeralKeyAgreement = sepEphemeralKeyAgreement
    }
}

public struct RuntimeHashes: Sendable {
    public let templateHashes: [String: String]

    public init(
        templateHashes: [String: String] = [:]
    ) {
        self.templateHashes = templateHashes
    }
}


// MARK: - Outbound message type (provider -> coordinator)

public enum OutboundMessage: Sendable {
    case drainBarrier(String)
    case drainBarrierNotice(ProviderDrainNotice)
    case inferenceAccepted(requestId: String)
    case serviceReservationReleased(serviceReservationID: String)
    case inferenceChunk(requestId: String, data: String, encryptedData: EncryptedPayload?)
    /// Raw `nonce || box` bytes for a wire v2 encrypted-chunk record (no base64).
    case inferenceChunkRaw(requestId: String, ciphertext: Data, publicKeyBase64: String)
    /// `profile` rides the terminal as the live BUILDER, not the wire
    /// struct: `SendHandle.send` stamps the flush barrier and the send
    /// instant on it, and `CoordinatorClientCodec.providerMessage(for:)`
    /// materializes `wireObject()` at encode time so those stamps (and the
    /// outbound-queue latency in `total_us`) land in the object.
    /// The response's stop sequence, hash and signature travel only inside
    /// `encryptedUsage` (`SealedTerminalFields`): this case has no field
    /// for their clear copies.
    case inferenceComplete(
        requestId: String,
        usage: UsageInfo,
        profile: RequestProfileBuilder? = nil,
        encryptedUsage: EncryptedPayload? = nil,
        /// A blind request's usage statement, signed by this Mac
        /// (`BlindStatement.usage`); nil for every other request.
        blindUsage: SignedBlindStatement? = nil
    )
    case inferenceError(
        requestId: String,
        failure: InferenceFailure,
        profile: RequestProfileBuilder? = nil
    )
    case attestationResponse(AttestationResponsePayload)
    case codeAttestationResponse(nonce: String, signature: String, onWritten: (@Sendable () -> Void)? = nil)
    case loadModelStatus(modelId: String, status: ProviderMessage.LoadModelStatus.Status, error: String?)
    case modelAutopilotStatus(ModelAutopilotStatus)
    case prefetchModelStatus(
        modelId: String,
        status: ProviderMessage.PrefetchModelStatus.Status,
        bytesDone: Int64,
        bytesTotal: Int64,
        error: String?
    )
    /// Authoritative out-of-band advertisement of newly-available builds
    /// (e.g. a verified prefetch), carrying full `ModelInfo` including the
    /// computed weight hash so the coordinator can cross-check before routing.
    case modelsUpdate(models: [ModelInfo])
    case modelsReplace(requestId: String, drainID: String, models: [ModelInfo], validateOnly: Bool)
    case modelsReplaceReady(requestId: String, drainID: String, capacitySeq: UInt64)
    case prefixCacheLookup(
        requestId: String,
        cacheReceiptNonce: String,
        outcome: PrefixCacheLookupOutcome,
        tier: PrefixCacheTier?,
        cachedTokens: UInt64?,
        prefillTokensSaved: UInt64?,
        stageMs: Double?
    )
    case prefixCacheReady(
        requestId: String,
        cacheReceiptNonce: String,
        readyTokens: UInt64,
        requiredRecomputeTokens: UInt64,
        expectedPrefillTokensSaved: UInt64,
        tier: PrefixCacheTier,
        stageMs: Double?
    )
    case prefixCacheLookupV2(ProviderMessage.PrefixCacheLookupV2)
    case prefixCacheReadyV2(ProviderMessage.PrefixCacheReadyV2)

    /// Convenience for bounded failures without terminal metadata. There is
    /// intentionally no overload accepting an arbitrary error string.
    public static func inferenceError(
        requestId: String,
        failureCode: InferenceFailureCode,
        statusCode: UInt16,
        errorReason: InferenceErrorReason? = nil
    ) -> OutboundMessage {
        .inferenceError(
            requestId: requestId,
            failure: InferenceFailure(
                code: failureCode,
                statusCode: statusCode,
                errorReason: errorReason))
    }
}

public struct AttestationResponsePayload: Sendable {
    public let nonce: String
    public let signature: String
    public let statusSignature: String?
    public let publicKey: String
    public let rdmaDisabled: Bool?
    public let sipEnabled: Bool?
    public let secureBootEnabled: Bool?
    public let binaryHash: String?
    public let activeModelHash: String?
    public let templateHashes: [String: String]
    public let modelHashes: [String: String]
    /// Signed only when the challenge asked (`ModelArtifactProtocol.v1`).
    public let modelArtifactHashes: [String: [String: String]]

    public init(
        nonce: String,
        signature: String,
        statusSignature: String? = nil,
        publicKey: String,
        rdmaDisabled: Bool? = nil,
        sipEnabled: Bool? = nil,
        secureBootEnabled: Bool? = nil,
        binaryHash: String? = nil,
        activeModelHash: String? = nil,
        templateHashes: [String: String] = [:],
        modelHashes: [String: String] = [:],
        modelArtifactHashes: [String: [String: String]] = [:]
    ) {
        self.nonce = nonce
        self.signature = signature
        self.statusSignature = statusSignature
        self.publicKey = publicKey
        self.rdmaDisabled = rdmaDisabled
        self.sipEnabled = sipEnabled
        self.secureBootEnabled = secureBootEnabled
        self.binaryHash = binaryHash
        self.activeModelHash = activeModelHash
        self.templateHashes = templateHashes
        self.modelHashes = modelHashes
        self.modelArtifactHashes = modelArtifactHashes
    }
}

/// One received WebSocket message, other than a close frame, as the session
/// treats it (`CoordinatorClient.inboundFrame`).
enum CoordinatorInboundFrame: Equatable {
    /// A ping or pong: answered by Network.framework, never decoded.
    case control
    /// No data and no control opcode: the transport ended without a close frame.
    case transportClosed
    /// A coordinator message for the codec.
    case message(Data)
}


// MARK: - Errors

/// `LocalizedError` so that the reconnect log and telemetry, which read
/// `localizedDescription`, give this text and not a generic error number.
public enum CoordinatorError: LocalizedError, CustomStringConvertible {
    case invalidURL(String)
    case encodingFailed
    case pongTimeout(after: Duration)
    case connectionClosed(Error)
    case suspensionDetected
    case handshakeTimeout(seconds: TimeInterval)
    case inboundBacklogExceeded(CoordinatorBacklogExcess)

    public var description: String {
        switch self {
        case .invalidURL(let url): return "Invalid coordinator URL: \(url)"
        case .encodingFailed: return "Failed to encode message"
        case .pongTimeout(let bound): return "WebSocket pong timeout (no frame from the coordinator in \(bound.components.seconds)s)"
        case .connectionClosed(let err): return "WebSocket connection closed: \(err.localizedDescription)"
        case .suspensionDetected: return "Process suspension detected (timer gap); forcing reconnect"
        case .handshakeTimeout(let seconds): return "WebSocket handshake did not complete in \(Int(seconds))s"
        case .inboundBacklogExceeded(let excess): return "Coordinator frames not handled in time (\(excess)); link closed"
        }
    }

    public var errorDescription: String? { description }
}

extension CoordinatorClientConfig {
    /// Whether a registration carries a model: the same rule as
    /// `ProviderLoopConfig.admitsModel` (`ProviderExecutionRole.admitsModel`).
    func admitsModel(_ modelID: String, modelType: String? = nil) -> Bool {
        executionRole.admitsModel(modelID, modelType: modelType,
            pairServingGrantedModelIDs: pairServingGrantedModelIDs,
            runtimeCapabilities: runtimeCapabilities,
            localOnlyModelIDs: localOnlyModelIDs)
    }
}
