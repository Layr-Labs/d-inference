import Foundation
#if canImport(ProviderCore)
@testable import ProviderCore
#endif

/// Deterministic offline simulation for the default-off unified memory budget.
/// Runs the real `ProcessMemoryLedger` admission code with injected memory
/// usage; usable standalone (compiled with the two production sources) and from
/// the provider test target.
enum UnifiedMemoryBudgetSimulation {
    static let gib: UInt64 = 1024 * 1024 * 1024
    static let onEnvironment = [UnifiedMemoryBudgetSwitch.environmentKey: "1"]
    static let offEnvironment: [String: String] = [:]

    struct ScenarioResult: Codable, Equatable {
        let name: String
        let description: String
        let metrics: [String: Int64]
        let checks: [String: Bool]
        let passed: Bool
    }

    struct Receipt: Codable, Equatable {
        let scenarios: [ScenarioResult]
        let allPassed: Bool
    }

    final class MemoryView: @unchecked Sendable {
        private let lock = NSLock()
        private var activeBytes: UInt64 = 0
        private var cacheBytes: UInt64 = 0
        private var systemAvailableBytes: UInt64 = 1_000 * gib

        init(activeBytes: UInt64 = 0, cacheBytes: UInt64 = 0, systemAvailableBytes: UInt64 = 1_000 * gib) {
            self.activeBytes = activeBytes
            self.cacheBytes = cacheBytes
            self.systemAvailableBytes = systemAvailableBytes
        }

        func setActive(_ bytes: UInt64) { lock.withLock { activeBytes = bytes } }
        func setCache(_ bytes: UInt64) { lock.withLock { cacheBytes = bytes } }
        func setSystemAvailable(_ bytes: UInt64) { lock.withLock { systemAvailableBytes = bytes } }

        var usage: ProcessMemoryLedger.Usage {
            lock.withLock {
                .init(activeBytes: activeBytes, cacheBytes: cacheBytes, systemAvailableBytes: systemAvailableBytes)
            }
        }
    }

    struct LedgerHarness {
        let ledger: ProcessMemoryLedger
        let memory: MemoryView

        static func make(
            capBytes: UInt64, reserveBytes: UInt64, environment: [String: String],
            memory: MemoryView = MemoryView(), epoch: UInt64 = 1
        ) -> LedgerHarness {
            let ledger = ProcessMemoryLedger(
                policy: .init(epoch: epoch, capBytes: capBytes, reserveBytes: reserveBytes),
                readUsage: { memory.usage },
                environment: environment)
            return LedgerHarness(ledger: ledger, memory: memory)
        }
    }

    struct CategoryCounts {
        var admitted: [UnifiedMemoryBudget.Category: Int] = [:]
        var refused: [UnifiedMemoryBudget.Category: Int] = [:]
        var admittedBytes: [UnifiedMemoryBudget.Category: UInt64] = [:]
    }

    static func runAll() -> Receipt {
        let scenarios = [
            hostBufferHeadroomGuard(),
            weightsAndKVCeilings(),
            policyShrinkDebtAndRecovery(),
            randomizedDefaultOffParity(),
        ]
        return Receipt(scenarios: scenarios, allPassed: scenarios.allSatisfy(\.passed))
    }

    // MARK: - Scenario 1: host buffers yield headroom to request KV

