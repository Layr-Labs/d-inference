// Copyright © 2026 Eigen Labs.

import Foundation
#if canImport(os)
import os
#endif

extension EngineV2Bridge {
    #if canImport(os)
    private static let ssdStatsLogger = Logger(
        subsystem: BuildEnvironment.current.logSubsystem, category: "prefix_cache")
    #endif

    /// Default cadence for refreshing `BackendSlotCapacity.prefixCache`
    /// telemetry (15s instead of 120s so coordinator routing sees fresh prefix-
    /// cache hit/write/eviction counts promptly).
    static let defaultPrefixCacheTelemetryRefreshIntervalSecs = 15

    /// Resolve the telemetry refresh interval in seconds. Honors
    /// `DARKBLOOM_PREFIX_CACHE_STATS_INTERVAL_SECS` when explicitly configured
    /// (`0` disables the task; any positive integer overrides the cadence),
    /// otherwise defaults to ``defaultPrefixCacheTelemetryRefreshIntervalSecs``
    /// (15s).
    static func prefixCacheTelemetryIntervalSecs(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        guard let raw = environment[PrefixCachePolicy.statsIntervalEnvironmentFlag],
            let parsed = Int(raw), parsed >= 0
        else {
            return defaultPrefixCacheTelemetryRefreshIntervalSecs
        }
        return parsed
    }

    /// Publishes fresh snapshots from the slot's accepted durable cache both
    /// immediately on SSD write/evict completions (event-driven) and on a
    /// periodic fallback cadence (`intervalSecs`, default 15s). Owns no cache
    /// arrays and ends when the store closes or the bridge stops.
    func startSSDPrefixCacheStatsLogger(
        intervalSecs: Int = EngineV2Bridge.prefixCacheTelemetryIntervalSecs()
    ) {
        prefixCacheStatsTask?.cancel()
        prefixCacheStatsTask = nil
        ssdHybridCheckpointStore?.statsBox.setOnWriteOrEvict(nil)
        ssdPrefixCache?.statsBox.setOnWriteOrEvict(nil)
        guard intervalSecs > 0 else { return }
        let telemetry = prefixCacheTelemetry
        let snapshot: @Sendable () -> PrefixCacheTelemetry?
        let unregisterEventHook: @Sendable () -> Void
        if let store = ssdHybridCheckpointStore {
            snapshot = { [weak store] in
                guard let store, !store.isClosed else { return nil }
                return PrefixCacheTelemetry(complete: store.stats())
            }
            // Event-driven publish on SSD write/evict/drop/corrupt completions
            // (all `statsBox` mutations run outside `store.lock`, so checking
            // `!store.isClosed` and reading `stats()` is deadlock-free).
            let token = store.statsBox.setOnWriteOrEvict { [weak store, telemetry] in
                guard let store, !store.isClosed else { return }
                telemetry.publish(PrefixCacheTelemetry(complete: store.stats()))
            }
            unregisterEventHook = { [weak store] in
                store?.statsBox.clearOnWriteOrEvict(token: token)
            }
        } else if let cache = ssdPrefixCache {
            snapshot = { [weak cache] in
                guard let cache, !cache.isClosed else { return nil }
                return PrefixCacheTelemetry(attention: cache.stats())
            }
            let token = cache.statsBox.setOnWriteOrEvict { [weak cache, telemetry] in
                guard let cache, !cache.isClosed else { return }
                telemetry.publish(PrefixCacheTelemetry(attention: cache.stats()))
            }
            let scanObserver = cache.addOnScanReadyObserver { [weak cache, telemetry] in
                guard let cache, !cache.isClosed else { return }
                telemetry.publish(PrefixCacheTelemetry(attention: cache.stats()))
            }
            unregisterEventHook = { [weak cache] in
                cache?.statsBox.clearOnWriteOrEvict(token: token)
                cache?.removeOnScanReadyObserver(token: scanObserver.token)
            }
        } else { return }
        let model = modelId
        let initial = snapshot()
        if let initial { telemetry.publish(initial) }
        // Keep info-level log chatter bounded on idle boxes while refreshing
        // `telemetry` immediately on write/evict completions and every
        // `intervalSecs` (default 15s) as a periodic fallback.
        let logEveryTicks = max(1, PrefixCachePolicy.defaultStatsIntervalSecs / intervalSecs)
        prefixCacheStatsTask = Task.detached {
            defer { unregisterEventHook() }
            var lastLogged = initial
            var ticksSinceLog = 0
            while !Task.isCancelled {
                try? await taskSleep(.seconds(intervalSecs))
                guard !Task.isCancelled, let current = snapshot() else { return }
                telemetry.publish(current)
                ticksSinceLog += 1
                if current != lastLogged || ticksSinceLog >= logEveryTicks {
                    #if canImport(os)
                    let summary = String(describing: current)
                    Self.ssdStatsLogger.info(
                        "prefix cache stats (engine=v2, tier=ssd, model=\(model, privacy: .public)): \(summary, privacy: .public)")
                    #endif
                    lastLogged = current
                    ticksSinceLog = 0
                }
            }
        }
    }
}
