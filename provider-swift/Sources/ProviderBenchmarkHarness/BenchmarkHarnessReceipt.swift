import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct BenchmarkHarnessHost: Codable, Equatable, Sendable {
    public let operatingSystemVersion: String
    public let osBuild: String?
    public let architecture: String
    public let chip: String?
    public let physicalMemoryBytes: UInt64
    public let logicalCPUCount: Int
    public let loadAverage: [Double]?

    public init(
        operatingSystemVersion: String,
        osBuild: String?,
        architecture: String,
        chip: String?,
        physicalMemoryBytes: UInt64,
        logicalCPUCount: Int,
        loadAverage: [Double]?
    ) {
        self.operatingSystemVersion = operatingSystemVersion
        self.osBuild = osBuild
        self.architecture = architecture
        self.chip = chip
        self.physicalMemoryBytes = physicalMemoryBytes
        self.logicalCPUCount = logicalCPUCount
        self.loadAverage = loadAverage
    }

    public static func current() -> BenchmarkHarnessHost {
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unknown"
        #endif
        let processInfo = ProcessInfo.processInfo
        var chip: String?
        var osBuild: String?
        #if canImport(Darwin)
        chip = sysctlString("machdep.cpu.brand_string")
        osBuild = sysctlString("kern.osversion")
        #endif
        return BenchmarkHarnessHost(
            operatingSystemVersion: processInfo.operatingSystemVersionString,
            osBuild: osBuild,
            architecture: architecture,
            chip: chip,
            physicalMemoryBytes: processInfo.physicalMemory,
            logicalCPUCount: processInfo.activeProcessorCount,
            loadAverage: loadAverage()
        )
    }

    #if canImport(Darwin)
    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        guard let value = String(bytes: bytes, encoding: .utf8) else { return nil }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    #endif

    private static func loadAverage() -> [Double]? {
        var loads = [Double](repeating: 0, count: 3)
        let count = loads.withUnsafeMutableBufferPointer { buffer in
            getloadavg(buffer.baseAddress, 3)
        }
        guard count > 0 else { return nil }
        return Array(loads.prefix(Int(count)))
    }
}

public struct BenchmarkHarnessPreflightCheck: Codable, Equatable, Sendable {
    public let kind: String
    public let name: String
    public let path: String
    public let expectedSHA256: String?
    public let actualSHA256: String?
    public let matched: Bool
}

/// Per-arm deltas from the measured decode interval. A successful B1 probe
/// cannot stand in for an offered and certified three-row decode.
public struct CertifiedHeadCounts: Codable, Equatable, Sendable {
    public let rows: Int
    public let offers: Int
    public let successes: Int
    public let fallbacks: Int

    static func accepts(_ counts: [Self]?, plan: BenchmarkHarnessPlan, arm: BenchmarkHarnessPlan.Arm) -> Bool {
        let environment = plan.recordedEnvironment(for: arm)
        func on(_ key: String) -> Bool {
            let value = environment[key] ?? ""
            return ["1", "true", "on", "yes"].contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        let head = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD", multiRow = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW"
        let requested = environment["DARKBLOOM_BENCHMARK_CERTIFIED_HEAD_ROWS"]
        let master = environment[head] ?? ""
        if arm.workload == .gemma4FullProjection && master != "0" { return false }
        guard arm.workload == .gemma4CertifiedHead else {
            return requested == nil && counts == nil && !on(head)
                && !on(multiRow) && !on("DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE")
        }
        guard let requested, let rows = Int(requested), (1...8).contains(rows),
              master.isEmpty || on(head),
              !on("DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE"), !on("DARKBLOOM_GEMMA4_CERTIFIED_HEAD_FORCE_FALLBACK"),
              let counts, !counts.isEmpty,
              counts.allSatisfy({ (1...8).contains($0.rows) && $0.offers > 0 && $0.offers == $0.successes && $0.fallbacks == 0 })
        else { return false }
        let shapes = Set(counts.map(\.rows))
        guard shapes.count == counts.count, shapes.contains(rows) else { return false }
        return !on(multiRow) || shapes.contains(3)
    }
}

public struct BenchmarkHarnessRun: Codable, Equatable, Sendable {
    public let index: Int
    public let block: Int
    public let position: Int
    public let arm: String
    public let executable: String
    public let executableSHA256: String?
    public let exitCode: Int?
    public let timedOut: Bool
    public let durationMilliseconds: Double
    public let stdoutBytes: Int
    public let stdoutSHA256: String?
    public let stderrBytes: Int
    public let stderrSHA256: String?
    public let metric: Double?
    public let parityDigest: String?
    public var certifiedHead: [CertifiedHeadCounts]? = nil
    public let error: String?

