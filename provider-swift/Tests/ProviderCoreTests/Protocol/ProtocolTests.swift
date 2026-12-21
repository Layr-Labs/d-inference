import Foundation
import ProviderAppAttest
import Testing
@testable import ProviderCore

@Test func prefixCacheV2CapabilityIsExplicitAndLegacyOmissionIsStable() throws {
    let legacy = ProviderMessage.register(ProviderMessage.Register(
        hardware: sampleHardware(),
        models: [sampleModel()],
        backend: "mlx_swift_lm",
        prefixCacheProtocol: 1))
    let legacyObject = try jsonObject(
        try ProviderProtocolCodec.encodeProviderMessage(legacy))
    #expect(legacyObject["prefix_cache_v2_models"] == nil)

    let capability = PrefixCacheV2Capability(
        modelId: "model",
        modelAggregateHash: String(repeating: "a", count: 64),
        promptContractId: String(repeating: "b", count: 64),
        blockHashVersion: "dbk3",
        blockSize: 256,
        cacheEpoch: "11111111-1111-1111-1111-111111111111",
        enabled: true,
        ready: true)
    let v2 = ProviderMessage.register(ProviderMessage.Register(
        hardware: sampleHardware(),
        models: [sampleModel()],
        backend: "mlx_swift_lm",
        prefixCacheProtocol: 2,
        prefixCacheV2Models: [capability]))
    let data = try ProviderProtocolCodec.encodeProviderMessage(v2)
    let object = try jsonObject(data)
    #expect(object["prefix_cache_protocol"] as? Int == 2)
    #expect((object["prefix_cache_v2_models"] as? [[String: Any]])?.count == 1)
    guard case .register(let decoded) =
        try ProviderProtocolCodec.decodeProviderMessage(from: data)
    else {
        throw TestFailure.unexpectedMessage
    }
    #expect(decoded.prefixCacheV2Models == [capability])
}

@Test func prefixCacheTelemetrySnapshotsAreOptionalBoundedWireEnums() throws {
    let legacy = ProviderMessage.heartbeat(ProviderMessage.Heartbeat(
        status: .idle,
        stats: ProviderStats(),
        systemMetrics: SystemMetrics(
            memoryPressure: 0, cpuUsage: 0, thermalState: .nominal)))
    let legacyObject = try jsonObject(
        try ProviderProtocolCodec.encodeProviderMessage(legacy))
    #expect(legacyObject["prefix_cache_statuses"] == nil)
    #expect(legacyObject["prefix_cache_donation_outcomes"] == nil)

    let status = PrefixCacheModelStatus(
        modelId: "model",
        backend: .contiguous,
        replayStrategy: .frozenFull,
        state: .disabled,
        reason: .weightHashUnavailable)
    let current = ProviderMessage.heartbeat(ProviderMessage.Heartbeat(
        status: .idle,
        stats: ProviderStats(),
        systemMetrics: SystemMetrics(
            memoryPressure: 0, cpuUsage: 0, thermalState: .nominal),
        prefixCacheProtocol: 1,
        prefixCacheV2Models: [],
        prefixCacheStatuses: [status],
        prefixCacheDonationOutcomes: [
            PrefixCacheDonationOutcomeCount(outcome: .writeQueueFull, count: 3)
        ]))
    let data = try ProviderProtocolCodec.encodeProviderMessage(current)
    let object = try jsonObject(data)
    let statusObject = try #require(
        (object["prefix_cache_statuses"] as? [[String: Any]])?.first)
    #expect(statusObject["replay_strategy"] as? String == "frozen_full")
    #expect(statusObject["reason"] as? String == "weight_hash_unavailable")
    let outcomeObject = try #require(
        (object["prefix_cache_donation_outcomes"] as? [[String: Any]])?.first)
    #expect(outcomeObject["outcome"] as? String == "write_queue_full")
    #expect(outcomeObject["count"] as? Int == 3)

    guard case .heartbeat(let decoded) =
        try ProviderProtocolCodec.decodeProviderMessage(from: data)
    else {
        throw TestFailure.unexpectedMessage
    }
    #expect(decoded.prefixCacheStatuses == [status])
    #expect(decoded.prefixCacheDonationOutcomes == [
        PrefixCacheDonationOutcomeCount(outcome: .writeQueueFull, count: 3)
    ])
}

@Test func prefixCacheStatusCarriesTheTypedCauseOnlyBehindAnError() throws {
    let failed = PrefixCacheModelStatus(
        modelId: "failed", backend: .paged, replayStrategy: .unknown,
        state: .error, reason: .cacheInitFailed, detail: .keyUnavailable)
    // A detail never rides on a non-error status.
    let ready = PrefixCacheModelStatus(
        modelId: "ready", backend: .paged, replayStrategy: .direct,
        state: .ready, reason: .ready, detail: .keyUnavailable)
    #expect(ready.detail == nil)
    let heartbeat = ProviderMessage.heartbeat(ProviderMessage.Heartbeat(
        status: .idle,
        stats: ProviderStats(),
        systemMetrics: SystemMetrics(
            memoryPressure: 0, cpuUsage: 0, thermalState: .nominal),
        prefixCacheProtocol: 1,
        prefixCacheV2Models: [],
        prefixCacheStatuses: [failed, ready]))
    let data = try ProviderProtocolCodec.encodeProviderMessage(heartbeat)
    let statuses = try #require(try jsonObject(data)["prefix_cache_statuses"] as? [[String: Any]])
    #expect(statuses.first?["reason"] as? String == "cache_init_failed")
    #expect(statuses.first?["detail"] as? String == "key_unavailable")
    #expect(statuses.last?.keys.contains("detail") == false, "omitted, not null")
    guard case .heartbeat(let decoded) = try ProviderProtocolCodec.decodeProviderMessage(from: data)
    else { throw TestFailure.unexpectedMessage }
    #expect(decoded.prefixCacheStatuses == [failed, ready])
}

@Test func prefixCacheTelemetryEnumCasingIsPinned() {
    #expect(Set(SSDPrefixCacheConstructionFailure.allCases.map(\.rawValue)) == [
        "missing_weight_hash", "unsupported_plan", "unsafe_path", "key_unavailable",
        "ephemeral_key_unavailable", "block_contract_mismatch", "epoch_unavailable",
        "prompt_contract_unavailable", "identity_unavailable", "layout_unavailable",
        "write_budget_unavailable", "cache_closed",
    ])
    #expect(Set(PrefixCacheStatusState.allCases.map(\.rawValue)) == [
        "ready", "pending", "disabled", "error",
    ])
    #expect(Set(PrefixCacheStatusReason.allCases.map(\.rawValue)) == [
        "ready", "config_disabled",
        "weight_hash_unavailable", "runtime_identity_unavailable",
        "unsupported_layout", "unsupported_backend",
        "paged_hybrid_unsupported", "scan_pending", "scan_failed",
        "disk_unavailable", "cache_init_failed",
    ])
    #expect(Set(PrefixCacheStatusBackend.allCases.map(\.rawValue)) == [
        "contiguous", "paged", "unknown",
    ])
    #expect(Set(PrefixCacheReplayStrategy.allCases.map(\.rawValue)) == [
        "direct", "frozen_full", "tail_replay", "none", "unknown",
    ])
    #expect(Set(PrefixCacheDonationOutcome.allCases.map(\.rawValue)) == [
        "donated", "below_effective_token_floor", "no_complete_block",
        "lossy_snapshot", "incomplete_layer_state", "stage_size_exceeded",
        "write_rate_limited", "write_priority_limited", "write_queue_full", "already_durable",
        "already_queued", "cache_closed", "disk_unavailable", "write_failed",
        "host_memory_unavailable", "cache_epoch_changed", "cache_maintenance_busy",
        "disk_space_insufficient", "unsafe_cache_root", "write_io_failed",
        "existing_cache_unreadable", "cache_entry_evicted", "skipped_novel",
    ])
}

@Test func prefixCacheV2MessagesRemainDistinctAndBoundReadyAnchors() throws {
    let prompt = PrefixCacheAnchor(
        chainHash: String(repeating: "c", count: 64), tokenCount: 256)
    let continuation = PrefixCacheAnchor(
        chainHash: String(repeating: "d", count: 64), tokenCount: 512)
    let excess = PrefixCacheAnchor(
        chainHash: String(repeating: "e", count: 64), tokenCount: 768)
    let lookup = ProviderMessage.prefixCacheLookupV2(
        ProviderMessage.PrefixCacheLookupV2(
            requestId: "request",
            cacheReceiptNonce: "nonce",
            modelId: "model",
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractId: String(repeating: "b", count: 64),
            cacheEpoch: "11111111-1111-1111-1111-111111111111",
            cacheSeq: 1,
            promptAnchor: prompt,
            matchedAnchor: nil,
            outcome: .missAbsent,
            tier: .ssd,
            requiredRecomputeTokens: 0,
            expectedPrefillTokensSaved: 0,
            stageMs: 1))
    let lookupData = try ProviderProtocolCodec.encodeProviderMessage(lookup)
    #expect(try jsonObject(lookupData)["type"] as? String == "prefix_cache_lookup_v2")
    guard case .prefixCacheLookupV2(let decodedLookup) =
        try ProviderProtocolCodec.decodeProviderMessage(from: lookupData)
    else {
        throw TestFailure.unexpectedMessage
    }
    #expect(decodedLookup.promptAnchor == prompt)

    let ready = ProviderMessage.prefixCacheReadyV2(
        ProviderMessage.PrefixCacheReadyV2(
            requestId: "request",
            cacheReceiptNonce: "nonce",
            modelId: "model",
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractId: String(repeating: "b", count: 64),
            cacheEpoch: "11111111-1111-1111-1111-111111111111",
            cacheSeq: 2,
            tier: .ssd,
            readyAnchors: [prompt, continuation, excess],
            requiredRecomputeTokens: 256,
            expectedPrefillTokensSaved: 256,
            stageMs: 2))
    let readyData = try ProviderProtocolCodec.encodeProviderMessage(ready)
    guard case .prefixCacheReadyV2(let decodedReady) =
        try ProviderProtocolCodec.decodeProviderMessage(from: readyData)
    else {
        throw TestFailure.unexpectedMessage
    }
    // An SSD checkpoint receipt keeps every retained boundary, deepest included.
    #expect(decodedReady.readyAnchors == [prompt, continuation, excess])
    let many = (1 ... 17).map { PrefixCacheAnchor(chainHash: String(repeating: "c", count: 64), tokenCount: UInt64($0 * 1024)) }
    let capped = ProviderMessage.PrefixCacheReadyV2(
        requestId: "request", cacheReceiptNonce: "nonce", modelId: "model",
        modelAggregateHash: String(repeating: "a", count: 64),
        promptContractId: String(repeating: "b", count: 64),
        cacheEpoch: "11111111-1111-1111-1111-111111111111", cacheSeq: 3, tier: .ssd,
        readyAnchors: many, requiredRecomputeTokens: 0, expectedPrefillTokensSaved: 16 * 1024, stageMs: 2)
    #expect(capped.readyAnchors == Array(many.suffix(16)),
            "the coordinator accepts at most 16 anchors; the deepest, ending at the final anchor, stay")
}

@Test func registerEncodingUsesSnakeCaseAndPreservesRawAttestation() throws {
    let rawAttestation = #"{"signature":"sig","attestation":{"z":1,"a":[true,false],"path":"a/b"}}"#
    let rawData = Data(rawAttestation.utf8)
    let message = ProviderMessage.register(ProviderMessage.Register(
        hardware: sampleHardware(),
        models: [sampleModel()],
        backend: "mlx_swift_lm",
        version: "0.4.0-swift",
        publicKey: "cHVibGlj",
        encryptedResponseChunks: true,
        attestation: RawJSON(rawBytes: rawData),
        prefillTps: 512.5,
        decodeTps: 123.25,
        templateHashes: ["chatml": "templatehash"],
        privacyCapabilities: samplePrivacyCapabilities()
    ))

    let data = try ProviderProtocolCodec.encodeProviderMessage(message)
    let json = String(data: data, encoding: .utf8) ?? ""
    let object = try jsonObject(data)

    #expect(object["type"] as? String == "register")
    #expect(object["encrypted_response_chunks"] as? Bool == true)
    #expect(object["public_key"] as? String == "cHVibGlj")
    #expect(object["prefill_tps"] as? Double == 512.5)
    #expect(object["decode_tps"] as? Double == 123.25)
    #expect(object["wallet_address"] == nil)
    #expect(object["auth_token"] == nil)
    #expect(json.contains(#""attestation":\#(rawAttestation)"#))

    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: data)
    guard case .register(let register) = decoded else {
        throw TestFailure.unexpectedMessage
    }
    #expect(register.attestation?.rawBytes == rawData)
}

@Test func registerEncodesPrivateOnlyOnlyWhenTrue() throws {
    // Default (false): the flag is omitted, mirroring the Go `omitempty` tag.
    let off = ProviderMessage.register(ProviderMessage.Register(
        hardware: sampleHardware(),
        models: [sampleModel()],
        backend: "mlx_swift_lm"
    ))
    let offObject = try jsonObject(try ProviderProtocolCodec.encodeProviderMessage(off))
    #expect(offObject["private_only"] == nil)

    // Explicit true: encoded as snake_case and round-trips back to true.
    let on = ProviderMessage.register(ProviderMessage.Register(
        hardware: sampleHardware(),
        models: [sampleModel()],
        backend: "mlx_swift_lm",
        privateOnly: true
    ))
    let onData = try ProviderProtocolCodec.encodeProviderMessage(on)
    let onObject = try jsonObject(onData)
    #expect(onObject["private_only"] as? Bool == true)

    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: onData)
    guard case .register(let register) = decoded else {
        throw TestFailure.unexpectedMessage
    }
    #expect(register.privateOnly == true)
}

@Test func registerEncodesAPNsFieldsOnlyWhenPresent() throws {
    // Omitted when nil (mirrors Go `omitempty`).
    let off = ProviderMessage.register(ProviderMessage.Register(
        hardware: sampleHardware(),
        models: [sampleModel()],
        backend: "mlx_swift_lm"
    ))
    let offObject = try jsonObject(try ProviderProtocolCodec.encodeProviderMessage(off))
    #expect(offObject["apns_device_token"] == nil)
    #expect(offObject["apns_environment"] == nil)

    // Present: snake_case keys, round-trips back to the same values.
    let on = ProviderMessage.register(ProviderMessage.Register(
        hardware: sampleHardware(),
        models: [sampleModel()],
        backend: "mlx_swift_lm",
        apnsDeviceToken: "cb1ceb489ec9",
        apnsEnvironment: "production"
    ))
    let onData = try ProviderProtocolCodec.encodeProviderMessage(on)
    let onObject = try jsonObject(onData)
    #expect(onObject["apns_device_token"] as? String == "cb1ceb489ec9")
    #expect(onObject["apns_environment"] as? String == "production")

    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: onData)
    guard case .register(let register) = decoded else {
        throw TestFailure.unexpectedMessage
    }
    #expect(register.apnsDeviceToken == "cb1ceb489ec9")
    #expect(register.apnsEnvironment == "production")
}

@Test func registerWithAttestationPreservesAPNsAndPrivateOnly() throws {
    // The raw-attestation encoding path (ProtocolCodec.encodeRegisterPreservingRawAttestation)
    // BYPASSES the Codable encoder, so the Codable-path tests above don't cover it.
    // This is the ATTESTED registration (production-common): every Register field
    // must survive this path too, or it silently drops on the wire.
    let raw = #"{"signature":"sig","blob":{"a":1,"b":[true,false]}}"#
    let capability = PrefixCacheV2Capability(
        modelId: "model",
        modelAggregateHash: String(repeating: "a", count: 64),
        promptContractId: String(repeating: "b", count: 64),
        blockHashVersion: "dbk3",
        blockSize: 256,
        cacheEpoch: "11111111-1111-1111-1111-111111111111",
        enabled: true,
        ready: true)
    let cacheStatus = PrefixCacheModelStatus(
        modelId: "model",
        backend: .contiguous,
        replayStrategy: .direct,
        state: .ready,
        reason: .ready)
    let donationOutcome = PrefixCacheDonationOutcomeCount(
        outcome: .donated, count: 7)
    let message = ProviderMessage.register(ProviderMessage.Register(
        hardware: sampleHardware(),
        models: [sampleModel()],
        backend: "mlx_swift_lm",
        attestation: RawJSON(rawBytes: Data(raw.utf8)),
        privateOnly: true,
        apnsDeviceToken: "cb1ceb489ec9",
        apnsEnvironment: "production",
        prefixCacheProtocol: 2,
        prefixCacheV2Models: [capability],
        prefixCacheStatuses: [cacheStatus],
        prefixCacheDonationOutcomes: [donationOutcome],
        toolConstraintProtocol: 1,
        toolConstraintModels: ["model"]
    ))
    let data = try ProviderProtocolCodec.encodeProviderMessage(message)
    let object = try jsonObject(data)
    #expect(object["apns_device_token"] as? String == "cb1ceb489ec9")
    #expect(object["apns_environment"] as? String == "production")
    #expect(object["private_only"] as? Bool == true)
    #expect(object["prefix_cache_protocol"] as? Int == 2)
    #expect((object["prefix_cache_v2_models"] as? [[String: Any]])?.count == 1)
    #expect((object["prefix_cache_statuses"] as? [[String: Any]])?.count == 1)
    #expect((object["prefix_cache_donation_outcomes"] as? [[String: Any]])?.count == 1)
    #expect(object["tool_constraint_protocol"] as? Int == 1)
    #expect(object["tool_constraint_models"] as? [String] == ["model"])
    // Raw attestation bytes preserved verbatim (the reason this path exists).
    let json = String(data: data, encoding: .utf8) ?? ""
    #expect(json.contains(#""attestation":\#(raw)"#))

    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: data)
    guard case .register(let r) = decoded else { throw TestFailure.unexpectedMessage }
    #expect(r.apnsDeviceToken == "cb1ceb489ec9")
    #expect(r.apnsEnvironment == "production")
    #expect(r.privateOnly == true)
    #expect(r.prefixCacheV2Models == [capability])
    #expect(r.prefixCacheStatuses == [cacheStatus])
    #expect(r.prefixCacheDonationOutcomes == [donationOutcome])
    #expect(r.toolConstraintProtocol == 1)
    #expect(r.toolConstraintModels == ["model"])
}

