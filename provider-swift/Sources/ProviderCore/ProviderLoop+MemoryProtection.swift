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

internal enum SleepTeardownOutcome: Sendable, Equatable {
    case completed
    case timedOut
}

/// Retains the single sleep teardown task across repeated power callbacks and
/// records synchronous sleep initiation and completion waiters without actor hops.
internal final class SleepTeardownState: @unchecked Sendable {
    private let lock = NSLock()
    private var initiated = false
    private var completed = false
    private var task: Task<Void, Never>?
    private var waiters: [ObjectIdentifier: DispatchSemaphore] = [:]

    var isSleepInitiated: Bool { lock.withLock { initiated } }
    var isCompleted: Bool { lock.withLock { completed } }

    func startOrJoin(launch: () -> Task<Void, Never>) -> DispatchSemaphore? {
        lock.withLock {
            initiated = true
            if completed { return nil }
            if task == nil {
                task = launch()
            }
            let waiter = DispatchSemaphore(value: 0)
            waiters[ObjectIdentifier(waiter)] = waiter
            return waiter
        }
    }

    func removeWaiter(_ waiter: DispatchSemaphore) {
        lock.withLock { _ = waiters.removeValue(forKey: ObjectIdentifier(waiter)) }
    }

    func markCompleted() {
        let pending: [DispatchSemaphore] = lock.withLock {
            completed = true
            task = nil
            let pending = Array(waiters.values)
            waiters.removeAll()
            return pending
        }
        for waiter in pending { waiter.signal() }
    }

    func activeTask() -> Task<Void, Never>? {
        lock.withLock { task }
    }
}

extension ProviderLoop {
    // MARK: - Memory protection

    internal var systemSleepRelease: SystemSleepRelease? {
        memoryPressureMonitor?.systemSleepRelease
    }

    @discardableResult
    internal nonisolated func handleSystemWillSleep(timeout: Duration = .seconds(10)) -> SleepTeardownOutcome {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        keyPair.wipe()
        kvBudget.memoryOnlyPool.releaseAll(reason: .sleep)
        localResponseTracker.closeForGood()
        guard let waiter = sleepTeardownState.startOrJoin(launch: {
            Task.detached(priority: .userInitiated) { [self] in
                await self.performSleepTeardown()
                self.sleepTeardownState.markCompleted()
            }
        }) else {
            return .completed
        }
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let seconds = max(0, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
        let result = waiter.wait(timeout: .now() + seconds)
        sleepTeardownState.removeWaiter(waiter)
        if result == .timedOut && !sleepTeardownState.isCompleted {
            logger.warning("Provider request teardown exceeded the system sleep deadline; cleanup continues in background")
            return .timedOut
        }
        return .completed
    }

    internal nonisolated func waitForSleepTeardownCompletionForTesting() async {
        if let task = sleepTeardownState.activeTask() {
            await task.value
        }
    }

    internal nonisolated func sleepPrivacySnapshotForTesting() -> (
        keyWiped: Bool,
        localAdmissionClosed: Bool,
        sleepInitiated: Bool,
        sleepCompleted: Bool
    ) {
        let localClosed: Bool
        do {
            let lease = try localResponseTracker.admit()
            lease.release()
            localClosed = false
        } catch {
            localClosed = true
        }
        return (
            keyWiped: keyPair.isWiped,
            localAdmissionClosed: localClosed,
            sleepInitiated: sleepTeardownState.isSleepInitiated,
            sleepCompleted: sleepTeardownState.isCompleted
        )
    }

    internal func setSleepTeardownHooksForTesting(
        coordinatorShutdown: (@Sendable () async -> Void)? = nil,
        clearCache: (@Sendable () -> Void)? = nil
    ) {
        sleepTeardownCoordinatorShutdownForTesting = coordinatorShutdown
        sleepTeardownClearCacheForTesting = clearCache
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
        if let shutdownHook = sleepTeardownCoordinatorShutdownForTesting {
            await shutdownHook()
        } else {
            await coordinatorClient?.shutdown()
        }
        for task in requests {
            task.cancel()
            await task.value
        }
        await localServer?.value
        kvBudget.memoryOnlyPool.releaseAll(reason: .sleep)
        CBv2RetainedKVSegments.requestRelease()
        if let clearCacheHook = sleepTeardownClearCacheForTesting {
            clearCacheHook()
        } else if nativeMiMoAllowsReclamation() {
            MLX.Memory.clearCache()
        }
        await ReleasedBufferWipe.flushAsync()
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

        if OOMContainment.isEnabled(config: loopConfig.config) {
            startOOMContainment(
                markerURL: markerURL,
                lastScanURL: lastScanURL,
                diagnosticReportsDirs: diagnosticReportsDirs)
            return
        }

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

        let pressureSignalsOn = ProviderPressureSignals.isEnabled(config: loopConfig.config)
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
            onLevel: { [weak self, lastMemoryPressureLevel] level in
                lastMemoryPressureLevel.value = level
                guard pressureSignalsOn, let self else { return }
                Task { await self.refreshPressureSignal() }
            })
        monitor.systemSleepRelease = SystemSleepRelease { [weak self] in _ = self?.handleSystemWillSleep() }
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