    public var succeeded: Bool {
        exitCode == 0 && !timedOut && error == nil && metric != nil
    }
}

public struct BenchmarkHarnessBlock: Codable, Equatable, Sendable {
    public let index: Int
    public let baselineMetrics: [Double]
    public let candidateMetrics: [Double]
    public let baselineMean: Double
    public let candidateMean: Double
    public let improvement: Double
}

public struct BenchmarkHarnessSummary: Codable, Equatable, Sendable {
    public let metricName: String
    public let metricUnit: String?
    public let pairedBlocks: Int
    public let baselineMedian: Double
    public let candidateMedian: Double
    public let medianImprovement: Double
    public let minImprovement: Double
    public let maxImprovement: Double
}

public struct BenchmarkHarnessGate: Codable, Equatable, Sendable {
    public let name: String
    public let passed: Bool
    public let detail: String
}

public struct BenchmarkHarnessReceipt: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var generatedAt: String
    public var host: BenchmarkHarnessHost
    public var plan: BenchmarkHarnessPlan
    public var planSHA256: String
    public var preflight: [BenchmarkHarnessPreflightCheck]
    public var runs: [BenchmarkHarnessRun]
    public var blocks: [BenchmarkHarnessBlock]
    public var summary: BenchmarkHarnessSummary?
    public var gates: [BenchmarkHarnessGate]
    public var verdict: String
    public var receiptSHA256: String?
}

struct BenchmarkHarnessEvaluation: Equatable {
    let blocks: [BenchmarkHarnessBlock]
    let summary: BenchmarkHarnessSummary?
    let gates: [BenchmarkHarnessGate]
    let verdict: String
}

