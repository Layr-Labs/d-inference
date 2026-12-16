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

    /// One low-rate snapshot from the slot's accepted durable cache. This task
    /// owns no cache arrays and ends when the store closes or the bridge stops.
    func startSSDPrefixCacheStatsLogger(
        intervalSecs: Int = EngineV2Bridge.prefixCacheTelemetryIntervalSecs()
    ) {
        prefixCacheStatsTask?.cancel()
        prefixCacheStatsTask = nil
        guard intervalSecs > 0 else { return }
        let snapshot: @Sendable () -> PrefixCacheTelemetry?
        if let store = ssdHybridCheckpointStore {
            snapshot = { [weak store] in
                guard let store, !store.isClosed else { return nil }
                return PrefixCacheTelemetry(complete: store.stats())
            }
        } else if let cache = ssdPrefixCache {
            snapshot = { [weak cache] in
                guard let cache, !cache.isClosed else { return nil }
                return PrefixCacheTelemetry(attention: cache.stats())
            }
        } else { return }
        let model = modelId
        let telemetry = prefixCacheTelemetry
        let initial = snapshot()
        if let initial { telemetry.publish(initial) }
        // Keep info-level log chatter bounded on idle boxes while still
        // refreshing `telemetry` every `intervalSecs` (default 15s) and
        // logging promptly whenever counters change.
        let logEveryTicks = max(1, PrefixCachePolicy.defaultStatsIntervalSecs / intervalSecs)
        prefixCacheStatsTask = Task.detached {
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
