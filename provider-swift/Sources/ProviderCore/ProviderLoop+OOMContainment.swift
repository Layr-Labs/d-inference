import Darwin
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXLMServer
import MLXVLM
#if canImport(os)
import os
#endif

/// Process footprint sampler for the containment sample. Best-effort: zero on
/// failure, never crashes the sampling path.
public enum OOMContainmentProcessMemory {
    public static func footprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPointer in
                task_info(
                    mach_task_self_, task_flavor_t(TASK_VM_INFO), intPointer, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return UInt64(max(0, info.phys_footprint))
    }
}

extension ProviderLoop {
    // MARK: - OOM containment wiring (default on; rollback DARKBLOOM_PROVIDER_OOM_CONTAINMENT=0)

    /// Current sampled observation shared by the periodic timer, the kernel
    /// pressure dispatch source and the immediate startup tick.
    ///
    /// Samples reclaimable headroom directly (immune to
    /// `DARKBLOOM_MEMORY_AVAILABILITY=free-only`) and falls back to `.max` on
    /// `host_statistics64` failure so a transient sampling failure never
    /// triggers false `.shedding` or active-request cancellation.
    nonisolated internal static func currentOOMMemorySample(
        kernelOverride: MemoryPressureLevel? = nil,
        availableBytesProvider: () -> UInt64? = { SystemMemory.reclaimableAvailableBytes() }
    ) -> OOMMemorySample {
        let level = kernelOverride ?? MemoryPressureMonitor.currentKernelLevel() ?? .normal
        let active = UInt64(max(0, MLX.Memory.activeMemory))
        let peak = UInt64(max(0, MLX.Memory.peakMemory))
        let cache = UInt64(max(0, MLX.Memory.cacheMemory))
        return OOMMemorySample(
            nowMs: OOMContainmentClock.monotonicNowMs(),
            kernelLevel: level,
            availableBytes: availableBytesProvider() ?? .max,
            physicalBytes: ProcessInfo.processInfo.physicalMemory,
            footprintBytes: OOMContainmentProcessMemory.footprintBytes(),
            mlxActiveBytes: active,
            mlxPeakBytes: peak,
            mlxCacheBytes: cache)
    }