@Test func attestedRegistrationCarriesEveryFieldAnUnattestedOneSends() throws {
    // Every Register field is set, so a field the raw-attestation encoder
    // (ProtocolCodec.encodeRegisterPreservingRawAttestation) does not mirror
    // fails here instead of silently dropping from every attested registration.
    let raw = #"{"signature":"sig","blob":{"a":1,"b":[true,false]}}"#
    let attested = try fullyPopulatedRegister(attestation: RawJSON(rawBytes: Data(raw.utf8)))
    let unsetInFixture = unsetRegisterFields(attested)
    #expect(unsetInFixture.isEmpty, "set \(unsetInFixture) in fullyPopulatedRegister")
    var unattested = attested
    unattested.attestation = nil

    let attestedData = try ProviderProtocolCodec.encodeProviderMessage(.register(attested))
    let unattestedData = try ProviderProtocolCodec.encodeProviderMessage(.register(unattested))
    #expect(String(decoding: attestedData, as: UTF8.self).contains(#""attestation":\#(raw)"#))
    var attestedObject = try jsonObject(attestedData)
    let unattestedObject = try jsonObject(unattestedData)
    let attestationValue = attestedObject.removeValue(forKey: "attestation")
    #expect(attestationValue != nil)
    let dropped = Set(unattestedObject.keys).subtracting(attestedObject.keys).sorted()
    let added = Set(attestedObject.keys).subtracting(unattestedObject.keys).sorted()
    #expect(dropped.isEmpty, "the attested registration drops \(dropped)")
    #expect(added.isEmpty, "the attested registration adds \(added)")
    for key in unattestedObject.keys.sorted() where attestedObject[key] != nil {
        let same = (attestedObject[key] as? NSObject)?.isEqual(unattestedObject[key]) ?? false
        #expect(same, "the attested registration's \(key) differs from the unattested one's")
    }

    guard case .register(var fromAttested) = try ProviderProtocolCodec.decodeProviderMessage(from: attestedData),
          case .register(let fromUnattested) = try ProviderProtocolCodec.decodeProviderMessage(from: unattestedData)
    else { throw TestFailure.unexpectedMessage }
    // Every field also survives the unattested path, so none is compared vacuously.
    let lostUnattested = unsetRegisterFields(fromUnattested).filter { $0 != "attestation" }
    #expect(lostUnattested.isEmpty, "the unattested registration does not carry \(lostUnattested)")
    #expect(fromAttested.attestation?.rawBytes == Data(raw.utf8))
    fromAttested.attestation = nil
    #expect(fromAttested == fromUnattested)
}

@Test func sepEphemeralAdvertisementRoundTripsAndOmitsNil() throws {
    let advertisement = sampleSEPAdvertisement()
    let field = "sep_ephemeral_key_agreement"
    for value in [nil, advertisement] {
        let config = CoordinatorClientConfig(url: "ws://localhost", hardware: sampleHardware(), models: [],
            backendName: "mlx_swift_lm", sepEphemeralKeyAgreement: { value })
        let register = CoordinatorClientCodec.registrationMessage(from: config)
        let heartbeat = CoordinatorClientCodec.heartbeatMessage(status: .idle, activeModel: nil, warmModels: [],
            stats: ProviderStats(), systemMetrics: SystemMetrics(memoryPressure: 0, cpuUsage: 0, thermalState: .nominal),
            backendCapacity: nil, sepEphemeralKeyAgreement: value)
        for message in [register, heartbeat] {
            let data = try ProviderProtocolCodec.encodeProviderMessage(message)
            let object = try jsonObject(data)
            #expect(try ProviderProtocolCodec.decodeProviderMessage(from: data) == message)
            if let value {
                let wire = try #require(object[field] as? [String: Any])
                #expect(Set(wire.keys) == [
                    "protocol_version", "suite", "public_key", "epoch", "issued_at_ms", "expires_at_ms",
                    "binding_signature",
                ])
                #expect(wire["public_key"] as? String == value.publicKey)
                #expect(wire["binding_signature"] as? String == value.bindingSignature)
            } else {
                #expect(object[field] == nil)
            }
        }
    }

    let member = CoordinatorClientConfig(url: "ws://localhost", hardware: sampleHardware(), models: [],
        backendName: "mlx_swift_lm", executionRole: .clusterMember, sepEphemeralKeyAgreement: { advertisement })
    let memberRegistration = try ProviderProtocolCodec.encodeProviderMessage(
        CoordinatorClientCodec.registrationMessage(from: member))
    #expect(try jsonObject(memberRegistration)[field] == nil)
}

private func sampleSEPAdvertisement() -> SEPEphemeralKeyAdvertisement {
    SEPEphemeralKeyAdvertisement(
        publicKey: SoftwareP256KeyAgreementKey().publicKeyX963.base64EncodedString(), epoch: 1,
        issuedAtMs: 1_700_000_000_000, expiresAtMs: 1_700_001_800_000, bindingSignature: "c2ln")
}

/// A registration whose every field holds a value both register encoders write.
private func fullyPopulatedRegister(attestation: RawJSON) throws -> ProviderMessage.Register {
    let capability = PrefixCacheV2Capability(
        modelId: "model",
        modelAggregateHash: String(repeating: "a", count: 64),
        promptContractId: String(repeating: "b", count: 64),
        blockHashVersion: "dbk3",
        blockSize: 256,
        cacheEpoch: "11111111-1111-1111-1111-111111111111",
        enabled: true,
        ready: true)
    let membership = try ClusterMembership(
        clusterID: "studio-pair", rank: 1, policySHA256: String(repeating: "b", count: 64))
        .resuming(ClusterMembership.Resume(epoch: String(repeating: "ab", count: 16), generation: 9))
    return ProviderMessage.Register(
        hardware: sampleHardware(),
        models: [sampleModel()],
        backend: "mlx_swift_lm",
        version: "0.10.17",
        publicKey: "cHVibGlj",
        encryptedResponseChunks: true,
        attestation: attestation,
        prefillTps: 512.5,
        decodeTps: 123.25,
        authToken: "token",
        templateHashes: ["chatml": "templatehash"],
        privacyCapabilities: samplePrivacyCapabilities(),
        runtimeCapabilities: [.modelRevisions],
        privateOnly: true,
        apnsDeviceToken: "cb1ceb489ec9",
        apnsEnvironment: "production",
        prefixCacheProtocol: 2,
        prefixCacheV2Models: [capability],
        prefixCacheMemoryModels: [capability],
        prefixCacheStatuses: [PrefixCacheModelStatus(
            modelId: "model", backend: .contiguous, replayStrategy: .direct, state: .ready, reason: .ready)],
        prefixCacheDonationOutcomes: [PrefixCacheDonationOutcomeCount(outcome: .donated, count: 7)],
        toolConstraintProtocol: 1,
        toolConstraintModels: ["model"],
        appAttestProtocol: 3,
        appAttestTranscript: 4,
        modelArtifactProtocol: 1,
        appAttestResumeProtocol: 1,
        appAttestResumeNonce: "bm9uY2U=",
        modelAutopilot: ModelAutopilotSnapshot(enabled: true, pinnedModels: ["model"]),
        autopilotInventory: [sampleModel()],
        executionRole: .clusterMember,
        memberRegistrationNonce: String(repeating: "c", count: 64),
        clusterModels: [sampleModel()],
        clusterMembership: membership,
        busy: ProviderBusy(reason: .addon, sinceMs: 1_700_000_000_000, addon: "io.darkbloom.sandbox"),
        gemmaPromptContract: 2,
        terminalFieldsSealed: 1,
        responsePadding: 1,
        sealedCacheScope: 1,
        blindProtocol: 1,
        requestSigning: ProviderRequestSigning(keys: [.init(keyID: "kid-1", expiresAtMs: 1_900_000_000_000)]),
        attestationSigningProtocol: 1,
        chunkFramingProtocol: 1,
        wireProtocol: 2,
        wireSessionID: "c2Vzc2lvbi1pZC0xMjM0NQ==",
        wireSessionPublicKey: "cHVibGlj",
        pressureProtocol: ProviderPressureSignal.protocolVersion,
        pressure: ProviderPressureSignal(
            state: .elevated,
            drainReason: .thermal,
            admitAfterMs: 2_000,
            shedFraction: 0.25,
            queueDepth: 1,
            queueLimit: 8,
            inflight: 2,
            effectiveConcurrency: 4,
            thermal: .serious,
            memoryPressure: .warning,
            acceptingNewWork: false,
            drainDeadlineMs: 1_800_000_000_500,
            availableSlots: 0,
            observedAtMs: 1_800_000_000_000,
            seq: 9),
        requestResumeProtocol: 1,
        resumableRequests: ["resume-1", "resume-2"],
        sepEphemeralKeyAgreement: sampleSEPAdvertisement())
}

/// The fields of `register` left empty (nil, empty, `false`, zero or the solo
/// role), values an encoder may omit, so the fixture must not use them.
private func unsetRegisterFields(_ register: ProviderMessage.Register) -> [String] {
    Mirror(reflecting: register).children.compactMap { child in
        isSetRegisterValue(child.value) ? nil : child.label ?? "<unlabeled>"
    }
}

private func isSetRegisterValue(_ value: Any) -> Bool {
    let mirror = Mirror(reflecting: value)
    switch mirror.displayStyle {
    case .optional:
        guard let wrapped = mirror.children.first?.value else { return false }
        return isSetRegisterValue(wrapped)
    case .collection, .dictionary, .set:
        return !mirror.children.isEmpty
    default:
        break
    }
    if let flag = value as? Bool { return flag }
    if let text = value as? String { return !text.isEmpty }
    if let number = value as? any BinaryInteger { return number.description != "0" }
    if let number = value as? any BinaryFloatingPoint { return !number.isZero }
    if let role = value as? ProviderExecutionRole { return role != .solo }
    return true
}

@Test func codeAttestationResponseEncodesSnakeCaseAndRoundTrips() throws {
    // The WebSocket return leg of the APNs push round-trip. Must match the Go
    // CodeAttestationResponseMessage wire shape (type=code_attestation_response).
    let message = ProviderMessage.codeAttestationResponse(
        ProviderMessage.CodeAttestationResponse(nonce: "bm9uY2U=", signature: "c2ln")
    )
    let data = try ProviderProtocolCodec.encodeProviderMessage(message)
    let object = try jsonObject(data)
    #expect(object["type"] as? String == "code_attestation_response")
    #expect(object["nonce"] as? String == "bm9uY2U=")
    #expect(object["signature"] as? String == "c2ln")

    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: data)
    guard case .codeAttestationResponse(let resp) = decoded else {
        throw TestFailure.unexpectedMessage
    }
    #expect(resp.nonce == "bm9uY2U=")
    #expect(resp.signature == "c2ln")
}

@Test func providerMessagesRoundTripThroughCodableEnvelope() throws {
    let messages: [ProviderMessage] = [
        .register(ProviderMessage.Register(
            hardware: sampleHardware(),
            models: [sampleModel()],
            backend: "mlx_swift_lm",
            encryptedResponseChunks: true
        )),
        .heartbeat(ProviderMessage.Heartbeat(
            status: .serving,
            activeModel: "mlx-community/Qwen2.5-7B-4bit",
            warmModels: ["mlx-community/Qwen2.5-7B-4bit"],
            stats: ProviderStats(requestsServed: 4, tokensGenerated: 4096),
            systemMetrics: SystemMetrics(memoryPressure: 0.2, cpuUsage: 0.3, thermalState: .nominal),
            backendCapacity: BackendCapacity(
                slots: [BackendSlotCapacity(
                    model: "mlx-community/Qwen2.5-7B-4bit",
                    state: "running",
                    numRunning: 1,
                    numWaiting: 0,
                    activeTokens: 512,
                    maxTokensPotential: 2048,
                    maxConcurrency: 4
                )],
                gpuMemoryActiveGb: 8.5,
                gpuMemoryPeakGb: 9.0,
                gpuMemoryCacheGb: 1.25,
                totalMemoryGb: 64.0
            )
        )),
        .inferenceAccepted(ProviderMessage.InferenceAccepted(requestId: "req-accepted")),
        .inferenceResponseChunk(ProviderMessage.InferenceResponseChunk(
            requestId: "req-chunk",
            data: "data: {\"choices\":[]}\n\n"
        )),
        .inferenceResponseChunk(ProviderMessage.InferenceResponseChunk(
            requestId: "req-encrypted",
            encryptedData: EncryptedPayload(ephemeralPublicKey: "ZXBoZW1lcmFs", ciphertext: "Y2lwaGVy")
        )),
        .inferenceComplete(ProviderMessage.InferenceComplete(
            requestId: "req-complete",
            usage: UsageInfo(promptTokens: 12, completionTokens: 34),
            encryptedUsage: EncryptedPayload(ephemeralPublicKey: "ZXBoZW1lcmFs", ciphertext: "dXNhZ2U=")
        )),
        .inferenceError(ProviderMessage.InferenceError(
            requestId: "req-error",
            failure: InferenceFailure(code: .modelUnavailable, statusCode: 503)
        )),
        .attestationResponse(ProviderMessage.AttestationResponse(
            nonce: "bm9uY2U=",
            signature: "c2ln",
            statusSignature: "c3RhdHVz",
            publicKey: "cGs=",
            rdmaDisabled: true,
            sipEnabled: true,
            secureBootEnabled: true,
            binaryHash: "binaryhash",
            activeModelHash: "modelhash",
            templateHashes: ["chatml": "templatehash"],
            modelHashes: ["model": "weighthash"]
        )),
    ]

    for message in messages {
        let encoded = try ProviderProtocolCodec.encodeProviderMessage(message)
        let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: encoded)
        #expect(decoded == message)
    }
}

@Test func inferenceErrorEncodesErrorReasonOnlyWhenPresent() throws {
    // DAR-341: the normalized `error_reason` rides the inference-error message.
    // Present → snake_case key on the wire + round-trips back to the value.
    let withReason = ProviderMessage.inferenceError(ProviderMessage.InferenceError(
        requestId: "req-error",
        failure: InferenceFailure(
            code: .templateRender,
            statusCode: 422,
            errorReason: .jinjaChannelTags)
    ))
    let withData = try ProviderProtocolCodec.encodeProviderMessage(withReason)
    let withObject = try jsonObject(withData)
    #expect(withObject["error_reason"] as? String == "jinja_channel_tags")

    let decodedWith = try ProviderProtocolCodec.decodeProviderMessage(from: withData)
    #expect(decodedWith == withReason)
    guard case .inferenceError(let e) = decodedWith else { throw TestFailure.unexpectedMessage }
    #expect(e.errorReason == .jinjaChannelTags)

    // Absent (nil) → the key is OMITTED on the wire (mirrors Go `omitempty`) and
    // round-trips back to nil.
    let withoutReason = ProviderMessage.inferenceError(ProviderMessage.InferenceError(
        requestId: "req-error",
        failure: InferenceFailure(code: .modelUnavailable, statusCode: 503)
    ))
    let withoutData = try ProviderProtocolCodec.encodeProviderMessage(withoutReason)
    let withoutObject = try jsonObject(withoutData)
    #expect(withoutObject["error_reason"] == nil)

    let decodedWithout = try ProviderProtocolCodec.decodeProviderMessage(from: withoutData)
    #expect(decodedWithout == withoutReason)
    guard case .inferenceError(let e2) = decodedWithout else { throw TestFailure.unexpectedMessage }
    #expect(e2.errorReason == nil)
}

