import Foundation
import Testing

@testable import ProviderCore

private let gib: UInt64 = 1024 * 1024 * 1024

private final class MemoryUsageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var active: UInt64
    private var cache: UInt64
    private var systemAvailable: UInt64

    init(active: UInt64 = 0, cache: UInt64 = 0, systemAvailable: UInt64 = 1_000 * gib) {
        self.active = active
        self.cache = cache
        self.systemAvailable = systemAvailable
    }

    func setActive(_ bytes: UInt64) { lock.withLock { active = bytes } }
    func setSystemAvailable(_ bytes: UInt64) { lock.withLock { systemAvailable = bytes } }

    var usage: ProcessMemoryLedger.Usage {
        lock.withLock {
            .init(activeBytes: active, cacheBytes: cache, systemAvailableBytes: systemAvailable)
        }
    }
}

private func makeLedger(
    capBytes: UInt64 = 100 * gib,
    reserveBytes: UInt64 = 10 * gib,
    environment: [String: String] = [UnifiedMemoryBudgetSwitch.environmentKey: "1"],
    usage: MemoryUsageBox = MemoryUsageBox()
) -> ProcessMemoryLedger {
    ProcessMemoryLedger(
        policy: .init(epoch: 1, capBytes: capBytes, reserveBytes: reserveBytes),
        readUsage: { usage.usage },
        environment: environment)
}

private func category(
    _ snapshot: UnifiedMemoryBudget.Snapshot, _ category: UnifiedMemoryBudget.Category
) -> UnifiedMemoryBudget.CategorySnapshot? {
    snapshot.categories.first { $0.category == category }
}

@Suite("Unified memory budget switch and arithmetic")
struct UnifiedMemoryBudgetPolicyTests {
    @Test func switchIsStrictOptIn() {
        let key = UnifiedMemoryBudgetSwitch.environmentKey
        #expect(!UnifiedMemoryBudgetSwitch.isEnabled(environment: [:]))
        #expect(!UnifiedMemoryBudgetSwitch.isEnabled(environment: [key: ""]))
        #expect(!UnifiedMemoryBudgetSwitch.isEnabled(environment: [key: "0"]))
        #expect(!UnifiedMemoryBudgetSwitch.isEnabled(environment: [key: "off"]))
        #expect(!UnifiedMemoryBudgetSwitch.isEnabled(environment: [key: "false"]))
        #expect(!UnifiedMemoryBudgetSwitch.isEnabled(environment: [key: "enabled"]))
        for value in ["1", "true", "TRUE", "on", " Yes "] {
            #expect(UnifiedMemoryBudgetSwitch.isEnabled(environment: [key: value]))
        }
        #expect(key == "DARKBLOOM_UNIFIED_MEMORY_BUDGET")
    }

    @Test func ceilingsUseIntegerFloorDivision() {
        #expect(UnifiedMemoryBudget.scale(0, basisPoints: 9_000) == 0)
        #expect(UnifiedMemoryBudget.scale(100 * gib, basisPoints: 0) == 0)
        #expect(UnifiedMemoryBudget.scale(100 * gib, basisPoints: 9_000) == 90 * gib)
        #expect(UnifiedMemoryBudget.scale(100 * gib, basisPoints: 2_000) == 20 * gib)
        // 9_999 * 3_333 / 10_000 = 3_332.6667 -> floor 3_332 (no float rounding).
        #expect(UnifiedMemoryBudget.scale(9_999, basisPoints: 3_333) == 3_332)
        // Large inputs stay exact floor arithmetic and 100% saturates without trapping.
        #expect(UnifiedMemoryBudget.scale(UInt64.max, basisPoints: 10_000) == UInt64.max)
        #expect(UnifiedMemoryBudget.scale(UInt64.max, basisPoints: 2_000) == 3_689_348_814_741_910_323)
        // Basis points above full scale clamp to 100%.
        let shares = UnifiedMemoryBudget.Shares(
            weightsBasisPoints: 20_000, kvCacheBasisPoints: 9_000,
            hostBufferBasisPoints: 2_000, nativeBasisPoints: 10_000)
        #expect(shares.weightsBasisPoints == 10_000)
        let policy = UnifiedMemoryBudget.Policy(epoch: 1, usableBytes: 90 * gib, shares: shares)
        #expect(policy.ceilingBytes(for: .weights) == 90 * gib)
        #expect(policy.ceilingBytes(for: .kvCache) == 81 * gib)
        #expect(policy.ceilingBytes(for: .hostBuffer) == 18 * gib)
        #expect(policy.ceilingBytes(for: .native) == 90 * gib)
    }