    /// Replaces the parent memory-protection path when the switch is on.
    /// Launch detection updates the bounded OOM journal and may start in
    /// crash-loop admission backoff; the controller then samples fresh headroom
    /// on its timer and applies the containment ladder.
    internal func startOOMContainment(
        markerURL: URL,
        lastScanURL: URL,
        diagnosticReportsDirs: [URL],
        journalURL: URL = OOMContainmentJournalStore.defaultURL()
    ) {
        let policy = OOMContainmentPolicy.standard(physicalBytes: ProcessInfo.processInfo.physicalMemory)
        let now = Date()
        let since = OOMDetector.loadLastScan(at: lastScanURL) ?? now.addingTimeInterval(-24 * 3600)
        let detection = OOMContainmentDetector.detectOnLaunch(
            markerURL: markerURL,
            diagnosticReportsDirs: diagnosticReportsDirs,
            journalURL: journalURL,
            since: since,
            now: now,
            policy: policy)
        for finding in detection.findings {
            var fields: [String: AnyCodableValue] = [
                "detector": .string("containment"),
                "detect_source": .string(finding.source),
            ]
            if let reason = finding.reason { fields["reason"] = .string(reason) }
            if let peak = finding.peakMemoryBytes { fields["peak_memory_bytes"] = .int64(Int64(clamping: peak)) }
            if let report = finding.reportName { fields["report"] = .string(report) }
            if let state = finding.markerState { fields["marker_state"] = .string(state) }
            if let minAvailable = finding.minAvailableBytes {
                fields["min_available_bytes"] = .int64(Int64(clamping: minAvailable))
            }
            TelemetryClient.shared.emit(
                kind: .oom, severity: .error, message: finding.message, fields: fields)
            logger.error("OOM detected on launch: \(finding.message)")
        }
        if detection.hadNonMemoryCrashReport {
            logger.notice(.previousRunCrashed)
        }
        OOMDetector.saveLastScan(now, at: lastScanURL)

        let reclaim: @Sendable () -> Void = { [nativeMiMoRegistry, memoryOnlyPool = kvBudget.memoryOnlyPool] in
            memoryOnlyPool.releaseAll(reason: .pressure)
            guard ProviderLoop.nativeProcessAllowsReclamation(),
                !nativeMiMoRegistry.hasRetainedFault,
                !nativeMiMoRegistry.hasUnretiredClosingTransactions
            else { return }
            CBv2RetainedKVSegments.requestRelease()
            MLX.Memory.clearCache()
        }
        let writeMarker: @Sendable (OOMContainmentMarker) -> Void = { marker in
            OOMContainmentMarker.write(marker, to: markerURL)
        }
        let clearMarker: @Sendable () -> Void = {
            OOMContainmentMarker.clear(at: markerURL)
        }
        let cancelActive: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            Task { await self.cancelAllInflightForOOMContainment() }
        }
        let emit: @Sendable (OOMContainmentEvent, OOMContainmentState, OOMMemorySample) -> Void = {
            [weak self] event, state, sample in
            TelemetryClient.shared.emit(
                kind: .oom,
                severity: event.severity,
                message: event.message,
                fields: [
                    "detector": .string("containment"),
                    "containment_event": .string(event.rawValue),
                    "containment_state": .string(state.rawValue),
                    "available_bytes": .int64(Int64(clamping: sample.availableBytes)),
                    "peak_footprint_bytes": .int64(Int64(clamping: sample.footprintBytes)),
                    "mlx_peak_bytes": .int64(Int64(clamping: sample.mlxPeakBytes)),
                ])
            guard let self else { return }
            Task { await self.announceMemoryRefusalChange() }
        }
        let recordJournal: @Sendable (OOMContainmentJournal.Entry) -> Void = { entry in
            OOMContainmentJournalStore.append(entry, to: journalURL)
        }
        let hooks = OOMContainmentHooks(
            reclaimCache: reclaim,
            writeMarker: writeMarker,
            clearMarker: clearMarker,
            cancelActiveRequests: cancelActive,
            emit: emit,
            recordJournal: recordJournal)
        let controller = OOMContainmentController(
            policy: policy,
            startupBackoffMs: detection.startupBackoffMs,
            nowMs: OOMContainmentClock.monotonicNowMs(),
            hooks: hooks)
        reportMemoryRefusalsInHeartbeat(from: controller)
        let pressureSignalsOn = ProviderPressureSignals.isEnabled(config: loopConfig.config)
        let sampleProvider: @Sendable () -> OOMMemorySample = { [weak self, lastMemoryPressureLevel] in
            let sample = ProviderLoop.currentOOMMemorySample()
            if lastMemoryPressureLevel.value != sample.kernelLevel {
                lastMemoryPressureLevel.value = sample.kernelLevel
                if pressureSignalsOn, let self {
                    Task { await self.refreshPressureSignal() }
                }
            }
            return sample
        }
        controller.startSampling(sampleProvider: sampleProvider)
        _ = controller.tick(sampleProvider())

