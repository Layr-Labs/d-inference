import Foundation
import Network
import Testing
@testable import ProviderCore

private final class RegistrationAttestationSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> RawJSON {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return RawJSON(rawBytes: Data(
            #"{"attestation":{"sequence":\#(value)},"signature":"sig"}"#.utf8))
    }
}

@Test func coordinatorRegistrationEncodingUsesProtocolCodec() throws {
    let rawAttestation = #"{"signature":"sig","attestation":{"hardwareModel":"Mac16,5","sipEnabled":true}}"#
    let config = CoordinatorClientConfig(
        url: "wss://api.dev.darkbloom.dev/v1/providers/ws",
        hardware: clientSampleHardware(),
        models: [clientSampleModel()],
        backendName: "mlx_swift_lm",
        publicKey: "cHVibGlj",
        attestation: RawJSON(rawBytes: Data(rawAttestation.utf8)),
        authToken: "device-token",
        runtimeHashes: RuntimeHashes(templateHashes: ["chatml": "templatehash"])
    )

    let data = try CoordinatorClientCodec.encodeRegistration(
        from: config,
        version: "0.4.0-swift-test",
        privacyCapabilities: clientPrivacyCapabilities()
    )
    let json = String(data: data, encoding: .utf8) ?? ""
    let object = try clientJSONObject(data)

    #expect(object["type"] as? String == "register")
    #expect(object["backend"] as? String == "mlx_swift_lm")
    #expect(object["version"] as? String == "0.4.0-swift-test")
    #expect(object["public_key"] as? String == "cHVibGlj")
    #expect(object["auth_token"] as? String == "device-token")
    #expect(object["encrypted_response_chunks"] as? Bool == true)
    #expect(object["prefix_cache_protocol"] as? Int == 1)
    #expect(object["app_attest_protocol"] as? Int == 3)
    #expect(object["app_attest_transcript"] as? Int == 4)
    #expect(object["model_artifact_protocol"] as? Int == 1)
    // Off, the registration is the one before the protocol, byte for byte.
    let without = try ModelArtifactProtocol.$enabled.withValue(false) {
        try CoordinatorClientCodec.encodeRegistration(
            from: config, version: "0.4.0-swift-test", privacyCapabilities: clientPrivacyCapabilities())
    }
    #expect(json.contains(#""model_artifact_protocol":1"#))
    #expect(!String(decoding: without, as: UTF8.self).contains("model_artifact_protocol"))
    var stripped = object
    stripped["model_artifact_protocol"] = nil
    #expect(NSDictionary(dictionary: stripped) == NSDictionary(dictionary: try clientJSONObject(without)))
    #expect(json.contains(#""attestation":\#(rawAttestation)"#))

    // privacy_capabilities carries exactly the Swift-runtime keys: no
    // retired hypervisor or Python-runtime flags on the wire.
    let caps = try #require(object["privacy_capabilities"] as? [String: Any])
    #expect(Set(caps.keys) == [
        "text_backend_inprocess", "text_proxy_disabled", "sip_enabled",
        "anti_debug_enabled", "core_dumps_disabled", "env_scrubbed",
    ])
    #expect(object["python_hash"] == nil)
    #expect(object["runtime_hash"] == nil)

    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: data)
    guard case .register(let register) = decoded else {
        throw ClientTestFailure.unexpectedMessage
    }
    #expect(register.attestation?.rawBytes == Data(rawAttestation.utf8))
    #expect(register.appAttestProtocol == 3)
    #expect(register.appAttestTranscript == 4)
    #expect(register.modelArtifactProtocol == 1)
    #expect(register.templateHashes["chatml"] == "templatehash")
    #expect(register.privacyCapabilities?.textBackendInprocess == true)
}

