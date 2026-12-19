import Foundation

/// Installed distributed listeners in one process share host admission across
/// native generations. This ledger charges the leader's local media
/// preprocessing and wire buffers (Qwen and GLM pairs alike); each worker
/// separately admits its complete native text/media quote.
enum DistributedMediaHostBudget {
    static let shared = GlobalKVCacheBudget()
}
