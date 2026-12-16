import Foundation

extension GlobalKVCacheBudget {
    /// Category accounting snapshot when `DARKBLOOM_UNIFIED_MEMORY_BUDGET` is
    /// enabled at process-ledger construction; nil on the parent path.
    nonisolated func unifiedMemoryBudgetSnapshot() -> UnifiedMemoryBudget.Snapshot? {
        processLedger.unifiedBudgetSnapshot()
    }
}
