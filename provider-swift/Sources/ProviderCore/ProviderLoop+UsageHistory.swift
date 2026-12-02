extension ProviderLoop {
    func recordLocalUsage(_ record: ProviderUsageRecord, sovereignTier: Bool = SovereignServingMode.isEnabled) {
        guard SovereignUsageSanitizer.shouldWriteLocalUsageHistory(sovereignTier: sovereignTier) else {
            return
        }
        usageHistory.enqueue(record)
    }
}
