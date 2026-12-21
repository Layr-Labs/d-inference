/// MockCoordinator -- self-contained Hummingbird-based fake coordinator used by
/// the integration test suite. Exposes the same HTTP and WebSocket surface the
/// real coordinator implements, scoped down to whatever the Swift provider's
/// startup, registration, attestation, telemetry, model-catalog,
/// release, and update-banner code paths exercise.
///
/// All routes run against a system-assigned port (`127.0.0.1:0`) so multiple
/// integration tests can bring up isolated instances in parallel without
/// stepping on each other. Tests start a mock with `start()`, drive the
/// provider against the returned base URL, push synthetic frames with
/// `pushAttestationChallenge` / `pushInferenceRequest` / `pushCancel`, and
/// drain captured messages via `snapshot()`.
///
/// The mock does not pretend to be cryptographically meaningful: it generates
/// no Secure Enclave material and does not validate signatures. It only
/// exists to round-trip the wire format and the libsodium NaCl box, which are
/// real (the encryption helpers run inside `NodeKeyPair`).

import Foundation
import ProviderAppAttest
import HTTPTypes
import Hummingbird
import HummingbirdCore
import HummingbirdWebSocket
import Logging
import NIOCore
@testable import ProviderCore

// MARK: - Public types

/// Captured wire messages received from the provider. Cumulative for the
/// lifetime of the mock; tests inspect a snapshot after each interaction.
public struct CapturedMessages: Sendable {
    public var drainBarriers: [String] = []
    public var drainBarrierNotices: [ProviderDrainNotice] = []
    public var appAttestShadow: [AppAttestShadowPayload] = []
    public var appAttestResume: [AppAttestResumeResponse] = []
    public var registers: [ProviderMessage.Register] = []
    /// The exact bytes of each `register` frame, in arrival order.
    public var registerFrames: [Data] = []
    /// How many provider WebSockets this mock accepted.
    public var webSocketsOpened = 0
    /// Report only: when each `register` frame arrived, in arrival order.
    public var registerArrivals: [ContinuousClock.Instant] = []
    /// Report only: when each provider WebSocket opened here.
    public var webSocketOpenTimes: [ContinuousClock.Instant] = []
    /// Report only: when the mock's handler of each provider WebSocket ended.
    public var webSocketsClosed: [ContinuousClock.Instant] = []
    public var heartbeats: [ProviderMessage.Heartbeat] = []
    public var attestationResponses: [ProviderMessage.AttestationResponse] = []
    public var codeAttestationResponses: [ProviderMessage.CodeAttestationResponse] = []
    public var inferenceAccepted: [ProviderMessage.InferenceAccepted] = []
    public var serviceReservationReleases: [String] = []
    public var inferenceChunks: [ProviderMessage.InferenceResponseChunk] = []
    public var inferenceComplete: [ProviderMessage.InferenceComplete] = []
    /// The exact bytes of each `inference_complete` frame, in arrival order.
    public var inferenceCompleteFrames: [Data] = []
    public var inferenceErrors: [ProviderMessage.InferenceError] = []
    /// The exact bytes of each `inference_error` frame, in arrival order.
    public var inferenceErrorFrames: [Data] = []
    public var loadModelStatuses: [ProviderMessage.LoadModelStatus] = []
    public var prefetchModelStatuses: [ProviderMessage.PrefetchModelStatus] = []
    public var modelsUpdates: [ProviderMessage.ModelsUpdate] = []
    public var modelsReplacements: [ProviderMessage.ModelsReplace] = []
    public var modelsReplacementReadiness: [ProviderMessage.ModelsReplaceReady] = []
    public var prefixCacheLookups: [ProviderMessage.PrefixCacheLookup] = []
    public var prefixCacheReady: [ProviderMessage.PrefixCacheReady] = []
    public var prefixCacheLookupsV2: [ProviderMessage.PrefixCacheLookupV2] = []
    public var prefixCacheReadyV2: [ProviderMessage.PrefixCacheReadyV2] = []
    public var capacityQuotes: [ProviderMessage.CapacityQuote] = []
    /// Native-pair member control frames, captured verbatim (never answered).
    public var nativePairs: [NativePairMessage] = []
    /// Raw bodies POSTed to the retired `/v1/telemetry/events` route. The
    /// provider never sends telemetry; this only catches a regression.
    public var telemetryPosts: [Data] = []
    /// The query of each `GET /v1/cluster/approvals`, in arrival order.
    public var clusterApprovalQueries: [String] = []
    /// The body and `Authorization` header of each `POST /v1/cluster/owner-approvals`, in arrival order.
    public var clusterApprovalPosts: [Data] = []
    public var clusterApprovalAuthorizations: [String] = []
    /// The `Authorization` header of each `GET /v1/cluster/owner-approvals`, in arrival order.
    public var ownerApprovalAuthorizations: [String] = []
    /// The id of each `DELETE /v1/cluster/owner-approvals/{id}`, in arrival order.
    public var ownerApprovalDeletes: [String] = []

    public init() {}
}