@Test func inferenceErrorEncodesTypedTerminalFieldsOnlyWhenPresent() throws {
    // Deadline-first-principles: the optional `terminal_cause` + `attempt_usage`
    // fields ride the existing inference_error message and mirror the Go side
    // (`coordinator/protocol/messages.go`) exactly.
    //
    // Present → snake_case keys on the wire, round-trip back to the values.
    let withTerminal = ProviderMessage.inferenceError(ProviderMessage.InferenceError(
        requestId: "req-term",
        failure: InferenceFailure(
            code: .generationFailure,
            statusCode: 500,
            terminalCause: .decodeStall,
            attemptUsage: UsageInfo(promptTokens: 7, completionTokens: 42))
    ))
    let withData = try ProviderProtocolCodec.encodeProviderMessage(withTerminal)
    let withObject = try jsonObject(withData)
    #expect(withObject["terminal_cause"] as? String == "decode_stall")
    let usageObject = withObject["attempt_usage"] as? [String: Any]
    #expect(usageObject?["prompt_tokens"] as? Int == 7)
    #expect(usageObject?["completion_tokens"] as? Int == 42)
    // reasoning_tokens is 0 here → omitted (mirrors Go `omitempty`).
    #expect(usageObject?["reasoning_tokens"] == nil)

    let decodedWith = try ProviderProtocolCodec.decodeProviderMessage(from: withData)
    #expect(decodedWith == withTerminal)
    guard case .inferenceError(let e) = decodedWith else { throw TestFailure.unexpectedMessage }
    #expect(e.terminalCause == .decodeStall)
    #expect(e.attemptUsage?.promptTokens == 7)
    #expect(e.attemptUsage?.completionTokens == 42)

    // New outbound failures always contain a closed code and fixed text while
    // optional terminal metadata remains omitted. Encoder uses sorted keys.
    let bounded = ProviderMessage.inferenceError(ProviderMessage.InferenceError(
        requestId: "req-error",
        failure: InferenceFailure(code: .modelUnavailable, statusCode: 503)
    ))
    let boundedData = try ProviderProtocolCodec.encodeProviderMessage(bounded)
    let boundedString = String(data: boundedData, encoding: .utf8)
    #expect(
        boundedString
            == #"{"error":"Requested model is unavailable.","failure_code":"model_unavailable","request_id":"req-error","status_code":503,"type":"inference_error"}"#)
    let boundedObject = try jsonObject(boundedData)
    #expect(boundedObject["terminal_cause"] == nil)
    #expect(boundedObject["attempt_usage"] == nil)
    #expect(try ProviderProtocolCodec.decodeProviderMessage(from: boundedData) == bounded)

    // Unknown terminal_cause string → tolerant decode (nil), never a throw; a
    // newer provider value must not crash an older decoder.
    let unknownJSON = #"{"type":"inference_error","request_id":"r","error":"x","status_code":500,"terminal_cause":"some_future_cause"}"#
    let decodedUnknown = try ProviderProtocolCodec.decodeProviderMessage(from: unknownJSON)
    guard case .inferenceError(let unknown) = decodedUnknown else {
        throw TestFailure.unexpectedMessage
    }
    #expect(unknown.terminalCause == nil)
    #expect(unknown.statusCode == 500)
    #expect(unknown.failureCode == nil)
    #expect(unknown.error == InferenceFailureCode.internalFailure.message)
}

@Test func inferenceErrorNeverEncodesLegacySecretText() throws {
    let secret = "PROMPT_SECRET https://private.invalid/path?token=raw"
    let legacyJSON = #"{"type":"inference_error","request_id":"r","error":"PROMPT_SECRET https://private.invalid/path?token=raw","status_code":500}"#
    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: legacyJSON)
    let reencoded = try ProviderProtocolCodec.encodeProviderMessage(decoded)
    let text = try #require(String(data: reencoded, encoding: .utf8))

    #expect(!text.contains(secret))
    #expect(text.contains(InferenceFailureCode.internalFailure.message))
}

@Test func loadModelMessagesRoundTripWithCoordinator() throws {
    // Coordinator → provider preload request
    let goLoadRequest = #"{"type":"load_model","model_id":"mlx-community/Qwen3-0.6B-8bit"}"#
    let decoded = try ProviderProtocolCodec.decodeCoordinatorMessage(from: goLoadRequest)
    guard case .loadModel(let load) = decoded else {
        throw TestFailure.unexpectedMessage
    }
    #expect(load.modelId == "mlx-community/Qwen3-0.6B-8bit")

    // Provider → coordinator status replies (covers all three lifecycle states)
    let replies: [ProviderMessage] = [
        .loadModelStatus(ProviderMessage.LoadModelStatus(
            modelId: "mlx-community/Qwen3-0.6B-8bit",
            status: .started
        )),
        .loadModelStatus(ProviderMessage.LoadModelStatus(
            modelId: "mlx-community/Qwen3-0.6B-8bit",
            status: .succeeded
        )),
        .loadModelStatus(ProviderMessage.LoadModelStatus(
            modelId: "mlx-community/Qwen3-0.6B-8bit",
            status: .failed,
            error: "model not in local cache"
        )),
    ]

    for reply in replies {
        let encoded = try ProviderProtocolCodec.encodeProviderMessage(reply)
        let object = try jsonObject(encoded)
        #expect(object["type"] as? String == "load_model_status")
        #expect(object["model_id"] as? String == "mlx-community/Qwen3-0.6B-8bit")

        let roundTripped = try ProviderProtocolCodec.decodeProviderMessage(from: encoded)
        #expect(roundTripped == reply)
    }

    // Failed status must surface the error string on the wire.
    let failed: ProviderMessage = .loadModelStatus(ProviderMessage.LoadModelStatus(
        modelId: "model-x",
        status: .failed,
        error: "GPU OOM"
    ))
    let failedData = try ProviderProtocolCodec.encodeProviderMessage(failed)
    let failedObj = try jsonObject(failedData)
    #expect(failedObj["status"] as? String == "failed")
    #expect(failedObj["error"] as? String == "GPU OOM")
}

@Test func prefetchModelMessagesRoundTripWithCoordinator() throws {
    // Coordinator → provider prefetch request (decode a Go-emitted wire form).
    let goPrefetchRequest = #"{"type":"prefetch_model","model_id":"mlx-community/gemma-4-26B-A4B-it-qat-4bit","priority":5}"#
    let decoded = try ProviderProtocolCodec.decodeCoordinatorMessage(from: goPrefetchRequest)
    guard case .prefetchModel(let pf) = decoded else {
        throw TestFailure.unexpectedMessage
    }
    #expect(pf.modelId == "mlx-community/gemma-4-26B-A4B-it-qat-4bit")
    #expect(pf.priority == 5)

    // priority is omitempty on the Go side: a request without it decodes to 0.
    let noPriority = #"{"type":"prefetch_model","model_id":"m"}"#
    guard case .prefetchModel(let pf0) = try ProviderProtocolCodec.decodeCoordinatorMessage(from: noPriority) else {
        throw TestFailure.unexpectedMessage
    }
    #expect(pf0.priority == 0)

    // Encoding a zero priority must omit the key (byte-compatible with Go).
    let zeroEncoded = try ProviderProtocolCodec.encodeCoordinatorMessage(
        .prefetchModel(CoordinatorMessage.PrefetchModel(modelId: "m"))
    )
    #expect(try jsonObject(zeroEncoded)["priority"] == nil)

    // Provider → coordinator status replies across the full lifecycle.
    let model = "mlx-community/gemma-4-26B-A4B-it-qat-4bit"
    let replies: [ProviderMessage] = [
        .prefetchModelStatus(ProviderMessage.PrefetchModelStatus(modelId: model, status: .started)),
        .prefetchModelStatus(ProviderMessage.PrefetchModelStatus(
            modelId: model, status: .downloading, bytesDone: 1_048_576, bytesTotal: 15_600_000_000)),
        .prefetchModelStatus(ProviderMessage.PrefetchModelStatus(modelId: model, status: .verified)),
        .prefetchModelStatus(ProviderMessage.PrefetchModelStatus(
            modelId: model, status: .failed, error: "hash mismatch")),
    ]
    for reply in replies {
        let encoded = try ProviderProtocolCodec.encodeProviderMessage(reply)
        let object = try jsonObject(encoded)
        #expect(object["type"] as? String == "prefetch_model_status")
        #expect(object["model_id"] as? String == model)
        let roundTripped = try ProviderProtocolCodec.decodeProviderMessage(from: encoded)
        #expect(roundTripped == reply)
    }

    // Progress fields appear only when non-zero; verified carries neither.
    let downloading = try jsonObject(try ProviderProtocolCodec.encodeProviderMessage(replies[1]))
    #expect(downloading["bytes_done"] as? Int64 == 1_048_576)
    #expect(downloading["bytes_total"] as? Int64 == 15_600_000_000)
    let verified = try jsonObject(try ProviderProtocolCodec.encodeProviderMessage(replies[2]))
    #expect(verified["bytes_done"] == nil)
    #expect(verified["bytes_total"] == nil)
    #expect(verified["error"] == nil)
}

@Test func desiredModelsMessageRoundTripsWithCoordinator() throws {
    // Coordinator → provider declarative desired-state (decode a Go-emitted wire
    // form). model_name / desired_build / previous_build are snake_case; the
    // first entry carries a previous build (mid-rollout), the second does not.
    let goDesired = #"{"type":"desired_models","models":[{"model_name":"gemma-4-26b","desired_build":"mlx-community/gemma-4-26B-A4B-it-qat-4bit","previous_build":"mlx-community/gemma-4-26B-A4B-it-fp8"},{"model_name":"qwen-0.6b","desired_build":"mlx-community/Qwen3-0.6B-8bit"}]}"#
    let decoded = try ProviderProtocolCodec.decodeCoordinatorMessage(from: goDesired)
    guard case .desiredModels(let desired) = decoded else {
        throw TestFailure.unexpectedMessage
    }
    #expect(desired.models.count == 2)
    #expect(desired.models[0].modelName == "gemma-4-26b")
    #expect(desired.models[0].desiredBuild == "mlx-community/gemma-4-26B-A4B-it-qat-4bit")
    #expect(desired.models[0].previousBuild == "mlx-community/gemma-4-26B-A4B-it-fp8")
    // omitempty parity: a Go entry without previous_build decodes to nil.
    #expect(desired.models[1].modelName == "qwen-0.6b")
    #expect(desired.models[1].desiredBuild == "mlx-community/Qwen3-0.6B-8bit")
    #expect(desired.models[1].previousBuild == nil)

    // Re-encode and confirm the wire shape: snake_case keys, previous_build
    // present only on the first entry (omitempty ↔ Swift optional parity), and a
    // full structural round-trip back to the same value.
    let encoded = try ProviderProtocolCodec.encodeCoordinatorMessage(decoded)
    let object = try jsonObject(encoded)
    #expect(object["type"] as? String == "desired_models")
    let models = try #require(object["models"] as? [[String: Any]])
    #expect(models.count == 2)
    #expect(models[0]["model_name"] as? String == "gemma-4-26b")
    #expect(models[0]["desired_build"] as? String == "mlx-community/gemma-4-26B-A4B-it-qat-4bit")
    #expect(models[0]["previous_build"] as? String == "mlx-community/gemma-4-26B-A4B-it-fp8")
    // Second entry omits previous_build entirely (nil optional → absent key).
    #expect(models[1]["previous_build"] == nil)
    #expect(models[1]["desired_build"] as? String == "mlx-community/Qwen3-0.6B-8bit")
    #expect(try ProviderProtocolCodec.decodeCoordinatorMessage(from: encoded) == decoded)

    // An empty/absent models array decodes to an empty list (no crash).
    let empty = try ProviderProtocolCodec.decodeCoordinatorMessage(from: #"{"type":"desired_models"}"#)
    guard case .desiredModels(let emptyDesired) = empty else {
        throw TestFailure.unexpectedMessage
    }
    #expect(emptyDesired.models.isEmpty)
}

@Test func desiredModelEntryCodableRoundTripUsesSnakeCaseKeys() throws {
    // Direct Codable round-trip of the entry struct (independent of the envelope):
    // proves the CodingKeys map to snake_case and previous_build omitempty parity.
    let withPrevious = CoordinatorMessage.DesiredModelEntry(
        modelName: "gemma-4-26b",
        desiredBuild: "build-desired",
        previousBuild: "build-previous"
    )
    let encoder = JSONEncoder()
    let data = try encoder.encode(withPrevious)
    let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(obj["model_name"] as? String == "gemma-4-26b")
    #expect(obj["desired_build"] as? String == "build-desired")
    #expect(obj["previous_build"] as? String == "build-previous")
    #expect(try JSONDecoder().decode(CoordinatorMessage.DesiredModelEntry.self, from: data) == withPrevious)

    // No previous_build → the key is omitted (Swift synthesized optional encode).
    let noPrevious = CoordinatorMessage.DesiredModelEntry(
        modelName: "qwen-0.6b",
        desiredBuild: "build-desired"
    )
    let noPrevData = try encoder.encode(noPrevious)
    let noPrevObj = try #require(try JSONSerialization.jsonObject(with: noPrevData) as? [String: Any])
    #expect(noPrevObj["previous_build"] == nil)
    #expect(noPrevObj.keys.contains("previous_build") == false)
    #expect(try JSONDecoder().decode(CoordinatorMessage.DesiredModelEntry.self, from: noPrevData) == noPrevious)
}

@Test func modelsUpdateRoundTripsAndReusesModelInfoEncoding() throws {
    // A verified prefetch advertises the authoritative ModelInfo (incl. the
    // computed weight hash) out-of-band so the coordinator can cross-check it
    // before routing. The wire form reuses the SAME ModelInfo shape as
    // register's models[]: {"type":"models_update","models":[{...}]}.
    let info = ModelInfo(
        id: "mlx-community/gemma-4-26B-A4B-it-qat-4bit",
        modelType: "gemma3",
        quantization: "4bit",
        sizeBytes: 15_600_000_000,
        estimatedMemoryGb: 16.0,
        weightHash: String(repeating: "ab", count: 32)
    )
    let message: ProviderMessage = .modelsUpdate(ProviderMessage.ModelsUpdate(models: [info]))

    let encoded = try ProviderProtocolCodec.encodeProviderMessage(message)
    let object = try jsonObject(encoded)
    #expect(object["type"] as? String == "models_update")

    // models[] carries the snake_case ModelInfo fields including weight_hash.
    let models = try #require(object["models"] as? [[String: Any]])
    #expect(models.count == 1)
    let m = models[0]
    #expect(m["id"] as? String == info.id)
    #expect(m["model_type"] as? String == "gemma3")
    #expect(m["quantization"] as? String == "4bit")
    #expect((m["size_bytes"] as? NSNumber)?.int64Value == 15_600_000_000)
    #expect(m["weight_hash"] as? String == info.weightHash)

    // Full round-trip through the Codable envelope preserves the message.
    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: encoded)
    #expect(decoded == message)

    // Decodes a Go-emitted wire form too (forward compat with the coordinator).
    let goWire = #"{"type":"models_update","models":[{"id":"org/m","size_bytes":1024,"estimated_memory_gb":1.5,"weight_hash":"deadbeef"}]}"#
    guard case .modelsUpdate(let u) = try ProviderProtocolCodec.decodeProviderMessage(from: goWire) else {
        throw TestFailure.unexpectedMessage
    }
    #expect(u.models.count == 1)
    #expect(u.models[0].id == "org/m")
    #expect(u.models[0].weightHash == "deadbeef")
}

@Test func modelInfoTemplateRenderOKTriState() throws {
    // Wire contract (shared with coordinator/protocol/messages.go):
    // `template_render_ok` is tri-state — absent (old provider / check
    // didn't run), true (all fixtures render), false (some fixture threw).
    // FALSE MUST GO ON THE WIRE: it is the routing signal. This differs
    // from `is_vision`, which encodes only-true.
    let encoder = JSONEncoder()

    // true → encoded as true, round-trips.
    var info = ModelInfo(id: "org/m", sizeBytes: 1024, estimatedMemoryGb: 1.5, templateRenderOK: true)
    var obj = try #require(try JSONSerialization.jsonObject(with: encoder.encode(info)) as? [String: Any])
    #expect(obj["template_render_ok"] as? Bool == true)
    #expect(try JSONDecoder().decode(ModelInfo.self, from: encoder.encode(info)) == info)

    // false → STILL encoded (the signal), round-trips as false.
    info = ModelInfo(id: "org/m", sizeBytes: 1024, estimatedMemoryGb: 1.5, templateRenderOK: false)
    obj = try #require(try JSONSerialization.jsonObject(with: encoder.encode(info)) as? [String: Any])
    #expect(obj["template_render_ok"] as? Bool == false)
    #expect(obj.keys.contains("template_render_ok"))
    #expect(try JSONDecoder().decode(ModelInfo.self, from: encoder.encode(info)) == info)

    // nil → key omitted entirely (wire-identical to an old provider).
    info = ModelInfo(id: "org/m", sizeBytes: 1024, estimatedMemoryGb: 1.5)
    obj = try #require(try JSONSerialization.jsonObject(with: encoder.encode(info)) as? [String: Any])
    #expect(obj.keys.contains("template_render_ok") == false)
    let decoded = try JSONDecoder().decode(ModelInfo.self, from: encoder.encode(info))
    #expect(decoded.templateRenderOK == nil)
    #expect(decoded == info)

    // Decodes a Go-emitted wire form carrying the field (protocol symmetry).
    let goWire = #"{"id":"org/m","size_bytes":1024,"estimated_memory_gb":1.5,"template_render_ok":false}"#
    let fromGo = try JSONDecoder().decode(ModelInfo.self, from: Data(goWire.utf8))
    #expect(fromGo.templateRenderOK == false)
}