    static func hostBufferHeadroomGuard() -> ScenarioResult {
        func run(environment: [String: String]) -> (CategoryCounts, UnifiedMemoryBudget.Snapshot?, ProcessMemoryLedger.Snapshot) {
            let memory = MemoryView(activeBytes: 45 * gib)
            let harness = LedgerHarness.make(
                capBytes: 100 * gib, reserveBytes: 10 * gib, environment: environment, memory: memory)
            var counts = CategoryCounts()
            for _ in 0..<9 {
                let bytes = 3 * gib
                let owner = harness.ledger.createOwner(category: .hostBuffer)
                if let _ = try? harness.ledger.replaceCharge(
                    owner: owner.owner, expectedRevision: owner.revision,
                    expectedPolicyEpoch: harness.ledger.policySnapshot().epoch, chargedBytes: bytes)
                {
                    counts.admitted[.hostBuffer, default: 0] += 1
                    counts.admittedBytes[.hostBuffer, default: 0] = UnifiedMemoryBudget.saturatingAdd(
                        counts.admittedBytes[.hostBuffer, default: 0], bytes)
                } else {
                    _ = harness.ledger.retire(owner.owner)
                    counts.refused[.hostBuffer, default: 0] += 1
                }
            }
            for _ in 0..<14 {
                let bytes = 2 * gib
                let owner = harness.ledger.createOwner(category: .kvCache)
                if let _ = try? harness.ledger.replaceCharge(
                    owner: owner.owner, expectedRevision: owner.revision,
                    expectedPolicyEpoch: harness.ledger.policySnapshot().epoch, chargedBytes: bytes)
                {
                    counts.admitted[.kvCache, default: 0] += 1
                    counts.admittedBytes[.kvCache, default: 0] = UnifiedMemoryBudget.saturatingAdd(
                        counts.admittedBytes[.kvCache, default: 0], bytes)
                } else {
                    _ = harness.ledger.retire(owner.owner)
                    counts.refused[.kvCache, default: 0] += 1
                }
            }
            return (counts, harness.ledger.unifiedBudgetSnapshot(), harness.ledger.snapshot())
        }

        let off = run(environment: offEnvironment)
        let on = run(environment: onEnvironment)
        var checks: [String: Bool] = [:]
        checks["off_host_admitted_9"] = off.0.admitted[.hostBuffer] == 9
        checks["off_kv_admitted_9"] = off.0.admitted[.kvCache] == 9
        checks["on_host_admitted_6"] = on.0.admitted[.hostBuffer] == 6
        checks["on_host_refused_3"] = on.0.refused[.hostBuffer] == 3
        checks["on_kv_admitted_13"] = on.0.admitted[.kvCache] == 13
        checks["on_kv_refused_1_global"] = on.0.refused[.kvCache] == 1
        checks["on_snapshot_present"] = on.1 != nil
        checks["off_snapshot_nil"] = off.1 == nil
        checks["on_host_bytes_capped_at_18gib"] =
            on.1?.categories.first(where: { $0.category == .hostBuffer })?.chargedBytes == 18 * gib
        checks["on_total_respects_usable"] = on.1?.totalChargedBytes == 44 * gib
        checks["off_parent_total_45gib"] = off.2.chargedBytes == 45 * gib
        let metrics: [String: Int64] = [
            "off_host_admitted": Int64(off.0.admitted[.hostBuffer] ?? 0),
            "off_kv_admitted": Int64(off.0.admitted[.kvCache] ?? 0),
            "off_kv_refused": Int64(off.0.refused[.kvCache] ?? 0),
            "on_host_admitted": Int64(on.0.admitted[.hostBuffer] ?? 0),
            "on_host_refused": Int64(on.0.refused[.hostBuffer] ?? 0),
            "on_kv_admitted": Int64(on.0.admitted[.kvCache] ?? 0),
            "on_kv_refused_global": Int64(on.0.refused[.kvCache] ?? 0),
            "off_charged_bytes": Int64(off.2.chargedBytes),
            "on_charged_bytes": Int64(on.1?.totalChargedBytes ?? 0),
        ]
        return ScenarioResult(
            name: "host-buffer-headroom-guard",
            description: "45 GiB live usage, 100 GiB cap, 10 GiB activation reserve, 90 GiB usable. Host buffers are capped at 20% (18 GiB) so request KV keeps headroom.",
            metrics: metrics, checks: checks, passed: checks.values.allSatisfy { $0 })
    }

    // MARK: - Scenario 2: weights/KV class ceilings and the existing global bound

