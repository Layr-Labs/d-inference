// Run with bash scripts/benchmarks/ssd-lru.sh <pre-change revision>.
// Measures real budget enforcement and index selection, excluding file I/O.
// Each store belongs to one synchronous benchmark run.
import Foundation

private final class Store: SSDEvictableStore, @unchecked Sendable {
    let index = SSDBlockIndex()
    let evictionRoot = URL(fileURLWithPath: "/")
    let ownsEvictionRoot = true
    var diskBytesOnDisk: Int { index.totalBytes }
    var victims: [Data] = []

    func oldestEntryAccess() -> Int64? { index.oldest()?.lastAccess }
    #if HAS_EVICTION_PASS
    func finishEvictionPass() { index.finishEvictionPass() }
    #endif

    func evictOldestEntry() -> Int {
        guard let entry = index.oldest() else { return 0 }
        victims.append(entry.tag16)
        return index.remove(tag16: entry.tag16)
    }

    func reconcileExternalRemovals() { fatalError("unexpected reconciliation") }
    func performExternalDestructiveChange(_ body: () -> Void) -> Bool { fatalError("unexpected mutation") }
    func retireOwnedEntries(_ urls: [URL], unusedSince: Int64?) -> Set<String> { fatalError("unexpected I/O") }
}

@main
private enum Benchmark {
    static func main() {
        for (count, removals, tieWidth) in [(4096, 1, 1), (4096, 2, 1), (4096, 5, 1), (4096, 16, 1), (4096, 1024, 1), (8192, 4096, 8)] {
            let tags = (0..<count).map { i in
                withUnsafeBytes(of: UInt64(i).bigEndian) { Data($0) + Data(repeating: 0, count: 8) }
            }
            var samples = [UInt64]()
            for iteration in 0...7 {
                let budget = SSDDiskBudget()
                let store = Store()
                budget.register(store)
                for i in tags.indices.reversed() {
                    store.index.insert(tag16: tags[i], fileBytes: 1, lastAccess: Int64(i / tieWidth))
                }
                let start = DispatchTime.now().uptimeNanoseconds
                let removed = budget.enforce(budgetBytes: count - removals)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                precondition(removed == removals && budget.evictionCount == removals)
                precondition(budget.totalBytes == count - removals)
                precondition(store.victims.elementsEqual(tags.prefix(removals)))
                if iteration > 0 { samples.append(elapsed) }
            }
            print("entries=\(count) removed=\(removals) tieWidth=\(tieWidth) median_us=\(Double(samples.sorted()[3]) / 1000)")
        }
    }
}