@Test func coordinatorMessagesDecodeAndEncodeWithSnakeCaseKeys() throws {
    let encryptedRequest = #"{"type":"inference_request","request_id":"go-enc-req-1","body":null,"encrypted_body":{"ephemeral_public_key":"ZXBoZW1lcmFs","ciphertext":"Y2lwaGVy"}}"#
    let request = try ProviderProtocolCodec.decodeCoordinatorMessage(from: encryptedRequest)
    guard case .inferenceRequest(let inferenceRequest) = request else {
        throw TestFailure.unexpectedMessage
    }
    #expect(inferenceRequest.requestId == "go-enc-req-1")
    #expect(inferenceRequest.encryptedBody?.ephemeralPublicKey == "ZXBoZW1lcmFs")

    let status = CoordinatorMessage.runtimeStatus(CoordinatorMessage.RuntimeStatus(
        verified: false,
        mismatches: [RuntimeMismatch(component: "runtime", expected: "good", got: "bad")]
    ))
    let encodedStatus = try ProviderProtocolCodec.encodeCoordinatorMessage(status)
    let object = try jsonObject(encodedStatus)
    #expect(object["type"] as? String == "runtime_status")
    #expect(object["verified"] as? Bool == false)
    #expect(object["mismatches"] != nil)
    #expect(try ProviderProtocolCodec.decodeCoordinatorMessage(from: encodedStatus) == status)
}

@Test func emptyOptionalCollectionsAreOmitted() throws {
    let heartbeat = ProviderMessage.heartbeat(ProviderMessage.Heartbeat(
        status: .idle,
        stats: ProviderStats(),
        systemMetrics: SystemMetrics(memoryPressure: 0, cpuUsage: 0, thermalState: .nominal)
    ))
    let heartbeatJSON = String(
        data: try ProviderProtocolCodec.encodeProviderMessage(heartbeat),
        encoding: .utf8
    ) ?? ""

    #expect(!heartbeatJSON.contains("active_model"))
    #expect(!heartbeatJSON.contains("warm_models"))
    #expect(!heartbeatJSON.contains("backend_capacity"))

    let runtimeStatus = CoordinatorMessage.runtimeStatus(CoordinatorMessage.RuntimeStatus(verified: true))
    let runtimeJSON = String(
        data: try ProviderProtocolCodec.encodeCoordinatorMessage(runtimeStatus),
        encoding: .utf8
    ) ?? ""
    #expect(!runtimeJSON.contains("mismatches"))
}

@Test func providerStatsOutcomeCountersRoundTripAndOmitZeroes() throws {
    let stats = ProviderStats(
        requestsServed: 11,
        tokensGenerated: 22,
        cancellationsReceived: 3,
        cancellationsBeforeOutput: 4,
        cancellationsPartialComplete: 5,
        generationErrorsAfterOutput: 6,
        chunkEncryptionErrors: 7,
        streamClosedWithoutTerminal: 8,
        cancelDuringModelLoad: 9,
        usageGaps: 10
    )

    let data = try JSONEncoder().encode(stats)
    let object = try jsonObject(data)

    #expect(object["requests_served"] as? Int == 11)
    #expect(object["tokens_generated"] as? Int == 22)
    #expect(object["cancellations_received"] as? Int == 3)
    #expect(object["cancellations_before_output"] as? Int == 4)
    #expect(object["cancellations_partial_complete"] as? Int == 5)
    #expect(object["generation_errors_after_output"] as? Int == 6)
    #expect(object["chunk_encryption_errors"] as? Int == 7)
    #expect(object["stream_closed_without_terminal"] as? Int == 8)
    #expect(object["cancel_during_model_load"] as? Int == 9)
    #expect(object["usage_gaps"] as? Int == 10)
    #expect(try JSONDecoder().decode(ProviderStats.self, from: data) == stats)

    let zeroObject = try jsonObject(JSONEncoder().encode(ProviderStats()))
    #expect(zeroObject["requests_served"] as? Int == 0)
    #expect(zeroObject["tokens_generated"] as? Int == 0)
    #expect(zeroObject["cancellations_received"] == nil)
    #expect(zeroObject["cancellations_before_output"] == nil)
    #expect(zeroObject["cancellations_partial_complete"] == nil)
    #expect(zeroObject["generation_errors_after_output"] == nil)
    #expect(zeroObject["chunk_encryption_errors"] == nil)
    #expect(zeroObject["stream_closed_without_terminal"] == nil)
    #expect(zeroObject["cancel_during_model_load"] == nil)
    #expect(zeroObject["usage_gaps"] == nil)

    let legacy = try JSONDecoder().decode(ProviderStats.self, from: Data(#"{}"#.utf8))
    #expect(legacy == ProviderStats())
}

@Test func backendSlotCapacityRoundTripsAdaptiveBatchingFields() throws {
    let slot = BackendSlotCapacity(
        model: "mlx-community/Qwen2.5-7B-4bit",
        state: "running",
        numRunning: 3,
        numWaiting: 2,
        activeTokens: 5_000,
        maxTokensPotential: 12_000,
        maxConcurrency: 6,
        observedDecodeTps: 85.5,
        observedPrefillTps: 412.0,
        activeTokenBudgetUsed: 28_000,
        activeTokenBudgetMax: 32_768,
        queuedTokenBudget: 4_096,
        kvBytesPerToken: 393_216,
        modelLoadTimeMs: 9_300
    )

    let data = try JSONEncoder().encode(slot)
    let object = try jsonObject(data)
    #expect(object["max_concurrency"] as? Int == 6)
    #expect(object["observed_decode_tps"] as? Double == 85.5)
    #expect(object["observed_prefill_tps"] as? Double == 412.0)
    #expect(object["active_token_budget_used"] as? Int == 28_000)
    #expect(object["active_token_budget_max"] as? Int == 32_768)
    #expect(object["queued_token_budget"] as? Int == 4_096)
    #expect(object["kv_bytes_per_token"] as? Int == 393_216)
    #expect(object["model_load_time_ms"] as? Int == 9_300)

    let decoded = try JSONDecoder().decode(BackendSlotCapacity.self, from: data)
    #expect(decoded == slot)
}

@Test func backendSlotCapacityDecodesMaxConcurrencyPresentAndNonzero() throws {
    let raw = #"{"model":"test","state":"running","num_running":2,"num_waiting":1,"active_tokens":3000,"max_tokens_potential":8000,"max_concurrency":4}"#
    let decoded = try JSONDecoder().decode(BackendSlotCapacity.self, from: Data(raw.utf8))

    #expect(decoded.maxConcurrency == 4)
}

@Test func backendSlotCapacityDecodesOldPayloadWithoutAdaptiveFields() throws {
    let raw = #"{"model":"test","state":"running","num_running":2,"num_waiting":0,"active_tokens":3000,"max_tokens_potential":8000}"#
    let decoded = try JSONDecoder().decode(BackendSlotCapacity.self, from: Data(raw.utf8))

    #expect(decoded.model == "test")
    #expect(decoded.numRunning == 2)
    #expect(decoded.maxConcurrency == 0)
    #expect(decoded.observedDecodeTps == 0)
    #expect(decoded.observedPrefillTps == 0)
    #expect(decoded.activeTokenBudgetUsed == 0)
    #expect(decoded.activeTokenBudgetMax == 0)
    #expect(decoded.queuedTokenBudget == 0)
    #expect(decoded.kvBytesPerToken == 0)
    #expect(decoded.modelLoadTimeMs == 0)
    // Pre-instrumentation provider: wedge fields default to zero/false.
    #expect(decoded.stepsExecuted == 0)
    #expect(decoded.admits == 0)
    #expect(decoded.firstTokensEmitted == 0)
    #expect(decoded.secondsSinceLastStep == 0)
    #expect(decoded.secondsSinceLastFirstToken == 0)
    #expect(decoded.wedgeSuspected == false)
    #expect(decoded.evalInFlightMs == 0)
    #expect(decoded.idleClearInFlightMs == 0)
}

@Test func backendSlotCapacityDecodesMaxConcurrencyZero() throws {
    let raw = #"{"model":"test","state":"running","num_running":2,"num_waiting":1,"active_tokens":3000,"max_tokens_potential":8000,"max_concurrency":0}"#
    let decoded = try JSONDecoder().decode(BackendSlotCapacity.self, from: Data(raw.utf8))

    #expect(decoded.maxConcurrency == 0)
}

@Test func backendSlotCapacityOmitsZeroAdditiveFields() throws {
    let slot = BackendSlotCapacity(
        model: "test",
        state: "running",
        numRunning: 1,
        numWaiting: 0,
        activeTokens: 0,
        maxTokensPotential: 0,
        maxConcurrency: 0,
        observedDecodeTps: 0,
        observedPrefillTps: 0,
        activeTokenBudgetUsed: 0,
        activeTokenBudgetMax: 0,
        queuedTokenBudget: 0,
        kvBytesPerToken: 0,
        modelLoadTimeMs: 0
    )

    let object = try jsonObject(JSONEncoder().encode(slot))

    #expect(object["active_tokens"] as? Int == 0)
    #expect(object["max_tokens_potential"] as? Int == 0)
    #expect(object["max_concurrency"] == nil)
    #expect(object["observed_decode_tps"] == nil)
    #expect(object["observed_prefill_tps"] == nil)
    #expect(object["active_token_budget_used"] == nil)
    #expect(object["active_token_budget_max"] == nil)
    #expect(object["queued_token_budget"] == nil)
    #expect(object["kv_bytes_per_token"] == nil)
    #expect(object["model_load_time_ms"] == nil)
    // Wedge fields default to zero/false and must be omitted too.
    #expect(object["steps_executed"] == nil)
    #expect(object["admits"] == nil)
    #expect(object["first_tokens_emitted"] == nil)
    #expect(object["seconds_since_last_step"] == nil)
    #expect(object["seconds_since_last_first_token"] == nil)
    #expect(object["wedge_suspected"] == nil)
    #expect(object["eval_in_flight_ms"] == nil)
    #expect(object["idle_clear_in_flight_ms"] == nil)
}

@Test func backendSlotCapacityRoundTripsWedgeFields() throws {
    // The wedge signature: admits climbing, 0 first tokens, steps frozen.
    let slot = BackendSlotCapacity(
        model: "gpt-oss-20b",
        state: "running",
        numRunning: 0,
        numWaiting: 0,
        activeTokens: 0,
        maxTokensPotential: 0,
        stepsExecuted: 4321,
        admits: 7,
        firstTokensEmitted: 0,
        secondsSinceLastStep: 12.5,
        secondsSinceLastFirstToken: 13.0,
        wedgeSuspected: true,
        evalInFlightMs: 11_000,
        idleClearInFlightMs: 1_500
    )

    let data = try JSONEncoder().encode(slot)
    let object = try jsonObject(data)
    #expect(object["steps_executed"] as? Int == 4321)
    #expect(object["admits"] as? Int == 7)
    // 0 first tokens is the wedge signal — omitted on the wire (its ABSENCE,
    // paired with admits>0, is what reveals the wedge).
    #expect(object["first_tokens_emitted"] == nil)
    #expect(object["seconds_since_last_step"] as? Double == 12.5)
    #expect(object["seconds_since_last_first_token"] as? Double == 13.0)
    #expect(object["wedge_suspected"] as? Bool == true)
    #expect(object["eval_in_flight_ms"] as? Int == 11_000)
    #expect(object["idle_clear_in_flight_ms"] as? Int == 1_500)

    let decoded = try JSONDecoder().decode(BackendSlotCapacity.self, from: data)
    #expect(decoded == slot)
}

@Test func privacyCapabilitiesJSONCarriesOnlySwiftRuntimeKeys() throws {
    // Registration privacy_capabilities carries exactly the Swift-runtime
    // flags under snake_case keys: the retired hypervisor and Python-runtime
    // flags (`hypervisor_active`, `python_runtime_locked`,
    // `dangerous_modules_blocked`) are never on the wire.
    let data = try JSONEncoder().encode(samplePrivacyCapabilities())
    let object = try jsonObject(data)

    #expect(Set(object.keys) == [
        "text_backend_inprocess", "text_proxy_disabled", "sip_enabled",
        "anti_debug_enabled", "core_dumps_disabled", "env_scrubbed",
    ])
    #expect(object["text_backend_inprocess"] as? Bool == true)
    #expect(object["env_scrubbed"] as? Bool == true)
}

@Test func attestationResponseJSONOmitsRetiredKeys() throws {
    // Challenge-response wire shape: no retired hypervisor or Python-runtime
    // hash keys, ever -- the canonical status bytes (StatusCanonical) omit
    // them too, so the coordinator and provider sign/verify the same bytes.
    let message = ProviderMessage.attestationResponse(ProviderMessage.AttestationResponse(
        nonce: "bm9uY2U=",
        signature: "c2ln",
        statusSignature: "c3RhdHVz",
        publicKey: "cGs=",
        rdmaDisabled: true,
        sipEnabled: true,
        secureBootEnabled: true,
        binaryHash: "binaryhash",
        activeModelHash: "modelhash",
        templateHashes: ["chatml": "templatehash"],
        modelHashes: ["model": "weighthash"]
    ))
    let data = try ProviderProtocolCodec.encodeProviderMessage(message)
    let object = try jsonObject(data)

    for retired in ["hypervisor_active", "hypervisorActive", "python_hash", "runtime_hash"] {
        #expect(object[retired] == nil, "\(retired) must not ride the attestation response")
    }
    // Sanity: the posture fields that remain still ride the response.
    #expect(object["rdma_disabled"] as? Bool == true)
    #expect(object["sip_enabled"] as? Bool == true)
}

@Test func heartbeatBackendCapacityEncodesSnakeCaseFields() throws {
    let heartbeat = ProviderMessage.heartbeat(ProviderMessage.Heartbeat(
        status: .serving,
        activeModel: "mlx-community/Qwen2.5-7B-4bit",
        stats: ProviderStats(requestsServed: 1, tokensGenerated: 2),
        systemMetrics: SystemMetrics(memoryPressure: 0.1, cpuUsage: 0.2, thermalState: .nominal),
        backendCapacity: BackendCapacity(
            slots: [BackendSlotCapacity(
                model: "mlx-community/Qwen2.5-7B-4bit",
                state: "running",
                numRunning: 1,
                numWaiting: 2,
                activeTokens: 3000,
                maxTokensPotential: 8000,
                maxConcurrency: 4,
                observedDecodeTps: 90,
                observedPrefillTps: 360,
                activeTokenBudgetUsed: 5000,
                activeTokenBudgetMax: 12000,
                queuedTokenBudget: 7000,
                kvBytesPerToken: 262144,
                modelLoadTimeMs: 8200
            )],
            gpuMemoryActiveGb: 5.5,
            gpuMemoryPeakGb: 6.5,
            gpuMemoryCacheGb: 1.5,
            totalMemoryGb: 36,
            mlxCacheReclaimer: MLXCacheReclaimerTelemetry(
                cacheLimitBytes: 8 * 1024 * 1024 * 1024,
                sweepSignals: 12,
                reclaims: 4,
                reclaimedBytes: 24 * 1024 * 1024 * 1024,
                lastReclaimedBytes: 6 * 1024 * 1024 * 1024,
                lastReclaimDurationMs: 17)
        )
    ))

    let data = try ProviderProtocolCodec.encodeProviderMessage(heartbeat)
    let object = try jsonObject(data)
    let capacity = object["backend_capacity"] as? [String: Any]
    let slot = (capacity?["slots"] as? [[String: Any]])?.first
    let reclaimer = capacity?["mlx_cache_reclaimer"] as? [String: Any]

    #expect(capacity?["gpu_memory_active_gb"] as? Double == 5.5)
    #expect(capacity?["gpu_memory_peak_gb"] as? Double == 6.5)
    #expect(capacity?["gpu_memory_cache_gb"] as? Double == 1.5)
    #expect(capacity?["total_memory_gb"] as? Double == 36)
    #expect((reclaimer?["cache_limit_bytes"] as? NSNumber)?.uint64Value == UInt64(8) * 1024 * 1024 * 1024)
    #expect(reclaimer?["sweep_signals"] as? Int == 12)
    #expect(reclaimer?["reclaims"] as? Int == 4)
    #expect((reclaimer?["reclaimed_bytes"] as? NSNumber)?.uint64Value == UInt64(24) * 1024 * 1024 * 1024)
    #expect((reclaimer?["last_reclaimed_bytes"] as? NSNumber)?.uint64Value == UInt64(6) * 1024 * 1024 * 1024)
    #expect(reclaimer?["last_reclaim_duration_ms"] as? Int == 17)
    #expect(slot?["num_running"] as? Int == 1)
    #expect(slot?["num_waiting"] as? Int == 2)
    #expect(slot?["active_tokens"] as? Int == 3000)
    #expect(slot?["max_tokens_potential"] as? Int == 8000)
    #expect(slot?["max_concurrency"] as? Int == 4)
    #expect(slot?["observed_decode_tps"] as? Double == 90)
    #expect(slot?["observed_prefill_tps"] as? Double == 360)
    #expect(slot?["active_token_budget_used"] as? Int == 5000)
    #expect(slot?["active_token_budget_max"] as? Int == 12000)
    #expect(slot?["queued_token_budget"] as? Int == 7000)
    #expect(slot?["kv_bytes_per_token"] as? Int == 262144)
    #expect(slot?["model_load_time_ms"] as? Int == 8200)
}