enum BenchmarkHarnessEvaluator {
    static func evaluate(
        plan: BenchmarkHarnessPlan,
        preflight: [BenchmarkHarnessPreflightCheck],
        runs: [BenchmarkHarnessRun]
    ) -> BenchmarkHarnessEvaluation {
        let expectedRuns = plan.expectedRuns
        var blocks: [BenchmarkHarnessBlock] = []
        if plan.blocks > 0 {
            for blockIndex in 0..<plan.blocks {
                let baselineIndices = [blockIndex * 4, blockIndex * 4 + 3]
                let candidateIndices = [blockIndex * 4 + 1, blockIndex * 4 + 2]
                guard (baselineIndices + candidateIndices).allSatisfy({ $0 < runs.count }) else { break }
                let baselineRuns = baselineIndices.map { runs[$0] }
                let candidateRuns = candidateIndices.map { runs[$0] }
                guard (baselineRuns + candidateRuns).allSatisfy({ $0.succeeded }),
                    let baselineFirst = baselineRuns[0].metric,
                    let baselineSecond = baselineRuns[1].metric,
                    let candidateFirst = candidateRuns[0].metric,
                    let candidateSecond = candidateRuns[1].metric
                else { break }
                let baselineMean = (baselineFirst + baselineSecond) / 2
                let candidateMean = (candidateFirst + candidateSecond) / 2
                guard baselineMean.isFinite, candidateMean.isFinite, baselineMean > 0, candidateMean > 0 else { break }
                let improvement = plan.metric.higherIsBetter
                    ? candidateMean / baselineMean
                    : baselineMean / candidateMean
                guard improvement.isFinite else { break }
                blocks.append(BenchmarkHarnessBlock(
                    index: blockIndex,
                    baselineMetrics: [baselineFirst, baselineSecond],
                    candidateMetrics: [candidateFirst, candidateSecond],
                    baselineMean: baselineMean,
                    candidateMean: candidateMean,
                    improvement: improvement
                ))
            }
        }

        let summary: BenchmarkHarnessSummary?
        if blocks.isEmpty {
            summary = nil
        } else {
            let baselineMetrics = blocks.flatMap(\.baselineMetrics)
            let candidateMetrics = blocks.flatMap(\.candidateMetrics)
            let improvements = blocks.map(\.improvement)
            summary = BenchmarkHarnessSummary(
                metricName: plan.metric.name,
                metricUnit: plan.metric.unit,
                pairedBlocks: blocks.count,
                baselineMedian: median(baselineMetrics),
                candidateMedian: median(candidateMetrics),
                medianImprovement: median(improvements),
                minImprovement: improvements.min() ?? 0,
                maxImprovement: improvements.max() ?? 0
            )
        }

        let preflightPassed = !preflight.isEmpty && preflight.allSatisfy(\.matched)

        let executionPassed: Bool
        let executionDetail: String
        if !preflightPassed {
            executionPassed = false
            executionDetail = "not run: preflight failed"
        } else if expectedRuns > 0, runs.count == expectedRuns, runs.allSatisfy(\.succeeded) {
            executionPassed = true
            executionDetail = "\(runs.count)/\(expectedRuns) runs succeeded"
        } else {
            executionPassed = false
            if let failed = runs.first(where: { !$0.succeeded }) {
                let reason: String
                if let error = failed.error {
                    reason = error
                } else if let exitCode = failed.exitCode {
                    reason = "exit \(exitCode)"
                } else {
                    reason = "unknown failure"
                }
                executionDetail = "run \(failed.index) (\(failed.arm)) failed: \(reason); \(runs.count)/\(expectedRuns) runs executed"
            } else {
                executionDetail = "\(runs.count)/\(expectedRuns) runs executed"
            }
        }

        var preflightByArm: [String: BenchmarkHarnessPreflightCheck] = [:]
        for check in preflight where check.kind == "executable" && preflightByArm[check.name] == nil {
            preflightByArm[check.name] = check
        }
        let artifactsPassed: Bool
        let artifactsDetail: String
        if !preflightPassed {
            artifactsPassed = false
            let failedNames = preflight.filter { !$0.matched }.map { "\($0.kind):\($0.name)" }
            artifactsDetail = "failed: " + failedNames.joined(separator: ",")
        } else {
            let mismatched = runs.contains { run in
                guard let check = preflightByArm[run.arm], let actual = check.actualSHA256 else { return true }
                return run.executable != check.path || run.executableSHA256 != actual
            }
            if mismatched {
                artifactsPassed = false
                artifactsDetail = "executable identity changed during runs"
            } else {
                artifactsPassed = true
                artifactsDetail = "all \(preflight.count) preflight checks matched"
            }
        }

        let parityPassed: Bool
        let parityDetail: String
        if let parity = plan.parity {
            let complete = expectedRuns > 0 && runs.count == expectedRuns
            let digests = runs.compactMap(\.parityDigest)
            if complete, digests.count == runs.count {
                let distinct = Set(digests)
                if distinct.count == 1, let digest = distinct.first {
                    parityPassed = true
                    parityDetail = "all \(runs.count) runs match \(parity.name) digest \(digest)"
                } else {
                    parityPassed = false
                    parityDetail = "\(distinct.count) distinct \(parity.name) digests across \(runs.count) runs"
                }
            } else {
                parityPassed = false
                parityDetail = "\(parity.name) parity incomplete: \(digests.count)/\(expectedRuns) runs produced a digest"
            }
        } else if plan.requireTokenParity {
            parityPassed = false
            parityDetail = "parity required but not configured"
        } else {
            parityPassed = true
            parityDetail = "not required"
        }

        let speedPassed: Bool
        let speedDetail: String
        if !executionPassed {
            speedPassed = false
            speedDetail = "execution failed"
        } else if let summary {
            if blocks.count < plan.minPairedBlocks {
                speedPassed = false
                speedDetail = "pairedBlocks=\(blocks.count) below required \(plan.minPairedBlocks)"
            } else if summary.minImprovement >= plan.minSpeedup, summary.medianImprovement >= plan.minSpeedup {
                speedPassed = true
                speedDetail = "pairedBlocks=\(blocks.count) medianImprovement=\(format(summary.medianImprovement)) minImprovement=\(format(summary.minImprovement)) threshold=\(format(plan.minSpeedup))"
            } else {
                speedPassed = false
                speedDetail = "pairedBlocks=\(blocks.count) medianImprovement=\(format(summary.medianImprovement)) minImprovement=\(format(summary.minImprovement)) below threshold=\(format(plan.minSpeedup))"
            }
        } else {
            speedPassed = false
            speedDetail = "no completed blocks"
        }

        let gates = [
            BenchmarkHarnessGate(name: "execution", passed: executionPassed, detail: executionDetail),
            BenchmarkHarnessGate(name: "artifacts", passed: artifactsPassed, detail: artifactsDetail),
            BenchmarkHarnessGate(name: "tokenParity", passed: parityPassed, detail: parityDetail),
            BenchmarkHarnessGate(name: "speed", passed: speedPassed, detail: speedDetail),
        ]
        let verdict = gates.allSatisfy(\.passed) ? "PASS" : "FAIL"
        return BenchmarkHarnessEvaluation(blocks: blocks, summary: summary, gates: gates, verdict: verdict)
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[middle] }
        return (sorted[middle - 1] + sorted[middle]) / 2
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.6f", value)
    }
}