    static func weightsAndKVCeilings() -> ScenarioResult {
        var checks: [String: Bool] = [:]
        var metrics: [String: Int64] = [:]

        let offHarness = LedgerHarness.make(capBytes: 100 * gib, reserveBytes: 10 * gib, environment: offEnvironment)
        let offOwner = offHarness.ledger.createOwner(category: .weights)
        let offAdmitted = (try? offHarness.ledger.replaceCharge(
            owner: offOwner.owner, expectedRevision: offOwner.revision,
            expectedPolicyEpoch: 1, chargedBytes: 82 * gib)) != nil
        checks["parent_admits_82gib_weights"] = offAdmitted

        let onMemory = MemoryView()
        let onHarness = LedgerHarness.make(
            capBytes: 100 * gib, reserveBytes: 10 * gib, environment: onEnvironment, memory: onMemory)
        let bigOwner = onHarness.ledger.createOwner(category: .weights)
        let refused = (try? onHarness.ledger.replaceCharge(
            owner: bigOwner.owner, expectedRevision: bigOwner.revision,
            expectedPolicyEpoch: 1, chargedBytes: 82 * gib)) != nil
        let afterRefusal = onHarness.ledger.snapshot()
        let refusalSnapshot = onHarness.ledger.unifiedBudgetSnapshot()
        checks["on_refuses_82gib_weights"] = !refused
        checks["refusal_leaves_charged_zero"] = afterRefusal.chargedBytes == 0 && afterRefusal.ownerCount == 1
        checks["refusal_recorded_on_weights"] =
            refusalSnapshot?.categories.first(where: { $0.category == .weights })?.refusalCount == 1

        let weightOwner = onHarness.ledger.createOwner(category: .weights)
        guard let weighted = try? onHarness.ledger.replaceCharge(
            owner: weightOwner.owner, expectedRevision: weightOwner.revision,
            expectedPolicyEpoch: 1, chargedBytes: 80 * gib),
            (try? onHarness.ledger.recordMaterialization(
                owner: weighted.owner, expectedRevision: weighted.revision, materializedBytes: 80 * gib)) != nil
        else {
            checks["weights_80gib_admitted_materialized"] = false
            return ScenarioResult(
                name: "weights-kv-ceilings",
                description: "Class ceilings enforce 90% maxima while the ledger keeps the global usable bound.",
                metrics: metrics, checks: checks, passed: false)
        }
        onMemory.setActive(80 * gib)
        checks["weights_80gib_admitted_materialized"] = true

        let kvOwner = onHarness.ledger.createOwner(category: .kvCache)
        let kv5 = (try? onHarness.ledger.replaceCharge(
            owner: kvOwner.owner, expectedRevision: kvOwner.revision, expectedPolicyEpoch: 1,
            chargedBytes: 5 * gib)) != nil
        checks["kv_5gib_admitted"] = kv5
        let kvSecond = onHarness.ledger.createOwner(category: .kvCache)
        let kv20 = (try? onHarness.ledger.replaceCharge(
            owner: kvSecond.owner, expectedRevision: kvSecond.revision, expectedPolicyEpoch: 1,
            chargedBytes: 20 * gib)) != nil
        checks["kv_20gib_refused_global"] = !kv20

        let snapshot = onHarness.ledger.unifiedBudgetSnapshot()
        let weightsCategory = snapshot?.categories.first(where: { $0.category == .weights })
        let kvCategory = snapshot?.categories.first(where: { $0.category == .kvCache })
        checks["weights_materialized_80gib"] = weightsCategory?.materializedBytes == 80 * gib
        checks["kv_charged_5gib_unmaterialized"] =
            kvCategory?.chargedBytes == 5 * gib && kvCategory?.unmaterializedBytes == 5 * gib
        checks["kv_ceiling_81gib"] = kvCategory?.ceilingBytes == 81 * gib
        checks["total_85gib"] = snapshot?.totalChargedBytes == 85 * gib
        checks["remaining_global_5gib"] = snapshot?.remainingGlobalBytes == 5 * gib

        metrics = [
            "weights_ceiling_bytes": Int64(weightsCategory?.ceilingBytes ?? 0),
            "kv_ceiling_bytes": Int64(kvCategory?.ceilingBytes ?? 0),
            "refused_weight_bytes": 82 * Int64(gib),
            "refusal_ledger_charged_bytes": Int64(afterRefusal.chargedBytes),
            "final_total_charged_bytes": Int64(snapshot?.totalChargedBytes ?? 0),
            "final_remaining_global_bytes": Int64(snapshot?.remainingGlobalBytes ?? 0),
        ]
        return ScenarioResult(
            name: "weights-kv-ceilings",
            description: "82 GiB weights admitted by parent is refused by the 81 GiB weights ceiling; 80 GiB weights + 5 GiB KV fit; a further 20 GiB KV is refused by the global usable bound.",
            metrics: metrics, checks: checks, passed: checks.values.allSatisfy { $0 })
    }