@Test func coordinatorRegistrationRegeneratesAttestationOnReconnect() throws {
    let sequence = RegistrationAttestationSequence()
    let config = CoordinatorClientConfig(
        url: "wss://coordinator.example/ws",
        hardware: clientSampleHardware(),
        models: [clientSampleModel()],
        backendName: "mlx-swift",
        registrationAttestation: { sequence.next() }
    )

    let first = try clientJSONObject(
        CoordinatorClientCodec.encodeRegistration(from: config))
    let second = try clientJSONObject(
        CoordinatorClientCodec.encodeRegistration(from: config))
    let firstAttestation = try #require(first["attestation"] as? [String: Any])
    let secondAttestation = try #require(second["attestation"] as? [String: Any])
    let firstBlob = try #require(firstAttestation["attestation"] as? [String: Any])
    let secondBlob = try #require(secondAttestation["attestation"] as? [String: Any])
    #expect(firstBlob["sequence"] as? Int == 1)
    #expect(secondBlob["sequence"] as? Int == 2)
}

@Test func registrationHonorsLateApnsTokenOverride() throws {
    // Provider started without an APNs token (slow APNs / GUI still coming up),
    // so the config carries none. A token that arrives later must override the
    // config so a reconnect re-registers WITH it (environment=production).
    let config = CoordinatorClientConfig(
        url: "wss://api.dev.darkbloom.dev/v1/providers/ws",
        hardware: clientSampleHardware(),
        models: [clientSampleModel()],
        backendName: "mlx_swift_lm",
        publicKey: "cHVibGlj"
    )

    // No override and no config token → no APNs fields on the wire.
    let base = try clientJSONObject(CoordinatorClientCodec.encodeRegistration(from: config))
    #expect(base["apns_device_token"] == nil)
    #expect(base["apns_environment"] == nil)

    // Late token override → token present + environment production.
    let withTok = try clientJSONObject(
        CoordinatorClientCodec.encodeRegistration(from: config, apnsDeviceTokenOverride: "deadbeefcafe")
    )
    #expect(withTok["apns_device_token"] as? String == "deadbeefcafe")
    #expect(withTok["apns_environment"] as? String == "production")
}

@Test func registrationAdvertisesExplicitGemmaAndQwenToolConstraintModels() throws {
    let gemma = ModelInfo(
        id: "gemma-4-26b-qat-4bit",
        modelType: "gemma4_text",
        parameters: nil,
        quantization: "4bit",
        sizeBytes: 1,
        estimatedMemoryGb: 1,
        toolConstraintTemplateHash:
            Gemma4ToolConstraintContract.pinnedTemplateSHA256)
    let typeOnlyGemma = ModelInfo(
        id: "custom-model-id",
        modelType: "gemma4_text",
        parameters: nil,
        quantization: "4bit",
        sizeBytes: 1,
        estimatedMemoryGb: 1,
        toolConstraintTemplateHash:
            Gemma4ToolConstraintContract.pinnedTemplateSHA256)
    let misleadingID = ModelInfo(
        id: "gemma-4-not-actually-gemma",
        modelType: "qwen",
        parameters: nil,
        quantization: "4bit",
        sizeBytes: 1,
        estimatedMemoryGb: 1)
    let driftedTemplate = ModelInfo(
        id: "gemma-4-drifted-template",
        modelType: "gemma4_text",
        parameters: nil,
        quantization: "4bit",
        sizeBytes: 1,
        estimatedMemoryGb: 1,
        toolConstraintTemplateHash: "wrong")
    let qwen38 = ModelInfo(
        id: "EigenLabs/Qwen3.8-27B-4bit",
        modelType: "qwen3_5",
        parameters: 27_000_000_000,
        quantization: "4bit",
        sizeBytes: 1,
        estimatedMemoryGb: 1)
    let otherQwen = ModelInfo(
        id: "EigenLabs/Qwen3.6-35B-A3B-4bit",
        modelType: "qwen3_5_moe",
        parameters: 35_000_000_000,
        quantization: "4bit",
        sizeBytes: 1,
        estimatedMemoryGb: 1)
    let config = CoordinatorClientConfig(
        url: "wss://api.dev.darkbloom.dev/v1/providers/ws",
        hardware: clientSampleHardware(),
        models: [
            clientSampleModel(), gemma, typeOnlyGemma, misleadingID,
            driftedTemplate, otherQwen, qwen38,
        ],
        backendName: "mlx_swift_lm",
        publicKey: "cHVibGlj",
        attestation: RawJSON(rawBytes: Data(#"{"signature":"sig"}"#.utf8)),
        runtimeCapabilities: [.appleM5, .mlxNAX])

    let data = try CoordinatorClientCodec.encodeRegistration(from: config)
    let object = try clientJSONObject(data)
    #expect(object["tool_constraint_protocol"] as? Int == 1)
    #expect(
        object["tool_constraint_models"] as? [String]
            == [typeOnlyGemma.id, gemma.id, qwen38.id].sorted())

    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: data)
    guard case .register(let registration) = decoded else {
        throw ClientTestFailure.unexpectedMessage
    }
    #expect(registration.toolConstraintProtocol == 1)
    #expect(
        registration.toolConstraintModels
            == [typeOnlyGemma.id, gemma.id, qwen38.id].sorted())

    let ordinary = CoordinatorClientConfig(
        url: config.url,
        hardware: config.hardware,
        models: [clientSampleModel()],
        backendName: config.backendName)
    let legacyShape = try clientJSONObject(
        CoordinatorClientCodec.encodeRegistration(from: ordinary))
    #expect(legacyShape["tool_constraint_protocol"] == nil)
    #expect(legacyShape["tool_constraint_models"] == nil)
}

