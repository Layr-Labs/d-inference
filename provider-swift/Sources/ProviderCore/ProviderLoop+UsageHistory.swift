extension ProviderLoop {
    /// Writes to `~/.darkbloom/usage-history.json` unless Sovereign Serving Mode
    /// was activated at startup (using the startup-injected flag rather than
    /// re-reading `ProcessInfo.environment` per request).
    func recordLocalUsage(_ record: ProviderUsageRecord) {
        guard SovereignUsageSanitizer.shouldWriteLocalUsageHistory(sovereignTier: sovereignModeActive) else {
            return
        }
        usageHistory.enqueue(record)
    }
}
