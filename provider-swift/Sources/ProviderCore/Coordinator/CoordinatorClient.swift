import Foundation
import Network


// MARK: - Coordinator Client Actor

// Access note: stored state and the methods reached across the split are
// `internal` (not `private`) so this actor can be split by concern across the
// CoordinatorClient+Connection/+Inbound/+Registration/+Outbound files in this
// module (Swift `private` is file-scoped). Only members reached across the split
// are widened; behavior is unchanged.
public actor CoordinatorClient {
    /// Upper bound on a single inbound WebSocket message. The coordinator sends each
    /// inference request as ONE text frame carrying the base64 NaCl-box of the full
    /// body; for a vision request that frame includes base64-encoded image bytes and
    /// can be several MiB. Applied to the connection via
    /// `NWProtocolWebSocket.Options.maximumMessageSize` at setup (see
    /// `connectAndRun`): a larger frame is rejected by the transport, which tears
    /// down the entire session and cancels every unrelated in-flight request on this
    /// provider (then reconnects with backoff). Size this comfortably above the
    /// coordinator's 16 MiB sealed-body cap after base64 expansion (×4/3 ≈ 21.3 MiB).
    static let maxInboundMessageBytes = 32 * 1024 * 1024

    internal let config: CoordinatorClientConfig
    internal let stats: AtomicProviderStats
    internal let state: ProviderState

    internal let logger = CoordinatorWSLogger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "coordinator")

    /// Tracks whether the box currently has a usable network path, so reconnect
    /// logs/telemetry can attribute flap to local connectivity vs the coordinator.
    internal let reachability = ReachabilityMonitor()

    internal var eventContinuation: AsyncStream<CoordinatorEvent>.Continuation?
    /// Holds the current connection's outbound continuation. The outbound stream
    /// is recreated per connection (see OutboundRouter / connectAndRun); reusing
    /// one AsyncStream across reconnects silently kills outbound delivery.
    internal let outboundRouter = OutboundRouter()
    internal var drainAcknowledgements: [String: AsyncStream<Bool>.Continuation] = [:]
    /// Signed coordinator requests already served, across connections.
    internal var servedSignedRequests = CoordinatorServedRequests()
    /// Blind requests whose signature verified, so a repeat is not served
    /// (`CoordinatorServedRequests.admitBlindSignature`).
    internal var servedBlindRequests = CoordinatorServedRequests()
    /// The current connection's comparison with the build's coordinator pin,
    /// which heartbeats report (`CoordinatorServerPin.tlsOptions`).
    internal var coordinatorConnectionReport = CoordinatorServerPin.ConnectionReport()
    internal var acknowledgedSwitchDrain: String?
    internal var modelReplacement: PendingModelReplacement?
    internal var modelReadiness: PendingModelReadiness?

    /// Inference-chunk fast path. `chunkBatcher` owns the dedicated serial queue
    /// + coalescing; `chunkSender` is the nonisolated, Sendable handle the
    /// ProviderLoop captures so `emitSSE` can write chunks straight to the live
    /// NWConnection — bypassing the OutboundRouter → AsyncStream → for-await
    /// control path (whose cooperative-pool consumer is starved by MLX decode).
    /// Both are `nonisolated` so the hot path never hops to this actor. The
    /// batcher's connection sink is (re)bound per session in `connectAndRun`;
    /// control messages (heartbeats, attestation, complete/error) keep flowing
    /// through `outboundRouter`.
    nonisolated internal let chunkBatcher: ChunkBatcher
    nonisolated internal let chunkSender: ChunkSender
    /// Per-connection compact binary chunk framing negotiation (contract B):
    /// set on the coordinator's grant, reset on every disconnect/reconnect.
    nonisolated internal let chunkFraming: CompactFramingNegotiation
    /// Resolved ONCE at init (env `DARKBLOOM_COMPACT_FRAMING=1` or injected):
    /// drives both the register offer and whether grants may be accepted.
    nonisolated internal let compactChunkFramingOptIn: Bool
    /// Per-connection wire v2 negotiation (default on; rollback `DARKBLOOM_WIRE_V2=0`). Keys exist only after
    /// a verified wire_v2 grant and are cleared at every connection boundary.
    nonisolated internal let wireV2: WireV2NegotiationState
    /// Resolved ONCE at init (default on; `DARKBLOOM_WIRE_V2=0` disables, or injected).
    nonisolated internal let wireV2OptIn: Bool
    /// Fresh ephemeral handshake offered in this connection's register; nil
    /// when v2 is off or no connection is being established.
    internal var wireV2Handshake: WireV2Handshake?

    /// Active Network.framework WebSocket connection (replaces the prior
    /// `URLSessionWebSocketTask`). Outbound frames are written with the
    /// non-blocking `NWConnection.send`, which buffers in the kernel and returns
    /// immediately instead of `await`-ing each TCP ACK — that is what unblocks
    /// per-stream inference-chunk throughput under concurrent load.
    internal var nwConnection: NWConnection?
    /// The connection a frame handler ended (`abandon(_:)`). Its frames read
    /// before the cancel are not handled; weak, so it never outlives the
    /// connection's own teardown.
    internal weak var abandonedConnection: NWConnection?
    internal var appAttestResumeNonce: String?
    internal var appAttestResumeAnswered = false
    /// Captures the existing process key, never a key serialized in config.
    internal let appAttestResumeResponder: (@Sendable (AppAttestResumeChallenge, String) throws -> AppAttestResumeResponse)?

    /// Serial queue that drives the NWConnection state machine, receive
    /// callbacks, send completions, and pong handlers. Kept off the cooperative
    /// pool and the actor executor. `internal` (not `private`) because the
    /// connection extension in `CoordinatorClient+Connection.swift` starts the
    /// connection and registers the pong handler on it (Swift `private` is
    /// file-scoped, and this actor is split across files).
    internal let connectionQueue = DispatchQueue(label: "dev.darkbloom.coordinator.nw")
    /// Device token that arrived after the initial registration (APNs slow at
    /// startup). Once set, every (re)registration carries it. See refreshAPNsToken.
    internal var apnsTokenOverride: String?

    /// Asked before each connection attempt (`connectAndRun`) for the privacy
    /// capabilities that connection registers with (nil: no change): the
    /// provider loop reads the Secure Boot policy again there while it is
    /// unread. Throwing ends the attempt before it connects, so nothing
    /// registers; `RegistrationRefused` also ends the connection loop and its
    /// event stream.
    internal var registrationPrivacyRefresh: (@Sendable () async throws -> PrivacyCapabilities?)?
    /// Its latest answer; registration sends it in place of `config.privacyCapabilities`.
    internal var refreshedPrivacyCapabilities: PrivacyCapabilities?
    /// The one connection loop `start()` began; nil before it.
    internal var runLoopTask: Task<Void, Never>?

    /// Live APNs device-token source, read by every heartbeat. Defaults to the
    /// process-wide ``APNsBridge`` so a token that ROTATES after registration is
    /// reflected in the next heartbeat — `apnsTokenOverride`/`config` only hold the
    /// value captured at startup, and the late-token watcher in `ProviderLoop`
    /// stops after the first token, so a rotation would otherwise keep the
    /// coordinator pushing code-identity challenges to the dead token until a
    /// reconnect. Injectable so unit tests drive rotation deterministically.
    internal let liveAPNsToken: @Sendable () -> String?

    /// Authoritative live per-model weight hashes pushed by the provider loop.
    /// Nil means the loop has not supplied a snapshot, so registration uses the
    /// daemon-start values. Once supplied, an omitted model hash deliberately
    /// clears the startup value rather than re-advertising stale attestation
    /// state. This does not force a reconnect; challenge responses already use
    /// the live map, and this keeps future registrations consistent.
    internal var modelWeightHashOverrides: [String: String]?

    /// True from the moment this connection's `register` frame was handed to
    /// the transport until the session tears down. Event-triggered heartbeats
    /// check it so an out-of-band heartbeat can never precede registration on
    /// a fresh connection (frames before `register` are a protocol violation);
    /// the baseline heartbeat task starts after registration and needs no
    /// gate. A cluster member's session is registered only at its nonce-bound
    /// acceptance, which sends the connection's first heartbeat at once.
    internal var sessionRegistered = false

    /// One connection's control-only member negotiation; created at connect
    /// when `config.executionRole == .clusterMember` and discarded on every
    /// reconnect. The nonce binds the acceptance to this exact connection.
    var memberNegotiation: ClusterMemberNegotiation?
    /// Set when member acceptance never arrives, arrives late, or is refused.
    /// The reconnect loop exits instead of cycling an unacknowledged member.
    internal var memberRoleFailure = false
    /// The failure was the coordinator not knowing the role: it answered this
    /// connection's registration as an ordinary provider's (`memberOrdinaryAnswer`)
    /// and the negotiation window ended with the connection still open.
    internal var memberRoleUnsupported = false
    /// This connection's coordinator answered the member's registration with
    /// an ordinary provider message (e.g. its desired builds) before any
    /// acknowledgement. Reset with every connection's negotiation.
    internal var memberOrdinaryAnswer = false
    /// When a starting member's registration wait gives up (set by its
    /// `ProviderLoop`); nil when nothing waits. Before it, a reconnect is
    /// never scheduled past it (CoordinatorClient+MemberRegistration).
    internal var memberRegistrationDeadline: ContinuousClock.Instant?
    /// Why the latest connection attempt could not reach the coordinator at
    /// all; nil once an attempt's transport was ready.
    internal var memberUnreachableReason: String?
    /// The reconnect the wait's deadline placed, and the end of its own
    /// terms (handshake, then the connection's negotiation window).
    internal var memberFinalAttemptUntil: ContinuousClock.Instant?
    /// The end of the current attempt's own terms (its handshake's window,
    /// then its connection's negotiation window); nil between attempts.
    internal var memberAttemptUntil: ContinuousClock.Instant?

    /// The member control installed before the first connection, and its
    /// attachment to the current accepted connection. The attachment is nil
    /// until this connection's acceptance and dropped at every boundary.
    internal var nativePairMember: NativePairMemberControl?
    internal var nativePairConnection: NativePairMemberConnection?

    private let shutdownFlag = ShutdownFlag()

    /// Fast, thread-safe shutdown visibility for connection tasks.
    ///
    /// The outbound WebSocket writer checks this once per inference chunk. Keep
    /// the read nonisolated so the hot path does not hop back to the
    /// CoordinatorClient actor just to read a Bool.
    nonisolated internal var shutdownRequested: Bool {
        shutdownFlag.isRequested
    }

    /// Mutable advertised-model list. Seeded from `config.models`; background
    /// prefetch (Layer 3) appends newly-verified builds so re-registration and
    /// reconnects pick them up without dropping the currently-served model.
    internal let advertisedModelStore: AdvertisedModelStore
    internal var ordinaryServingModelIDs: Set<String>

    /// Initial reconnect policy; `runLoop` owns the working copy.
    internal let reconnectPolicy: CoordinatorReconnectPolicy
    /// Ping interval and dead-link bound of every session.
    internal let linkLiveness: CoordinatorLinkLiveness
    /// How much a connection may hold read but not yet handled (`CoordinatorFrameBacklog`).
    internal let inboundBacklog: CoordinatorInboundBacklog

    public init(
        config: CoordinatorClientConfig,
        stats: AtomicProviderStats,
        state: ProviderState,
        liveAPNsToken: (@Sendable () -> String?)? = nil,
        appAttestResumeResponder: (@Sendable (AppAttestResumeChallenge, String) throws -> AppAttestResumeResponse)? = nil,
        reconnectPolicy: CoordinatorReconnectPolicy = CoordinatorReconnectPolicy(),
        linkLiveness: CoordinatorLinkLiveness = CoordinatorLinkLiveness(),
        inboundBacklog: CoordinatorInboundBacklog = CoordinatorInboundBacklog(),
        compactChunkFramingOptIn: Bool = CompactChunkFraming.providerOptIn(),
        wireFastPathOptIn: Bool = ProviderWireFastPath.isEnabled(),
        wireV2OptIn: Bool = WireV2.providerOptIn()
    ) {
        self.config = config
        self.ordinaryServingModelIDs = Set(config.models.map(\.id))
        self.stats = stats
        self.state = state
        self.advertisedModelStore = AdvertisedModelStore(config.models.filter {
            config.admitsModel($0.id, modelType: $0.modelType)
        })
        self.liveAPNsToken = liveAPNsToken ?? { APNsBridge.shared.currentDeviceToken() }
        self.appAttestResumeResponder = appAttestResumeResponder
        self.reconnectPolicy = reconnectPolicy
        self.linkLiveness = linkLiveness
        self.inboundBacklog = inboundBacklog

        // Inference-chunk fast path. The encode closure is the same pure static
        // codec the control path uses; on the (effectively impossible) encode
        // failure of a fixed-shape chunk it returns nil so SendHandle falls back
        // to the control path. A local logger is captured (not `self.logger`,
        // which isn't available while initializing stored properties) to avoid a
        // retain cycle through the actor.
        let chunkLogger = CoordinatorWSLogger(
            subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "coordinator.chunks")
        let wireV2State = WireV2NegotiationState(providerOptIn: wireV2OptIn)
        let batcher = ChunkBatcher(v2Encoder: { records in wireV2State.encodeBatch(records) })
        let framing = CompactFramingNegotiation(providerOptIn: compactChunkFramingOptIn)
        self.chunkFraming = framing
        self.compactChunkFramingOptIn = compactChunkFramingOptIn
        self.wireV2 = wireV2State
        self.wireV2OptIn = wireV2OptIn
        self.wireV2Handshake = nil
        self.chunkBatcher = batcher
        // Choose the hot-path encoder ONCE from the resolved opt-in: the
        // default-off path never reads the negotiation lock or does binary work.
        let reportEncodeFailure: @Sendable () -> Data? = {
            chunkLogger.error(.coordinatorChunkEncodeFailed)
            TelemetryClient.shared.emit(
                kind: .protocolError,
                severity: .error,
                message: "outbound chunk encode failed"
            )
            return nil
        }
        let encode: @Sendable (OutboundMessage) -> Data?
        if wireFastPathOptIn {
            if compactChunkFramingOptIn {
                encode = { message in
                    do {
                        if case .inferenceChunk = message, framing.isNegotiated {
                            return try CoordinatorClientCodec.encodeOutboundMessage(
                                message, compactChunkFraming: true, wireFastPath: true)
                        }
                        return try CoordinatorClientCodec.encodeOutboundMessage(message, wireFastPath: true)
                    } catch {
                        return reportEncodeFailure()
                    }
                }
            } else {
                encode = { message in
                    do {
                        return try CoordinatorClientCodec.encodeOutboundMessage(message, wireFastPath: true)
                    } catch {
                        return reportEncodeFailure()
                    }
                }
            }
        } else if compactChunkFramingOptIn {
            encode = { message in
                do {
                    if case .inferenceChunk = message, framing.isNegotiated {
                        return try CoordinatorClientCodec.encodeOutboundMessage(
                            message, compactChunkFraming: true)
                    }
                    return try CoordinatorClientCodec.encodeOutboundMessage(message)
                } catch {
                    return reportEncodeFailure()
                }
            }
        } else {
            encode = { message in
                do {
                    return try CoordinatorClientCodec.encodeOutboundMessage(message)
                } catch {
                    return reportEncodeFailure()
                }
            }
        }
        self.chunkSender = ChunkSender(batcher: batcher, encode: encode, wireV2: wireV2State)
    }

    /// Add a runtime-verified build to the advertised set so the coordinator
    /// sees it on the NEXT registration (reconnect). Returns true if the model
    /// was newly advertised. The store always holds the FULL union (startup ∪
    /// prefetched), so the currently-served model is never dropped during the
    /// transition — registration carries old + new.
    ///
    /// Why not force a mid-connection re-register here: re-sending a `register`
    /// on the live socket makes the coordinator construct a brand-new provider
    /// record — resetting reputation, re-running attestation, and starting a
    /// SECOND challenge loop alongside the first. That is too disruptive to the
    /// model this provider is actively serving. The clean instant-pickup path is
    /// a dedicated, non-resetting coordinator `models_update` message (Layer 4);
    /// until then the new build is loadable locally immediately (it is in the
    /// advertised set + appears warm in heartbeats once loaded) and is added to
    /// the coordinator's advertised inventory on the next reconnect.
    @discardableResult
    public func advertiseModel(_ model: ModelInfo) -> Bool {
        guard ModelRuntimeRequirements.isNetworkEligible(
            modelID: model.id, modelType: model.modelType,
            localOnlyModelIDs: config.localOnlyModelIDs, available: config.runtimeCapabilities)
        else {
            logger.error(
                "advertiseModel(\(model.id)): permanently ineligible for network serving; refusing advertisement")
            return false
        }
        let isNew = advertisedModelStore.add(model)
        if isNew {
            logger.info("advertiseModel(\(model.id)): added to advertised set (\(self.advertisedModelStore.models.count) total); coordinator picks it up on next registration")
        }
        return isNew
    }

    /// Retire a build from the advertised set (hard swap). After this, a register
    /// or reconnect no longer announces the superseded build to the coordinator.
    @discardableResult
    public func unadvertiseModel(_ modelID: String) -> Bool {
        let removed = advertisedModelStore.remove(id: modelID)
        if removed {
            logger.info("unadvertiseModel(\(modelID)): dropped from advertised set (\(self.advertisedModelStore.models.count) total)")
        }
        return removed
    }

    /// Snapshot of the current advertised model list (startup ∪ runtime
    /// prefetched builds).
    public func currentAdvertisedModels() -> [ModelInfo] {
        advertisedModelStore.models
    }

    /// Start the connection loop. Returns an AsyncStream of events for the caller
    /// to consume, and provides a way to send outbound messages.
    public func start() -> (events: AsyncStream<CoordinatorEvent>, send: @Sendable (OutboundMessage) -> Void) {
        // One connection loop per client: a later start gets an ended stream and a send that drops.
        guard runLoopTask == nil else {
            let (ended, continuation) = AsyncStream<CoordinatorEvent>.makeStream()
            continuation.finish()
            return (ended, { _ in })
        }
        let (eventStream, eventCont) = AsyncStream<CoordinatorEvent>.makeStream()
        self.eventContinuation = eventCont

        // The outbound stream is created per-connection inside connectAndRun and
        // registered with the router; the stable send closure always routes
        // through the router to the live session.
        let router = self.outboundRouter
        let sendFn: @Sendable (OutboundMessage) -> Void = { msg in
            router.yield(msg)
        }

        runLoopTask = Task { [weak self] in
            guard let self else { return }
            await self.runLoop()
        }

        return (eventStream, sendFn)
    }

    public func shutdown() {
        failDrainBarriers()
        failModelReplacements()
        shutdownFlag.request()
        closeCurrentConnection()
        eventContinuation?.finish()
        outboundRouter.finish()
    }

    /// Send a WebSocket close frame (going-away) on the current connection and
    /// then tear it down. Mirrors the old
    /// `URLSessionWebSocketTask.cancel(with: .goingAway, reason: nil)`: a clean
    /// close lets the coordinator deregister us promptly instead of waiting out a
    /// ping/pong timeout. Queue the frame and cancel immediately so shutdown does
    /// not depend on an unreachable peer acknowledging it. Used for permanent shutdown
    /// and for the APNs-refresh forced reconnect (the reconnect loop re-runs
    /// registration while `shutdownRequested` is still false). Fire-and-forget:
    /// the actor is not blocked waiting for the frame to flush.
    private func closeCurrentConnection() {
        detachNativePairMember()
        guard let connection = nwConnection else { return }
        nwConnection = nil
        appAttestResumeNonce = nil
        appAttestResumeAnswered = false
        // Best-effort close frame: enqueue a .goingAway close frame so the
        // coordinator sees a clean WS shutdown. Then cancel immediately —
        // don't gate on the close frame flushing, because if the connection is
        // still handshaking, the write side is wedged, or the peer is
        // unreachable, the completion handler never fires and cancel() never
        // runs, leaving the connection (and its reconnect-blocking state) alive.
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = .protocolCode(.goingAway)
        let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
        connection.send(
            content: nil,
            contentContext: context,
            isComplete: true,
            completion: .contentProcessed { _ in }
        )
        connection.cancel()
    }

    /// Record late token delivery without interrupting a live connection.
    /// ProviderLoop owns the subsequent drain and re-registration.
    internal func updateAPNsTokenForNextRegistration(_ token: String) -> Bool {
        guard apnsTokenOverride != token else { return false }
        apnsTokenOverride = token
        return true
    }

    /// Raw transport action. Production callers must pass through ProviderLoop's
    /// admitted-work + terminal acknowledgement barrier before invoking it.
    internal func reconnectAfterDrain() {
        closeCurrentConnection()
    }

    /// Replace the authoritative per-model weight-hash snapshot used by future
    /// (re)registrations. Omitted entries clear daemon-start hashes.
    public func updateModelWeightHashes(_ hashes: [String: String]) {
        modelWeightHashOverrides = hashes
    }

    /// Sets what each connection attempt asks for its privacy capabilities
    /// first (`registrationPrivacyRefresh`); set it before `start()`.
    public func setRegistrationPrivacyRefresh(_ refresh: (@Sendable () async throws -> PrivacyCapabilities?)?) {
        registrationPrivacyRefresh = refresh
    }
}

/// Thrown by `CoordinatorClient.registrationPrivacyRefresh` when this Mac must
/// not register at all (a boot-settings refusal found after startup): the
/// connection loop makes no more attempts and ends its event stream.
public struct RegistrationRefused: LocalizedError, Equatable {
    public let reason: String
    public init(reason: String) { self.reason = reason }
    public var errorDescription: String? { reason }
}

// MARK: - Security Checks Namespace

/// Coordinator-facing access to the provider's live SIP posture check.
enum SecurityChecks {
    static func isSIPEnabled() -> Bool {
        checkSIPEnabled()
    }
}


// MARK: - Logger

// Keep the historical coordinator-specific name while sharing ProviderLogger's
// closed public vocabulary and private-by-default String overloads.
internal typealias CoordinatorWSLogger = ProviderLogger