@Test func hotModelUpdateRefreshesToolConstraintCapabilities() throws {
    let gemma = ModelInfo(
        id: "gemma-4-hot-build",
        modelType: "gemma4_text",
        parameters: nil,
        quantization: "4bit",
        sizeBytes: 1,
        estimatedMemoryGb: 1,
        toolConstraintTemplateHash:
            Gemma4ToolConstraintContract.pinnedTemplateSHA256)
    let data = try CoordinatorClientCodec.encodeOutboundMessage(
        .modelsUpdate(models: [gemma]))
    let object = try clientJSONObject(data)
    #expect(object["type"] as? String == "models_update")
    #expect(object["tool_constraint_protocol"] as? Int == 1)
    #expect(object["tool_constraint_models"] as? [String] == [gemma.id])

    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: data)
    guard case .modelsUpdate(let update) = decoded else {
        throw ClientTestFailure.unexpectedMessage
    }
    #expect(update.toolConstraintProtocol == 1)
    #expect(update.toolConstraintModels == [gemma.id])
}

@Test func registrationHonorsAuthoritativeModelWeightHashSnapshots() throws {
    // The daemon-start weight hash goes stale when a model is re-published and
    // re-downloaded while the daemon runs. After the loop refreshes the hash at
    // model (re)load, reconnect registrations must carry the FRESH hash in
    // models[].weight_hash — the coordinator's per-model catalog filter keys
    // off the register-time value.
    var staleModel = clientSampleModel()
    staleModel.weightHash = "stale-hash-from-daemon-start"
    let config = CoordinatorClientConfig(
        url: "wss://api.dev.darkbloom.dev/v1/providers/ws",
        hardware: clientSampleHardware(),
        models: [staleModel],
        backendName: "mlx_swift_lm",
        publicKey: "cHVibGlj"
    )

    func registeredModels(_ overrides: [String: String]?) throws -> [[String: Any]] {
        let data = try CoordinatorClientCodec.encodeRegistration(
            from: config,
            modelWeightHashOverrides: overrides
        )
        let object = try clientJSONObject(data)
        return object["models"] as? [[String: Any]] ?? []
    }

    // No live snapshot yet → the config (daemon-start) hash goes out unchanged.
    let base = try registeredModels(nil)
    #expect(base.count == 1)
    #expect(base[0]["weight_hash"] as? String == "stale-hash-from-daemon-start")

    // A live entry replaces the daemon-start hash.
    let refreshed = try registeredModels([staleModel.id: "fresh-hash-after-reload"])
    #expect(refreshed.count == 1)
    #expect(refreshed[0]["weight_hash"] as? String == "fresh-hash-after-reload")

    // An authoritative snapshot that omits the model clears its stale hash.
    let unavailable = try registeredModels([:])
    #expect(unavailable.count == 1)
    #expect(unavailable[0]["weight_hash"] == nil)
}