    @Test func usableBytesSaturatesAtZero() {
        #expect(UnifiedMemoryBudget.usableBytes(capBytes: 50 * gib, reserveBytes: 10 * gib) == 40 * gib)
        #expect(UnifiedMemoryBudget.usableBytes(capBytes: 10 * gib, reserveBytes: 10 * gib) == 0)
        #expect(UnifiedMemoryBudget.usableBytes(capBytes: 5 * gib, reserveBytes: 10 * gib) == 0)
    }

    @Test func snapshotUsesFixedCategoryOrder() {
        let ledger = makeLedger()
        let snapshot = ledger.unifiedBudgetSnapshot()
        #expect(snapshot?.categories.map(\.category) == UnifiedMemoryBudget.Category.allCases)
        #expect(UnifiedMemoryBudget.Category.allCases == [.weights, .kvCache, .hostBuffer, .native])
        #expect(snapshot?.policy.epoch == 1)
        #expect(snapshot?.policy.usableBytes == 90 * gib)
        #expect(snapshot?.totalChargedBytes == 0)
    }
}

@Suite("ProcessMemoryLedger unified budget")
struct ProcessMemoryLedgerUnifiedBudgetTests {
    @Test func switchedOffParentPathHasNoBudgetSnapshotOrCeiling() throws {
        let ledger = makeLedger(
            environment: [:],
            usage: MemoryUsageBox(active: 0))
        let owner = ledger.createOwner(category: .hostBuffer)
        let accepted = try ledger.replaceCharge(
            owner: owner.owner, expectedRevision: owner.revision,
            expectedPolicyEpoch: 1, chargedBytes: 30 * gib)
        #expect(accepted.chargedBytes == 30 * gib)
        #expect(ledger.unifiedBudgetSnapshot() == nil)
        #expect(ledger.snapshot().chargedBytes == 30 * gib)
    }