/// Events emitted by the mock to let tests synchronize with the WebSocket
/// lifecycle and the messages flowing across it. The stream survives the
/// mock's lifetime; close it via `shutdown()`.
public enum MockEvent: Sendable {
    /// A provider WebSocket connection was upgraded.
    case wsConnected
    /// A wire message was received from the provider.
    case providerMessage(ProviderMessage)
    /// Something was POSTed to the retired `/v1/telemetry/events` route.
    case telemetryPosted(Data)
    /// The active WebSocket connection ended (cleanly or otherwise).
    case wsClosed
}

/// Override knob for the device-code flow. Defaults to "authorized on first
/// poll" so tests don't have to wait through retry intervals.
public struct MockDeviceCodeFixture: Sendable {
    public var deviceCode: String
    public var userCode: String
    public var verificationURI: String
    public var expiresIn: Int
    public var interval: Int
    public var token: String
    public var authorizeImmediately: Bool

    public init(
        deviceCode: String = "mock-device-code",
        userCode: String = "MOCK-1234",
        verificationURI: String = "https://example.test/link",
        expiresIn: Int = 300,
        interval: Int = 1,
        token: String = "mock-auth-token",
        authorizeImmediately: Bool = true
    ) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationURI = verificationURI
        self.expiresIn = expiresIn
        self.interval = interval
        self.token = token
        self.authorizeImmediately = authorizeImmediately
    }
}

/// Fixture for `GET /v1/releases/latest`. The shape mirrors what
/// `SelfUpdater` decodes (it accepts `bundle_hash`, `sha256`, or
/// `binary_hash`).
public struct MockReleaseFixture: Sendable {
    public var version: String
    public var platform: String
    public var url: String
    public var bundleHash: String
    public var binaryHash: String?
    public var metallibHash: String?

    public init(
        version: String = "0.99.0",
        platform: String = "macos-arm64",
        url: String = "https://example.test/darkbloom-bundle-macos-arm64.tar.gz",
        bundleHash: String = String(repeating: "a", count: 64),
        binaryHash: String? = nil,
        metallibHash: String? = nil
    ) {
        self.version = version
        self.platform = platform
        self.url = url
        self.bundleHash = bundleHash
        self.binaryHash = binaryHash
        self.metallibHash = metallibHash
    }
}

/// Fixture for `GET /api/version` (the UpdateBanner endpoint).
public struct MockVersionFixture: Sendable {
    public var version: String
    public var changelog: String?

    public init(version: String, changelog: String? = nil) {
        self.version = version
        self.changelog = changelog
    }
}

// MARK: - MockCoordinator

public final class MockCoordinator: @unchecked Sendable {

    // MARK: Fixtures

    /// Default catalog used by `GET /v1/models/catalog` unless overridden.
    public static let defaultCatalog: [CatalogModel] = [
        CatalogModel(
            id: "mlx-community/Qwen3-0.6B-8bit",
            s3Name: "Qwen3-0.6B-8bit",
            displayName: "Qwen3 0.6B 8bit",
            modelType: "text",
            sizeGb: 0.7,
            architecture: "0.6B dense",
            description: "Tiny test model",
            minRamGb: 4,
            active: true,
            weightHash: String(repeating: "d", count: 64)
        )
    ]

    public let catalog: [CatalogModel]
    public let release: MockReleaseFixture
    public let releaseArtifact: Data?
    public let version: MockVersionFixture
    public let deviceCode: MockDeviceCodeFixture

    // MARK: State

    private let lock = NSLock()
    private var captured = CapturedMessages()
    private var acknowledgedReadiness = Set<String>()
    /// `GET /v1/cluster/approvals`: the status and exact body bytes answered; nil answers 404 (pair control off).
    private var clusterApprovals: (status: Int, body: Data, location: String?)?
    /// `POST /v1/cluster/owner-approvals` and `GET /v1/cluster/owner-approvals`: the same; nil answers 404 (owner
    /// approvals off).
    private var clusterApprovalRequests: (status: Int, body: Data, location: String?)?
    private var ownerApprovals: (status: Int, body: Data, location: String?)?
    /// `DELETE /v1/cluster/owner-approvals/{id}`: the status answered.
    private var ownerApprovalDeleteStatus = 204
    private var activeOutbound: WebSocketOutboundWriter?
    private var bound: BoundServer?

    private let (eventStream, eventContinuation): (
        AsyncStream<MockEvent>, AsyncStream<MockEvent>.Continuation
    ) = {
        let (s, c) = AsyncStream<MockEvent>.makeStream(bufferingPolicy: .unbounded)
        return (s, c)
    }()

    private struct BoundServer {
        let baseURL: URL
        let serverTask: Task<Void, Never>
    }

    private let acknowledgeDrains: Bool
    private let acknowledgeModelReplacements: Bool
    private let acknowledgeModelReadiness: Bool
    private let modelReplacementRejection: String?
    private let rejectedReplacementModelIDs: Set<String>

    // MARK: Init