@Test func coordinatorOutboundMessagesUseProviderEnvelope() throws {
    let accepted = try CoordinatorClientCodec.encodeOutboundMessageString(
        .inferenceAccepted(requestId: "req-1")
    )
    #expect(accepted.contains(#""type":"inference_accepted""#))
    #expect(accepted.contains(#""request_id":"req-1""#))

    let chunk = try CoordinatorClientCodec.encodeOutboundMessageString(
        .inferenceChunk(
            requestId: "req-2",
            data: "",
            encryptedData: EncryptedPayload(ephemeralPublicKey: "ZXBo", ciphertext: "Y2lwaGVy")
        )
    )
    #expect(chunk.contains(#""type":"inference_response_chunk""#))
    #expect(!chunk.contains(#""data""#))
    #expect(chunk.contains(#""encrypted_data""#))

    let complete = try ProviderProtocolCodec.decodeProviderMessage(
        from: try CoordinatorClientCodec.encodeOutboundMessage(.inferenceComplete(
            requestId: "req-3",
            usage: UsageInfo(promptTokens: 10, completionTokens: 20)))
    )
    // The outbound terminal has no field for the clear stop sequence, hash
    // or signature, so none is ever encoded.
    #expect(complete == .inferenceComplete(ProviderMessage.InferenceComplete(
        requestId: "req-3",
        usage: UsageInfo(promptTokens: 10, completionTokens: 20)
    )))

    let lookup = try CoordinatorClientCodec.encodeOutboundMessageString(.prefixCacheLookup(
        requestId: "req-3",
        cacheReceiptNonce: "nonce",
        outcome: .hit,
        tier: .ssd,
        cachedTokens: 512,
        prefillTokensSaved: 384,
        stageMs: 2.5))
    #expect(lookup.contains(#""type":"prefix_cache_lookup""#))
    #expect(lookup.contains(#""cache_receipt_nonce":"nonce""#))

    let ready = try CoordinatorClientCodec.encodeOutboundMessageString(.prefixCacheReady(
        requestId: "req-3",
        cacheReceiptNonce: "nonce",
        readyTokens: 1024,
        requiredRecomputeTokens: 256,
        expectedPrefillTokensSaved: 768,
        tier: .ssd,
        stageMs: 3.5))
    #expect(ready.contains(#""type":"prefix_cache_ready""#))
    #expect(ready.contains(#""stage_ms":3.5"#))
}

@Test func coordinatorHeartbeatConstructionOmitRulesMatchProtocol() throws {
    let idle = CoordinatorClientCodec.heartbeatMessage(
        status: .idle,
        activeModel: nil,
        warmModels: [],
        stats: ProviderStats(requestsServed: 0, tokensGenerated: 0),
        systemMetrics: SystemMetrics(memoryPressure: 0, cpuUsage: 0, thermalState: .nominal),
        backendCapacity: nil
    )
    let idleJSON = String(
        data: try ProviderProtocolCodec.encodeProviderMessage(idle),
        encoding: .utf8
    ) ?? ""

    #expect(idleJSON.contains(#""type":"heartbeat""#))
    #expect(idleJSON.contains(#""status":"idle""#))
    #expect(!idleJSON.contains("active_model"))
    #expect(!idleJSON.contains("warm_models"))

    let serving = CoordinatorClientCodec.heartbeatMessage(
        status: .serving,
        activeModel: "model-a",
        warmModels: ["model-a"],
        stats: ProviderStats(requestsServed: 7, tokensGenerated: 800),
        systemMetrics: SystemMetrics(memoryPressure: 0.7, cpuUsage: 0.4, thermalState: .fair),
        backendCapacity: nil
    )
    let servingData = try ProviderProtocolCodec.encodeProviderMessage(serving)
    let servingObject = try clientJSONObject(servingData)
    #expect(servingObject["status"] as? String == "serving")
    #expect(servingObject["active_model"] as? String == "model-a")
    #expect(servingObject["warm_models"] as? [String] == ["model-a"])
}

