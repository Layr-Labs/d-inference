// CoordinatorClient registration + heartbeat: send the registration frame and build
// the periodic heartbeat JSON (capacity, warm models, system metrics).

import Foundation
import Network
#if canImport(os)
import os
#endif

extension CoordinatorClient {
    // MARK: - Registration

    /// The refreshed capabilities, else the configured ones, else a fallback
    /// that claims no serving environment it never checked (`envScrubbed`
    /// false: that needs `SecurityPosture`).
    static func registrationPrivacyCapabilities(
        refreshed: PrivacyCapabilities?, configured: PrivacyCapabilities?,
        sipEnabled: () -> Bool = SecurityChecks.isSIPEnabled
    ) -> PrivacyCapabilities {
        refreshed ?? configured ?? PrivacyCapabilities(
            textBackendInprocess: true,
            textProxyDisabled: true,
            sipEnabled: sipEnabled(),
            antiDebugEnabled: true,
            coreDumpsDisabled: true,
            envScrubbed: false
        )
    }

    /// Builds the exact registration message `sendRegistration` puts on the
    /// wire. The chunk-framing offer uses the opt-in resolved once at client
    /// init, never a fresh environment read.
    internal func buildRegistrationMessage(for connection: NWConnection?) -> ProviderMessage {
        buildRegistrationMessage(for: connection, prefixCache: state.prefixCacheV2Advertisement())
    }

    private func buildRegistrationMessage(
        for connection: NWConnection?,
        prefixCache: (
            protocolVersion: Int,
            models: [PrefixCacheV2Capability],
            memoryModels: [PrefixCacheV2Capability],
            statuses: [PrefixCacheModelStatus],
            donationOutcomes: [PrefixCacheDonationOutcomeCount]
        )
    ) -> ProviderMessage {
        let privacyCapabilities = Self.registrationPrivacyCapabilities(
            refreshed: refreshedPrivacyCapabilities, configured: config.privacyCapabilities)
        // Read the live advertised list (startup ∪ prefetched builds) rather
        // than the immutable `config.models`, so a re-registration after a
        // verified prefetch carries the updated set; a Qwen4 build this Mac
        // can't load now is left out (`Qwen4TruthfulListing`).
        let autopilot = state.modelAutopilotRegistration
        let wireHandshake = connection != nil && nwConnection === connection ? wireV2Handshake : nil
        return CoordinatorClientCodec.registrationMessage(
            from: config,
            models: registrationModels(),
            privacyCapabilities: privacyCapabilities,
            apnsDeviceTokenOverride: apnsTokenOverride,
            modelWeightHashOverrides: modelWeightHashOverrides,
            prefixCacheProtocol: prefixCache.protocolVersion,
            prefixCacheV2Models: prefixCache.protocolVersion == 2
                ? prefixCache.models : nil,
            prefixCacheMemoryModels: prefixCache.protocolVersion == 2
                ? prefixCache.memoryModels : nil,
            prefixCacheStatuses: prefixCache.statuses,
            prefixCacheDonationOutcomes: prefixCache.donationOutcomes,
            modelAutopilot: autopilot.snapshot,
            ordinaryServingModelIDs: ordinaryServingModelIDs,
            autopilotInventory: autopilot.inventory,
            memberRegistrationNonce: memberNegotiation?.nonce,
            clusterResume: nativePairMember?.resumeClaim,
            appAttestResumeNonce: connection != nil && nwConnection === connection ? appAttestResumeNonce : nil,
            // A hold survives reconnects: the fresh session must not look
            // routable until its first heartbeat.
            busy: state.busy,
            chunkFramingOptIn: compactChunkFramingOptIn,
            wireSessionID: wireHandshake?.sessionIDBase64,
            wireSessionPublicKey: wireHandshake?.sessionPublicKeyBase64,
            wireV2OptIn: wireV2OptIn,
            pressureProtocol: state.pressureProtocol,
            pressure: state.pressure,
            // The requests a matching dispatch may take (`RequestResume`).
            resumableRequests: state.resumableRequests
        )
    }

