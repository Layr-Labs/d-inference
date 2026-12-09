/// ProviderLoop -- OOM surfacing + live memory-pressure protection.
///
/// Consumes any prior-run OOM marker into telemetry and watches live memory
/// pressure (reclaim cache + drop a marker on critical for next-launch attribution).

import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXLMServer
import MLXVLM
#if canImport(os)
import os
#endif

extension ProviderLoop {
    // MARK: - Memory protection

    internal var systemSleepRelease: SystemSleepRelease? {
        memoryPressureMonitor?.systemSleepRelease
    }

    internal nonisolated func handleSystemWillSleep(timeout: Duration = .seconds(10)) {
        keyPair.wipe()
        kvBudget.memoryOnlyPool.releaseAll(reason: .sleep)
        localResponseTracker.closeForGood()
        let finished = DispatchSemaphore(value: 0)
        let started = ContinuousClock.now
        Task.detached(priority: .userInitiated) { [self] in
            await performSleepTeardown()
            finished.signal()
        }
        let remaining = ContinuousClock.now.duration(to: started.advanced(by: timeout)).components
        let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        if finished.wait(timeout: .now() + max(0, seconds)) == .timedOut {
            logger.warning("Provider request teardown exceeded the system sleep deadline")
            ReleasedBufferWipe.flush()
        }
    }

    internal func performSleepTeardown() async {
        // Close admission before any await. Shutting down the client ends this
        // serving run so a later process registers with a fresh endpoint key.
        if !servingDrain.refusingForServiceChange { beginServingDrain(owner: .lifecycle) }
        isShuttingDown = true
        let localServer = localServerTask
        stopLocalEndpoint()
        let requests = Array(inflightTasks.values)
        await cancelAllInflight(cause: .stoppedOnThisMac)
        await coordinatorClient?.shutdown()
        for task in requests {
            task.cancel()
            await task.value
        }
        await localServer?.value
        kvBudget.memoryOnlyPool.releaseAll(reason: .sleep)
        CBv2RetainedKVSegments.requestRelease()
        if nativeMiMoAllowsReclamation() { MLX.Memory.clearCache() }
        ReleasedBufferWipe.flush()
    }

    /// Surface any prior-run OOM (consume marker + scrape crash logs → oom
    /// telemetry) and watch live memory pressure (reclaim cache + drop a marker
    /// on critical so a kill before we can report it is attributed next launch).
    internal func startMemoryProtection(
        markerURL: URL = OOMDetector.defaultMarkerURL(),
        lastScanURL: URL = OOMDetector.defaultLastScanURL(),
        diagnosticReportsDirs: [URL] = OOMDetector.defaultDiagnosticReportsDirs()
    ) {
        do { try requireNativeMiMoProcessWorkAllowed() } catch { return }
        // Pin the MLX memory ceiling BEFORE any model weights are loaded (the
        // first big allocation happens in ensureModelLoaded → ModelContainerLoading,
        // which runs after this). Idempotent; StandaloneServer invokes the same
        // guard directly before its first load. See MLXMemoryGuard.
        MLXMemoryGuard.configureOnce(log: { [logger] limits in
            logger.info(
                "MLX memory ceiling: limit=\(limits.memoryLimitBytes / (1024 * 1024 * 1024))GB cache=\(limits.cacheLimitBytes / (1024 * 1024 * 1024))GB")
        })

        let now = Date()
        let since = OOMDetector.loadLastScan(at: lastScanURL) ?? now.addingTimeInterval(-24 * 3600)
        let findings = OOMDetector.detectOnLaunch(markerURL: markerURL, diagnosticReportsDirs: diagnosticReportsDirs, since: since)
        for finding in findings {
            var fields: [String: AnyCodableValue] = ["detect_source": .string(finding.source.rawValue)]
            if let reason = finding.reason { fields["reason"] = .string(reason) }
            if let peak = finding.peakMemoryBytes { fields["peak_memory_bytes"] = .int64(Int64(clamping: peak)) }
            if let report = finding.reportName { fields["report"] = .string(report) }
            TelemetryClient.shared.emit(
                kind: .oom, severity: .error, message: finding.message, fields: fields)
            logger.error("OOM detected on launch: \(finding.message)")
        }
        // A crash since the last scan of any darkbloom process (the provider or
        // a CLI command) that is not a memory kill (a trap such as an MLX
        // error's fatalError, a bad access): one fixed public line, so
        // `darkbloom logs` shows it. The summaries reach the operator only
        // through the user-initiated `darkbloom report` (`ReportCrashSummaries`).
        if !FatalCrashReport.scan(dirs: diagnosticReportsDirs, since: since).isEmpty {
            logger.notice(.previousRunCrashed)
        }
        // Advance the scan watermark only AFTER findings are handed to telemetry,
        // so a crash before this point re-scans the same reports next launch.
        OOMDetector.saveLastScan(now, at: lastScanURL)

        let monitor = MemoryPressureMonitor(
            clearCache: { [nativeMiMoRegistry, memoryOnlyPool = kvBudget.memoryOnlyPool] in
                // Host memory, so no native owner needs to agree first.
                memoryOnlyPool.releaseAll(reason: .pressure)
                guard ProviderLoop.nativeProcessAllowsReclamation(),
                    !nativeMiMoRegistry.hasRetainedFault,
                    !nativeMiMoRegistry.hasUnretiredClosingTransactions else { return }
                // Engines also drop retained free KV segments at their next step.
                CBv2RetainedKVSegments.requestRelease()
                MLX.Memory.clearCache()
            },
            writeMarker: { _ in
                let marker = OOMDetector.Marker(
                    pid: ProcessInfo.processInfo.processIdentifier,
                    epochSeconds: Date().timeIntervalSince1970,
                    peakMemoryBytes: UInt64(max(0, MLX.Memory.peakMemory)),
                    availableBytesAtEvent: SystemMemory.availableBytes() ?? 0)
                OOMDetector.writeMarker(marker, to: markerURL)
            },
            emit: { level, severity in
                TelemetryClient.shared.emit(
                    kind: .oom, severity: severity,
                    message: "memory pressure \(level.rawValue) — possible imminent OOM",
                    fields: [
                        "pressure": .string(level.rawValue),
                        "available_bytes": .int64(Int64(clamping: SystemMemory.availableBytes() ?? 0)),
                        "mlx_active_bytes": .int64(Int64(clamping: UInt64(max(0, MLX.Memory.activeMemory)))),
                    ])
            },
            // Profiler: remember the last level for the heartbeat's
            // `backend_capacity.telemetry.memory_pressure_level`.
            onLevel: { [lastMemoryPressureLevel] level in
                lastMemoryPressureLevel.value = level
            })
        monitor.systemSleepRelease = SystemSleepRelease { [weak self] in self?.handleSystemWillSleep() }
        monitor.start()
        self.memoryPressureMonitor = monitor
        switch HibernateModePosture.current() {
        case .safeMemoryOnly:
            logger.info("Sleep posture: hibernatemode 0")
        case .hibernationImageEnabled(let mode):
            logger.warning("Sleep posture: hibernatemode \(mode) can write RAM to disk")
        case .unknown:
            logger.warning("Sleep posture: hibernatemode is unknown")
        }
        logger.info("Memory protection active (OOM detection + pressure monitor)")
    }

}