    public init(
        acknowledgeDrains: Bool = true,
        acknowledgeModelReplacements: Bool = true,
        acknowledgeModelReadiness: Bool = true,
        modelReplacementRejection: String? = nil,
        rejectedReplacementModelIDs: Set<String> = [],
        catalog: [CatalogModel] = MockCoordinator.defaultCatalog,
        release: MockReleaseFixture = MockReleaseFixture(),
        releaseArtifact: Data? = nil,
        version: MockVersionFixture = MockVersionFixture(version: "0.5.0"),
        deviceCode: MockDeviceCodeFixture = MockDeviceCodeFixture()
    ) {
        self.acknowledgeDrains = acknowledgeDrains
        self.acknowledgeModelReplacements = acknowledgeModelReplacements
        self.acknowledgeModelReadiness = acknowledgeModelReadiness
        self.modelReplacementRejection = modelReplacementRejection
        self.rejectedReplacementModelIDs = rejectedReplacementModelIDs
        self.catalog = catalog
        self.release = release
        self.releaseArtifact = releaseArtifact
        self.version = version
        self.deviceCode = deviceCode
    }

    // MARK: Public API

    /// AsyncStream of lifecycle and message events. Iterate with caution: the
    /// stream only finishes when `shutdown()` is called.
    public var events: AsyncStream<MockEvent> { eventStream }

    /// What `GET /v1/cluster/approvals` answers from now on; nil answers 404, as a coordinator without pairing does.
    /// `location` adds a `Location` header (a redirect the provider must not follow).
    public func setClusterApprovals(status: Int = 200, body: Data?, location: String? = nil) {
        lock.withLock { clusterApprovals = body.map { (status, $0, location) } }
    }

    /// What `POST /v1/cluster/owner-approvals` answers from now on; nil answers 404, as a coordinator without owner
    /// approvals does. `location` adds a `Location` header (a redirect the provider must not follow).
    public func setClusterApprovalRequests(status: Int = 201, body: Data?, location: String? = nil) {
        lock.withLock { clusterApprovalRequests = body.map { (status, $0, location) } }
    }

    /// What `GET /v1/cluster/owner-approvals` answers from now on; nil answers 404.
    public func setOwnerApprovals(status: Int = 200, body: Data?, location: String? = nil) {
        lock.withLock { ownerApprovals = body.map { (status, $0, location) } }
    }

    /// What `DELETE /v1/cluster/owner-approvals/{id}` answers from now on (204 by default).
    public func setOwnerApprovalDeleteStatus(_ status: Int) {
        lock.withLock { ownerApprovalDeleteStatus = status }
    }

    /// The coordinator's strict reading of a `POST /v1/cluster/owner-approvals` body: exactly `provider_version`,
    /// `model`, `artifact_sha256` (64 lowercase hex) and `schedule` (1 or 2), each once; anything else is its 400.
    static func isOwnerApprovalRequest(_ body: Data) -> Bool {
        guard let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              Set(fields.keys) == ["provider_version", "model", "artifact_sha256", "schedule"],
              let version = fields["provider_version"] as? String, !version.isEmpty,
              let model = fields["model"] as? String, !model.isEmpty,
              let artifact = fields["artifact_sha256"] as? String, artifact.count == 64,
              artifact.allSatisfy({ "0123456789abcdef".contains($0) }),
              let schedule = fields["schedule"] as? Int, [1, 2].contains(schedule) else { return false }
        return true
    }

