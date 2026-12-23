import Foundation
import ProviderAppAttest

/// Testable message construction for the NWConnection-based coordinator
/// client. The client owns transport/reconnect concerns; this type owns the
/// wire messages it sends and receives.
public enum CoordinatorClientCodec {
    public static func registrationMessage(
        from config: CoordinatorClientConfig,
        models: [ModelInfo]? = nil,
        version: String = ProviderCore.version,
        privacyCapabilities: PrivacyCapabilities? = nil,
        apnsDeviceTokenOverride: String? = nil,
        modelWeightHashOverrides: [String: String]? = nil,
        prefixCacheProtocol: Int = 1,
        prefixCacheV2Models: [PrefixCacheV2Capability]? = nil,
        prefixCacheMemoryModels: [PrefixCacheV2Capability]? = nil,
        prefixCacheStatuses: [PrefixCacheModelStatus]? = nil,
        prefixCacheDonationOutcomes: [PrefixCacheDonationOutcomeCount]? = nil,
        modelAutopilot: ModelAutopilotSnapshot? = nil,
        ordinaryServingModelIDs: Set<String>? = nil,
        autopilotInventory: [ModelInfo]? = nil,
        memberRegistrationNonce: String? = nil,
        clusterResume: ClusterMembership.Resume? = nil,
        appAttestResumeNonce: String? = nil,
        busy: ProviderBusy? = nil,
        chunkFramingProtocol: Int? = nil,
        chunkFramingOptIn: Bool? = nil,
        wireProtocol: Int? = nil,
        wireSessionID: String? = nil,
        wireSessionPublicKey: String? = nil,
        wireV2OptIn: Bool? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pressureProtocol: Int? = nil,
        pressure: ProviderPressureSignal? = nil,
        resumableRequests: [String] = []
    ) -> ProviderMessage {
        // A token that arrived after the config was built (APNs slow at startup)
        // overrides the config value so a reconnect re-registers WITH it.
        let effectiveToken = apnsDeviceTokenOverride ?? config.apnsDeviceToken
        let effectiveEnv = apnsDeviceTokenOverride != nil
            ? (config.apnsEnvironment ?? "production")
            : config.apnsEnvironment
        // Once the provider loop supplies a live hash snapshot, it is
        // authoritative: missing entries clear daemon-start hashes that could
        // no longer be verified. The advertised set may still be overridden on
        // reconnect; the live snapshot is applied to whichever set we send.
        // A Mac that does not qualify for Qwen4's network serving never lists it (`Qwen4NetworkPolicy`).
        // Nor a model Autopilot keeps off it while not resident (`AutopilotExclusionFilter`).
        let baseModels = AutopilotExclusionFilter.advertisable(
            Qwen4NetworkPolicy.advertisable((models ?? config.models).filter { config.admitsModel($0.id, modelType: $0.modelType) }))
        let effectiveModels: [ModelInfo]
        if let modelWeightHashOverrides {
            effectiveModels = baseModels.map { model in
                var patched = model
                patched.weightHash = modelWeightHashOverrides[model.id]
                return patched
            }
        } else {
            effectiveModels = baseModels
        }
        // The initial and every reconnect registration keep observation-only
        // candidates out of `models`, including when a previous lease was live.
        let inventory = AutopilotExclusionFilter.advertisable(
            Qwen4NetworkPolicy.advertisable((autopilotInventory ?? config.autopilotInventory))).filter {
            modelAutopilot?.enabled == true
                && modelAutopilot?.selectedModels.contains($0.id) == true
                && ModelRuntimeRequirements.isNetworkEligible(
                    modelID: $0.id, modelType: $0.modelType,
                    localOnlyModelIDs: config.localOnlyModelIDs, available: config.runtimeCapabilities)
        }.map { model in
            var current = model
            if let overrides = modelWeightHashOverrides, overrides[model.id] != model.weightHash { current.weightHash = nil }
            return current
        }.filter { $0.weightHash?.isEmpty == false }
        // Inventory added at runtime stays out of `models` like start inventory.
        let candidateIDs = Set((config.autopilotInventory + (autopilotInventory ?? [])).map(\.id))
            .subtracting(ordinaryServingModelIDs ?? Set(config.models.map(\.id)))
        let servingModels = effectiveModels.filter { !candidateIDs.contains($0.id) }
        let constrainedModels = toolConstraintModelIDs(servingModels + inventory)
        // A control-only cluster member publishes an EMPTY ordinary inventory
        // (old coordinators cannot cold-route it) and carries its cluster
        // inventory separately; the coordinator closes the connection on any
        // role-field mismatch (darkbloom-platform coordinator/protocol/execution_role.go).
        let memberMode = config.executionRole == .clusterMember
        let offeredChunkFraming = CompactChunkFraming.offeredProtocol(
            optIn: chunkFramingOptIn, configured: chunkFramingProtocol, environment: environment)
        let wireOffered = WireV2.offeredProtocol(
            optIn: wireV2OptIn, configured: wireProtocol, environment: environment)
        let hasWireSession = wireSessionID != nil && wireSessionPublicKey != nil
        let offeredWireProtocol = (!memberMode && hasWireSession) ? wireOffered : nil
        return .register(ProviderMessage.Register(
            hardware: config.hardware,
            models: memberMode ? [] : servingModels,
            backend: config.backendName,
            version: version,
            publicKey: config.publicKey,
            encryptedResponseChunks: true,
            attestation: config.registrationAttestation(),
            authToken: config.authToken,
            templateHashes: config.runtimeHashes?.templateHashes ?? [:],
            privacyCapabilities: privacyCapabilities,
            runtimeCapabilities: config.runtimeCapabilities.sorted(),
            privateOnly: config.privateOnly,
            apnsDeviceToken: effectiveToken,
            apnsEnvironment: effectiveEnv,
            prefixCacheProtocol: prefixCacheProtocol,
            prefixCacheV2Models: prefixCacheV2Models,
            prefixCacheMemoryModels: prefixCacheMemoryModels,
            prefixCacheStatuses: prefixCacheStatuses,
            prefixCacheDonationOutcomes: prefixCacheDonationOutcomes,
            toolConstraintProtocol: constrainedModels.isEmpty ? nil : 1,
            toolConstraintModels: constrainedModels.isEmpty ? nil : constrainedModels,
            appAttestProtocol: 3,
            appAttestTranscript: AppAttestTranscript.v4,
            modelArtifactProtocol: ModelArtifactProtocol.offered,
            appAttestResumeProtocol: appAttestResumeNonce == nil ? nil : 1,
            appAttestResumeNonce: appAttestResumeNonce,
            modelAutopilot: modelAutopilot,
            autopilotInventory: inventory.isEmpty ? nil : inventory,
            executionRole: config.executionRole,
            memberRegistrationNonce: memberMode ? memberRegistrationNonce : nil,
            clusterModels: memberMode ? servingModels : nil,
            // A member away in its session's disconnect grace claims it here.
            clusterMembership: memberMode ? config.clusterMembership?.resuming(clusterResume) : nil,
            busy: busy,
            gemmaPromptContract: GemmaPromptContract.advertisedVersion,
            terminalFieldsSealed: SealedTerminalFields.protocolVersion,
            responsePadding: ResponseFramePadding.protocolVersion,
            sealedCacheScope: SealedPrefixCacheMetadata.protocolVersion,
            // A member never serves blind requests.
            blindProtocol: memberMode ? nil : config.blindRequests?.protocolVersion,
            requestSigning: memberMode ? nil : config.blindRequests.flatMap {
                ProviderRequestSigning(pins: $0.pins, now: Date())
            },
            attestationSigningProtocol: AttestationSigningProtocol.advertised.rawValue,
            chunkFramingProtocol: offeredChunkFraming,
            wireProtocol: offeredWireProtocol,
            wireSessionID: offeredWireProtocol == nil ? nil : wireSessionID,
            wireSessionPublicKey: offeredWireProtocol == nil ? nil : wireSessionPublicKey,
            pressureProtocol: pressureProtocol,
            pressure: pressure,
            // Request resume v1: never on a member's control connection (pair
            // and cluster requests are never resumed). The held list is a
            // routing hint, newest first: the newest 64 at most.
            requestResumeProtocol: memberMode || !RequestResume.enabled ? nil : RequestResume.protocolVersion,
            resumableRequests: memberMode || !RequestResume.enabled || resumableRequests.isEmpty
                ? nil : Array(resumableRequests.prefix(RequestResume.maxHeldRequests)),
            sepEphemeralKeyAgreement: memberMode ? nil : config.sepEphemeralKeyAgreement()
        ))
    }