    @Test func switchedOffRestoresExactParentBoundary() throws {
        let memory = MemoryUsageBox(active: 45 * gib)
        let ledger = makeLedger(environment: [:], usage: memory)
        let fitting = ledger.createOwner(category: .hostBuffer)
        let accepted = try ledger.replaceCharge(
            owner: fitting.owner, expectedRevision: fitting.revision,
            expectedPolicyEpoch: 1, chargedBytes: 45 * gib)
        #expect(accepted.chargedBytes == 45 * gib)
        let over = ledger.createOwner(category: .hostBuffer)
        #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) {
            try ledger.replaceCharge(
                owner: over.owner, expectedRevision: over.revision,
                expectedPolicyEpoch: 1, chargedBytes: 1 * gib)
        }
    }

    @Test func hostBufferCeilingRefusesAndLeavesStateUnchanged() throws {
        let memory = MemoryUsageBox(active: 45 * gib)
        let ledger = makeLedger(usage: memory)
        let first = ledger.createOwner(category: .hostBuffer)
        let accepted = try ledger.replaceCharge(
            owner: first.owner, expectedRevision: first.revision,
            expectedPolicyEpoch: 1, chargedBytes: 18 * gib)
        #expect(accepted.chargedBytes == 18 * gib)
        let second = ledger.createOwner(category: .hostBuffer)
        #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) {
            try ledger.replaceCharge(
                owner: second.owner, expectedRevision: second.revision,
                expectedPolicyEpoch: 1, chargedBytes: 512 * 1024 * 1024)
        }
        #expect(ledger.state(for: second.owner)?.chargedBytes == 0)
        let snapshot = ledger.unifiedBudgetSnapshot()
        #expect(category(snapshot!, .hostBuffer)?.chargedBytes == 18 * gib)
        #expect(category(snapshot!, .hostBuffer)?.refusalCount == 1)
        #expect(snapshot?.totalChargedBytes == 18 * gib)
        // KV is a separate class and keeps its own ceiling and global headroom.
        let kv = ledger.createOwner(category: .kvCache)
        let acceptedKV = try ledger.replaceCharge(
            owner: kv.owner, expectedRevision: kv.revision,
            expectedPolicyEpoch: 1, chargedBytes: 20 * gib)
        #expect(acceptedKV.chargedBytes == 20 * gib)
        #expect(ledger.unifiedBudgetSnapshot()?.totalChargedBytes == 38 * gib)
    }

    @Test func refusalDoesNotChangeOwnerRevisionAndGrowthSucceedsAfterRelease() throws {
        let ledger = makeLedger(usage: MemoryUsageBox(active: 45 * gib))
        let owner = ledger.createOwner(category: .hostBuffer)
        _ = try ledger.replaceCharge(
            owner: owner.owner, expectedRevision: owner.revision,
            expectedPolicyEpoch: 1, chargedBytes: 18 * gib)
        let other = ledger.createOwner(category: .hostBuffer)
        #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) {
            try ledger.replaceCharge(
                owner: other.owner, expectedRevision: other.revision,
                expectedPolicyEpoch: 1, chargedBytes: 1 * gib)
        }
        #expect(ledger.state(for: other.owner)?.revision == other.revision)
        let zero = try ledger.replaceCharge(
            owner: owner.owner, expectedRevision: ledger.state(for: owner.owner)!.revision,
            expectedPolicyEpoch: 0, chargedBytes: 0)
        _ = ledger.retire(owner.owner)
        #expect(zero.chargedBytes == 0)
        let accepted = try ledger.replaceCharge(
            owner: other.owner, expectedRevision: other.revision,
            expectedPolicyEpoch: 1, chargedBytes: 1 * gib)
        #expect(accepted.chargedBytes == 1 * gib)
    }

    @Test func weightsCeilingRefusesWhileNativeStaysElastic() throws {
        let ledger = makeLedger()
        let weights = ledger.createOwner(category: .weights)
        #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) {
            try ledger.replaceCharge(
                owner: weights.owner, expectedRevision: weights.revision,
                expectedPolicyEpoch: 1, chargedBytes: 82 * gib)
        }
        let native = ledger.createOwner(category: .native)
        let accepted = try ledger.replaceCharge(
            owner: native.owner, expectedRevision: native.revision,
            expectedPolicyEpoch: 1, chargedBytes: 82 * gib)
        #expect(accepted.chargedBytes == 82 * gib)
        #expect(ledger.unifiedBudgetSnapshot()?.totalChargedBytes == 82 * gib)
    }

    @Test func materializationWithdrawalAndRetirementTrackClassTotals() throws {
        let ledger = makeLedger()
        let weights = ledger.createOwner(category: .weights)
        var state = try ledger.replaceCharge(
            owner: weights.owner, expectedRevision: weights.revision,
            expectedPolicyEpoch: 1, chargedBytes: 20 * gib)
        state = try ledger.recordMaterialization(
            owner: state.owner, expectedRevision: state.revision, materializedBytes: 15 * gib)
        var snapshot = ledger.unifiedBudgetSnapshot()
        #expect(category(snapshot!, .weights)?.chargedBytes == 20 * gib)
        #expect(category(snapshot!, .weights)?.materializedBytes == 15 * gib)
        #expect(category(snapshot!, .weights)?.unmaterializedBytes == 5 * gib)
        #expect(ledger.retire(state.owner) == .draining(chargedBytes: 20 * gib, materializedBytes: 15 * gib))
        snapshot = ledger.unifiedBudgetSnapshot()
        #expect(category(snapshot!, .weights)?.ownerCount == 1)
        #expect(category(snapshot!, .weights)?.closingOwnerCount == 1)
        var current = ledger.state(for: state.owner)!
        let withdrawn = try ledger.withdrawCoverage(owner: current.owner, bytes: 5 * gib)
        current = try ledger.replaceCharge(
            owner: withdrawn.owner, expectedRevision: withdrawn.revision,
            expectedPolicyEpoch: 0, chargedBytes: 10 * gib)
        snapshot = ledger.unifiedBudgetSnapshot()
        #expect(category(snapshot!, .weights)?.chargedBytes == 10 * gib)
        #expect(category(snapshot!, .weights)?.materializedBytes == 10 * gib)
        #expect(category(snapshot!, .weights)?.closingOwnerCount == 1)
        let drainedCoverage = try ledger.withdrawCoverage(owner: current.owner, bytes: 10 * gib)
        _ = try ledger.replaceCharge(
            owner: drainedCoverage.owner, expectedRevision: drainedCoverage.revision,
            expectedPolicyEpoch: 0, chargedBytes: 0)
        snapshot = ledger.unifiedBudgetSnapshot()
        #expect(category(snapshot!, .weights)?.ownerCount == 0)
        #expect(category(snapshot!, .weights)?.chargedBytes == 0)
        #expect(category(snapshot!, .weights)?.materializedBytes == 0)
        #expect(snapshot?.totalChargedBytes == 0)
    }

    @Test func policyShrinkClassDebtRefusesGrowthParentWouldAdmit() throws {
        let memory = MemoryUsageBox()
        let ledger = makeLedger(usage: memory)
        let weights = ledger.createOwner(category: .weights)
        var state = try ledger.replaceCharge(
            owner: weights.owner, expectedRevision: weights.revision,
            expectedPolicyEpoch: 1, chargedBytes: 60 * gib)
        state = try ledger.recordMaterialization(
            owner: state.owner, expectedRevision: state.revision, materializedBytes: 60 * gib)
        memory.setActive(60 * gib)
        // usable 62 GiB, weights ceiling floor(62 * 0.9) = 55.8 GiB, debt 4.2 GiB.
        #expect(ledger.updatePolicy(.init(epoch: 2, capBytes: 72 * gib, reserveBytes: 10 * gib)))
        let ceiling = UnifiedMemoryBudget.scale(62 * gib, basisPoints: 9_000)
        var snapshot = ledger.unifiedBudgetSnapshot()
        #expect(category(snapshot!, .weights)?.ceilingBytes == ceiling)
        #expect(category(snapshot!, .weights)?.debtBytes == 60 * gib - ceiling)
        #expect(snapshot?.globalDebtBytes == 0)
        // Parent headroom is 2 GiB (72 - 60 active - 10 reserve), so the parent
        // ledger alone would admit a 1 GiB growth; the weights ceiling refuses it.
        #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) {
            try ledger.replaceCharge(
                owner: state.owner, expectedRevision: state.revision,
                expectedPolicyEpoch: 2, chargedBytes: 61 * gib)
        }
        let withdrawn = try ledger.withdrawCoverage(owner: state.owner, bytes: 5 * gib)
        let reduced = try ledger.replaceCharge(
            owner: withdrawn.owner, expectedRevision: withdrawn.revision,
            expectedPolicyEpoch: 0, chargedBytes: 55 * gib)
        snapshot = ledger.unifiedBudgetSnapshot()
        #expect(reduced.chargedBytes == 55 * gib)
        #expect(category(snapshot!, .weights)?.debtBytes == 0)
        memory.setActive(55 * gib)
        #expect(ledger.updatePolicy(.init(epoch: 3, capBytes: 80 * gib, reserveBytes: 10 * gib)))
        let grown = try ledger.replaceCharge(
            owner: reduced.owner, expectedRevision: reduced.revision,
            expectedPolicyEpoch: 3, chargedBytes: 56 * gib)
        #expect(grown.chargedBytes == 56 * gib)
    }

    @Test func closingOwnerStaysCountedUntilChargeDrains() throws {
        let ledger = makeLedger()
        let host = ledger.createOwner(category: .hostBuffer)
        var state = try ledger.replaceCharge(
            owner: host.owner, expectedRevision: host.revision,
            expectedPolicyEpoch: 1, chargedBytes: 4 * gib)
        #expect(ledger.retire(state.owner) == .draining(chargedBytes: 4 * gib, materializedBytes: 0))
        var snapshot = ledger.unifiedBudgetSnapshot()
        #expect(category(snapshot!, .hostBuffer)?.ownerCount == 1)
        #expect(category(snapshot!, .hostBuffer)?.closingOwnerCount == 1)
        #expect(throws: ProcessMemoryLedger.Refusal.ownerClosing) {
            try ledger.replaceCharge(
                owner: state.owner, expectedRevision: ledger.state(for: state.owner)!.revision,
                expectedPolicyEpoch: 1, chargedBytes: 5 * gib)
        }
        state = try ledger.replaceCharge(
            owner: state.owner, expectedRevision: ledger.state(for: state.owner)!.revision,
            expectedPolicyEpoch: 0, chargedBytes: 0)
        snapshot = ledger.unifiedBudgetSnapshot()
        #expect(category(snapshot!, .hostBuffer)?.ownerCount == 0)
        #expect(category(snapshot!, .hostBuffer)?.closingOwnerCount == 0)
        #expect(snapshot?.totalChargedBytes == 0)
    }

    @Test func policyShrinkReportsDebtBlocksGrowthAndAllowsReductions() throws {
        let memory = MemoryUsageBox()
        let ledger = makeLedger(usage: memory)
        let weights = ledger.createOwner(category: .weights)
        var w = try ledger.replaceCharge(
            owner: weights.owner, expectedRevision: weights.revision,
            expectedPolicyEpoch: 1, chargedBytes: 60 * gib)
        w = try ledger.recordMaterialization(
            owner: w.owner, expectedRevision: w.revision, materializedBytes: 60 * gib)
        memory.setActive(60 * gib)
        let kv = ledger.createOwner(category: .kvCache)
        _ = try ledger.replaceCharge(
            owner: kv.owner, expectedRevision: kv.revision,
            expectedPolicyEpoch: 1, chargedBytes: 20 * gib)
        #expect(ledger.updatePolicy(.init(epoch: 2, capBytes: 80 * gib, reserveBytes: 10 * gib)))
        var snapshot = ledger.unifiedBudgetSnapshot()
        #expect(snapshot?.policy.usableBytes == 70 * gib)
        #expect(snapshot?.globalDebtBytes == 10 * gib)
        #expect(category(snapshot!, .weights)?.ceilingBytes == 63 * gib)
        #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) {
            try ledger.replaceCharge(
                owner: weights.owner, expectedRevision: w.revision,
                expectedPolicyEpoch: 2, chargedBytes: 61 * gib)
        }
        // Recheck honors the shrunk class/global budget too.
        #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) {
            try ledger.recheckCharge(
                owner: weights.owner, expectedRevision: w.revision, expectedPolicyEpoch: 2)
        }
        let kvState = ledger.state(for: kv.owner)!
        _ = try ledger.replaceCharge(
            owner: kv.owner, expectedRevision: kvState.revision,
            expectedPolicyEpoch: 0, chargedBytes: 5 * gib)
        snapshot = ledger.unifiedBudgetSnapshot()
        #expect(snapshot?.globalDebtBytes == 0)
        #expect(snapshot?.totalChargedBytes == 65 * gib)
    }

    @Test func closingOwnerChargeCanReduceBelowMaterializedAfterWithdrawal() throws {
        let ledger = makeLedger()
        let weights = ledger.createOwner(category: .weights)
        var w = try ledger.replaceCharge(
            owner: weights.owner, expectedRevision: weights.revision,
            expectedPolicyEpoch: 1, chargedBytes: 60 * gib)
        w = try ledger.recordMaterialization(
            owner: w.owner, expectedRevision: w.revision, materializedBytes: 60 * gib)
        #expect(throws: ProcessMemoryLedger.Refusal.invalidCoverage) {
            try ledger.replaceCharge(
                owner: w.owner, expectedRevision: w.revision,
                expectedPolicyEpoch: 0, chargedBytes: 40 * gib)
        }
        let withdrawn = try ledger.withdrawCoverage(owner: w.owner, bytes: 20 * gib)
        let reduced = try ledger.replaceCharge(
            owner: w.owner, expectedRevision: withdrawn.revision,
            expectedPolicyEpoch: 0, chargedBytes: 40 * gib)
        #expect(reduced.chargedBytes == 40 * gib)
        #expect(reduced.materializedBytes == 40 * gib)
    }

    @Test func hugeChargeRefusesWithoutTrapping() {
        let ledger = makeLedger()
        let owner = ledger.createOwner(category: .native)
        #expect(throws: ProcessMemoryLedger.Refusal.self) {
            try ledger.replaceCharge(
                owner: owner.owner, expectedRevision: owner.revision,
                expectedPolicyEpoch: 1, chargedBytes: UInt64.max)
        }
        #expect(ledger.snapshot().chargedBytes == 0)
        #expect(ledger.unifiedBudgetSnapshot()?.totalChargedBytes == 0)
    }

    @Test func concurrentOwnersKeepCategorySumsAndCeilings() async {
        let ledger = makeLedger(usage: MemoryUsageBox(active: 15 * gib))
        let categories: [UnifiedMemoryBudget.Category] = [.weights, .kvCache, .hostBuffer, .native]
        let snapshots = await withTaskGroup(of: [UnifiedMemoryBudget.Snapshot].self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var localSnapshots: [UnifiedMemoryBudget.Snapshot] = []
                    for iteration in 0..<80 {
                        let category = categories[(worker + iteration) % categories.count]
                        let owner = ledger.createOwner(category: category)
                        let amount = UInt64((iteration % 5) + 1) * 256 * 1024 * 1024
                        if var state = try? ledger.replaceCharge(
                            owner: owner.owner, expectedRevision: owner.revision,
                            expectedPolicyEpoch: 1, chargedBytes: amount) {
                            if iteration % 3 == 0,
                                let materialized = try? ledger.recordMaterialization(
                                    owner: state.owner, expectedRevision: state.revision,
                                    materializedBytes: amount / 2)
                            {
                                state = materialized
                            }
                            if let snapshot = ledger.unifiedBudgetSnapshot() {
                                localSnapshots.append(snapshot)
                            }
                            if state.materializedBytes > 0 {
                                _ = try? ledger.withdrawCoverage(
                                    owner: state.owner, bytes: state.materializedBytes)
                                if let refreshed = ledger.state(for: state.owner) { state = refreshed }
                            }
                            _ = try? ledger.replaceCharge(
                                owner: state.owner, expectedRevision: state.revision,
                                expectedPolicyEpoch: 0, chargedBytes: 0)
                        }
                        _ = ledger.retire(owner.owner)
                    }
                    return localSnapshots
                }
            }
            var all: [UnifiedMemoryBudget.Snapshot] = []
            for await chunk in group { all.append(contentsOf: chunk) }
            return all
        }
        #expect(!snapshots.isEmpty)
        for snapshot in snapshots {
            let sumCharged = snapshot.categories.reduce(UInt64(0)) {
                UnifiedMemoryBudget.saturatingAdd($0, $1.chargedBytes)
            }
            let sumMaterialized = snapshot.categories.reduce(UInt64(0)) {
                UnifiedMemoryBudget.saturatingAdd($0, $1.materializedBytes)
            }
            #expect(sumCharged == snapshot.totalChargedBytes)
            #expect(sumMaterialized == snapshot.totalMaterializedBytes)
            #expect(snapshot.totalChargedBytes <= snapshot.policy.usableBytes)
            #expect(snapshot.categories.allSatisfy { $0.chargedBytes <= $0.ceilingBytes && $0.debtBytes == 0 })
        }
        let final = ledger.unifiedBudgetSnapshot()!
        #expect(final.totalChargedBytes == 0)
        #expect(final.categories.allSatisfy { $0.chargedBytes == 0 && $0.ownerCount == 0 })
    }
}