public struct BenchmarkHarnessVerification: Codable, Equatable, Sendable {
    public let valid: Bool
    public let verdict: String
    public let issues: [String]
    public let receiptSHA256: String?
}

public enum BenchmarkHarnessReceiptVerifier {
    public static func verify(_ receipt: BenchmarkHarnessReceipt) -> BenchmarkHarnessVerification {
        var issues: [String] = []
        if receipt.schemaVersion != BenchmarkHarnessReceipt.currentSchemaVersion {
            issues.append("unsupported receipt schemaVersion \(receipt.schemaVersion)")
        }
        for issue in receipt.plan.validationIssues() {
            issues.append("plan: \(issue)")
        }
        if let computedPlanSHA = try? receipt.plan.sha256Hex() {
            if computedPlanSHA != receipt.planSHA256 {
                issues.append("planSHA256 does not match plan contents")
            }
        } else {
            issues.append("cannot re-encode plan for planSHA256 verification")
        }

        let expectedPreflight: [(kind: String, name: String, path: String, expected: String?)] =
            receipt.plan.artifacts.map { ("artifact", $0.name, $0.path, $0.sha256) }
            + [
                ("executable", "baseline", receipt.plan.baseline.executable, receipt.plan.baseline.expectedExecutableSHA256),
                ("executable", "candidate", receipt.plan.candidate.executable, receipt.plan.candidate.expectedExecutableSHA256),
            ]
        if receipt.preflight.count != expectedPreflight.count {
            issues.append("preflight check count does not match plan")
        } else {
            for (index, expected) in expectedPreflight.enumerated() {
                let actual = receipt.preflight[index]
                if actual.kind != expected.kind || actual.name != expected.name
                    || actual.path != expected.path || actual.expectedSHA256 != expected.expected
                {
                    issues.append("preflight check \(index) does not match plan")
                }
            }
        }
        for check in receipt.preflight {
            let expectedMatched = check.actualSHA256 != nil
                && (check.expectedSHA256 == nil || check.actualSHA256 == check.expectedSHA256)
            if check.matched != expectedMatched {
                issues.append("preflight check \(check.name) has inconsistent matched flag")
            }
            if let actual = check.actualSHA256, !isLowercaseHex(actual, count: 64) {
                issues.append("preflight check \(check.name) actualSHA256 is not 64 lowercase hex")
            }
            if let expected = check.expectedSHA256, !isLowercaseHex(expected, count: 64) {
                issues.append("preflight check \(check.name) expectedSHA256 is not 64 lowercase hex")
            }
        }

        let order = receipt.plan.executionOrder()
        if receipt.runs.count > order.count {
            issues.append("runs exceed planned execution order")
        }
        for (index, run) in receipt.runs.enumerated() {
            if run.index != index {
                issues.append("run \(index) has index \(run.index)")
            }
            if run.block != index / 4 || run.position != index % 4 {
                issues.append("run \(index) has inconsistent block/position")
            }
            if index < order.count, run.arm != order[index] {
                issues.append("run \(index) has arm \(run.arm), expected \(order[index])")
            }
            if !run.durationMilliseconds.isFinite || run.durationMilliseconds < 0 {
                issues.append("run \(index) has invalid durationMilliseconds")
            }
            if run.stdoutBytes < 0 || run.stderrBytes < 0 {
                issues.append("run \(index) has negative output byte count")
            }
            if let metric = run.metric, (!metric.isFinite || metric <= 0) {
                issues.append("run \(index) has invalid metric")
            }
            let arm = run.arm == "baseline" ? receipt.plan.baseline : receipt.plan.candidate
            if run.succeeded && !CertifiedHeadCounts.accepts(run.certifiedHead, plan: receipt.plan, arm: arm) {
                issues.append("run \(index) lacks successful certified-head evidence")
            }
            if run.succeeded {
                let pin = receipt.preflight.first { $0.kind == "executable" && $0.name == run.arm }
                if run.executable != arm.executable || pin?.matched != true || run.executableSHA256 != pin?.actualSHA256 {
                    issues.append("run \(index) does not match its preflight executable")
                }
            }
            for (label, value) in [
                ("executableSHA256", run.executableSHA256),
                ("stdoutSHA256", run.stdoutSHA256),
                ("stderrSHA256", run.stderrSHA256),
                ("parityDigest", run.parityDigest),
            ] where value != nil {
                if !isLowercaseHex(value!, count: 64) {
                    issues.append("run \(index) \(label) is not 64 lowercase hex")
                }
            }
        }

        let evaluation = BenchmarkHarnessEvaluator.evaluate(
            plan: receipt.plan, preflight: receipt.preflight, runs: receipt.runs
        )
        if evaluation.blocks != receipt.blocks {
            issues.append("blocks do not match runs")
        }
        if evaluation.summary != receipt.summary {
            issues.append("summary does not match runs")
        }
        if evaluation.gates != receipt.gates {
            issues.append("gates do not match runs")
        }
        if evaluation.verdict != receipt.verdict {
            issues.append("verdict does not match gates")
        }

        if receipt.receiptSHA256 == nil {
            issues.append("missing receiptSHA256")
        } else {
            var unsigned = receipt
            unsigned.receiptSHA256 = nil
            if let data = try? BenchmarkHarnessJSON.canonicalData(unsigned) {
                let computed = BenchmarkHarnessDigest.sha256Hex(data)
                if computed != receipt.receiptSHA256 {
                    issues.append("receiptSHA256 does not match canonical receipt contents")
                }
            } else {
                issues.append("cannot re-encode receipt for digest verification")
            }
        }

        return BenchmarkHarnessVerification(
            valid: issues.isEmpty,
            verdict: evaluation.verdict,
            issues: issues,
            receiptSHA256: receipt.receiptSHA256
        )
    }
}

private func isLowercaseHex(_ value: String, count: Int) -> Bool {
    guard value.count == count else { return false }
    return value.unicodeScalars.allSatisfy {
        ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
    }
}