        let monitor = makeOOMContainmentMonitor(
            controller: controller,
            pressureSignalsOn: pressureSignalsOn)
        monitor.start()
        self.memoryPressureMonitor = monitor
        logger.info("OOM containment active (sampled pressure state machine, marker, journal)")
    }

    /// Builds the `MemoryPressureMonitor` wired to the OOM containment
    /// controller while mirroring kernel pressure transitions into
    /// `lastMemoryPressureLevel` (for heartbeat telemetry) and
    /// `refreshPressureSignal()` (when pressure signals are enabled).
    internal func makeOOMContainmentMonitor(
        controller: OOMContainmentController,
        pressureSignalsOn: Bool,
        sampleBuilder: @escaping @Sendable (MemoryPressureLevel) -> OOMMemorySample = { level in
            ProviderLoop.currentOOMMemorySample(kernelOverride: level)
        }
    ) -> MemoryPressureMonitor {
        let monitor = MemoryPressureMonitor(
            clearCache: {},
            writeMarker: { _ in },
            emit: { _, _ in },
            onLevel: { [weak self, lastMemoryPressureLevel] level in
                lastMemoryPressureLevel.value = level
                _ = controller.tick(sampleBuilder(level))
                guard pressureSignalsOn, let self else { return }
                Task { await self.refreshPressureSignal() }
            })
        monitor.oomContainment = controller
        return monitor
    }

    /// Lets heartbeats say `draining` while `controller` refuses new work, so
    /// the coordinator sends it elsewhere instead of trying again after each
    /// refusal. Nothing else changes: running requests, loaded models, saved
    /// prompts and local requests are untouched. `serving` or `idle` comes
    /// back with admission, after the protection's own calm hold
    /// (`recoveryHoldMs`).
    ///
    /// A cluster member keeps its earlier heartbeat: a leader's plain drain
    /// ends the pair's reward time at the coordinator.
    internal func reportMemoryRefusalsInHeartbeat(
        from controller: OOMContainmentController,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard !isClusterMember, OOMContainment.reportsRefusalInHeartbeat(environment: environment) else {
            state.memoryProtectionRefuses = nil
            return
        }
        state.memoryProtectionRefuses = { [weak controller] in
            controller?.admissionRefusal(nowMs: OOMContainmentClock.monotonicNowMs()) != nil
        }
        memoryRefusalAnnounced = state.memoryProtectionRefuses?() ?? false
    }

    /// Sends one event heartbeat when refusing starts or ends. Changes inside
    /// a refusal (shedding, containing, recovering) send none.
    internal func announceMemoryRefusalChange() async {
        guard let refuses = state.memoryProtectionRefuses?(), refuses != memoryRefusalAnnounced else { return }
        memoryRefusalAnnounced = refuses
        await coordinatorClient?.sendEventHeartbeat()
    }

    /// Cancels every active request once under sustained critical pressure so
    /// KV/activation buffers free before macOS jetsam kills the process.
    ///
    /// Unlike `cancelAllInflight(cause:)` (which wipes every tracking map on
    /// coordinator connection loss), OOM containment runs on a live WebSocket:
    /// it snapshots active request IDs across both `inflightTasks` and
    /// `requestToModel` (excluding engine-v2 recovery pins), marks pre-output
    /// tokens with `giveWay()` so they emit retryable `503 draining` instead of
    /// unverified `499` or silently dropping after `ensureModelLoaded`, and
    /// cancels each request individually without clearing live actor tracking
    /// maps across suspensions. Requests already past first output refuse
    /// `giveWay()` and settle partial usage via `inference_complete` under
    /// `.stoppedOnThisMac`.
    internal func cancelAllInflightForOOMContainment() async {
        logger.error("OOM containment: cancelling active requests under sustained critical memory pressure")
        let requestIDs = Set(inflightTasks.keys)
            .union(requestToModel.keys.filter { !$0.hasPrefix(Self.engineV2RecoveryPinPrefix) })
        for requestID in requestIDs.sorted() {
            guard inflightTasks[requestID] != nil || requestToModel[requestID] != nil else { continue }
            _ = cancellationRegistry.token(for: requestID)?.giveWay()
            await handleCancellation(
                requestId: requestID,
                receivedFromCoordinator: false,
                localCause: .stoppedOnThisMac)
        }
    }

    /// Admission gate placed after the parent drain and pressure-shedding
    /// gates. Returns false immediately when the switch is off (no controller).
    @discardableResult
    internal func rejectIfOOMContainment(
        requestId: String,
        send: SendHandle,
        lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer
    ) -> Bool {
        guard let controller = memoryPressureMonitor?.oomContainment,
            let refusal = controller.admissionRefusal(nowMs: OOMContainmentClock.monotonicNowMs())
        else { return false }
        let retryAfter = max(1, refusal.retryAfterMs)
        let base = Self.drainRefusal(modelId: nil, published: state.publishedCapacity)
        let failure = InferenceFailure(
            code: base.code,
            statusCode: base.statusCode,
            errorReason: base.errorReason,
            terminalCause: base.terminalCause,
            attemptUsage: base.attemptUsage,
            rejectionReason: base.rejectionReason,
            availableTokenBudget: base.availableTokenBudget,
            feasibleAfterMs: base.feasibleAfterMs ?? retryAfter,
            capacitySeq: base.capacitySeq,
            toolCheck: base.toolCheck,
            refusal: base.refusal,
            retryAfterMs: retryAfter,
            shedReason: refusal.reason)
        lookupReceiptFinalizer.sendTerminal(
            .inferenceError(
                requestId: requestId,
                failure: failure,
                profile: inflightProfiles[requestId]),
            fallbackFailure: .capacity,
            send: send)
        logger.info(
            "[\(requestId)] OOM containment admission refusal state=\(refusal.state.rawValue) retry_after_ms=\(retryAfter)")
        return true
    }

    /// Test seam: attach a controller without starting clocks, timers or file I/O.
    internal func setOOMContainmentForTesting(_ controller: OOMContainmentController?) {
        if let controller {
            if memoryPressureMonitor == nil {
                memoryPressureMonitor = MemoryPressureMonitor(
                    clearCache: {}, writeMarker: { _ in }, emit: { _, _ in })
            }
            memoryPressureMonitor?.oomContainment = controller
        } else {
            memoryPressureMonitor?.oomContainment = nil
        }
    }

    internal func oomContainmentSnapshotForTesting() -> OOMContainmentController.Snapshot? {
        memoryPressureMonitor?.oomContainment?.snapshot()
    }
}