@Test func heartbeatAPNsTokenRoundTripsAndOmitsWhenAbsent() throws {
    // W5 Fix 2: with a token, the snake_case fields are present and round-trip.
    let withToken = ProviderMessage.heartbeat(ProviderMessage.Heartbeat(
        status: .idle,
        stats: ProviderStats(),
        systemMetrics: SystemMetrics(memoryPressure: 0, cpuUsage: 0, thermalState: .nominal),
        apnsDeviceToken: "cb1ceb489ec9",
        apnsEnvironment: "production"
    ))
    let data = try ProviderProtocolCodec.encodeProviderMessage(withToken)
    let object = try jsonObject(data)
    #expect(object["apns_device_token"] as? String == "cb1ceb489ec9")
    #expect(object["apns_environment"] as? String == "production")
    #expect(try ProviderProtocolCodec.decodeProviderMessage(from: data) == withToken)

    // Without a token (steady state / legacy): both fields omitted — omitempty
    // parity with the Go HeartbeatMessage, or the symmetry tests drift.
    let noToken = ProviderMessage.heartbeat(ProviderMessage.Heartbeat(
        status: .idle,
        stats: ProviderStats(),
        systemMetrics: SystemMetrics(memoryPressure: 0, cpuUsage: 0, thermalState: .nominal)
    ))
    let noTokenJSON = String(
        data: try ProviderProtocolCodec.encodeProviderMessage(noToken),
        encoding: .utf8
    ) ?? ""
    #expect(!noTokenJSON.contains("apns_device_token"))
    #expect(!noTokenJSON.contains("apns_environment"))
}

@Test func prefixCacheProtocolCapabilityEncodesOnBothRegistrationPaths() throws {
    func message(attestation: RawJSON?) -> ProviderMessage {
        .register(ProviderMessage.Register(
            hardware: sampleHardware(),
            models: [sampleModel()],
            backend: "mlx_swift_lm",
            attestation: attestation,
            prefixCacheProtocol: 1))
    }
    for attestation in [nil, RawJSON(rawBytes: Data(#"{"ok":true}"#.utf8))] {
        let data = try ProviderProtocolCodec.encodeProviderMessage(message(attestation: attestation))
        let object = try jsonObject(data)
        #expect(object["prefix_cache_protocol"] as? Int == 1)
        guard case .register(let decoded) = try ProviderProtocolCodec.decodeProviderMessage(from: data)
        else { throw TestFailure.unexpectedMessage }
        #expect(decoded.prefixCacheProtocol == 1)
    }

    let legacy = ProviderMessage.register(ProviderMessage.Register(
        hardware: sampleHardware(), models: [], backend: "mlx_swift_lm"))
    #expect(try jsonObject(ProviderProtocolCodec.encodeProviderMessage(legacy))["prefix_cache_protocol"] == nil)
}

@Test func inferenceRequestFirstContentBudgetIsOptionalOuterAndCompatible() throws {
    let budgeted = CoordinatorMessage.inferenceRequest(.init(
        requestId: "req-budget",
        encryptedBody: EncryptedPayload(ephemeralPublicKey: "a", ciphertext: "b"),
        firstContentBudgetMs: 2_750))
    let data = try ProviderProtocolCodec.encodeCoordinatorMessage(budgeted)
    let object = try jsonObject(data)
    #expect((object["first_content_budget_ms"] as? NSNumber)?.int64Value == 2_750)
    #expect(object["firstContentBudgetMs"] == nil)
    #expect(try ProviderProtocolCodec.decodeCoordinatorMessage(from: data) == budgeted)

    let legacy = #"{"type":"inference_request","request_id":"legacy","body":null}"#
    guard case .inferenceRequest(let legacyRequest) =
        try ProviderProtocolCodec.decodeCoordinatorMessage(from: legacy)
    else { throw TestFailure.unexpectedMessage }
    #expect(legacyRequest.firstContentBudgetMs == nil)

    let future = #"{"type":"inference_request","request_id":"future","body":null,"first_content_budget_ms":900,"future_outer_field":{"enabled":true}}"#
    guard case .inferenceRequest(let futureRequest) =
        try ProviderProtocolCodec.decodeCoordinatorMessage(from: future)
    else { throw TestFailure.unexpectedMessage }
    #expect(futureRequest.firstContentBudgetMs == 900)

    let without = CoordinatorMessage.inferenceRequest(.init(requestId: "req-no-budget"))
    let withoutObject = try jsonObject(
        ProviderProtocolCodec.encodeCoordinatorMessage(without))
    #expect(withoutObject["first_content_budget_ms"] == nil)

    for invalidBudgetMs in [Int64(0), -1] {
        let invalid = CoordinatorMessage.inferenceRequest(.init(
            requestId: "req-invalid-budget",
            firstContentBudgetMs: invalidBudgetMs))
        guard case .inferenceRequest(let sanitized) = invalid
        else { throw TestFailure.unexpectedMessage }
        #expect(sanitized.firstContentBudgetMs == nil)
        let invalidObject = try jsonObject(
            ProviderProtocolCodec.encodeCoordinatorMessage(invalid))
        #expect(invalidObject["first_content_budget_ms"] == nil)
    }
}

@Test func inferenceRequestCacheEnvelopeFieldsRoundTripAndRemainOptional() throws {
    let scoped = CoordinatorMessage.inferenceRequest(.init(
        requestId: "req-cache",
        encryptedBody: EncryptedPayload(ephemeralPublicKey: "a", ciphertext: "b"),
        cacheReceiptNonce: "nonce-1",
        cacheScope: "account-route-key",
        prefixCacheProtocol: 2,
        cacheReceiptBoundaryMode: PrefixCacheV2Capability.checkpointBoundaryMode,
        cacheRepeatedPrefixTokens: 0,
        toolSchemaMetadataProtocol: 1))
    let data = try ProviderProtocolCodec.encodeCoordinatorMessage(scoped)
    let object = try jsonObject(data)
    #expect(object["cache_receipt_nonce"] as? String == "nonce-1")
    #expect(object["cache_scope"] as? String == "account-route-key")
    #expect(object["prefix_cache_protocol"] as? Int == 2)
    #expect(object["cache_receipt_boundary_mode"] as? String == "checkpoint")
    // 0 is a real value (novel fleet-wide) and must survive the round trip;
    // only a missing key means the coordinator predates the field.
    #expect(object["cache_repeated_prefix_tokens"] as? Int == 0)
    #expect(object["tool_schema_metadata_protocol"] as? Int == 1)
    #expect(try ProviderProtocolCodec.decodeCoordinatorMessage(from: data) == scoped)

    let repeated = #"{"type":"inference_request","request_id":"r","body":null,"cache_scope":"s","cache_repeated_prefix_tokens":2048,"future_outer_field":1}"#
    guard case .inferenceRequest(let repeatedRequest) = try ProviderProtocolCodec.decodeCoordinatorMessage(
        from: Data(repeated.utf8))
    else { throw TestFailure.unexpectedMessage }
    #expect(repeatedRequest.cacheRepeatedPrefixTokens == 2048)
    #expect(CoordinatorMessage.InferenceRequest(requestId: "neg", cacheRepeatedPrefixTokens: -3)
        .cacheRepeatedPrefixTokens == 0)

    // A first-sight admission is a positive count; anything else means none.
    let firstSight = #"{"type":"inference_request","request_id":"r","body":null,"cache_scope":"s","cache_repeated_prefix_tokens":0,"cache_first_sight_tokens":1537}"#
    guard case .inferenceRequest(let firstSightRequest) = try ProviderProtocolCodec.decodeCoordinatorMessage(
        from: Data(firstSight.utf8))
    else { throw TestFailure.unexpectedMessage }
    #expect(firstSightRequest.cacheFirstSightTokens == 1537)
    #expect(try jsonObject(ProviderProtocolCodec.encodeCoordinatorMessage(.inferenceRequest(firstSightRequest)))[
        "cache_first_sight_tokens"] as? Int == 1537)
    for invalid in [0, -4] {
        #expect(CoordinatorMessage.InferenceRequest(requestId: "x", cacheFirstSightTokens: invalid)
            .cacheFirstSightTokens == nil)
    }
    #expect(object["cache_first_sight_tokens"] == nil)

    let legacy = #"{"type":"inference_request","request_id":"r","body":null}"#
    guard case .inferenceRequest(let decoded) = try ProviderProtocolCodec.decodeCoordinatorMessage(
        from: Data(legacy.utf8))
    else { throw TestFailure.unexpectedMessage }
    #expect(decoded.cacheReceiptNonce == nil)
    #expect(decoded.cacheScope == nil)
    #expect(decoded.prefixCacheProtocol == nil)
    #expect(decoded.cacheReceiptBoundaryMode == nil)
    #expect(decoded.cacheRepeatedPrefixTokens == nil)
    #expect(decoded.cacheFirstSightTokens == nil)
    #expect(decoded.toolSchemaMetadataProtocol == nil)
}

@Test func donationOutcomeVocabularyIncludesSkippedNovel() {
    // Mirrors coordinator/registry/cache_eligibility.go (23 known buckets).
    #expect(PrefixCacheDonationOutcome.allCases.count == 23)
    #expect(PrefixCacheDonationOutcome.skippedNovel.rawValue == "skipped_novel")
    #expect(PrefixCacheDonationOutcome(rawValue: "skipped_novel") == .skippedNovel)
}

@Test func checkpointCapabilityModeIsOptionalAndRoundTrips() throws {
    let capability = PrefixCacheV2Capability(
        modelId: "model", modelAggregateHash: String(repeating: "a", count: 64),
        promptContractId: String(repeating: "b", count: 64), blockHashVersion: "dbk3",
        blockSize: 256, cacheEpoch: "11111111-1111-1111-1111-111111111111",
        enabled: true, ready: true,
        readyBoundaryMode: PrefixCacheV2Capability.checkpointBoundaryMode)
    let encoded = try JSONEncoder().encode(capability)
    #expect(try JSONDecoder().decode(PrefixCacheV2Capability.self, from: encoded) == capability)
    var object = try jsonObject(encoded)
    #expect(object.removeValue(forKey: "ready_boundary_mode") as? String == "checkpoint")
    let legacyData = try JSONSerialization.data(withJSONObject: object)
    let legacy = try JSONDecoder().decode(PrefixCacheV2Capability.self, from: legacyData)
    #expect(legacy.readyBoundaryMode == nil)
    #expect(legacy.modelAggregateHash == capability.modelAggregateHash)
    #expect(try jsonObject(JSONEncoder().encode(legacy))["ready_boundary_mode"] == nil)
}

@Test func prefixCacheReceiptMessagesMatchWireContract() throws {
    let lookup = ProviderMessage.prefixCacheLookup(.init(
        requestId: "req-1",
        cacheReceiptNonce: "nonce-1",
        outcome: .hit,
        tier: .ssd,
        cachedTokens: 4096,
        prefillTokensSaved: 2560,
        stageMs: 12.5))
    let ready = ProviderMessage.prefixCacheReady(.init(
        requestId: "req-1",
        cacheReceiptNonce: "nonce-1",
        readyTokens: 8192,
        requiredRecomputeTokens: 1536,
        expectedPrefillTokensSaved: 6656,
        tier: .ssd,
        stageMs: 18.75))
    for message in [lookup, ready] {
        let data = try ProviderProtocolCodec.encodeProviderMessage(message)
        #expect(try ProviderProtocolCodec.decodeProviderMessage(from: data) == message)
    }
    let lookupObject = try jsonObject(ProviderProtocolCodec.encodeProviderMessage(lookup))
    #expect(lookupObject["type"] as? String == "prefix_cache_lookup")
    #expect(lookupObject["cache_receipt_nonce"] as? String == "nonce-1")
    #expect(lookupObject["outcome"] as? String == "hit")
    #expect(lookupObject["cached_tokens"] as? Int == 4096)
    #expect(lookupObject["prefill_tokens_saved"] as? Int == 2560)
    let readyObject = try jsonObject(ProviderProtocolCodec.encodeProviderMessage(ready))
    #expect(readyObject["type"] as? String == "prefix_cache_ready")
    #expect(readyObject["ready_tokens"] as? Int == 8192)
    #expect(readyObject["required_recompute_tokens"] as? Int == 1536)
    #expect(readyObject["stage_ms"] as? Double == 18.75)

    let legacyReadyJSON = #"{"type":"prefix_cache_ready","request_id":"r","cache_receipt_nonce":"n","ready_tokens":8,"required_recompute_tokens":0,"expected_prefill_tokens_saved":8,"tier":"ssd"}"#
    guard case .prefixCacheReady(let legacyReady) = try ProviderProtocolCodec.decodeProviderMessage(
        from: Data(legacyReadyJSON.utf8))
    else { throw TestFailure.unexpectedMessage }
    #expect(legacyReady.stageMs == nil)
}

@Test func usageInfoCacheFieldsAreOptionalAndBackwardCompatible() throws {
    let legacy = UsageInfo(promptTokens: 10, completionTokens: 2)
    let legacyObject = try jsonObject(JSONEncoder().encode(legacy))
    #expect(legacyObject["cache_outcome"] == nil)
    #expect(legacyObject["cache_tier"] == nil)
    #expect(legacyObject["cached_tokens"] == nil)
    #expect(legacyObject["prefill_tokens_saved"] == nil)
    #expect(legacyObject["cache_stage_ms"] == nil)

    let detailed = UsageInfo(
        promptTokens: 5000,
        completionTokens: 20,
        cacheOutcome: .missCorrupt,
        cacheTier: .ssd,
        cachedTokens: 0,
        prefillTokensSaved: 0,
        cacheStageMs: 4.25)
    let encoded = try JSONEncoder().encode(detailed)
    let object = try jsonObject(encoded)
    #expect(object["cache_outcome"] as? String == "miss_corrupt")
    #expect(object["cache_tier"] as? String == "ssd")
    #expect(object["cached_tokens"] as? Int == 0)
    #expect(object["cache_stage_ms"] as? Double == 4.25)
    #expect(try JSONDecoder().decode(UsageInfo.self, from: encoded) == detailed)
}

// MARK: - Profiler (slice 2): `profile` object + heartbeat `telemetry`

/// Every `InferenceProfile` field set to the top of the coordinator's
/// accepted range (`_us` ≤ 3.6e9, `_ns` ≤ 3.6e12, counts ≤ 1e9, bytes ≤ 2^48)
/// so the size-cap tests exercise the widest encoding, not a toy one.
func fullInferenceProfile() -> InferenceProfile {
    let maxUs: Int64 = 3_600_000_000
    let maxNs: Int64 = 3_600_000_000_000
    let maxCount: Int64 = 1_000_000_000
    let maxBytes: Int64 = 1 << 48
    var p = InferenceProfile(schema: 1, wallMs: 1_788_307_200_123)
    p.dequeuedUs = maxUs
    p.decryptedUs = maxUs
    p.parsedUs = maxUs
    p.admissionUs = maxUs
    p.acceptedSentUs = maxUs
    p.loadWaitStartUs = maxUs
    p.loadWaitEndUs = maxUs
    p.taskSpawnedUs = maxUs
    p.promptPrepStartUs = maxUs
    p.promptPrepEndUs = maxUs
    p.engineSubmitUs = maxUs
    p.engineAdmittedUs = maxUs
    p.firstDeltaUs = maxUs
    p.firstFrameUs = maxUs
    p.lastDeltaUs = maxUs
    p.terminalBuiltUs = maxUs
    p.terminalSentUs = maxUs
    p.cancelReceivedUs = maxUs
    p.cancelAbortedUs = maxUs
    p.totalUs = maxUs
    p.toolConstraintUs = maxUs
    p.visionPrepUs = maxUs
    p.visionFeatureCacheHits = 1024
    p.visionEncoderImages = 1024
    p.ssdStageUs = maxUs
    p.kvReserveUs = maxUs
    p.flushUs = maxUs
    p.seSignUs = maxUs
    p.sleptUs = maxUs
    p.promptTokens = maxCount
    p.framesEmitted = maxCount
    p.bytesEmitted = maxBytes
    p.usageRecovered = true
    p.loadCold = true
    p.loadParked = true
    p.runningAtAdmit = maxCount
    p.waitingAtAdmit = maxCount
    p.queuedPrefillTokensAtAdmit = maxCount
    p.kvBytesInUseAtAdmit = maxBytes
    p.kvBytesCapacity = maxBytes
    p.stepsAtSubmit = maxCount
    p.stepsAtFinish = maxCount
    p.projectedPrefillTokens = maxCount
    p.projectedDecodeTokens = maxCount
    p.projectedServiceUs = maxUs
    p.budgetRemainingAtAdmitUs = maxUs
    p.mtpActive = true
    p.partialPrefillCap = maxCount
    p.mlxActiveBytesAtFinish = maxBytes
    p.mlxPeakBytes = maxBytes
    p.lowPowerMode = true
    p.answerPrefillApplied = true
    p.tokensAfterCancel = maxCount
    p.toolCalls = maxCount
    p.toolCallsBreakingDeclaration = maxCount
    p.deadlineMode = .projected
    p.thermalState = .critical
    p.cancelStage = .postTerminal
    var e = EngineProfile()
    e.admittedNs = maxNs
    e.kvAllocatedNs = maxNs
    e.prefillFirstLaunchNs = maxNs
    e.promptComputedNs = maxNs
    e.firstTokenNs = maxNs
    e.finishedNs = maxNs
    e.readmissions = maxCount
    e.preemptions = maxCount
    e.capacityRequeues = maxCount
    e.prefillChunks = maxCount
    e.packedPrefillChunks = maxCount
    e.visionChunks = maxCount
    e.soloStripeChunks = maxCount
    e.prefillChunkTokensMax = maxCount
    e.decodeSteps = maxCount
    e.chainedDecodeSteps = maxCount
    e.batchRowsSum = maxCount
    e.batchRowsMin = maxCount
    e.batchRowsMax = maxCount
    e.stepLatencyNsSum = maxNs
    e.stepLatencyNsMax = maxNs
    e.mtpRounds = maxCount
    e.mtpProposed = maxCount
    e.mtpAccepted = maxCount
    e.pausedNs = maxNs
    e.pauseCount = maxCount
    e.detokDelayFirstNs = maxNs
    e.prefixLookupNs = maxNs
    e.prefixAdoptionNs = maxNs
    e.finishReason = .stopSequence
    e.mtpIneligible = allMTPGatesFailed()
    p.engine = e
    var d = DeadlineDecisionProfile()
    d.verdict = .expiredBeforeSubmit
    d.continuation = .cancelled
    d.projection = .notAttempted
    d.projectionReason = .unsupportedScheduler
    d.unboundedReason = .invalidProjectionTransition
    d.observedUs = maxUs
    d.remainingUs = maxUs
    d.submitRemainingUs = maxUs
    d.projectedServiceUs = maxUs
    d.projectedPrefillTokens = maxCount
    d.projectedDecodeTokens = maxCount
    d.prefillTps = 999_999_999.1234567
    d.decodeTps = 999_999_999.1234567
    p.deadlineDecision = d
    return p
}