@Test func coordinatorHeartbeatCarriesAPNsTokenForRearm() throws {
    // W5 Fix 2: the heartbeat carries the APNs device token so the coordinator can
    // re-arm a code-identity challenge WITHOUT a reconnect.
    let withToken = CoordinatorClientCodec.heartbeatMessage(
        status: .idle,
        activeModel: nil,
        warmModels: [],
        stats: ProviderStats(requestsServed: 0, tokensGenerated: 0),
        systemMetrics: SystemMetrics(memoryPressure: 0, cpuUsage: 0, thermalState: .nominal),
        backendCapacity: nil,
        apnsDeviceToken: "tok-late",
        apnsEnvironment: "production"
    )
    let object = try clientJSONObject(try ProviderProtocolCodec.encodeProviderMessage(withToken))
    #expect(object["apns_device_token"] as? String == "tok-late")
    #expect(object["apns_environment"] as? String == "production")

    // Token-less providers keep the wire shape unchanged (fields omitted).
    let noToken = CoordinatorClientCodec.heartbeatMessage(
        status: .idle,
        activeModel: nil,
        warmModels: [],
        stats: ProviderStats(requestsServed: 0, tokensGenerated: 0),
        systemMetrics: SystemMetrics(memoryPressure: 0, cpuUsage: 0, thermalState: .nominal),
        backendCapacity: nil
    )
    let noTokenJSON = String(
        data: try ProviderProtocolCodec.encodeProviderMessage(noToken),
        encoding: .utf8
    ) ?? ""
    #expect(!noTokenJSON.contains("apns_device_token"))
    #expect(!noTokenJSON.contains("apns_environment"))
}

@Test func heartbeatSendsLiveRotatedApnsToken() async throws {
    // W5 Fix 2 follow-up: `buildHeartbeatJSON` must send the CURRENT (live) APNs
    // token. When APNs rotates the token AFTER registration, the bridge is updated
    // immediately but `apnsTokenOverride`/`config` still hold the startup value
    // (the late-token watcher in ProviderLoop stops after the first token). The
    // heartbeat must carry the rotated token so the coordinator re-arms
    // code-attestation WITHOUT waiting for a reconnect.
    let live = LiveTokenBox("tok-startup")
    let config = CoordinatorClientConfig(
        url: "wss://api.dev.darkbloom.dev/v1/providers/ws",
        hardware: clientSampleHardware(),
        models: [clientSampleModel()],
        backendName: "mlx_swift_lm",
        publicKey: "cHVibGlj",
        apnsDeviceToken: "tok-startup",
        apnsEnvironment: "production"
    )
    let client = CoordinatorClient(
        config: config,
        stats: AtomicProviderStats(),
        state: ProviderState(),
        liveAPNsToken: { live.get() }
    )

    let beforeJSON = try #require(await client.buildHeartbeatJSON())
    let before = try clientJSONObject(Data(beforeJSON.utf8))
    #expect(before["apns_device_token"] as? String == "tok-startup")
    #expect(before["apns_environment"] as? String == "production")

    // APNs rotates the token post-registration (bridge updated; override/config stale).
    live.set("tok-rotated")

    let afterJSON = try #require(await client.buildHeartbeatJSON())
    let after = try clientJSONObject(Data(afterJSON.utf8))
    #expect(after["apns_device_token"] as? String == "tok-rotated",
        "heartbeat must carry the LIVE rotated token, not the startup value")
    #expect(after["apns_environment"] as? String == "production")
}

@Test func heartbeatFallsBackToConfigTokenWhenBridgeEmpty() async throws {
    // No live bridge token (token not yet observed by the bridge in this path):
    // the heartbeat falls back to the startup config token — prior behavior.
    let config = CoordinatorClientConfig(
        url: "wss://api.dev.darkbloom.dev/v1/providers/ws",
        hardware: clientSampleHardware(),
        models: [clientSampleModel()],
        backendName: "mlx_swift_lm",
        publicKey: "cHVibGlj",
        apnsDeviceToken: "tok-startup",
        apnsEnvironment: "production"
    )
    let client = CoordinatorClient(
        config: config,
        stats: AtomicProviderStats(),
        state: ProviderState(),
        liveAPNsToken: { nil }
    )
    let json = try #require(await client.buildHeartbeatJSON())
    let object = try clientJSONObject(Data(json.utf8))
    #expect(object["apns_device_token"] as? String == "tok-startup")
    #expect(object["apns_environment"] as? String == "production")
}