    // MARK: - Scenario 3: policy shrink reports debt, reductions stay available

    static func policyShrinkDebtAndRecovery() -> ScenarioResult {
        var checks: [String: Bool] = [:]
        let memory = MemoryView()
        let harness = LedgerHarness.make(
            capBytes: 100 * gib, reserveBytes: 10 * gib, environment: onEnvironment, memory: memory)
        let weights = harness.ledger.createOwner(category: .weights)
        guard let weighted = try? harness.ledger.replaceCharge(
            owner: weights.owner, expectedRevision: weights.revision, expectedPolicyEpoch: 1,
            chargedBytes: 60 * gib),
            (try? harness.ledger.recordMaterialization(
                owner: weighted.owner, expectedRevision: weighted.revision, materializedBytes: 60 * gib)) != nil
        else {
            checks["setup"] = false
            return ScenarioResult(
                name: "policy-shrink-debt-recovery", description: "Policy shrink creates debt, blocks growth and allows reductions.",
                metrics: [:], checks: checks, passed: false)
        }
        let kvOwner = harness.ledger.createOwner(category: .kvCache)
        guard let _ = try? harness.ledger.replaceCharge(
            owner: kvOwner.owner, expectedRevision: kvOwner.revision,
            expectedPolicyEpoch: 1, chargedBytes: 20 * gib)
        else {
            checks["kv_setup"] = false
            return ScenarioResult(
                name: "policy-shrink-debt-recovery", description: "Policy shrink creates debt, blocks growth and allows reductions.",
                metrics: [:], checks: checks, passed: false)
        }
        let kv = kvOwner.owner
        memory.setActive(60 * gib)
        checks["initial_total_80gib"] = harness.ledger.unifiedBudgetSnapshot()?.totalChargedBytes == 80 * gib

        let updatedEpoch2 = harness.ledger.updatePolicy(.init(epoch: 2, capBytes: 80 * gib, reserveBytes: 10 * gib))
        let snapshot2 = harness.ledger.unifiedBudgetSnapshot()
        checks["epoch2_updated"] = updatedEpoch2
        checks["epoch2_usable_70gib"] = snapshot2?.policy.usableBytes == 70 * gib
        checks["epoch2_global_debt_10gib"] = snapshot2?.globalDebtBytes == 10 * gib
        checks["epoch2_total_80gib"] = snapshot2?.totalChargedBytes == 80 * gib

        guard let currentWeights = harness.ledger.state(for: weights.owner),
            let currentKV = harness.ledger.state(for: kv)
        else {
            checks["states_present"] = false
            return ScenarioResult(
                name: "policy-shrink-debt-recovery", description: "Policy shrink creates debt, blocks growth and allows reductions.",
                metrics: [:], checks: checks, passed: false)
        }
        let grow = try? harness.ledger.replaceCharge(
            owner: currentWeights.owner, expectedRevision: currentWeights.revision,
            expectedPolicyEpoch: 2, chargedBytes: 61 * gib)
        checks["growth_refused_in_global_debt"] = grow == nil
        let shrinkKV = try? harness.ledger.replaceCharge(
            owner: currentKV.owner, expectedRevision: currentKV.revision,
            expectedPolicyEpoch: 0, chargedBytes: 5 * gib)
        checks["reduction_allowed_in_debt"] = shrinkKV?.chargedBytes == 5 * gib

        guard let laterWeights = harness.ledger.state(for: weights.owner) else {
            checks["later_weights_present"] = false
            return ScenarioResult(
                name: "policy-shrink-debt-recovery", description: "Policy shrink creates debt, blocks growth and allows reductions.",
                metrics: [:], checks: checks, passed: false)
        }
        let growAfter = try? harness.ledger.replaceCharge(
            owner: laterWeights.owner, expectedRevision: laterWeights.revision,
            expectedPolicyEpoch: 2, chargedBytes: 61 * gib)
        checks["growth_admitted_after_reduction"] = growAfter?.chargedBytes == 61 * gib
        let snapshot2b = harness.ledger.unifiedBudgetSnapshot()
        checks["epoch2_debt_cleared"] = snapshot2b?.globalDebtBytes == 0

        let updatedEpoch3 = harness.ledger.updatePolicy(.init(epoch: 3, capBytes: 60 * gib, reserveBytes: 10 * gib))
        let snapshot3 = harness.ledger.unifiedBudgetSnapshot()
        let weightsCategory3 = snapshot3?.categories.first(where: { $0.category == .weights })
        checks["epoch3_updated"] = updatedEpoch3
        checks["epoch3_weights_debt_16gib"] = weightsCategory3?.debtBytes == 16 * gib
        checks["epoch3_global_debt_16gib"] = snapshot3?.globalDebtBytes == 16 * gib
        guard let weights3 = harness.ledger.state(for: weights.owner) else {
            checks["epoch3_state_present"] = false
            return ScenarioResult(
                name: "policy-shrink-debt-recovery", description: "Policy shrink creates debt, blocks growth and allows reductions.",
                metrics: [:], checks: checks, passed: false)
        }
        let growWeights3 = try? harness.ledger.replaceCharge(
            owner: weights3.owner, expectedRevision: weights3.revision,
            expectedPolicyEpoch: 3, chargedBytes: 62 * gib)
        checks["epoch3_growth_refused_class_and_global"] = growWeights3 == nil
        // Owned backing must withdraw before its charge falls below M; both
        // reductions remain available while in debt.
        let withdrawn3 = try? harness.ledger.withdrawCoverage(owner: weights3.owner, bytes: 20 * gib)
        let afterWithdraw3 = withdrawn3?.revision ?? weights3.revision
        let reduceWeights3 = try? harness.ledger.replaceCharge(
            owner: weights3.owner, expectedRevision: afterWithdraw3,
            expectedPolicyEpoch: 0, chargedBytes: 40 * gib)
        checks["epoch3_reduction_allowed"] = reduceWeights3?.chargedBytes == 40 * gib
        memory.setActive(40 * gib)
        let snapshot3b = harness.ledger.unifiedBudgetSnapshot()
        checks["epoch3_debt_cleared_after_reduction"] =
            snapshot3b?.globalDebtBytes == 0
            && snapshot3b?.categories.first(where: { $0.category == .weights })?.debtBytes == 0

        let metrics: [String: Int64] = [
            "epoch2_usable_bytes": Int64(snapshot2?.policy.usableBytes ?? 0),
            "epoch2_global_debt_bytes": Int64(snapshot2?.globalDebtBytes ?? 0),
            "epoch3_weights_debt_bytes": Int64(weightsCategory3?.debtBytes ?? 0),
            "epoch3_global_debt_bytes": Int64(snapshot3?.globalDebtBytes ?? 0),
            "epoch3_final_total_bytes": Int64(snapshot3b?.totalChargedBytes ?? 0),
            "epoch3_final_remaining_global_bytes": Int64(snapshot3b?.remainingGlobalBytes ?? 0),
        ]
        return ScenarioResult(
            name: "policy-shrink-debt-recovery",
            description: "Activation/cap policy shrink raises class and global debt; growth is refused until debt clears, while reductions remain available.",
            metrics: metrics, checks: checks, passed: checks.values.allSatisfy { $0 })
    }