private func fullSlotTelemetry() -> SlotTelemetry {
    SlotTelemetry(
        queuedPrefillTokens: 1_000_000_000,
        partialPrefillRows: 1_000_000_000,
        prefillTokensTotal: 1_000_000_000_000,
        isolatedPrefillTps: 19_999.987654321,
        ewmaInitialized: true,
        pumpTasks: 1_000_000_000,
        mtpRoundsTotal: 1_000_000_000_000,
        mtpProposedTotal: 1_000_000_000_000,
        mtpAcceptedTotal: 1_000_000_000_000,
        kvBytesInUse: 1 << 48,
        kvBytesCapacity: 1 << 48,
        evalInFlightMs: 3_600_000,
        stepWallNsTotal: 1_000_000_000_000,
        decodeRowsTotal: 1_000_000_000_000)
}

private func fullCapacityTelemetry() -> CapacityTelemetry {
    CapacityTelemetry(
        lowPowerMode: true,
        memoryPressureLevel: .critical,
        mlxNumResources: 1_000_000_000,
        inAdmission: 1_000_000_000,
        inflightTasks: 1_000_000_000)
}

/// The fixed `engine.mtp_ineligible` keys (shared with the coordinator).
private let mtpIneligibleKeys: Set<String> = [
    "media", "reasoning_budget", "grammar", "sampling", "logprobs", "logit_bias",
    "repetition_penalty", "penalties", "stop_strings", "multimodal_history",
]

private func allMTPGatesFailed() -> EngineMTPIneligibility {
    var gates = EngineMTPIneligibility()
    gates.media = true
    gates.reasoningBudget = true
    gates.grammar = true
    gates.sampling = true
    gates.logprobs = true
    gates.logitBias = true
    gates.repetitionPenalty = true
    gates.penalties = true
    gates.stopStrings = true
    gates.multimodalHistory = true
    return gates
}

/// Exact key set of `object`, recursing into nested objects as "a.b" paths.
private func keyPaths(_ object: [String: Any], prefix: String = "") -> Set<String> {
    var keys: Set<String> = []
    for (key, value) in object {
        let path = prefix.isEmpty ? key : "\(prefix).\(key)"
        keys.insert(path)
        if let nested = value as? [String: Any] {
            keys.formUnion(keyPaths(nested, prefix: path))
        }
    }
    return keys
}

@Test func profilerInferenceCompleteEncodesProfileOnlyWhenPresent() throws {
    let profile = fullInferenceProfile()
    let with = ProviderMessage.inferenceComplete(ProviderMessage.InferenceComplete(
        requestId: "req-profile",
        usage: UsageInfo(promptTokens: 12, completionTokens: 34),
        profile: profile))
    let withData = try ProviderProtocolCodec.encodeProviderMessage(with)
    let withObject = try jsonObject(withData)
    let profileObject = try #require(withObject["profile"] as? [String: Any])
    #expect(profileObject["schema"] as? Int == 1)
    #expect(profileObject["engine_submit_us"] as? Int64 == 3_600_000_000)
    #expect(profileObject["mlx_peak_bytes"] as? Int64 == 1 << 48)
    #expect(profileObject["deadline_mode"] as? String == "projected")
    #expect(profileObject["cancel_stage"] as? String == "post_terminal")
    // The clear profile names a stop string's finish as `stop`.
    #expect((profileObject["engine"] as? [String: Any])?["finish_reason"] as? String == "stop")
    var clearProfile = profile
    clearProfile.engine?.finishReason = .stop
    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: withData)
    #expect(decoded == ProviderMessage.inferenceComplete(ProviderMessage.InferenceComplete(
        requestId: "req-profile",
        usage: UsageInfo(promptTokens: 12, completionTokens: 34),
        profile: clearProfile)))
    guard case .inferenceComplete(let c) = decoded else { throw TestFailure.unexpectedMessage }
    #expect(c.profile == clearProfile)

    // Absent → key omitted (mirrors Go `omitempty`), round-trips to nil, and
    // the legacy wire shape is untouched.
    let without = ProviderMessage.inferenceComplete(ProviderMessage.InferenceComplete(
        requestId: "req-profile",
        usage: UsageInfo(promptTokens: 12, completionTokens: 34)))
    let withoutData = try ProviderProtocolCodec.encodeProviderMessage(without)
    #expect(try jsonObject(withoutData)["profile"] == nil)
    #expect(try ProviderProtocolCodec.decodeProviderMessage(from: withoutData) == without)

    // A sparse profile (early reject) encodes only what was stamped.
    let sparse = InferenceProfile(schema: 1, wallMs: 5)
    let sparseData = try ProviderProtocolCodec.encodeProviderMessage(
        .inferenceComplete(ProviderMessage.InferenceComplete(
            requestId: "req-sparse",
            usage: UsageInfo(promptTokens: 1, completionTokens: 1),
            profile: sparse)))
    let sparseObject = try #require(try jsonObject(sparseData)["profile"] as? [String: Any])
    #expect(Set(sparseObject.keys) == ["schema", "wall_ms"])
}

@Test func inferenceCompleteEncodesSealedUsageBesideThePlaintextUsage() throws {
    let usage = UsageInfo(promptTokens: 12, completionTokens: 34)
    let sealed = EncryptedPayload(ephemeralPublicKey: "cHJvdmlkZXI=", ciphertext: "c2VhbGVk")
    let with = ProviderMessage.inferenceComplete(ProviderMessage.InferenceComplete(
        requestId: "req-sealed", usage: usage, encryptedUsage: sealed))
    let withData = try ProviderProtocolCodec.encodeProviderMessage(with)
    let withObject = try jsonObject(withData)
    #expect(withObject["usage"] as? [String: Int] == ["prompt_tokens": 12, "completion_tokens": 34])
    let sealedObject = try #require(withObject["encrypted_usage"] as? [String: String])
    #expect(sealedObject == ["ephemeral_public_key": "cHJvdmlkZXI=", "ciphertext": "c2VhbGVk"])
    #expect(try ProviderProtocolCodec.decodeProviderMessage(from: withData) == with)

    // Absent: the key is omitted, so the frame is the one older providers send.
    let without = ProviderMessage.inferenceComplete(ProviderMessage.InferenceComplete(
        requestId: "req-sealed", usage: usage))
    let withoutData = try ProviderProtocolCodec.encodeProviderMessage(without)
    #expect(try jsonObject(withoutData)["encrypted_usage"] == nil)
    #expect(try ProviderProtocolCodec.decodeProviderMessage(from: withoutData) == without)
}

@Test func inferenceCompleteDecodesButNeverEncodesClearTerminalFields() throws {
    // An older provider's clear copies decode; re-encoding never writes them,
    // because they travel only inside `encrypted_usage`.
    let json = #"{"type":"inference_complete","request_id":"r","usage":{"prompt_tokens":1,"completion_tokens":1},"stop_sequence":"<END>","se_signature":"c2ln","response_hash":"aGFzaA=="}"#
    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: json)
    guard case .inferenceComplete(let c) = decoded else { throw TestFailure.unexpectedMessage }
    #expect(c.stopSequence == "<END>")
    #expect(c.seSignature == "c2ln")
    #expect(c.responseHash == "aGFzaA==")
    let reencoded = try jsonObject(try ProviderProtocolCodec.encodeProviderMessage(decoded))
    #expect(Set(reencoded.keys) == ["type", "request_id", "usage"])
}

@Test func profilerInferenceErrorEncodesProfileOnlyWhenPresent() throws {
    var profile = InferenceProfile(schema: 1, wallMs: 1_788_307_200_123)
    profile.dequeuedUs = 95
    profile.admissionUs = 1_200
    profile.terminalBuiltUs = 30_000_100
    profile.totalUs = 30_000_500
    // `CancelStage.none` spelled out: a bare `.none` on an Optional resolves
    // to `Optional.none` and silently drops the field.
    profile.cancelStage = CancelStage.none
    profile.deadlineMode = .legacy
    let with = ProviderMessage.inferenceError(ProviderMessage.InferenceError(
        requestId: "req-error",
        failure: InferenceFailure(
            code: .capacity, statusCode: 503, errorReason: .capacityTimeout,
            terminalCause: .admissionTimeout),
        profile: profile))
    let withData = try ProviderProtocolCodec.encodeProviderMessage(with)
    let withObject = try jsonObject(withData)
    let profileObject = try #require(withObject["profile"] as? [String: Any])
    #expect(
        Set(profileObject.keys) == [
            "schema", "wall_ms", "dequeued_us", "admission_us", "terminal_built_us",
            "total_us", "cancel_stage", "deadline_mode",
        ])
    #expect(profileObject["cancel_stage"] as? String == "none")
    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: withData)
    #expect(decoded == with)
    guard case .inferenceError(let e) = decoded else { throw TestFailure.unexpectedMessage }
    #expect(e.profile == profile)
    #expect(e.terminalCause == .admissionTimeout)

    let without = ProviderMessage.inferenceError(ProviderMessage.InferenceError(
        requestId: "req-error",
        failure: InferenceFailure(code: .modelUnavailable, statusCode: 503)))
    let withoutData = try ProviderProtocolCodec.encodeProviderMessage(without)
    #expect(try jsonObject(withoutData)["profile"] == nil)
    // Byte-identical legacy shape (same assertion as the typed-terminal test).
    #expect(
        String(data: withoutData, encoding: .utf8)
            == #"{"error":"Requested model is unavailable.","failure_code":"model_unavailable","request_id":"req-error","status_code":503,"type":"inference_error"}"#)
    #expect(try ProviderProtocolCodec.decodeProviderMessage(from: withoutData) == without)
}

@Test func profilerEnumsFoldUnknownWireValuesToOther() throws {
    // A newer provider's enum value must never fail the whole message decode:
    // it folds to `other` (the coordinator does the same and flags it).
    let json = #"{"type":"inference_complete","request_id":"r","usage":{"prompt_tokens":1,"completion_tokens":1},"profile":{"schema":1,"deadline_mode":"quantum","thermal_state":"melting","cancel_stage":"somewhere","engine":{"finish_reason":"teleported"}}}"#
    let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: json)
    guard case .inferenceComplete(let c) = decoded else { throw TestFailure.unexpectedMessage }
    let profile = try #require(c.profile)
    #expect(profile.deadlineMode == .other)
    #expect(profile.thermalState == .other)
    #expect(profile.cancelStage == .other)
    #expect(profile.engine?.finishReason == .other)
    // Unknown KEYS are ignored (new provider + old coordinator symmetry).
    let extra = #"{"type":"inference_complete","request_id":"r","usage":{"prompt_tokens":1,"completion_tokens":1},"profile":{"schema":1,"from_the_future_us":7}}"#
    guard case .inferenceComplete(let c2) = try ProviderProtocolCodec.decodeProviderMessage(from: extra)
    else { throw TestFailure.unexpectedMessage }
    #expect(c2.profile?.schema == 1)
    // Every closed enum encodes its exact raw value.
    #expect(DeadlineMode.allCases.map(\.rawValue) == ["none", "projected", "legacy", "other"])
    #expect(
        ProfileThermalState.allCases.map(\.rawValue)
            == ["nominal", "fair", "serious", "critical", "other"])
    #expect(
        CancelStage.allCases.map(\.rawValue)
            == ["none", "pre_accept", "pre_engine", "prefill", "decode", "post_terminal", "other"])
    #expect(
        EngineFinishReason.allCases.map(\.rawValue)
            == ["stop", "length", "stop_sequence", "cancelled", "error", "other"])
    // The clear profile names a stop string's finish only as `stop`; every
    // other reason, `other` included, keeps its own value.
    #expect(
        EngineFinishReason.allCases.map(\.clearWireValue.rawValue)
            == ["stop", "length", "stop", "cancelled", "error", "other"])
    #expect(
        MemoryPressureLevelWire.allCases.map(\.rawValue)
            == ["normal", "warning", "critical", "other"])
}

@Test func profilerFullProfileEncodesWithin4096Bytes() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(fullInferenceProfile())
    #expect(data.count <= 4096, "full profile encoded to \(data.count) bytes")
}

@Test func worstCaseCompletionFrameStaysUnder64KiB() throws {
    // The completion always carries the sealed usage, and with it the matched
    // stop string, bounded in UTF-8 bytes on that sealed copy
    // (`SealedTerminalFields.maxStopSequenceBytes`), not on requests. The
    // worst case seals the longest stop string kept, of a character JSON
    // escapes to six bytes (`\u0001`), beside a usage with every field at its
    // longest encoding, a 64-hex response hash, a 72-byte DER signature (the
    // longest P-256 one) and the full profile.
    let stop = String(repeating: "\u{01}", count: 4096)
    let usage = UsageInfo(
        promptTokens: .max, completionTokens: .max, reasoningTokens: .max, cacheOutcome: .skippedCapacity,
        cacheTier: .memory, cachedTokens: .max, prefillTokensSaved: .max,
        cacheStageMs: -Double.greatestFiniteMagnitude)
    let terminal = SealedTerminalFields(
        finishReason: .stop, stopSequence: stop, responseHash: String(repeating: "f", count: 64),
        seSignature: Data(repeating: 0xff, count: 72).base64EncodedString())
    #expect(terminal.stopSequence == stop)
    let provider = NodeKeyPair.generate()
    let consumer = NodeKeyPair.generate()
    let sealer = ResponseFrameSealer(
        keyPair: provider, sharedKey: try provider.precomputeSharedKey(recipientPublicKey: consumer.publicKeyBytes))
    let frame = try ProviderProtocolCodec.encodeProviderMessage(
        .inferenceComplete(ProviderMessage.InferenceComplete(
            requestId: "0f3c2b8e-6b1a-4c8f-9d2e-7a5b3c1d9e0f",
            usage: usage,
            encryptedUsage: try sealer.sealUsage(usage, terminal: terminal),
            profile: fullInferenceProfile())))
    #expect(frame.count < 64 << 10, "worst-case completion encoded to \(frame.count) bytes")
}

@Test func profilerBackendSlotCapacityRoundTripsTelemetry() throws {
    let telemetry = fullSlotTelemetry()
    let slot = BackendSlotCapacity(
        model: "mlx-community/Qwen2.5-7B-4bit", state: "running",
        numRunning: 2, numWaiting: 1, activeTokens: 2_310, maxTokensPotential: 6_144,
        maxConcurrency: 4, kvBackend: "contiguous", evalInFlightMs: 12,
        telemetry: telemetry)
    let data = try JSONEncoder().encode(slot)
    let object = try jsonObject(data)
    let telemetryObject = try #require(object["telemetry"] as? [String: Any])
    #expect(
        Set(telemetryObject.keys) == [
            "queued_prefill_tokens", "partial_prefill_rows", "prefill_tokens_total",
            "isolated_prefill_tps", "ewma_initialized", "pump_tasks", "mtp_rounds_total",
            "mtp_proposed_total", "mtp_accepted_total", "kv_bytes_in_use", "kv_bytes_capacity",
            "eval_in_flight_ms", "step_wall_ns_total", "decode_rows_total",
        ])
    #expect(object["eval_in_flight_ms"] as? Int == 12)
    let decoded = try JSONDecoder().decode(BackendSlotCapacity.self, from: data)
    #expect(decoded == slot)
    #expect(decoded.telemetry == telemetry)

    // Absent → omitted and decodes to nil (legacy provider), never to an
    // empty object (which would forge the "new provider" sentinel).
    let legacy = BackendSlotCapacity(
        model: "m", state: "idle", numRunning: 0, numWaiting: 0, activeTokens: 0,
        maxTokensPotential: 0)
    let legacyData = try JSONEncoder().encode(legacy)
    #expect(try jsonObject(legacyData)["telemetry"] == nil)
    #expect(try JSONDecoder().decode(BackendSlotCapacity.self, from: legacyData).telemetry == nil)
    let raw = #"{"model":"m","state":"idle","num_running":0,"num_waiting":0,"active_tokens":0,"max_tokens_potential":0}"#
    #expect(try JSONDecoder().decode(BackendSlotCapacity.self, from: Data(raw.utf8)).telemetry == nil)

    // A present-but-sparse object survives as present with nil numerics.
    let sparse = #"{"model":"m","state":"idle","num_running":0,"num_waiting":0,"active_tokens":0,"max_tokens_potential":0,"telemetry":{"pump_tasks":0}}"#
    let sparseDecoded = try JSONDecoder().decode(BackendSlotCapacity.self, from: Data(sparse.utf8))
    #expect(sparseDecoded.telemetry == SlotTelemetry(pumpTasks: 0))
}