    public static func encodeRegistration(
        from config: CoordinatorClientConfig,
        models: [ModelInfo]? = nil,
        version: String = ProviderCore.version,
        privacyCapabilities: PrivacyCapabilities? = nil,
        apnsDeviceTokenOverride: String? = nil,
        modelWeightHashOverrides: [String: String]? = nil,
        prefixCacheProtocol: Int = 1,
        prefixCacheV2Models: [PrefixCacheV2Capability]? = nil,
        prefixCacheMemoryModels: [PrefixCacheV2Capability]? = nil,
        prefixCacheStatuses: [PrefixCacheModelStatus]? = nil,
        prefixCacheDonationOutcomes: [PrefixCacheDonationOutcomeCount]? = nil,
        modelAutopilot: ModelAutopilotSnapshot? = nil,
        ordinaryServingModelIDs: Set<String>? = nil,
        autopilotInventory: [ModelInfo]? = nil,
        memberRegistrationNonce: String? = nil,
        clusterResume: ClusterMembership.Resume? = nil,
        appAttestResumeNonce: String? = nil,
        busy: ProviderBusy? = nil,
        chunkFramingProtocol: Int? = nil,
        chunkFramingOptIn: Bool? = nil,
        wireProtocol: Int? = nil,
        wireSessionID: String? = nil,
        wireSessionPublicKey: String? = nil,
        wireV2OptIn: Bool? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pressureProtocol: Int? = nil,
        pressure: ProviderPressureSignal? = nil,
        resumableRequests: [String] = []
    ) throws -> Data {
        try ProviderProtocolCodec.encodeProviderMessage(
            registrationMessage(
                from: config,
                models: models,
                version: version,
                privacyCapabilities: privacyCapabilities,
                apnsDeviceTokenOverride: apnsDeviceTokenOverride,
                modelWeightHashOverrides: modelWeightHashOverrides,
                prefixCacheProtocol: prefixCacheProtocol,
                prefixCacheV2Models: prefixCacheV2Models,
                prefixCacheMemoryModels: prefixCacheMemoryModels,
                prefixCacheStatuses: prefixCacheStatuses,
                prefixCacheDonationOutcomes: prefixCacheDonationOutcomes,
                modelAutopilot: modelAutopilot,
                ordinaryServingModelIDs: ordinaryServingModelIDs,
                autopilotInventory: autopilotInventory,
                memberRegistrationNonce: memberRegistrationNonce,
                clusterResume: clusterResume,
                appAttestResumeNonce: appAttestResumeNonce,
                busy: busy,
                chunkFramingProtocol: chunkFramingProtocol,
                chunkFramingOptIn: chunkFramingOptIn,
                wireProtocol: wireProtocol,
                wireSessionID: wireSessionID,
                wireSessionPublicKey: wireSessionPublicKey,
                wireV2OptIn: wireV2OptIn,
                environment: environment,
                pressureProtocol: pressureProtocol,
                pressure: pressure,
                resumableRequests: resumableRequests
            )
        )
    }