@Test func heartbeatOmitsApnsFieldsWhenNoToken() async throws {
    // No live token and no config token (headless / token-less provider): the
    // APNs fields are omitted so the wire shape is unchanged.
    let config = CoordinatorClientConfig(
        url: "wss://api.dev.darkbloom.dev/v1/providers/ws",
        hardware: clientSampleHardware(),
        models: [clientSampleModel()],
        backendName: "mlx_swift_lm",
        publicKey: "cHVibGlj"
    )
    let client = CoordinatorClient(
        config: config,
        stats: AtomicProviderStats(),
        state: ProviderState(),
        liveAPNsToken: { nil }
    )
    let json = try #require(await client.buildHeartbeatJSON())
    #expect(!json.contains("apns_device_token"))
    #expect(!json.contains("apns_environment"))
}

@Test func shutdownRequestedIsNonisolatedAndIdempotent() async {
    let config = CoordinatorClientConfig(
        url: "wss://api.dev.darkbloom.dev/v1/providers/ws",
        hardware: clientSampleHardware(),
        models: [clientSampleModel()],
        backendName: "mlx_swift_lm",
        publicKey: "cHVibGlj"
    )
    let client = CoordinatorClient(
        config: config,
        stats: AtomicProviderStats(),
        state: ProviderState()
    )

    // This read intentionally has no `await`: the outbound WebSocket writer
    // checks the same property once per frame on the inference hot path.
    #expect(client.shutdownRequested == false)

    await client.shutdown()
    #expect(client.shutdownRequested == true)

    await client.shutdown()
    #expect(client.shutdownRequested == true)
}

@Test func shutdownFlagHandlesConcurrentReadersAndRequests() async {
    let flag = ShutdownFlag()

    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<16 {
            group.addTask {
                for _ in 0..<1_000 {
                    _ = flag.isRequested
                }
            }
        }
        for _ in 0..<4 {
            group.addTask {
                for _ in 0..<100 {
                    flag.request()
                }
            }
        }
    }

    #expect(flag.isRequested == true)
}

@Test func atomicProviderStatsSnapshotIncludesOutcomeCounters() {
    let stats = AtomicProviderStats()
    stats.incrementRequestsServed()
    stats.addTokensGenerated(42)
    stats.incrementCancellationsReceived()
    stats.incrementCancellationsBeforeOutput()
    stats.incrementCancellationsPartialComplete()
    stats.incrementGenerationErrorsAfterOutput()
    stats.incrementChunkEncryptionErrors()
    stats.incrementStreamClosedWithoutTerminal()
    stats.incrementCancelDuringModelLoad()
    stats.incrementUsageGaps()

    let snapshot = stats.snapshot()
    #expect(snapshot.requestsServed == 1)
    #expect(snapshot.tokensGenerated == 42)
    #expect(snapshot.cancellationsReceived == 1)
    #expect(snapshot.cancellationsBeforeOutput == 1)
    #expect(snapshot.cancellationsPartialComplete == 1)
    #expect(snapshot.generationErrorsAfterOutput == 1)
    #expect(snapshot.chunkEncryptionErrors == 1)
    #expect(snapshot.streamClosedWithoutTerminal == 1)
    #expect(snapshot.cancelDuringModelLoad == 1)
    #expect(snapshot.usageGaps == 1)
}