@Test func profilerBackendCapacityRoundTripsTelemetry() throws {
    let telemetry = fullCapacityTelemetry()
    let capacity = BackendCapacity(
        slots: [], gpuMemoryActiveGb: 1, gpuMemoryPeakGb: 2, gpuMemoryCacheGb: 0.5,
        totalMemoryGb: 64, freeForLoadGb: 10,
        loadUsableGb: 14.3, loadHeadroomGb: 6.5,
        loadTransitionActive: true, telemetry: telemetry)
    let data = try JSONEncoder().encode(capacity)
    let object = try jsonObject(data)
    let telemetryObject = try #require(object["telemetry"] as? [String: Any])
    #expect(
        Set(telemetryObject.keys) == [
            "low_power_mode", "memory_pressure_level", "mlx_num_resources", "in_admission",
            "inflight_tasks",
        ])
    #expect(telemetryObject["memory_pressure_level"] as? String == "critical")
    #expect(object["load_usable_gb"] as? Double == 14.3)
    #expect(object["load_headroom_gb"] as? Double == 6.5)
    #expect(object["load_transition_active"] as? Bool == true)
    let decoded = try JSONDecoder().decode(BackendCapacity.self, from: data)
    #expect(decoded == capacity)

    let legacy = BackendCapacity(
        slots: [], gpuMemoryActiveGb: 1, gpuMemoryPeakGb: 2, gpuMemoryCacheGb: 0.5,
        totalMemoryGb: 64)
    let legacyData = try JSONEncoder().encode(legacy)
    #expect(try jsonObject(legacyData)["telemetry"] == nil)
    #expect(try jsonObject(legacyData)["load_usable_gb"] == nil)
    #expect(try jsonObject(legacyData)["load_headroom_gb"] == nil)
    #expect(try jsonObject(legacyData)["load_transition_active"] == nil)
    #expect(try JSONDecoder().decode(BackendCapacity.self, from: legacyData).telemetry == nil)
    #expect(try JSONDecoder().decode(BackendCapacity.self, from: legacyData).loadUsableGb == nil)
    let unknownLevel = #"{"slots":[],"gpu_memory_active_gb":1,"gpu_memory_peak_gb":2,"gpu_memory_cache_gb":0.5,"total_memory_gb":64,"telemetry":{"memory_pressure_level":"apocalyptic"}}"#
    #expect(
        try JSONDecoder().decode(BackendCapacity.self, from: Data(unknownLevel.utf8))
            .telemetry?.memoryPressureLevel == .other)
}

@Test func profilerProviderStatsEncodeCancelCountersOnlyWhenNonZero() throws {
    let stats = ProviderStats(
        requestsServed: 1, tokensGenerated: 2,
        cancelStagePreAcceptTotal: 3, cancelStagePreEngineTotal: 9, cancelStagePrefillTotal: 7,
        cancelStageDecodeTotal: 20, cancelStagePostTerminalTotal: 2,
        tokensAfterCancelTotal: 58, cancelAbortNsSum: 1_284_000_000)
    let data = try JSONEncoder().encode(stats)
    let object = try jsonObject(data)
    #expect(object["cancel_stage_pre_accept_total"] as? Int == 3)
    #expect(object["cancel_stage_pre_engine_total"] as? Int == 9)
    #expect(object["cancel_stage_prefill_total"] as? Int == 7)
    #expect(object["cancel_stage_decode_total"] as? Int == 20)
    #expect(object["cancel_stage_post_terminal_total"] as? Int == 2)
    #expect(object["tokens_after_cancel_total"] as? Int == 58)
    #expect(object["cancel_abort_ns_sum"] as? Int == 1_284_000_000)
    #expect(try JSONDecoder().decode(ProviderStats.self, from: data) == stats)

    let zero = try jsonObject(JSONEncoder().encode(ProviderStats(requestsServed: 1, tokensGenerated: 2)))
    #expect(zero["cancel_stage_pre_accept_total"] == nil)
    #expect(zero["cancel_stage_pre_engine_total"] == nil)
    #expect(zero["cancel_stage_prefill_total"] == nil)
    #expect(zero["cancel_stage_decode_total"] == nil)
    #expect(zero["cancel_stage_post_terminal_total"] == nil)
    #expect(zero["tokens_after_cancel_total"] == nil)
    #expect(zero["cancel_abort_ns_sum"] == nil)

    // The atomic producer maps every stage onto its counter; `none`/`other`
    // are not counted.
    let atomic = AtomicProviderStats()
    for stage in CancelStage.allCases { atomic.incrementCancelStage(stage) }
    atomic.addTokensAfterCancel(5)
    atomic.addCancelAbortNs(7)
    let snapshot = atomic.snapshot()
    #expect(snapshot.cancelStagePreAcceptTotal == 1)
    #expect(snapshot.cancelStagePreEngineTotal == 1)
    #expect(snapshot.cancelStagePrefillTotal == 1)
    #expect(snapshot.cancelStageDecodeTotal == 1)
    #expect(snapshot.cancelStagePostTerminalTotal == 1)
    #expect(snapshot.tokensAfterCancelTotal == 5)
    #expect(snapshot.cancelAbortNsSum == 7)
}

@Test func profilerHeartbeatWithTwoSlotsAndTelemetryEncodesWithin8192Bytes() throws {
    func slot(_ model: String) -> BackendSlotCapacity {
        BackendSlotCapacity(
            model: model, state: "running", numRunning: 4, numWaiting: 64,
            activeTokens: 1_000_000_000, maxTokensPotential: 1_000_000_000,
            maxConcurrency: 4, observedDecodeTps: 123.456789, observedPrefillTps: 19_999.123456,
            activeTokenBudgetUsed: 1_000_000_000, activeTokenBudgetMax: 1_000_000_000,
            queuedTokenBudget: 0, kvBytesPerToken: 1_000_000, modelLoadTimeMs: 3_600_000,
            kvBackend: "contiguous",
            kvBackendFallbackReason: String(repeating: "k", count: EngineV2Bridge.maxHeartbeatFallbackReasonLength),
            stepsExecuted: 1_000_000_000_000, admits: 1_000_000_000, firstTokensEmitted: 1_000_000_000,
            secondsSinceLastStep: 3_600.123456, secondsSinceLastFirstToken: 3_600.123456,
            wedgeSuspected: true, evalInFlightMs: 3_600_000, idleClearInFlightMs: 3_600_000,
            telemetry: fullSlotTelemetry())
    }
    let heartbeat = ProviderMessage.heartbeat(ProviderMessage.Heartbeat(
        status: .serving,
        activeModel: "mlx-community/gemma-4-26b-it-qat-4bit-with-a-long-name",
        warmModels: [
            "mlx-community/gemma-4-26b-it-qat-4bit-with-a-long-name",
            "mlx-community/Qwen3.6-35B-A3B-Instruct-4bit-with-a-long-name",
        ],
        stats: ProviderStats(
            requestsServed: 1_000_000_000_000, tokensGenerated: 1_000_000_000_000,
            cancellationsReceived: 1_000_000_000, cancellationsBeforeOutput: 1_000_000_000,
            cancellationsPartialComplete: 1_000_000_000, generationErrorsAfterOutput: 1_000_000_000,
            chunkEncryptionErrors: 1_000_000_000, streamClosedWithoutTerminal: 1_000_000_000,
            cancelDuringModelLoad: 1_000_000_000, usageGaps: 1_000_000_000,
            cancelStagePreAcceptTotal: 1_000_000_000, cancelStagePreEngineTotal: 1_000_000_000,
            cancelStagePrefillTotal: 1_000_000_000, cancelStageDecodeTotal: 1_000_000_000,
            cancelStagePostTerminalTotal: 1_000_000_000, tokensAfterCancelTotal: 1_000_000_000_000,
            cancelAbortNsSum: 1_000_000_000_000_000),
        systemMetrics: SystemMetrics(memoryPressure: 0.123456, cpuUsage: 0.987654, thermalState: .critical),
        backendCapacity: BackendCapacity(
            slots: [
                slot("mlx-community/gemma-4-26b-it-qat-4bit-with-a-long-name"),
                slot("mlx-community/Qwen3.6-35B-A3B-Instruct-4bit-with-a-long-name"),
            ],
            gpuMemoryActiveGb: 123.456789, gpuMemoryPeakGb: 123.456789, gpuMemoryCacheGb: 12.3456789,
            totalMemoryGb: 512, freeForLoadGb: 123.456789,
            mlxCacheReclaimer: MLXCacheReclaimerTelemetry(
                cacheLimitBytes: 1 << 48, sweepSignals: 1_000_000_000, reclaims: 1_000_000_000,
                reclaimedBytes: 1 << 48, lastReclaimedBytes: 1 << 48, lastReclaimDurationMs: 3_600_000),
            telemetry: fullCapacityTelemetry()),
        prefixCacheProtocol: 2))
    let data = try ProviderProtocolCodec.encodeProviderMessage(heartbeat)
    #expect(data.count <= 8192, "heartbeat encoded to \(data.count) bytes")
    #expect(try ProviderProtocolCodec.decodeProviderMessage(from: data) == heartbeat)
}

@Test func profilerWireObjectsHaveNoStringStoredProperties() throws {
    // Closed by construction: the profile and telemetry objects must never
    // carry free-form text (mirrors the coordinator's reflective P2 test).
    func assertNoStrings(_ subject: Any, label: String) {
        for child in Mirror(reflecting: subject).children {
            let typeName = String(describing: type(of: child.value))
            #expect(!(child.value is String), "\(label).\(child.label ?? "?") is a String")
            #expect(
                !typeName.contains("String"),
                "\(label).\(child.label ?? "?") has type \(typeName)")
        }
    }
    let profile = fullInferenceProfile()
    assertNoStrings(profile, label: "InferenceProfile")
    assertNoStrings(try #require(profile.engine), label: "EngineProfile")
    assertNoStrings(try #require(profile.engine?.mtpIneligible), label: "EngineMTPIneligibility")
    assertNoStrings(try #require(profile.deadlineDecision), label: "DeadlineDecisionProfile")
    assertNoStrings(fullSlotTelemetry(), label: "SlotTelemetry")
    assertNoStrings(fullCapacityTelemetry(), label: "CapacityTelemetry")
    // 2 anchors + 20 offsets + 7 durations + 32 counts/flags + 3 enums + engine + deadline decision.
    #expect(Mirror(reflecting: profile).children.count == 66)
    #expect(Mirror(reflecting: try #require(profile.engine)).children.count == 31)
    #expect(Mirror(reflecting: try #require(profile.engine?.mtpIneligible)).children.count == 10)
}

@Test func profilerSharedFixtureRoundTripsAndKeySetsMatch() throws {
    // The shared golden fixture was written by the Go side; both sides
    // decode every frame, re-encode, and compare the
    // key sets of the contract additions (`profile`, `telemetry`, `stats`).
    let fixtureURL = try #require(Bundle.module.url(
        forResource: "profiler_wire_fixture", withExtension: "json", subdirectory: "Fixtures/Protocol"))
    let fixtureData = try Data(contentsOf: fixtureURL)
    let fixture = try #require(
        try JSONSerialization.jsonObject(with: fixtureData) as? [String: Any])
    let frameNames = fixture.keys.filter { !$0.hasPrefix("_") }.sorted()
    #expect(
        Set(frameNames) == [
            "heartbeat_omitted", "heartbeat_telemetry",
            "inference_complete_full", "inference_complete_omitted",
            "inference_error_minimal", "inference_error_omitted",
            "inference_error_deadline", "inference_error_accepted_expired",
        ])

    func roundTrip(_ name: String) throws -> (ProviderMessage, [String: Any], [String: Any]) {
        let frame = try #require(fixture[name] as? [String: Any], "\(name) frame missing")
        let frameData = try JSONSerialization.data(withJSONObject: frame)
        let decoded = try ProviderProtocolCodec.decodeProviderMessage(from: frameData)
        let reencodedData = try ProviderProtocolCodec.encodeProviderMessage(decoded)
        let reencoded = try jsonObject(reencodedData)
        #expect(
            try ProviderProtocolCodec.decodeProviderMessage(from: reencodedData) == decoded,
            "\(name) does not round-trip")
        return (decoded, frame, reencoded)
    }
    func expectSameKeys(_ a: [String: Any]?, _ b: [String: Any]?, _ label: String) throws {
        let lhs = try #require(a, "\(label): fixture object missing")
        let rhs = try #require(b, "\(label): re-encoded object missing")
        #expect(keyPaths(lhs) == keyPaths(rhs), "\(label): key sets differ \(keyPaths(lhs).symmetricDifference(keyPaths(rhs)))")
    }

    // inference_complete: full profile (incl. engine) ⇄ omitted.
    let (completeFull, completeFrame, completeReencoded) = try roundTrip("inference_complete_full")
    guard case .inferenceComplete(let c) = completeFull else { throw TestFailure.unexpectedMessage }
    let fullProfile = try #require(c.profile)
    #expect(fullProfile.schema == 1)
    #expect(fullProfile.visionFeatureCacheHits == 2)
    #expect(fullProfile.visionEncoderImages == 0)
    #expect(fullProfile.wallMs == 1_788_307_200_123)
    #expect(fullProfile.engineAdmittedUs == 41_200)
    #expect(fullProfile.deadlineMode == .projected)
    #expect(fullProfile.cancelStage == .postTerminal)
    #expect(fullProfile.engine?.finishReason == .stop)
    #expect(fullProfile.engine?.mtpAccepted == 96)
    #expect(fullProfile.engine?.mtpIneligible == allMTPGatesFailed())
    let fixtureEngine = (completeFrame["profile"] as? [String: Any])?["engine"] as? [String: Any]
    let fixtureIneligible = try #require(fixtureEngine?["mtp_ineligible"] as? [String: Any])
    #expect(Set(fixtureIneligible.keys) == mtpIneligibleKeys)
    try expectSameKeys(
        completeFrame["profile"] as? [String: Any],
        completeReencoded["profile"] as? [String: Any], "inference_complete_full.profile")
    let (completeOmitted, _, completeOmittedReencoded) = try roundTrip("inference_complete_omitted")
    guard case .inferenceComplete(let c2) = completeOmitted else { throw TestFailure.unexpectedMessage }
    #expect(c2.profile == nil)
    #expect(completeOmittedReencoded["profile"] == nil)

    // inference_error: minimal profile ⇄ omitted.
    let (errorMinimal, errorFrame, errorReencoded) = try roundTrip("inference_error_minimal")
    guard case .inferenceError(let e) = errorMinimal else { throw TestFailure.unexpectedMessage }
    let minimalProfile = try #require(e.profile)
    #expect(minimalProfile.runningAtAdmit == 4)
    #expect(minimalProfile.cancelStage == CancelStage.none)
    #expect(minimalProfile.firstDeltaUs == nil)
    #expect(e.terminalCause == .admissionTimeout)
    try expectSameKeys(
        errorFrame["profile"] as? [String: Any],
        errorReencoded["profile"] as? [String: Any], "inference_error_minimal.profile")
    let (errorOmitted, _, errorOmittedReencoded) = try roundTrip("inference_error_omitted")
    guard case .inferenceError(let e2) = errorOmitted else { throw TestFailure.unexpectedMessage }
    #expect(e2.profile == nil)
    #expect(errorOmittedReencoded["profile"] == nil)

    for name in ["inference_error_deadline", "inference_error_accepted_expired"] {
        let (decoded, original, encoded) = try roundTrip(name)
        guard case .inferenceError(let message) = decoded else { throw TestFailure.unexpectedMessage }
        let profile = try #require(message.profile)
        #expect(profile.deadlineDecision?.verdict == (name == "inference_error_deadline"
            ? .deadlineUnreachable : .accepted))
        #expect(profile.deadlineDecision?.projection == .bounded)
        #expect(profile.deadlineDecision?.projectedServiceUs == 200_000)
        #expect(profile.deadlineDecision?.continuation == (name == "inference_error_deadline"
            ? nil : .expired))
        #expect(profile.engineAdmittedUs == nil)
        #expect(profile.projectedServiceUs == nil)
        try expectSameKeys(
            original["profile"] as? [String: Any], encoded["profile"] as? [String: Any], name)
    }

    // heartbeat: both telemetry sub-objects + the new stats counters ⇄ omitted.
    let (heartbeat, heartbeatFrame, heartbeatReencoded) = try roundTrip("heartbeat_telemetry")
    guard case .heartbeat(let h) = heartbeat else { throw TestFailure.unexpectedMessage }
    let capacity = try #require(h.backendCapacity)
    #expect(capacity.telemetry?.memoryPressureLevel == .normal)
    #expect(capacity.telemetry?.inflightTasks == 3)
    #expect(capacity.slots.first?.telemetry?.prefillTokensTotal == 1_237_904)
    #expect(capacity.slots.first?.telemetry?.isolatedPrefillTps == 1655.2)
    #expect(capacity.slots.first?.telemetry?.prefillRequestsTotal == 512)
    #expect(capacity.slots.first?.performanceMeasurements?.isolatedPrefill?.sampleCount == 20)
    #expect(capacity.slots.first?.performanceMeasurements?.workloadBuckets.first?.otherModelActivity == true)
    #expect(capacity.slots.first?.evalInFlightMs == 0)  // top-level field absent in fixture
    #expect(h.stats.cancelStageDecodeTotal == 20)
    #expect(h.stats.cancelAbortNsSum == 1_284_000_000)
    let fixtureCapacity = try #require(heartbeatFrame["backend_capacity"] as? [String: Any])
    let reencodedCapacity = try #require(heartbeatReencoded["backend_capacity"] as? [String: Any])
    try expectSameKeys(
        fixtureCapacity["telemetry"] as? [String: Any],
        reencodedCapacity["telemetry"] as? [String: Any], "heartbeat.backend_capacity.telemetry")
    try expectSameKeys(
        (fixtureCapacity["slots"] as? [[String: Any]])?.first?["telemetry"] as? [String: Any],
        (reencodedCapacity["slots"] as? [[String: Any]])?.first?["telemetry"] as? [String: Any],
        "heartbeat.backend_capacity.slots[0].telemetry")
    try expectSameKeys(
        heartbeatFrame["stats"] as? [String: Any],
        heartbeatReencoded["stats"] as? [String: Any], "heartbeat.stats")
    let (heartbeatOmitted, _, heartbeatOmittedReencoded) = try roundTrip("heartbeat_omitted")
    guard case .heartbeat(let h2) = heartbeatOmitted else { throw TestFailure.unexpectedMessage }
    #expect(h2.backendCapacity?.telemetry == nil)
    #expect(h2.backendCapacity?.slots.first?.telemetry == nil)
    #expect(h2.stats.cancelStagePreAcceptTotal == 0)
    let omittedCapacity = try #require(heartbeatOmittedReencoded["backend_capacity"] as? [String: Any])
    #expect(omittedCapacity["telemetry"] == nil)
    #expect((omittedCapacity["slots"] as? [[String: Any]])?.first?["telemetry"] == nil)
}