    public static func heartbeatMessage(
        status: ProviderStatus,
        activeModel: String?,
        warmModels: [String],
        stats: ProviderStats,
        systemMetrics: SystemMetrics,
        backendCapacity: BackendCapacity?,
        apnsDeviceToken: String? = nil,
        apnsEnvironment: String? = nil,
        prefixCacheProtocol: Int? = nil,
        prefixCacheV2Models: [PrefixCacheV2Capability]? = nil,
        prefixCacheMemoryModels: [PrefixCacheV2Capability]? = nil,
        prefixCacheStatuses: [PrefixCacheModelStatus]? = nil,
        prefixCacheDonationOutcomes: [PrefixCacheDonationOutcomeCount]? = nil,
        idleUnloadMins: UInt64? = nil,
        modelAutopilot: ModelAutopilotSnapshot? = nil,
        clusterSession: ClusterSessionStatus? = nil,
        busy: ProviderBusy? = nil,
        coordinatorConnectionCheck: String? = nil,
        pressureProtocol: Int? = nil,
        pressure: ProviderPressureSignal? = nil,
        sepEphemeralKeyAgreement: SEPEphemeralKeyAdvertisement? = nil
    ) -> ProviderMessage {
        .heartbeat(ProviderMessage.Heartbeat(
            status: status,
            activeModel: activeModel,
            warmModels: warmModels,
            stats: stats,
            systemMetrics: systemMetrics,
            backendCapacity: backendCapacity,
            apnsDeviceToken: apnsDeviceToken,
            apnsEnvironment: apnsEnvironment,
            prefixCacheProtocol: prefixCacheProtocol,
            prefixCacheV2Models: prefixCacheV2Models,
            prefixCacheMemoryModels: prefixCacheMemoryModels,
            prefixCacheStatuses: prefixCacheStatuses,
            prefixCacheDonationOutcomes: prefixCacheDonationOutcomes,
            idleUnloadMins: idleUnloadMins,
            modelAutopilot: modelAutopilot,
            clusterSession: clusterSession,
            busy: busy,
            coordinatorConnectionCheck: coordinatorConnectionCheck,
            pressureProtocol: pressureProtocol,
            pressure: pressure,
            sepEphemeralKeyAgreement: sepEphemeralKeyAgreement
        ))
    }

