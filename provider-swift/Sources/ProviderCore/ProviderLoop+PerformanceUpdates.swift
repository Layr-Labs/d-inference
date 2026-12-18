import Foundation

extension ProviderLoop {
    /// Prompt completion can precede output and terminal delivery by seconds.
    /// Rebuild from the current runtime roster, never from a callback's slot:
    /// a retiring/replaced bridge cannot republish its stale measurements.
    internal func startPerformanceRefreshMonitor() {
        performanceRefreshTask?.cancel()
        prefixCacheReadyTask?.cancel()
        let changes = engineV2Runtime.performanceUpdates.changes()
        performanceRefreshTask = Task { [weak self] in
            for await _ in changes {
                guard !Task.isCancelled, let self else { break }
                await self.refreshPerformanceCapacity()
            }
        }
        let readyChanges = engineV2Runtime.prefixCacheReadyUpdates.changes()
        prefixCacheReadyTask = Task { [weak self] in
            var isInitial = true
            for await _ in readyChanges {
                if isInitial {
                    isInitial = false
                    continue
                }
                guard !Task.isCancelled, let self else { break }
                await self.handlePrefixCacheScanReady()
            }
        }
    }

    internal func stopPerformanceRefreshMonitor() async {
        let task = performanceRefreshTask
        performanceRefreshTask = nil
        task?.cancel()
        let readyTask = prefixCacheReadyTask
        prefixCacheReadyTask = nil
        readyTask?.cancel()
        await task?.value
        await readyTask?.value
    }

    private func refreshPerformanceCapacity() async {
        guard !isShuttingDown else { return }
        await updateAggregateCapacity()
    }

    /// Refreshes the prefix-cache snapshot and sends an immediate event
    /// heartbeat when an attention-only `SSDPrefixCache` transitions
    /// `.pending -> .ready` on async disk-scan completion.
    internal func handlePrefixCacheScanReady() async {
        guard !isShuttingDown else { return }
        publishLoadedPrefixCacheSnapshot()
        await coordinatorClient?.sendEventHeartbeat()
    }
}