@Test func profilerMessageEncoderSaturatesOverRangeProfiles() throws {
    // The canonical `ProviderMessage` encoder — not only the builder — pins
    // every numeric into the coordinator's accepted ranges, so an over-range
    // value degrades one field instead of invalidating the record as `range`.
    var over = InferenceProfile(schema: 1, wallMs: 1_788_307_200_123)
    over.engineSubmitUs = 5_000_000_000          // > 3.6e9
    over.engineAdmittedUs = 6_000_000_000
    over.stepsAtSubmit = 7_000_000_000           // lifetime engine counter
    over.stepsAtFinish = 7_000_000_100
    over.kvBytesCapacity = 1 << 50               // > 2^48
    over.tokensAfterCancel = -3
    over.kvReserveUs = Int64.max
    var engine = EngineProfile()
    engine.finishedNs = 9_000_000_000_000        // > 3.6e12
    engine.decodeSteps = 3_000_000_000
    engine.batchRowsMin = -1
    over.engine = engine

    func assertSaturated(_ profileObject: [String: Any]) {
        #expect(profileObject["engine_submit_us"] as? Int64 == InferenceProfile.maxWireMicros)
        #expect(profileObject["engine_admitted_us"] as? Int64 == InferenceProfile.maxWireMicros)
        #expect(profileObject["steps_at_submit"] as? Int64 == InferenceProfile.maxWireCount)
        #expect(profileObject["steps_at_finish"] as? Int64 == InferenceProfile.maxWireCount)
        #expect(profileObject["kv_bytes_capacity"] as? Int64 == InferenceProfile.maxWireBytes)
        #expect(profileObject["tokens_after_cancel"] as? Int64 == 0)
        #expect(profileObject["kv_reserve_us"] as? Int64 == InferenceProfile.maxWireMicros)
        let engineObject = profileObject["engine"] as? [String: Any]
        #expect(engineObject?["finished_ns"] as? Int64 == InferenceProfile.maxWireNanos)
        #expect(engineObject?["decode_steps"] as? Int64 == InferenceProfile.maxWireCount)
        #expect(engineObject?["batch_rows_min"] as? Int64 == 0)
    }

    let complete = ProviderMessage.inferenceComplete(ProviderMessage.InferenceComplete(
        requestId: "req-over", usage: UsageInfo(promptTokens: 1, completionTokens: 1),
        profile: over))
    let completeData = try ProviderProtocolCodec.encodeProviderMessage(complete)
    assertSaturated(try #require(try jsonObject(completeData)["profile"] as? [String: Any]))
    guard case .inferenceComplete(let c) = try ProviderProtocolCodec.decodeProviderMessage(from: completeData)
    else { throw TestFailure.unexpectedMessage }
    #expect(c.profile == over.saturatedToWireRanges())

    let error = ProviderMessage.inferenceError(ProviderMessage.InferenceError(
        requestId: "req-over",
        failure: InferenceFailure(code: .capacity, statusCode: 503),
        profile: over))
    let errorData = try ProviderProtocolCodec.encodeProviderMessage(error)
    assertSaturated(try #require(try jsonObject(errorData)["profile"] as? [String: Any]))
    guard case .inferenceError(let e) = try ProviderProtocolCodec.decodeProviderMessage(from: errorData)
    else { throw TestFailure.unexpectedMessage }
    #expect(e.profile == over.saturatedToWireRanges())

    // An in-range profile is unchanged but for the clear finish reason, and
    // saturating twice changes nothing more.
    let inRange = fullInferenceProfile()
    var clearInRange = inRange
    clearInRange.engine?.finishReason = .stop
    #expect(inRange.saturatedToWireRanges() == clearInRange)
    #expect(clearInRange.saturatedToWireRanges() == clearInRange)
}

private func sampleHardware() -> HardwareInfo {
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

private func sampleModel() -> ModelInfo {
    ModelInfo(
        id: "mlx-community/Qwen2.5-7B-4bit",
        modelType: "qwen2",
        parameters: nil,
        quantization: "4bit",
        sizeBytes: 4_000_000_000,
        estimatedMemoryGb: 4.5
    )
}

private func samplePrivacyCapabilities() -> PrivacyCapabilities {
    PrivacyCapabilities(
        textBackendInprocess: true,
        textProxyDisabled: true,
        sipEnabled: true,
        antiDebugEnabled: true,
        coreDumpsDisabled: true,
        envScrubbed: true
    )
}

@Test func usageInfoEncodesReasoningTokensAndDecodesLegacyPayload() throws {
    // Encoding includes the snake_case reasoning_tokens key.
    let usage = UsageInfo(promptTokens: 10, completionTokens: 30, reasoningTokens: 12)
    let encoded = try JSONEncoder().encode(usage)
    let obj = try jsonObject(encoded)
    #expect((obj["prompt_tokens"] as? Int) == 10)
    #expect((obj["completion_tokens"] as? Int) == 30)
    #expect((obj["reasoning_tokens"] as? Int) == 12)

    // Round-trips.
    let decoded = try JSONDecoder().decode(UsageInfo.self, from: encoded)
    #expect(decoded == usage)

    // Backward-compat: a legacy payload without reasoning_tokens decodes
    // with the field defaulting to 0.
    let legacy = #"{"prompt_tokens":5,"completion_tokens":7}"#
    let legacyDecoded = try JSONDecoder().decode(UsageInfo.self, from: Data(legacy.utf8))
    #expect(legacyDecoded.promptTokens == 5)
    #expect(legacyDecoded.completionTokens == 7)
    #expect(legacyDecoded.reasoningTokens == 0)
}

// The v0.8.0 paged-KV rollout discriminator. `kvBackend` is `String?`, not
// `String`, and encodes with `encodeIfPresent` rather than the non-zero/false
// omission every other additive field here uses: a pre-0.8.0 provider omits
// `kv_backend` entirely and nil MUST stay distinguishable from an explicit
// value, or the coordinator books every legacy provider as a contiguous
// sample and the rollout A/B is measuring its own blind spot. Mirrors
// `KVBackend *string` + `omitempty` in coordinator/protocol/messages.go; the
// Go-side triple lives in messages_backend_capacity_test.go.
//
// BOTH directions on purpose. `BackendSlotCapacity` hand-rolls CodingKeys,
// `init(from:)` and `encode(to:)`, so one wire field costs six coordinated
// edits — and an encode-only assertion still passes when `init(from:)` forgot
// the key.
@Test func backendSlotCapacityRoundTripsKVBackendDiscriminator() throws {
    // 1. PRESENT — both shipped kinds survive encode → wire → decode.
    for kind in ["paged", "contiguous"] {
        let slot = BackendSlotCapacity(
            model: "gemma-4-26b-qat-4bit",
            state: "running",
            numRunning: 1,
            numWaiting: 0,
            activeTokens: 128,
            maxTokensPotential: 512,
            kvBackend: kind)
        let encoded = try JSONEncoder().encode(slot)
        let object = try jsonObject(encoded)
        #expect(object["kv_backend"] as? String == kind)
        let decoded = try JSONDecoder().decode(BackendSlotCapacity.self, from: encoded)
        #expect(decoded.kvBackend == kind)
    }

    // What the provider actually puts in that field is the RESOLVED engine
    // kind (EngineV2Bridge+Capacity passes `kvBackendKind.rawValue`), so pin
    // the two literals the wire can carry — renaming a case would otherwise
    // change the wire silently.
    #expect(EngineV2KVBackendKind.paged.rawValue == "paged")
    #expect(EngineV2KVBackendKind.contiguous.rawValue == "contiguous")

    // 2. OMITTED — a pre-0.8.0 payload decodes to nil (UNKNOWN, never
    //    "contiguous"), and a slot that never sets it re-encodes without the
    //    key, so the wire shape older consumers see is unchanged.
    let legacyRaw = #"{"model":"qwen","state":"running","num_running":2,"num_waiting":0,"active_tokens":3000,"max_tokens_potential":8000}"#
    let legacy = try JSONDecoder().decode(BackendSlotCapacity.self, from: Data(legacyRaw.utf8))
    #expect(legacy.kvBackend == nil)
    let legacyReencoded = try jsonObject(JSONEncoder().encode(legacy))
    #expect(legacyReencoded["kv_backend"] == nil)

    // 3. EXPLICIT EMPTY — survives both directions and stays distinct from
    //    omission. This is the case a plain `String` (or the `encodeIfNonZero`
    //    treatment the counters get) would silently collapse into "unknown".
    let emptyRaw = #"{"model":"qwen","state":"running","num_running":1,"num_waiting":0,"active_tokens":0,"max_tokens_potential":0,"kv_backend":""}"#
    let empty = try JSONDecoder().decode(BackendSlotCapacity.self, from: Data(emptyRaw.utf8))
    #expect(empty.kvBackend == "")
    #expect(empty.kvBackend != legacy.kvBackend)
    let emptyReencoded = try jsonObject(JSONEncoder().encode(empty))
    #expect(emptyReencoded["kv_backend"] as? String == "")
}

// The other half of the rollout discriminator, with the OPPOSITE omission
// rule: `kv_backend_fallback_reason` absent means the slot did NOT degrade,
// where `kv_backend` absent means unknown. Mirrors
// `KVBackendFallbackReason *string` + `omitempty` in
// coordinator/protocol/messages.go; the Go-side triple lives in
// messages_backend_capacity_test.go.
//
// Both halves are asserted. A field that is always present is not a signal:
// the degraded slot carrying its reason is worth nothing unless the healthy
// slot provably keeps the key OFF the wire.
@Test func backendSlotCapacityRoundTripsKVBackendFallbackReason() throws {
    // 1. DEGRADED — the slot was configured paged, paged did not happen, it
    //    serves contiguous and says why.
    let reason = "pool_construction_capacity: needed 3221225472, available 2147483648"
    let degraded = BackendSlotCapacity(
        model: "gemma-4-26b-qat-4bit",
        state: "running",
        numRunning: 1,
        numWaiting: 0,
        activeTokens: 128,
        maxTokensPotential: 512,
        kvBackend: "contiguous",
        kvBackendFallbackReason: reason)
    let degradedEncoded = try JSONEncoder().encode(degraded)
    let degradedObject = try jsonObject(degradedEncoded)
    #expect(degradedObject["kv_backend"] as? String == "contiguous")
    #expect(degradedObject["kv_backend_fallback_reason"] as? String == reason)
    let degradedDecoded = try JSONDecoder().decode(
        BackendSlotCapacity.self, from: degradedEncoded)
    #expect(degradedDecoded.kvBackendFallbackReason == reason)

    // 2. NOT DEGRADED — an operator who configured contiguous. Same resolved
    //    kind; the key must be ABSENT, not "" and not "none".
    let chosen = BackendSlotCapacity(
        model: "gemma-4-26b-qat-4bit",
        state: "running",
        numRunning: 1,
        numWaiting: 0,
        activeTokens: 128,
        maxTokensPotential: 512,
        kvBackend: "contiguous")
    let chosenEncoded = try JSONEncoder().encode(chosen)
    let chosenObject = try jsonObject(chosenEncoded)
    #expect(chosenObject["kv_backend"] as? String == "contiguous")
    #expect(chosenObject["kv_backend_fallback_reason"] == nil)
    let chosenDecoded = try JSONDecoder().decode(
        BackendSlotCapacity.self, from: chosenEncoded)
    #expect(chosenDecoded.kvBackendFallbackReason == nil)

    // The whole point: two slots reporting the same resolved kind are now
    // distinguishable on the wire. Before this key they were identical.
    #expect(degraded.kvBackend == chosen.kvBackend)
    #expect(degradedEncoded != chosenEncoded)

    // 3. PRE-0.8.0 — neither key. Absence of the reason here is NOT "did not
    //    degrade": with no `kv_backend` either, the slot is unknown, which is
    //    why the coordinator reads the two together.
    let legacyRaw = #"{"model":"qwen","state":"running","num_running":2,"num_waiting":0,"active_tokens":3000,"max_tokens_potential":8000}"#
    let legacy = try JSONDecoder().decode(
        BackendSlotCapacity.self, from: Data(legacyRaw.utf8))
    #expect(legacy.kvBackend == nil)
    #expect(legacy.kvBackendFallbackReason == nil)
    let legacyReencoded = try jsonObject(JSONEncoder().encode(legacy))
    #expect(legacyReencoded["kv_backend_fallback_reason"] == nil)

    // 4. Decode is wired too — an encode-only assertion still passes when
    //    `init(from:)` forgot the key, and then the coordinator's own
    //    heartbeat round-trip would drop it.
    let wire = #"{"model":"qwen","state":"running","num_running":1,"num_waiting":0,"active_tokens":0,"max_tokens_potential":0,"kv_backend":"contiguous","kv_backend_fallback_reason":"kill_switch"}"#
    let fromWire = try JSONDecoder().decode(
        BackendSlotCapacity.self, from: Data(wire.utf8))
    #expect(fromWire.kvBackendFallbackReason == "kill_switch")
}

private func jsonObject(_ data: Data) throws -> [String: Any] {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw TestFailure.notJSONObject
    }
    return object
}

private enum TestFailure: Error {
    case notJSONObject
    case unexpectedMessage
}

@Test func appAttestShadowWireRoundTripsBothDirections() throws {
    var payload = AppAttestShadowPayload(action: "ready", session: "session")
    payload.result = "unsupported"
    let outbound = ProviderMessage.appAttestShadow(payload)
    let data = try ProviderProtocolCodec.encodeProviderMessage(outbound)
    let object = try jsonObject(data)
    #expect(object["type"] as? String == "app_attest_shadow")
    #expect((object["payload"] as? [String: Any])?["result"] as? String == "unsupported")
    #expect(try ProviderProtocolCodec.decodeProviderMessage(from: data) == outbound)
    payload.action = "prepare"; payload.result = nil; payload.environment = "production"
    let inbound = CoordinatorMessage.appAttestShadow(payload)
    let encoded = try JSONEncoder().encode(inbound)
    #expect(try JSONDecoder().decode(CoordinatorMessage.self, from: encoded) == inbound)
    let legacy = ProviderMessage.register(ProviderMessage.Register(hardware: sampleHardware(), models: [sampleModel()], backend: "mlx_swift_lm"))
    #expect(try jsonObject(ProviderProtocolCodec.encodeProviderMessage(legacy))["app_attest_protocol"] == nil)
    #expect(try jsonObject(ProviderProtocolCodec.encodeProviderMessage(legacy))["app_attest_transcript"] == nil)
    #expect(try jsonObject(ProviderProtocolCodec.encodeProviderMessage(legacy))["model_artifact_protocol"] == nil)
}