    /// The answer set for a cluster approval route: its status, exact body bytes and `Location`; nil is a 404.
    private static func answer(_ answer: (status: Int, body: Data, location: String?)?) -> Response {
        guard let answer else { return makeJSONResponse(body: ["error": "not found"], status: .notFound) }
        var headers: HTTPFields = [.contentType: "application/json"]
        if let location = answer.location { headers[.location] = location }
        return Response(status: .init(code: answer.status), headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: answer.body)))
    }

    /// Return a snapshot of all messages captured so far. Each call clones the
    /// underlying state, so the returned value is safe to inspect without
    /// holding any locks.
    public func snapshot() -> CapturedMessages {
        lock.withLock { captured }
    }

    /// Bring the server up on a system-assigned port and return the bound
    /// base URL. The WebSocket route is at `${baseURL}/ws/provider` (with
    /// `ws://` scheme); HTTP routes use the returned URL directly. `port`
    /// brings it up on a port a client is already retrying (a coordinator
    /// that comes back).
    public func start(port: Int = 0) async throws -> URL {
        // Hummingbird logs at .error during graceful shutdown ("Already
        // closed", child-channel cancellation) which pollutes the test
        // output without indicating a real problem. Crank the level so the
        // mock is silent in normal runs; bump back down with an env var if
        // you're debugging the harness itself.
        var logger = Logger(label: "MockCoordinator")
        if let envLevel = ProcessInfo.processInfo.environment["MOCK_COORDINATOR_LOG_LEVEL"],
           let level = Logger.Level(rawValue: envLevel)
        {
            logger.logLevel = level
        } else {
            logger.logLevel = .critical
        }
        let router = makeRouter()

        // Hummingbird picks an ephemeral port when port == 0; we discover the
        // actual port via onServerRunning. Funneled through a one-shot
        // continuation so start() can resolve only once the listening socket
        // is up.
        let portBox = OneShotPortBox()

        let app = Application(
            router: router,
            server: .http1WebSocketUpgrade(webSocketRouter: router),
            configuration: .init(
                address: .hostname("127.0.0.1", port: port),
                serverName: "MockCoordinator"
            ),
            onServerRunning: { @Sendable channel in
                let port = channel.localAddress?.port ?? 0
                portBox.complete(port)
            },
            logger: logger
        )

        let serverTask = Task<Void, Never> {
            do {
                try await app.runService(gracefulShutdownSignals: [])
            } catch {
                // ServiceGroup swallows cancellation; anything else is a
                // bug in the test harness, not the production code we care
                // about. Signal it via the event stream so the test can
                // notice if it's looking.
                logger.warning("MockCoordinator server crashed: \(error)")
            }
        }

        let port = await portBox.value
        guard port > 0 else {
            serverTask.cancel()
            throw MockCoordinatorError.failedToBind
        }

        let baseURL = URL(string: "http://127.0.0.1:\(port)")!
        lock.withLock {
            self.bound = BoundServer(baseURL: baseURL, serverTask: serverTask)
        }
        return baseURL
    }

    /// Shut down the mock, closing any active WebSocket and stopping the
    /// HTTP server. Safe to call multiple times.
    public func shutdown() async {
        let snapshot: BoundServer? = lock.withLock {
            let outbound = self.activeOutbound
            self.activeOutbound = nil
            let bound = self.bound
            self.bound = nil
            // Close the WS politely; ignore failures.
            if let outbound {
                Task { try? await outbound.close(.goingAway, reason: nil) }
            }
            return bound
        }
        snapshot?.serverTask.cancel()
        _ = await snapshot?.serverTask.value
        eventContinuation.finish()
    }

    /// Wait until `predicate` becomes true on a fresh snapshot, polling at
    /// roughly 25ms intervals. Returns the matching snapshot or nil after the
    /// deadline.
    public func waitForSnapshot(
        timeout: Duration = .seconds(5),
        where predicate: @Sendable (CapturedMessages) -> Bool
    ) async throws -> CapturedMessages? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let s = snapshot()
            if predicate(s) { return s }
            try await Task.sleep(for: .milliseconds(25))
        }
        let final = snapshot()
        return predicate(final) ? final : nil
    }

    /// Wait for the first register message and return it.
    public func awaitFirstRegister(
        timeout: Duration = .seconds(5)
    ) async throws -> ProviderMessage.Register? {
        let s = try await waitForSnapshot(timeout: timeout) { !$0.registers.isEmpty }
        return s?.registers.first
    }

    // MARK: Push helpers

    public func pushAppAttestResume(_ challenge: AppAttestResumeChallenge) async throws {
        try await sendCoordinatorMessage(.appAttestResume(challenge))
    }

    public func pushAppAttestShadow(_ payload: AppAttestShadowPayload) async throws {
        try await sendCoordinatorMessage(.appAttestShadow(payload))
    }

    public func pushCapacityProbe(_ probe: CoordinatorMessage.CapacityProbe) async throws {
        try await sendCoordinatorMessage(.capacityProbe(probe))
    }

    public func pushTrustStatus(_ status: CoordinatorMessage.TrustStatus) async throws {
        try await sendCoordinatorMessage(.trustStatus(status))
    }

    public func pushAttestationChallenge(
        nonce: String,
        timestamp: String,
        signingProtocol: Int? = nil,
        modelArtifactProtocol: Int? = nil
    ) async throws {
        let msg = CoordinatorMessage.attestationChallenge(
            .init(nonce: nonce, timestamp: timestamp, signingProtocol: signingProtocol,
                  modelArtifactProtocol: modelArtifactProtocol))
        try await sendCoordinatorMessage(msg)
    }

    /// A nonce of the coordinator's shape (standard base64 of 32 bytes), which
    /// `ProviderLoop` signs only with a current `challengeTimestamp()`.
    public static func challengeNonce(_ fill: UInt8) -> String {
        Data(repeating: fill, count: 32).base64EncodedString()
    }

    /// The coordinator's challenge timestamp (UTC RFC 3339, to the second).
    public static func challengeTimestamp(_ date: Date = Date()) -> String {
        date.formatted(.iso8601)
    }

    /// Encrypt `chatRequestJSON` to `providerPublicKeyBase64` using a fresh
    /// ephemeral keypair, then push a synthetic `inference_request` over the
    /// active WebSocket.
    public func pushInferenceRequest(
        requestId: String,
        providerPublicKeyBase64: String,
        chatRequestJSON: Data,
        firstContentBudgetMs: Int64? = nil,
        cacheReceiptNonce: String? = nil,
        cacheScope: String? = nil,
        visionCacheScope: String? = nil,
        consumerKeyPair: NodeKeyPair? = nil,
        serviceReservationID: String? = nil,
        gemmaPromptContract: Int? = nil,
        responsePadding: Int? = nil
    ) async throws {
        guard let providerPubKeyData = Data(base64Encoded: providerPublicKeyBase64),
              providerPubKeyData.count == 32
        else {
            throw MockCoordinatorError.invalidProviderPublicKey
        }
        let consumerKeys = consumerKeyPair ?? NodeKeyPair.generate()
        let payload = try consumerKeys.encryptPayload(
            recipientPublicKey: providerPubKeyData,
            plaintext: chatRequestJSON
        )
        let msg = CoordinatorMessage.inferenceRequest(.init(
            requestId: requestId,
            encryptedBody: payload,
            firstContentBudgetMs: firstContentBudgetMs,
            cacheReceiptNonce: cacheReceiptNonce,
            cacheScope: cacheScope,
            visionCacheScope: visionCacheScope,
            serviceReservationID: serviceReservationID,
            gemmaPromptContract: gemmaPromptContract,
            responsePadding: responsePadding
        ))
        try await sendCoordinatorMessage(msg)
    }

    /// Pushes an `inference_request` the test built itself.
    public func pushInferenceRequest(_ request: CoordinatorMessage.InferenceRequest) async throws {
        try await sendCoordinatorMessage(.inferenceRequest(request))
    }

    /// Pushes one coordinator frame as raw JSON, whatever members it has.
    public func pushRawFrame(_ object: [String: Any]) async throws {
        let outbound: WebSocketOutboundWriter? = lock.withLock { activeOutbound }
        guard let outbound else { throw MockCoordinatorError.noActiveWebSocket }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        try await outbound.write(.text(json))
    }

    public func pushCancel(requestId: String) async throws {
        let msg = CoordinatorMessage.cancel(.init(requestId: requestId))
        try await sendCoordinatorMessage(msg)
    }

    public func pushModelsReplaceAck(_ ack: CoordinatorMessage.ModelsReplaceAck) async throws {
        try await sendCoordinatorMessage(.modelsReplaceAck(ack))
    }

    public func pushModelsReplaceResumed(_ ack: CoordinatorMessage.ModelsReplaceResumed) async throws {
        try await sendCoordinatorMessage(.modelsReplaceResumed(ack))
    }

    public func pushDesiredModels(_ entries: [CoordinatorMessage.DesiredModelEntry]) async throws {
        try await sendCoordinatorMessage(.desiredModels(.init(models: entries)))
    }

    public func pushLoadModel(modelId: String) async throws {
        let msg = CoordinatorMessage.loadModel(.init(modelId: modelId))
        try await sendCoordinatorMessage(msg)
    }

    public func pushPrefetchModel(modelId: String, priority: Int = 0) async throws {
        try await sendCoordinatorMessage(.prefetchModel(.init(modelId: modelId, priority: priority)))
    }

    /// Echo a member acceptance exactly as the coordinator sends it; the
    /// client's negotiation refuses any nonce that is not its own.
    public func pushClusterMemberAcceptance(nonce: String, providerID: String = "mock-provider") async throws {
        try await sendCoordinatorMessage(.clusterMemberAccepted(ClusterMemberAccepted(
            executionRole: .clusterMember, memberRegistrationNonce: nonce, providerID: providerID)))
    }

    /// Push a native-pair coordinator frame as raw text (bypasses the
    /// CoordinatorMessage codec exactly like the real wire).
    public func pushNativePair(_ message: NativePairMessage) async throws {
        let outbound: WebSocketOutboundWriter? = lock.withLock { activeOutbound }
        guard let outbound else { throw MockCoordinatorError.noActiveWebSocket }
        let bytes = try JSONEncoder().encode(message)
        try await outbound.write(.text(String(decoding: bytes, as: UTF8.self)))
    }

    /// Force-close the active provider WebSocket so the provider's reconnect
    /// loop kicks in. The close frame carries `closeCode` and `reason`: an
    /// ordinary close (1000) by default, so a test can inject a close that the
    /// server side sends to every provider at once (1001, or 1012 from the edge
    /// on a Conductor change).
    public func dropActiveWebSocket(
        closeCode: UInt16 = 1000, reason: String? = "mock dropping"
    ) async {
        let outbound: WebSocketOutboundWriter? = lock.withLock {
            let o = self.activeOutbound
            self.activeOutbound = nil
            return o
        }
        if let outbound {
            try? await outbound.close(.init(codeNumber: Int(closeCode)), reason: reason)
        }
    }

    // MARK: Internals

    private func sendCoordinatorMessage(_ msg: CoordinatorMessage) async throws {
        let outbound: WebSocketOutboundWriter? = lock.withLock { activeOutbound }
        guard let outbound else { throw MockCoordinatorError.noActiveWebSocket }
        let json = try ProviderProtocolCodec.encodeCoordinatorMessageString(msg)
        try await outbound.write(.text(json))
    }

    // MARK: Router

    private func makeRouter() -> Router<BasicWebSocketRequestContext> {
        let router = Router(context: BasicWebSocketRequestContext.self)

        // ----- WebSocket: /ws/provider -----
        router.ws("/ws/provider") { [weak self] inbound, outbound, _ in
            guard let self else { return }
            self.lock.withLock {
                self.activeOutbound = outbound
                self.captured.webSocketsOpened += 1
                self.captured.webSocketOpenTimes.append(.now)
            }
            self.eventContinuation.yield(.wsConnected)
            defer {
                self.lock.withLock {
                    if self.activeOutbound != nil {
                        self.activeOutbound = nil
                    }
                    self.captured.webSocketsClosed.append(.now)
                }
                self.eventContinuation.yield(.wsClosed)
            }

            do {
                var iterator = inbound.makeAsyncIterator()
                while let message = try await iterator.nextMessage(maxSize: 1_000_000) {
                    switch message {
                    case .text(let text):
                        self.handleProviderMessage(text)
                    case .binary(let buffer):
                        if let text = buffer.getString(at: buffer.readerIndex,
                                                      length: buffer.readableBytes) {
                            self.handleProviderMessage(text)
                        }
                    }
                }
            } catch {
                // Connection-level errors (closed, protocol error) end the
                // handler. The defer above tags it as closed.
            }
        }

        // ----- HTTP: /v1/models/catalog -----
        router.get("/v1/models/catalog") { [weak self] _, _ -> Response in
            guard let self else {
                return MockCoordinator.makeJSONResponse(
                    body: ["error": "mock dead"], status: .internalServerError
                )
            }
            return MockCoordinator.makeJSONResponse(body: ["models": self.catalog])
        }

        // ----- HTTP: /v1/cluster/approvals -----
        router.get("/v1/cluster/approvals") { [weak self] request, _ -> Response in
            guard let self else {
                return MockCoordinator.makeJSONResponse(body: ["error": "mock dead"], status: .internalServerError)
            }
            let query = request.uri.query ?? ""
            let answer = self.lock.withLock { () -> (status: Int, body: Data, location: String?)? in
                self.captured.clusterApprovalQueries.append(query)
                return self.clusterApprovals
            }
            return MockCoordinator.answer(answer)
        }

        // ----- HTTP: /v1/cluster/owner-approvals -----
        router.post("/v1/cluster/owner-approvals") { [weak self] request, _ -> Response in
            guard let self else {
                return MockCoordinator.makeJSONResponse(body: ["error": "mock dead"], status: .internalServerError)
            }
            let body = Data(try await request.body.collect(upTo: 64 * 1024).readableBytesView)
            let answer = self.lock.withLock { () -> (status: Int, body: Data, location: String?)? in
                self.captured.clusterApprovalPosts.append(body)
                self.captured.clusterApprovalAuthorizations.append(request.headers[.authorization] ?? "")
                return self.clusterApprovalRequests
            }
            guard answer == nil || MockCoordinator.isOwnerApprovalRequest(body) else {
                return MockCoordinator.makeJSONResponse(body: ["error": "invalid request"], status: .badRequest)
            }
            return MockCoordinator.answer(answer)
        }
        router.delete("/v1/cluster/owner-approvals/**") { [weak self] request, _ -> Response in
            guard let self else {
                return MockCoordinator.makeJSONResponse(body: ["error": "mock dead"], status: .internalServerError)
            }
            let prefix = "/v1/cluster/owner-approvals/"
            let path = request.uri.path.removingPercentEncoding ?? request.uri.path
            let status = self.lock.withLock { () -> Int in
                self.captured.ownerApprovalDeletes.append(String(path.dropFirst(prefix.count)))
                return self.ownerApprovalDeleteStatus
            }
            return Response(status: .init(code: status))
        }
        router.get("/v1/cluster/owner-approvals") { [weak self] request, _ -> Response in
            guard let self else {
                return MockCoordinator.makeJSONResponse(body: ["error": "mock dead"], status: .internalServerError)
            }
            return MockCoordinator.answer(self.lock.withLock { () -> (status: Int, body: Data, location: String?)? in
                self.captured.ownerApprovalAuthorizations.append(request.headers[.authorization] ?? "")
                return self.ownerApprovals
            })
        }

        // ----- HTTP: /v1/releases/latest -----
        router.get("/v1/releases/latest") { [weak self] _, _ -> Response in
            guard let self else {
                return MockCoordinator.makeJSONResponse(
                    body: ["error": "mock dead"], status: .internalServerError
                )
            }
            let releaseURL: String
            if self.release.url == "mock://release-artifact" {
                releaseURL = self.lock.withLock {
                    self.bound?.baseURL
                        .appendingPathComponent("mock-release-artifact")
                        .absoluteString
                } ?? self.release.url
            } else {
                releaseURL = self.release.url
            }
            let body = ReleaseLatestPayload(
                version: self.release.version,
                platform: self.release.platform,
                url: releaseURL,
                bundle_hash: self.release.bundleHash,
                binary_hash: self.release.binaryHash,
                metallib_hash: self.release.metallibHash
            )
            return MockCoordinator.makeJSONResponse(body: body)
        }

        router.get("/mock-release-artifact") { [weak self] _, _ -> Response in
            guard let artifact = self?.releaseArtifact else {
                return MockCoordinator.makeJSONResponse(
                    body: ["error": "release artifact missing"],
                    status: .notFound
                )
            }
            return Response(
                status: .ok,
                headers: [.contentType: "application/gzip"],
                body: .init(byteBuffer: ByteBuffer(bytes: artifact))
            )
        }

        // ----- HTTP: /api/version (UpdateBanner) -----
        router.get("/api/version") { [weak self] _, _ -> Response in
            guard let self else {
                return MockCoordinator.makeJSONResponse(
                    body: ["error": "mock dead"], status: .internalServerError
                )
            }
            let body = APIVersionPayload(
                version: self.version.version,
                changelog: self.version.changelog
            )
            return MockCoordinator.makeJSONResponse(body: body)
        }

        // ----- HTTP: /v1/device/code -----
        router.post("/v1/device/code") { [weak self] _, _ -> Response in
            guard let self else {
                return MockCoordinator.makeJSONResponse(
                    body: ["error": "mock dead"], status: .internalServerError
                )
            }
            let body = DeviceCodePayload(
                device_code: self.deviceCode.deviceCode,
                user_code: self.deviceCode.userCode,
                verification_uri: self.deviceCode.verificationURI,
                expires_in: self.deviceCode.expiresIn,
                interval: self.deviceCode.interval
            )
            return MockCoordinator.makeJSONResponse(body: body)
        }

        // ----- HTTP: /v1/device/token -----
        router.post("/v1/device/token") { [weak self] _, _ -> Response in
            guard let self else {
                return MockCoordinator.makeJSONResponse(
                    body: ["error": "mock dead"], status: .internalServerError
                )
            }
            if self.deviceCode.authorizeImmediately {
                let body = DeviceTokenAuthorized(
                    status: "authorized",
                    token: self.deviceCode.token
                )
                return MockCoordinator.makeJSONResponse(body: body)
            } else {
                let body = DeviceTokenPending(status: "authorization_pending")
                return MockCoordinator.makeJSONResponse(body: body)
            }
        }

        // ----- HTTP: /v1/telemetry/events (retired; regression trap) -----
        router.post("/v1/telemetry/events") { [weak self] request, _ -> Response in
            guard let self else {
                return MockCoordinator.makeJSONResponse(
                    body: ["error": "mock dead"], status: .internalServerError
                )
            }
            let buffer: ByteBuffer
            do {
                buffer = try await request.body.collect(upTo: 5_000_000)
            } catch {
                return MockCoordinator.makeJSONResponse(
                    body: ["error": "body collection failed: \(error)"],
                    status: .badRequest
                )
            }
            // Record every body, whatever its shape: any POST here is a
            // privacy regression.
            let body = Data(buffer: buffer)
            self.lock.withLock { self.captured.telemetryPosts.append(body) }
            self.eventContinuation.yield(.telemetryPosted(body))
            return MockCoordinator.makeJSONResponse(body: ["accepted": true])
        }

        return router
    }

    private func handleProviderMessage(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        // Native-pair member frames are captured raw alongside ordinary
        // provider messages; the mock never signs or answers them.
        if let native = try? NativePairMessage.decodePublicFrame(data) {
            lock.withLock { captured.nativePairs.append(native) }
            return
        }
        guard let parsed = try? ProviderProtocolCodec.decodeProviderMessage(from: data) else {
            return
        }

        lock.withLock {
            switch parsed {
            case .drainBarrier(let id): captured.drainBarriers.append(id)
            case .drainBarrierNotice(let notice):
                captured.drainBarriers.append(notice.requestId)
                captured.drainBarrierNotices.append(notice)
            case .appAttestShadow(let p): captured.appAttestShadow.append(p)
            case .appAttestResume(let p): captured.appAttestResume.append(p)
            case .register(let r):
                captured.registers.append(r)
                captured.registerFrames.append(data)
                captured.registerArrivals.append(.now)
            case .heartbeat(let h):          captured.heartbeats.append(h)
            case .attestationResponse(let a): captured.attestationResponses.append(a)
            case .codeAttestationResponse(let c): captured.codeAttestationResponses.append(c)
            case .inferenceAccepted(let a):   captured.inferenceAccepted.append(a)
            case .serviceReservationReleased(let id): captured.serviceReservationReleases.append(id)
            case .inferenceResponseChunk(let c): captured.inferenceChunks.append(c)
            case .inferenceComplete(let c):
                captured.inferenceComplete.append(c)
                captured.inferenceCompleteFrames.append(data)
            case .inferenceError(let e):
                captured.inferenceErrors.append(e)
                captured.inferenceErrorFrames.append(data)
            case .modelAutopilotStatus: break // Observable through providerMessage event stream.
            case .loadModelStatus(let s):    captured.loadModelStatuses.append(s)
            case .prefetchModelStatus(let s): captured.prefetchModelStatuses.append(s)
            case .modelsUpdate(let u):       captured.modelsUpdates.append(u)
            case .modelsReplace(let r): captured.modelsReplacements.append(r)
            case .modelsReplaceReady(let r): captured.modelsReplacementReadiness.append(r)
            case .prefixCacheLookup(let r):  captured.prefixCacheLookups.append(r)
            case .prefixCacheReady(let r):   captured.prefixCacheReady.append(r)
            case .prefixCacheLookupV2(let r): captured.prefixCacheLookupsV2.append(r)
            case .prefixCacheReadyV2(let r): captured.prefixCacheReadyV2.append(r)
            case .capacityQuote(let q):      captured.capacityQuotes.append(q)
            }
        }
        eventContinuation.yield(.providerMessage(parsed))
        if acknowledgeDrains, case .drainBarrier(let id) = parsed {
            Task { try? await self.sendCoordinatorMessage(.drainAck(id)) }
        } else if acknowledgeDrains, case .drainBarrierNotice(let notice) = parsed {
            Task { try? await self.sendCoordinatorMessage(.drainAck(notice.requestId)) }
        }
        if acknowledgeModelReplacements, case .modelsReplace(let replacement) = parsed {
            let rejection = modelReplacementRejection ?? (replacement.models.contains {
                rejectedReplacementModelIDs.contains($0.id)
            } ? "invalid_models" : nil)
            Task {
                try? await self.sendCoordinatorMessage(.modelsReplaceAck(.init(
                    requestId: replacement.requestId,
                    drainRequestId: replacement.drainRequestId,
                    validateOnly: replacement.validateOnly,
                    accepted: rejection == nil,
                    error: rejection)))
            }
        }
        if acknowledgeModelReadiness {
            let readyToAck: ProviderMessage.ModelsReplaceReady? = lock.withLock {
                switch parsed {
                case .heartbeat, .modelsReplaceReady: break
                default: return nil
                }
                guard let ready = captured.modelsReplacementReadiness.last,
                      captured.heartbeats.contains(where: { heartbeat in
                          (heartbeat.status == .idle || heartbeat.status == .serving) &&
                              (heartbeat.backendCapacity?.capacitySeq ?? 0) >= ready.capacitySeq
                      }) else { return nil }
                let key = "\(ready.requestId):\(ready.drainRequestId):\(ready.capacitySeq)"
                if case .heartbeat = parsed, acknowledgedReadiness.contains(key) { return nil }
                acknowledgedReadiness.insert(key)
                return ready
            }
            if let readyToAck {
                Task { try? await self.sendCoordinatorMessage(.modelsReplaceResumed(.init(
                    requestId: readyToAck.requestId,
                    drainRequestId: readyToAck.drainRequestId,
                    capacitySeq: readyToAck.capacitySeq))) }
            }
        }
    }

    // MARK: Response helpers

    private static func makeJSONResponse<T: Encodable>(
        body: T,
        status: HTTPResponse.Status = .ok
    ) -> Response {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(body)
        } catch {
            data = Data("{\"error\":\"encode failed\"}".utf8)
        }
        return Response(
            status: status,
            headers: [.contentType: "application/json"],
            body: .init(byteBuffer: ByteBuffer(bytes: data))
        )
    }
}