@Test func coordinatorIncomingMessagesDecodeForDispatch() throws {
    let challenge = try CoordinatorClientCodec.decodeIncomingMessage(
        from: #"{"type":"attestation_challenge","nonce":"bm9uY2U=","timestamp":"2026-04-03T12:00:00Z"}"#
    )
    #expect(challenge == .attestationChallenge(CoordinatorMessage.AttestationChallenge(
        nonce: "bm9uY2U=",
        timestamp: "2026-04-03T12:00:00Z"
    )))
    let labelledChallenge = try CoordinatorClientCodec.decodeIncomingMessage(
        from: #"{"type":"attestation_challenge","nonce":"bm9uY2U=","timestamp":"2026-04-03T12:00:00Z","signing_protocol":1}"#
    )
    #expect(labelledChallenge == .attestationChallenge(CoordinatorMessage.AttestationChallenge(
        nonce: "bm9uY2U=",
        timestamp: "2026-04-03T12:00:00Z",
        signingProtocol: 1
    )))
    let artifactChallenge = try CoordinatorClientCodec.decodeIncomingMessage(
        from: #"{"type":"attestation_challenge","nonce":"bm9uY2U=","timestamp":"2026-04-03T12:00:00Z","signing_protocol":1,"model_artifact_protocol":1}"#
    )
    #expect(artifactChallenge == .attestationChallenge(CoordinatorMessage.AttestationChallenge(
        nonce: "bm9uY2U=",
        timestamp: "2026-04-03T12:00:00Z",
        signingProtocol: 1,
        modelArtifactProtocol: 1
    )))

    let cancel = try CoordinatorClientCodec.decodeIncomingMessage(
        from: #"{"type":"cancel","request_id":"req-cancel"}"#
    )
    #expect(cancel == .cancel(CoordinatorMessage.Cancel(requestId: "req-cancel")))

    let runtimeStatus = try CoordinatorClientCodec.decodeIncomingMessage(
        from: #"{"type":"runtime_status","verified":false,"mismatches":[{"component":"runtime","expected":"a","got":"b"}]}"#
    )
    guard case .runtimeStatus(let status) = runtimeStatus else {
        throw ClientTestFailure.unexpectedMessage
    }
    #expect(status.verified == false)
    #expect(status.mismatches.first?.component == "runtime")
}

@Test func exponentialBackoffDoublesWithJitterUntilMaximumAndResets() {
    var backoff = ExponentialBackoff(base: 1, max: 4)

    // Equal jitter: each delay range is [deterministic/2, deterministic], where
    // the deterministic component doubles (1, 2, 4, 4) and caps at max.
    var ranges: [ClosedRange<TimeInterval>] = []
    for _ in 0..<4 { ranges.append(backoff.nextDelayRange()) }
    let expected: [ClosedRange<TimeInterval>] = [0.5...1, 1...2, 2...4, 2...4]
    #expect(ranges == expected) // still capped at max

    backoff.reset()
    let afterReset = backoff.nextDelayRange()
    #expect(afterReset == (0.5...1.0))
}

@Test("NWProtocolWebSocket options set maximum message size above default")
func wsOptionsMaximumMessageSize() {
    let wsOptions = NWProtocolWebSocket.Options()
    wsOptions.maximumMessageSize = CoordinatorClient.maxInboundMessageBytes
    // Verify the constant is 32 MiB and the options object accepted it
    #expect(CoordinatorClient.maxInboundMessageBytes == 32 * 1024 * 1024)
    #expect(wsOptions.maximumMessageSize == CoordinatorClient.maxInboundMessageBytes)
}

private func clientSampleHardware() -> HardwareInfo {
    HardwareInfo(
        machineModel: "Mac16,5",
        chipName: "Apple M4 Max",
        chipFamily: .m4,
        chipTier: .max,
        memoryGb: 128,
        memoryAvailableGb: 124,
        cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
        gpuCores: 40,
        memoryBandwidthGbs: 546
    )
}

private func clientSampleModel() -> ModelInfo {
    ModelInfo(
        id: "mlx-community/Qwen2.5-7B-4bit",
        modelType: "qwen2",
        parameters: nil,
        quantization: "4bit",
        sizeBytes: 4_000_000_000,
        estimatedMemoryGb: 4.5
    )
}

private func clientPrivacyCapabilities() -> PrivacyCapabilities {
    PrivacyCapabilities(
        textBackendInprocess: true,
        textProxyDisabled: true,
        sipEnabled: true,
        antiDebugEnabled: true,
        coreDumpsDisabled: true,
        envScrubbed: true
    )
}

private func clientJSONObject(_ data: Data) throws -> [String: Any] {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw ClientTestFailure.notJSONObject
    }
    return object
}

private enum ClientTestFailure: Error {
    case notJSONObject
    case unexpectedMessage
}

/// Thread-safe mutable box so a `@Sendable` live-token closure can observe a
/// rotation driven from the test thread (mirrors how `APNsBridge` guards its
/// token with a lock).
private final class LiveTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    init(_ value: String?) { self.value = value }
    func get() -> String? { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: String?) { lock.lock(); value = newValue; lock.unlock() }
}