    // MARK: - Scenario 4: randomized default-off parity and on-switch invariants

    struct LCG {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
        mutating func int(_ upperBound: Int) -> Int {
            upperBound > 0 ? Int(next() % UInt64(upperBound)) : 0
        }
    }

    struct ReferenceOwner {
        var charged: UInt64 = 0
        var materialized: UInt64 = 0
        var closing = false
        var exists = true
    }

    /// Independent parent-path reference for the ledger's admission arithmetic.
    struct ReferenceLedger {
        let capBytes: UInt64
        let reserveBytes: UInt64
        var owners: [ReferenceOwner]
        var charged: UInt64 = 0
        var materialized: UInt64 = 0

        func headroom(_ usage: ProcessMemoryLedger.Usage) -> UInt64 {
            let (used, overflow) = usage.activeBytes.addingReportingOverflow(usage.cacheBytes)
            guard !overflow else { return 0 }
            let capRemainder = capBytes > used ? capBytes - used : 0
            let minRemainder = min(capRemainder, usage.systemAvailableBytes)
            return minRemainder > reserveBytes ? minRemainder - reserveBytes : 0
        }

        mutating func replaceCharge(index: Int, bytes: UInt64, usage: ProcessMemoryLedger.Usage) -> Bool {
            guard owners[index].exists else { return false }
            if bytes < owners[index].materialized { return false }
            if bytes == owners[index].charged { return true }
            let growing = bytes > owners[index].charged
            if growing {
                if owners[index].closing { return false }
                let nextCharged = charged - owners[index].charged + bytes
                if nextCharged - materialized > headroom(usage) { return false }
            }
            charged = charged - owners[index].charged + bytes
            owners[index].charged = bytes
            if owners[index].closing && bytes == 0 {
                owners[index].exists = false
            }
            return true
        }