    internal func sendRegistration(connection: NWConnection) async throws {
        let prefixCache = state.prefixCacheV2Advertisement()
        let registration = buildRegistrationMessage(for: connection, prefixCache: prefixCache)
        let jsonData = try ProviderProtocolCodec.encodeProviderMessage(registration)
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw CoordinatorError.encodingFailed
        }
        // Registration is a BLOCKING send: the reconnect loop must not proceed to
        // the session tasks until the register frame is actually handed to the
        // transport (and any immediate write error surfaces here, triggering
        // backoff). Wrap the completion in a continuation to await it — unlike the
        // fire-and-forget hot path, this is once per connection, not per chunk.
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "register", metadata: [metadata])
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(
                content: Data(jsonString.utf8),
                contentContext: context,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        cont.resume(throwing: CoordinatorError.connectionClosed(error))
                    } else {
                        cont.resume()
                    }
                }
            )
        }
        if case .register(let sent) = registration {
            state.registeredAutopilotInventoryIDs = Set((sent.autopilotInventory ?? []).map(\.id))
            // A cluster member's `models` is empty by design; its routing is the
            // pair's, so the set stays unknown rather than empty.
            state.registeredModelIDs = config.executionRole == .solo ? Set(sent.models.map(\.id)) : nil
        }
        state.recordPrefixCacheRegistrationSent(prefixCache)
    }

    // MARK: - Heartbeat

    /// nil when nothing may be sent (see `buildHeartbeatFrame`).
    func buildHeartbeatJSON() -> String? {
        buildHeartbeatFrame()?.json
    }

    /// Keep the sequence paired with the exact encoded frame. The published
    /// quote snapshot can outlive a nil/failed heartbeat and cannot prove what
    /// this send actually contained. Every heartbeat send (the baseline timer
    /// and the event heartbeats) builds its frame here; nil means it sends
    /// nothing: a cluster member's frame that failed to encode.
    func buildHeartbeatFrame() -> (json: String, capacitySeq: UInt64?, onWritten: (@Sendable () -> Void)?)? {
        let isActive = state.inferenceActive
        let activeModel = state.currentModel
        let warmModels = state.warmModels
        // Stamp this heartbeat's capacity payload with the next per-connection
        // capacity_seq and publish it as the quote snapshot (routing v2).
        // EVERY heartbeat build flows through here — the 5s baseline and the
        // event-triggered sends — so seq is dense, monotonic, and the
        // published snapshot is exactly what the coordinator last saw.
        let (capacity, modelAutopilot) = state.modelAutopilotHeartbeat()
        let heartbeatNow = ContinuousClock.now
        let coalescedPrefixCache = state.prefixCacheHeartbeatAdvertisement(at: heartbeatNow)
        let prefixCacheProtocol: Int?
        let prefixCacheV2Models: [PrefixCacheV2Capability]?
        let prefixCacheMemoryModels: [PrefixCacheV2Capability]?
        let prefixCacheStatuses: [PrefixCacheModelStatus]?
        let prefixCacheDonationOutcomes: [PrefixCacheDonationOutcomeCount]?
        if let coalescedPrefixCache {
            if coalescedPrefixCache.decision == .send {
                prefixCacheProtocol = coalescedPrefixCache.snapshot.protocolVersion
                prefixCacheV2Models = coalescedPrefixCache.snapshot.models
                prefixCacheMemoryModels = coalescedPrefixCache.snapshot.memoryModels
                prefixCacheStatuses = coalescedPrefixCache.snapshot.statuses
                prefixCacheDonationOutcomes = coalescedPrefixCache.snapshot.donationOutcomes
            } else {
                prefixCacheProtocol = nil
                prefixCacheV2Models = nil
                prefixCacheMemoryModels = nil
                prefixCacheStatuses = nil
                prefixCacheDonationOutcomes = nil
            }
        } else {
            let prefixCache = state.prefixCacheV2Advertisement()
            prefixCacheProtocol = prefixCache.protocolVersion
            prefixCacheV2Models = prefixCache.protocolVersion == 2 ? prefixCache.models : nil
            prefixCacheMemoryModels = prefixCache.protocolVersion == 2 ? prefixCache.memoryModels : nil
            prefixCacheStatuses = prefixCache.statuses
            prefixCacheDonationOutcomes = prefixCache.donationOutcomes
        }
        let metrics = SystemMetricsCollector.collect(cpuCores: config.hardware.cpuCores.total)

        // Carry the APNs device token in every heartbeat (W5 Fix 2) so the
        // coordinator can re-arm a code-identity challenge WITHOUT a reconnect when
        // the token arrived after registration or rotated. Prefer the LIVE token
        // from the APNs bridge: on a post-registration rotation the bridge is
        // updated immediately, but `apnsTokenOverride`/`config` still hold the
        // value captured at startup, so reading them would keep pushing challenges
        // to the dead token until a reconnect. Fall back to the late-arrival
        // override, then the startup config value, when the bridge has none
        // (headless / no-GUI boxes never get a bridge token). nil when there is no
        // token at all, so token-less providers keep the wire shape unchanged
        // (encodeIfPresent omits the fields).
        let liveToken = liveAPNsToken()
        let effectiveToken = liveToken ?? apnsTokenOverride ?? config.apnsDeviceToken
        // Env mirrors the registration path: a dynamically-sourced token (live
        // bridge or late override) defaults to "production" when config carried no
        // environment; a config-only token keeps config's environment as-is.
        let effectiveEnv: String? = (liveToken != nil || apnsTokenOverride != nil)
            ? (config.apnsEnvironment ?? "production")
            : config.apnsEnvironment

        // A drain (update / shutdown) or the owner pause outranks
        // serving/idle: the box may still be decoding in-flight work, but it
        // refuses new work, and the coordinator must stop selecting it now
        // rather than after enough 503 bounces trip a cooldown.
        let status: ProviderStatus = state.refusingDarkbloomWork
            ? .draining : (isActive ? .serving : .idle)
        // Busy fields explain a draining status; never send them beside a
        // routable one.
        let busy = status == .draining ? state.busy : nil
        // Pressure/drain fields are nil with the feature off (byte-identical
        // heartbeat); when enabled they ride every heartbeat and registration.
        let pressureProtocol = state.pressureProtocol
        let pressure = pressureProtocol == nil ? nil : state.pressure
        let message = CoordinatorClientCodec.heartbeatMessage(
            status: status,
            activeModel: activeModel,
            warmModels: warmModels,
            stats: stats.snapshot(),
            systemMetrics: metrics,
            backendCapacity: capacity,
            apnsDeviceToken: effectiveToken,
            apnsEnvironment: effectiveEnv,
            prefixCacheProtocol: prefixCacheProtocol,
            prefixCacheV2Models: prefixCacheV2Models,
            prefixCacheMemoryModels: prefixCacheMemoryModels,
            prefixCacheStatuses: prefixCacheStatuses,
            prefixCacheDonationOutcomes: prefixCacheDonationOutcomes,
            idleUnloadMins: config.idleUnloadMins,
            modelAutopilot: modelAutopilot,
            // S16: a member's current session and its data-plane protection.
            clusterSession: nativePairMember?.sessionStatus,
            busy: busy,
            coordinatorConnectionCheck: coordinatorConnectionReport.value?.rawValue,
            pressureProtocol: pressureProtocol,
            pressure: pressure,
            sepEphemeralKeyAgreement: config.executionRole == .clusterMember ? nil : config.sepEphemeralKeyAgreement()
        )

        do {
            let data = try ProviderProtocolCodec.encodeProviderMessage(message)
            guard let json = String(data: data, encoding: .utf8) else {
                throw CoordinatorError.encodingFailed
            }
            // Record the coalescer baseline only after the transport confirms
            // the frame was handed off; a failed write leaves the next
            // heartbeat free to send the full advertisement again.
            let onWritten: (@Sendable () -> Void)?
            if let coalescedPrefixCache, coalescedPrefixCache.decision == .send {
                let snapshot = coalescedPrefixCache.snapshot
                let state = state
                let sentAt = heartbeatNow
                onWritten = { state.recordPrefixCacheHeartbeatSent(snapshot, at: sentAt) }
            } else {
                onWritten = nil
            }
            return (json, capacity?.capacitySeq, onWritten)
        } catch {
            recordEncodeFailure("heartbeat", error)
            // A cluster member sends nothing; its next heartbeat covers it.
            // The minimal frame has no `capacity_seq`, so the coordinator
            // applies it outside the sequence order, and it has no
            // `cluster_session`, so it withdraws the member's session report:
            // the pair would stop serving public requests until the next
            // full heartbeat.
            guard config.executionRole == .solo else { return nil }
            // Last resort: a minimal valid heartbeat keeps the connection alive
            // rather than shipping malformed bytes the coordinator would drop.
            // It carries the status computed above — a draining box must not
            // announce itself idle just because its capacity payload failed to
            // encode, or the coordinator keeps routing to it.
            return ("{\"type\":\"heartbeat\",\"status\":\"\(status.rawValue)\",\"stats\":{\"requests_served\":0,\"tokens_generated\":0},\"system_metrics\":{\"memory_pressure\":0,\"cpu_usage\":0,\"thermal_state\":\"nominal\"}}", nil, nil)
        }
    }

    /// Out-of-band event-triggered heartbeat (routing v2, Phase 1): reuses the
    /// baseline heartbeat builder verbatim — same payload, same seq stamping,
    /// same publication — and fires it on the live connection immediately.
    /// Rate-capping and coalescing happen at the caller (`ProviderLoop`'s
    /// `CapacityHeartbeatThrottle`); this method only refuses to write into a
    /// dead or not-yet-registered session, where a heartbeat frame ahead of
    /// `register` would be a protocol violation.
    func sendEventHeartbeat() {
        _ = sendEventHeartbeatWithCapacitySeq()
    }

    /// The baseline timer's heartbeat. Built and written inside the actor, as
    /// an event heartbeat is, so every heartbeat leaves in `capacity_seq`
    /// order: the coordinator applies only a higher sequence than the last
    /// it applied, and treats an older frame as liveness only.
    func sendBaselineHeartbeat(on connection: NWConnection) {
        guard let frame = buildHeartbeatFrame() else { return }
        sendTextFrame(frame.json, on: connection, identifier: "heartbeat", onWritten: frame.onWritten)
    }

    /// Returns the capacity sequence stamped into this exact heartbeat so a
    /// model-switch ready frame can require its application before routing.
    func sendEventHeartbeatWithCapacitySeq() -> UInt64? {
        guard sessionRegistered, let connection = nwConnection,
              let frame = buildHeartbeatFrame() else { return nil }
        sendTextFrame(frame.json, on: connection, identifier: "heartbeat", onWritten: frame.onWritten)
        return frame.capacitySeq
    }

}