@Suite("Unified memory budget simulation")
struct UnifiedMemoryBudgetSimulationTests {
    @Test func deterministicScenariosPassEveryCheck() {
        let receipt = UnifiedMemoryBudgetSimulation.runAll()
        #expect(receipt.allPassed)
        #expect(receipt.scenarios.count == 4)
        #expect(receipt.scenarios.allSatisfy { $0.passed && !$0.checks.isEmpty })
        let json = UnifiedMemoryBudgetSimulation.jsonString(receipt)
        #expect(json.contains("\"allPassed\" : true"))
        #expect(UnifiedMemoryBudgetSimulation.jsonString(receipt) == json)
    }

    @Test func hostBufferScenarioPreservesKVAdmissions() throws {
        let result = UnifiedMemoryBudgetSimulation.hostBufferHeadroomGuard()
        #expect(result.passed)
        #expect(result.metrics["off_kv_admitted"] == 9)
        #expect(result.metrics["on_kv_admitted"] == 13)
        #expect(result.metrics["on_host_refused"] == 3)
    }

    @Test func randomizedOffParityHasNoReferenceMismatch() {
        let result = UnifiedMemoryBudgetSimulation.randomizedDefaultOffParity()
        #expect(result.passed)
        #expect(result.metrics["operations"] == 5_000)
        #expect(result.metrics["reference_mismatches"] == 0)
        #expect(result.metrics["invariant_failures"] == 0)
        #expect((result.metrics["on_off_admission_divergences"] ?? 0) > 0)
    }
}