        mutating func materialize(index: Int, bytes: UInt64) -> Bool {
            guard owners[index].exists, bytes >= owners[index].materialized, bytes <= owners[index].charged else { return false }
            materialized = materialized - owners[index].materialized + bytes
            owners[index].materialized = bytes
            return true
        }

        mutating func withdraw(index: Int, bytes: UInt64) -> Bool {
            guard owners[index].exists, bytes <= owners[index].materialized else { return false }
            guard bytes > 0 else { return true }
            materialized -= bytes
            owners[index].materialized -= bytes
            return true
        }

        mutating func retire(index: Int) -> Bool {
            guard owners[index].exists else { return false }
            if owners[index].charged == 0 {
                owners[index].exists = false
                return true
            }
            owners[index].closing = true
            return true
        }
    }

    static func randomizedDefaultOffParity() -> ScenarioResult {
        let capBytes = 40 * gib
        let reserveBytes = 5 * gib
        let ownerCount = 12
        let operationCount = 5_000
        let memory = MemoryView(activeBytes: 4 * gib, cacheBytes: 2 * gib, systemAvailableBytes: 200 * gib)
        let offLedger = LedgerHarness.make(
            capBytes: capBytes, reserveBytes: reserveBytes, environment: offEnvironment, memory: memory).ledger
        let onLedger = LedgerHarness.make(
            capBytes: capBytes, reserveBytes: reserveBytes, environment: onEnvironment, memory: memory).ledger
        let categories: [UnifiedMemoryBudget.Category] = [.weights, .kvCache, .hostBuffer, .native]

        var rng = LCG(state: 0x57_322D_3633_0000_01)
        var offOwners: [ProcessMemoryLedger.OwnerState?] = []
        var onOwners: [ProcessMemoryLedger.OwnerState?] = []
        var reference = ReferenceLedger(
            capBytes: capBytes, reserveBytes: reserveBytes,
            owners: Array(repeating: ReferenceOwner(), count: ownerCount))
        for index in 0..<ownerCount {
            let category = categories[index % categories.count]
            offOwners.append(offLedger.createOwner(category: category))
            onOwners.append(onLedger.createOwner(category: category))
        }

        var mismatches = 0
        var offSuccesses = 0
        var onSuccesses = 0
        var onDivergences = 0
        var invariantFailures = 0
        var totalOperations = 0

        func chargeBytes(_ rng: inout LCG) -> UInt64 {
            let step = UInt64(256 * 1024 * 1024)
            if rng.int(17) == 0 { return UInt64(rng.int(40) + 1) * gib }
            return UInt64(rng.int(49)) * step
        }

        for _ in 0..<operationCount {
            totalOperations += 1
            let index = rng.int(ownerCount)
            let op = rng.int(10)
            if rng.int(13) == 0 { memory.setActive(UInt64(rng.int(30)) * gib) }
            if rng.int(19) == 0 { memory.setSystemAvailable(UInt64(rng.int(35) + 8) * gib) }
            if offOwners[index] == nil {
                let category = categories[index % categories.count]
                offOwners[index] = offLedger.createOwner(category: category)
                onOwners[index] = onLedger.createOwner(category: category)
                reference.owners[index] = ReferenceOwner()
            }
            let usage = memory.usage

            switch op {
            case 0...5:
                let bytes = chargeBytes(&rng)
                var offHit = false
                if let state = offOwners[index] {
                    if let next = try? offLedger.replaceCharge(
                        owner: state.owner, expectedRevision: state.revision,
                        expectedPolicyEpoch: 1, chargedBytes: bytes) {
                        offOwners[index] = next
                        offHit = true
                    }
                }
                let refHit = reference.replaceCharge(index: index, bytes: bytes, usage: usage)
                if offHit != refHit { mismatches += 1 }
                if offHit { offSuccesses += 1 }

                var onHit = false
                if let state = onOwners[index] {
                    if let next = try? onLedger.replaceCharge(
                        owner: state.owner, expectedRevision: state.revision,
                        expectedPolicyEpoch: 1, chargedBytes: bytes) {
                        onOwners[index] = next
                        onHit = true
                    }
                }
                if onHit { onSuccesses += 1 }
                if onHit != offHit {
                    onDivergences += 1
                }
            case 6, 8:
                let maxMat = offOwners[index].flatMap { offLedger.state(for: $0.owner)?.chargedBytes } ?? 0
                let unit = UInt64(256 * 1024 * 1024)
                let bounded = maxMat == 0 ? 0 : min(maxMat, UInt64(rng.int(Int(min(maxMat, 14 * gib) / unit) + 1)) * unit)
                var offHit = false
                if let state = offOwners[index] {
                    if let next = try? offLedger.recordMaterialization(
                        owner: state.owner, expectedRevision: state.revision, materializedBytes: bounded) {
                        offOwners[index] = next
                        offHit = true
                    }
                }
                if offHit != reference.materialize(index: index, bytes: bounded) { mismatches += 1 }
                if let onState = onOwners[index], let onCurrent = onLedger.state(for: onState.owner) {
                    let onBounded = min(bounded, onCurrent.chargedBytes)
                    if let next = try? onLedger.recordMaterialization(
                        owner: onState.owner, expectedRevision: onState.revision, materializedBytes: onBounded) {
                        onOwners[index] = next
                    }
                }
            case 7:
                let mat = offOwners[index].flatMap { offLedger.state(for: $0.owner)?.materializedBytes } ?? 0
                let unit = UInt64(256 * 1024 * 1024)
                let bytes = mat == 0 ? 0 : min(mat, UInt64(rng.int(Int(min(mat, 4 * gib) / unit) + 1)) * unit)
                var offHit = false
                if let state = offOwners[index] {
                    if let next = try? offLedger.withdrawCoverage(owner: state.owner, bytes: bytes) {
                        offOwners[index] = next
                        offHit = true
                    }
                }
                if offHit != reference.withdraw(index: index, bytes: bytes) { mismatches += 1 }
                if let onState = onOwners[index], let onCurrent = onLedger.state(for: onState.owner) {
                    let onBytes = min(bytes, onCurrent.materializedBytes)
                    if let next = try? onLedger.withdrawCoverage(owner: onState.owner, bytes: onBytes) {
                        onOwners[index] = next
                    }
                }
            default:
                guard let offOwner = offOwners[index] else { break }
                let offRetired = offLedger.retire(offOwner.owner)
                let refExisted = reference.retire(index: index)
                switch offRetired {
                case .alreadyRetired:
                    if refExisted { mismatches += 1 }
                case .retired, .draining:
                    if !refExisted { mismatches += 1 }
                }
                if let current = offLedger.state(for: offOwner.owner) {
                    offOwners[index] = current
                } else {
                    offOwners[index] = nil
                }
                if let onOwner = onOwners[index] {
                    _ = onLedger.retire(onOwner.owner)
                    if let current = onLedger.state(for: onOwner.owner) {
                        onOwners[index] = current
                    } else {
                        onOwners[index] = nil
                    }
                }
            }

            let offSnapshot = offLedger.snapshot()
            if offSnapshot.chargedBytes != reference.charged
                || offSnapshot.materializedBytes != reference.materialized
                || offSnapshot.ownerCount != reference.owners.filter(\.exists).count
                || offSnapshot.closingOwnerCount != reference.owners.filter({ $0.exists && $0.closing }).count {
                mismatches += 1
            }
            if offLedger.unifiedBudgetSnapshot() != nil { invariantFailures += 1 }

            if let unified = onLedger.unifiedBudgetSnapshot() {
                let sumCharged = unified.categories.reduce(UInt64(0)) {
                    UnifiedMemoryBudget.saturatingAdd($0, $1.chargedBytes)
                }
                let sumMaterialized = unified.categories.reduce(UInt64(0)) {
                    UnifiedMemoryBudget.saturatingAdd($0, $1.materializedBytes)
                }
                if sumCharged != unified.totalChargedBytes
                    || sumMaterialized != unified.totalMaterializedBytes
                    || unified.totalChargedBytes > unified.policy.usableBytes
                    || unified.categories.contains(where: { $0.chargedBytes > $0.ceilingBytes || $0.debtBytes != 0 }) {
                    invariantFailures += 1
                }
            } else {
                invariantFailures += 1
            }
        }

        let offFinal = offLedger.snapshot()
        let onFinal = onLedger.snapshot()
        let onUnified = onLedger.unifiedBudgetSnapshot()
        var checks: [String: Bool] = [:]
        checks["off_matches_reference_every_step"] = mismatches == 0
        checks["off_unified_snapshot_nil"] = offLedger.unifiedBudgetSnapshot() == nil
        checks["on_invariants_every_step"] = invariantFailures == 0
        checks["on_has_unified_snapshot"] = onUnified != nil
        checks["on_budget_changed_at_least_one_admission"] = onDivergences > 0
        let metrics: [String: Int64] = [
            "operations": Int64(totalOperations),
            "reference_mismatches": Int64(mismatches),
            "invariant_failures": Int64(invariantFailures),
            "off_successful_charges": Int64(offSuccesses),
            "on_successful_charges": Int64(onSuccesses),
            "on_off_admission_divergences": Int64(onDivergences),
            "off_final_charged_bytes": Int64(offFinal.chargedBytes),
            "on_final_charged_bytes": Int64(onFinal.chargedBytes),
            "on_final_categories": Int64(onUnified?.categories.count ?? 0),
        ]
        return ScenarioResult(
            name: "randomized-default-off-parity",
            description: "5000 deterministic mixed ledger operations. Off matches an independent parent-path reference on every step snapshot; on keeps class sums equal to totals and within every ceiling and the usable bound.",
            metrics: metrics, checks: checks, passed: checks.values.allSatisfy { $0 })
    }

    static func jsonString(_ receipt: Receipt) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(receipt), let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }
}