// MARK: - Errors

public enum MockCoordinatorError: Error, CustomStringConvertible, Sendable {
    case failedToBind
    case noActiveWebSocket
    case invalidProviderPublicKey

    public var description: String {
        switch self {
        case .failedToBind:               "Mock coordinator failed to bind a port"
        case .noActiveWebSocket:          "No active provider WebSocket on the mock"
        case .invalidProviderPublicKey:   "Provider public key was not a 32-byte X25519 key"
        }
    }
}

// MARK: - Wire payload structs

private struct ReleaseLatestPayload: Encodable {
    let version: String
    let platform: String
    let url: String
    let bundle_hash: String
    let binary_hash: String?
    let metallib_hash: String?
}

private struct APIVersionPayload: Encodable {
    let version: String
    let changelog: String?
}

private struct DeviceCodePayload: Encodable {
    let device_code: String
    let user_code: String
    let verification_uri: String
    let expires_in: Int
    let interval: Int
}

private struct DeviceTokenAuthorized: Encodable {
    let status: String
    let token: String
}

private struct DeviceTokenPending: Encodable {
    let status: String
}

// MARK: - URL helpers

extension URL {
    /// Convert a `http(s)://host:port` base URL into the `ws(s)://...` URL
    /// where the mock coordinator's `/ws/provider` route lives.
    public func mockProviderWebSocketURL() -> String {
        let scheme = (self.scheme == "https") ? "wss" : "ws"
        let host = self.host ?? "127.0.0.1"
        let port = self.port ?? 80
        return "\(scheme)://\(host):\(port)/ws/provider"
    }
}

// MARK: - NSLock convenience

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        self.lock()
        defer { self.unlock() }
        return body()
    }
}