    public static func providerMessage(for outbound: OutboundMessage) -> ProviderMessage {
        switch outbound {
        case .drainBarrier(let id): return .drainBarrier(id)
        case .drainBarrierNotice(let notice): return .drainBarrierNotice(notice)
        case .serviceReservationReleased(let id):
            return .serviceReservationReleased(id)

        case .inferenceAccepted(let requestId):
            return .inferenceAccepted(ProviderMessage.InferenceAccepted(requestId: requestId))

        case .inferenceChunk(let requestId, let data, let encryptedData):
            return .inferenceResponseChunk(ProviderMessage.InferenceResponseChunk(
                requestId: requestId,
                data: data,
                encryptedData: encryptedData
            ))

        case .inferenceChunkRaw(let requestId, let ciphertext, let publicKeyBase64):
            // Only sent on a negotiated v2 session, where it is intercepted by
            // ChunkSender before JSON encoding. Reaching the JSON encoder is a
            // programming error: encode the same chunk in the legacy shape.
            return .inferenceResponseChunk(ProviderMessage.InferenceResponseChunk(
                requestId: requestId,
                data: "",
                encryptedData: EncryptedPayload(
                    ephemeralPublicKey: publicKeyBase64,
                    ciphertext: ciphertext.base64EncodedString())
            ))

        case .inferenceComplete(let requestId, let usage, let profile, let encryptedUsage, let blindUsage):
            return .inferenceComplete(ProviderMessage.InferenceComplete(
                requestId: requestId,
                usage: usage,
                encryptedUsage: encryptedUsage,
                blindUsage: blindUsage,
                // Materialized HERE (encode time) so `terminal_sent_us` /
                // `flush_us` stamped by SendHandle.send are included and
                // `total_us` covers the outbound-queue wait.
                profile: profile?.wireObject()
            ))

        case .inferenceError(let requestId, let failure, let profile):
            return .inferenceError(ProviderMessage.InferenceError(
                requestId: requestId,
                failure: failure,
                profile: profile?.wireObject(),
                retryAfterMs: failure.retryAfterMs,
                shedReason: failure.shedReason
            ))

        case .attestationResponse(let payload):
            return .attestationResponse(ProviderMessage.AttestationResponse(
                nonce: payload.nonce,
                signature: payload.signature,
                statusSignature: payload.statusSignature,
                publicKey: payload.publicKey,
                rdmaDisabled: payload.rdmaDisabled,
                sipEnabled: payload.sipEnabled,
                secureBootEnabled: payload.secureBootEnabled,
                binaryHash: payload.binaryHash,
                activeModelHash: payload.activeModelHash,
                templateHashes: payload.templateHashes,
                modelHashes: payload.modelHashes,
                modelArtifactHashes: payload.modelArtifactHashes
            ))

        case .codeAttestationResponse(let nonce, let signature, _):
            return .codeAttestationResponse(ProviderMessage.CodeAttestationResponse(
                nonce: nonce,
                signature: signature
            ))

        case .modelAutopilotStatus(let status):
            return .modelAutopilotStatus(status)

        case .loadModelStatus(let modelId, let status, let error):
            return .loadModelStatus(ProviderMessage.LoadModelStatus(
                modelId: modelId,
                status: status,
                error: error
            ))

        case .prefetchModelStatus(let modelId, let status, let bytesDone, let bytesTotal, let error):
            return .prefetchModelStatus(ProviderMessage.PrefetchModelStatus(
                modelId: modelId,
                status: status,
                bytesDone: bytesDone,
                bytesTotal: bytesTotal,
                error: error
            ))

        case .modelsUpdate(let listed):
            let models = AutopilotExclusionFilter.advertisable(Qwen4NetworkPolicy.advertisable(listed))
            return .modelsUpdate(ProviderMessage.ModelsUpdate(
                models: models,
                toolConstraintProtocol: 1,
                toolConstraintModels: toolConstraintModelIDs(models)))

        case .modelsReplace(let requestId, let drainID, let listed, let validateOnly):
            let models = AutopilotExclusionFilter.advertisable(Qwen4NetworkPolicy.advertisable(listed))
            return .modelsReplace(ProviderMessage.ModelsReplace(
                requestId: requestId, drainRequestId: drainID, models: models,
                validateOnly: validateOnly,
                toolConstraintProtocol: 1,
                toolConstraintModels: toolConstraintModelIDs(models)))

        case .modelsReplaceReady(let requestId, let drainID, let capacitySeq):
            return .modelsReplaceReady(.init(requestId: requestId, drainRequestId: drainID, capacitySeq: capacitySeq))

        case .prefixCacheLookup(
            let requestId, let nonce, let outcome, let tier,
            let cachedTokens, let prefillTokensSaved, let stageMs
        ):
            return .prefixCacheLookup(ProviderMessage.PrefixCacheLookup(
                requestId: requestId,
                cacheReceiptNonce: nonce,
                outcome: outcome,
                tier: tier,
                cachedTokens: cachedTokens,
                prefillTokensSaved: prefillTokensSaved,
                stageMs: stageMs
            ))

        case .prefixCacheReady(
            let requestId, let nonce, let readyTokens,
            let requiredRecomputeTokens, let expectedPrefillTokensSaved, let tier, let stageMs
        ):
            return .prefixCacheReady(ProviderMessage.PrefixCacheReady(
                requestId: requestId,
                cacheReceiptNonce: nonce,
                readyTokens: readyTokens,
                requiredRecomputeTokens: requiredRecomputeTokens,
                expectedPrefillTokensSaved: expectedPrefillTokensSaved,
                tier: tier,
                stageMs: stageMs
            ))

        case .prefixCacheLookupV2(let message):
            return .prefixCacheLookupV2(message)

        case .prefixCacheReadyV2(let message):
            return .prefixCacheReadyV2(message)
        }
    }

    private static func toolConstraintModelIDs(
        _ models: [ModelInfo]
    ) -> [String] {
        Set(models.filter(ToolChoiceEnforcementPolicy.advertisesCapability)
            .map(\.id)).sorted()
    }

    public static func encodeOutboundMessage(
        _ outbound: OutboundMessage,
        compactChunkFraming: Bool = false,
        wireFastPath: Bool = false
    ) throws -> Data {
        if case .inferenceChunk(let requestId, let data, let encryptedData) = outbound {
            if compactChunkFraming {
                return try CompactChunkFraming.encode(ProviderMessage.InferenceResponseChunk(
                    requestId: requestId, data: data, encryptedData: encryptedData))
            }
            if wireFastPath,
               let fast = encodeFastInferenceChunk(
                    requestId: requestId, data: data, encryptedData: encryptedData) {
                return fast
            }
        }
        return try ProviderProtocolCodec.encodeProviderMessage(providerMessage(for: outbound))
    }

    /// Fast path for the encrypted inference chunk hot path: emits the same
    /// sorted-key JSON bytes as `ProviderProtocolCodec.encodeProviderMessage`
    /// without constructing a `ProviderMessage` or walking it with
    /// `JSONEncoder`. Returns nil when any string holds a byte whose JSON
    /// escaping could differ (quotes, backslashes, control characters or
    /// non-ASCII), so the caller falls back to the standard encoder.
    static func encodeFastInferenceChunk(
        requestId: String,
        data: String,
        encryptedData: EncryptedPayload?
    ) -> Data? {
        guard jsonSafeASCII(requestId), jsonSafeASCII(data) else { return nil }
        if let encryptedData {
            guard jsonSafeASCII(encryptedData.ciphertext),
                  jsonSafeASCII(encryptedData.ephemeralPublicKey) else { return nil }
        }
        let capacity = 96 + data.utf8.count + requestId.utf8.count
            + (encryptedData.map {
                $0.ciphertext.utf8.count + $0.ephemeralPublicKey.utf8.count
            } ?? 0)
        var out = Data()
        out.reserveCapacity(capacity)
        out.append(0x7B)
        var wroteField = false
        if !data.isEmpty {
            out.append(contentsOf: "\"data\":\"".utf8)
            out.append(contentsOf: data.utf8)
            out.append(0x22)
            wroteField = true
        }
        if let encryptedData {
            if wroteField { out.append(0x2C) }
            out.append(contentsOf: "\"encrypted_data\":{\"ciphertext\":\"".utf8)
            out.append(contentsOf: encryptedData.ciphertext.utf8)
            out.append(contentsOf: "\",\"ephemeral_public_key\":\"".utf8)
            out.append(contentsOf: encryptedData.ephemeralPublicKey.utf8)
            out.append(contentsOf: "\"}".utf8)
            wroteField = true
        }
        if wroteField { out.append(0x2C) }
        out.append(contentsOf: "\"request_id\":\"".utf8)
        out.append(contentsOf: requestId.utf8)
        out.append(contentsOf: "\",\"type\":\"inference_response_chunk\"}".utf8)
        return out
    }

    private static func jsonSafeASCII(_ string: String) -> Bool {
        string.utf8.allSatisfy { byte in
            byte >= 0x20 && byte < 0x7F && byte != 0x22 && byte != 0x5C
        }
    }

    public static func encodeOutboundMessageString(_ outbound: OutboundMessage) throws -> String {
        try ProviderProtocolCodec.encodeProviderMessageString(providerMessage(for: outbound))
    }

    public static func decodeIncomingMessage(from data: Data) throws -> CoordinatorMessage {
        try ProviderProtocolCodec.decodeCoordinatorMessage(from: data)
    }

    public static func decodeIncomingMessage(from string: String) throws -> CoordinatorMessage {
        try ProviderProtocolCodec.decodeCoordinatorMessage(from: string)
    }
}
