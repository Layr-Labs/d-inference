import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum BenchmarkHarnessTimestamp {
    public static func now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }
}

public enum BenchmarkHarnessRunner {
    private static let maximumStdoutBytes = 64 << 20

    public static func run(
        plan: BenchmarkHarnessPlan,
        host: BenchmarkHarnessHost = .current(),
        generatedAt: String = BenchmarkHarnessTimestamp.now()
    ) throws -> BenchmarkHarnessReceipt {
        let issues = plan.validationIssues()
        guard issues.isEmpty else { throw BenchmarkHarnessError.invalidPlan(issues) }

        let preflight = preflightChecks(plan: plan)
        let preflightPassed = !preflight.isEmpty && preflight.allSatisfy(\.matched)
        var runs: [BenchmarkHarnessRun] = []
        if preflightPassed {
            for (index, armName) in plan.executionOrder().enumerated() {
                let arm = armName == "baseline" ? plan.baseline : plan.candidate
                guard let digest = preflight.first(where: {
                    $0.kind == "executable" && $0.name == armName
                })?.actualSHA256 else { break }
                let run = execute(plan: plan, armName: armName, arm: arm, index: index, preflightSHA: digest)
                runs.append(run)
                if !run.succeeded { break }
            }
        }

        let evaluation = BenchmarkHarnessEvaluator.evaluate(plan: plan, preflight: preflight, runs: runs)
        var receipt = BenchmarkHarnessReceipt(
            schemaVersion: BenchmarkHarnessReceipt.currentSchemaVersion,
            generatedAt: generatedAt,
            host: host,
            plan: plan,
            planSHA256: try plan.sha256Hex(),
            preflight: preflight,
            runs: runs,
            blocks: evaluation.blocks,
            summary: evaluation.summary,
            gates: evaluation.gates,
            verdict: evaluation.verdict,
            receiptSHA256: nil
        )
        receipt.receiptSHA256 = BenchmarkHarnessDigest.sha256Hex(try BenchmarkHarnessJSON.canonicalData(receipt))
        return receipt
    }

    static func preflightChecks(plan: BenchmarkHarnessPlan) -> [BenchmarkHarnessPreflightCheck] {
        var checks: [BenchmarkHarnessPreflightCheck] = []
        for artifact in plan.artifacts {
            let actual = FileManager.default.fileExists(atPath: artifact.path)
                ? BenchmarkHarnessDigest.fileSHA256(URL(fileURLWithPath: artifact.path))
                : nil
            checks.append(BenchmarkHarnessPreflightCheck(
                kind: "artifact",
                name: artifact.name,
                path: artifact.path,
                expectedSHA256: artifact.sha256,
                actualSHA256: actual,
                matched: actual == artifact.sha256
            ))
        }
        for (name, arm) in [("baseline", plan.baseline), ("candidate", plan.candidate)] {
            let executable = FileManager.default.isExecutableFile(atPath: arm.executable)
            let actual = executable
                ? BenchmarkHarnessDigest.fileSHA256(URL(fileURLWithPath: arm.executable))
                : nil
            let matched = actual != nil
                && (arm.expectedExecutableSHA256 == nil || actual == arm.expectedExecutableSHA256)
            checks.append(BenchmarkHarnessPreflightCheck(
                kind: "executable",
                name: name,
                path: arm.executable,
                expectedSHA256: arm.expectedExecutableSHA256,
                actualSHA256: actual,
                matched: matched
            ))
        }
        return checks
    }

    static func childEnvironment(plan: BenchmarkHarnessPlan, arm: BenchmarkHarnessPlan.Arm) -> [String: String] {
        let processInfo = ProcessInfo.processInfo
        var environment: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": processInfo.environment["HOME"] ?? NSHomeDirectory(),
            "TMPDIR": processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(),
        ]
        for (key, value) in plan.recordedEnvironment(for: arm) { environment[key] = value }
        return environment
    }

    private static func execute(
        plan: BenchmarkHarnessPlan,
        armName: String,
        arm: BenchmarkHarnessPlan.Arm,
        index: Int,
        preflightSHA: String
    ) -> BenchmarkHarnessRun {
        let block = index / 4
        let position = index % 4
        let started = ProcessInfo.processInfo.systemUptime
        let executableURL = URL(fileURLWithPath: arm.executable)
        let executableSHA = BenchmarkHarnessDigest.fileSHA256(executableURL)

        func failure(
            exitCode: Int? = nil,
            timedOut: Bool = false,
            stdoutBytes: Int = 0,
            stdoutSHA256: String? = nil,
            stderrBytes: Int = 0,
            stderrSHA256: String? = nil,
            error: String
        ) -> BenchmarkHarnessRun {
            BenchmarkHarnessRun(
                index: index,
                block: block,
                position: position,
                arm: armName,
                executable: arm.executable,
                executableSHA256: executableSHA,
                exitCode: exitCode,
                timedOut: timedOut,
                durationMilliseconds: max(0, (ProcessInfo.processInfo.systemUptime - started) * 1000),
                stdoutBytes: stdoutBytes,
                stdoutSHA256: stdoutSHA256,
                stderrBytes: stderrBytes,
                stderrSHA256: stderrSHA256,
                metric: nil,
                parityDigest: nil,
                error: error
            )
        }

        guard FileManager.default.isExecutableFile(atPath: arm.executable) else {
            return failure(error: "executable not found or not executable")
        }
        guard executableSHA == preflightSHA else {
            return failure(error: "executable changed after preflight")
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("darkbloom-benchmark-harness-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return failure(error: "cannot create temporary directory")
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let stdoutURL = directory.appendingPathComponent("stdout")
        let stderrURL = directory.appendingPathComponent("stderr")
        guard FileManager.default.createFile(atPath: stdoutURL.path, contents: nil),
            FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
        else {
            return failure(error: "cannot create temporary output files")
        }
        let stdoutHandle: FileHandle
        let stderrHandle: FileHandle
        do {
            stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
            stderrHandle = try FileHandle(forWritingTo: stderrURL)
        } catch {
            return failure(error: "cannot open temporary output files")
        }
        defer {
            try? stdoutHandle.close()
            try? stderrHandle.close()
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arm.arguments
        process.environment = childEnvironment(plan: plan, arm: arm)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle
        let waiter = ProcessWaiter()
        process.terminationHandler = { _ in waiter.signal() }
        do {
            try process.run()
        } catch {
            return failure(error: "cannot launch process")
        }

        let timedOut = waiter.wait(seconds: plan.timeoutSeconds) == .timedOut
        if timedOut {
            process.terminate()
            if waiter.wait(seconds: 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = waiter.wait(seconds: 2)
            }
        }

        try? stdoutHandle.close()
        try? stderrHandle.close()
        let stdoutBytes = fileSize(stdoutURL)
        let stdoutSHA = BenchmarkHarnessDigest.fileSHA256(stdoutURL)
        let stderrBytes = fileSize(stderrURL)
        let stderrSHA = BenchmarkHarnessDigest.fileSHA256(stderrURL)
        let exitCode: Int? = timedOut ? nil : Int(process.terminationStatus)

        if timedOut {
            return failure(
                exitCode: exitCode, timedOut: true,
                stdoutBytes: stdoutBytes, stdoutSHA256: stdoutSHA,
                stderrBytes: stderrBytes, stderrSHA256: stderrSHA,
                error: "timed out after \(plan.timeoutSeconds) seconds"
            )
        }
        if let exitCode, exitCode != 0 {
            return failure(
                exitCode: exitCode,
                stdoutBytes: stdoutBytes, stdoutSHA256: stdoutSHA,
                stderrBytes: stderrBytes, stderrSHA256: stderrSHA,
                error: "exit \(exitCode)"
            )
        }
        guard stdoutBytes <= maximumStdoutBytes else {
            return failure(
                exitCode: exitCode ?? 0,
                stdoutBytes: stdoutBytes, stdoutSHA256: stdoutSHA,
                stderrBytes: stderrBytes, stderrSHA256: stderrSHA,
                error: "stdout exceeds \(maximumStdoutBytes) bytes"
            )
        }
        guard let stdoutData = try? Data(contentsOf: stdoutURL) else {
            return failure(
                exitCode: exitCode ?? 0,
                stdoutBytes: stdoutBytes, stdoutSHA256: stdoutSHA,
                stderrBytes: stderrBytes, stderrSHA256: stderrSHA,
                error: "cannot read stdout"
            )
        }
        let json: BenchmarkHarnessJSONValue
        do {
            json = try JSONDecoder().decode(BenchmarkHarnessJSONValue.self, from: stdoutData)
        } catch {
            return failure(
                exitCode: exitCode ?? 0,
                stdoutBytes: stdoutBytes, stdoutSHA256: stdoutSHA,
                stderrBytes: stderrBytes, stderrSHA256: stderrSHA,
                error: "stdout is not valid JSON"
            )
        }
        struct PathEvidence: Decodable { let certifiedHead: [CertifiedHeadCounts] }
        var counts: [CertifiedHeadCounts]?
        if case let .object(fields) = json, fields["certifiedHead"] != nil {
            counts = (try? JSONDecoder().decode(PathEvidence.self, from: stdoutData))?.certifiedHead ?? []
        }
        guard CertifiedHeadCounts.accepts(counts, plan: plan, arm: arm) else {
            return failure(
                exitCode: exitCode ?? 0, stdoutBytes: stdoutBytes, stdoutSHA256: stdoutSHA,
                stderrBytes: stderrBytes, stderrSHA256: stderrSHA,
                error: "missing, malformed or fallback certified-head path evidence")
        }
        guard let metricPath = BenchmarkHarnessJSONPath(plan.metric.path),
            let metricValue = metricPath.value(in: json),
            let metric = metricValue.finitePositiveNumber
        else {
            return failure(
                exitCode: exitCode ?? 0,
                stdoutBytes: stdoutBytes, stdoutSHA256: stdoutSHA,
                stderrBytes: stderrBytes, stderrSHA256: stderrSHA,
                error: "metric \(plan.metric.name) missing or not a finite positive number at \(plan.metric.path)"
            )
        }
        var parityDigest: String?
        if let parity = plan.parity {
            guard let parityPath = BenchmarkHarnessJSONPath(parity.path),
                let parityValue = parityPath.value(in: json)
            else {
                return failure(
                    exitCode: exitCode ?? 0,
                    stdoutBytes: stdoutBytes, stdoutSHA256: stdoutSHA,
                    stderrBytes: stderrBytes, stderrSHA256: stderrSHA,
                    error: "\(parity.name) missing at \(parity.path)"
                )
            }
            guard let canonical = try? BenchmarkHarnessJSON.canonicalData(parityValue) else {
                return failure(
                    exitCode: exitCode ?? 0,
                    stdoutBytes: stdoutBytes, stdoutSHA256: stdoutSHA,
                    stderrBytes: stderrBytes, stderrSHA256: stderrSHA,
                    error: "\(parity.name) cannot be canonicalized"
                )
            }
            parityDigest = BenchmarkHarnessDigest.sha256Hex(canonical)
        }
        return BenchmarkHarnessRun(
            index: index,
            block: block,
            position: position,
            arm: armName,
            executable: arm.executable,
            executableSHA256: executableSHA,
            exitCode: exitCode ?? 0,
            timedOut: false,
            durationMilliseconds: max(0, (ProcessInfo.processInfo.systemUptime - started) * 1000),
            stdoutBytes: stdoutBytes,
            stdoutSHA256: stdoutSHA,
            stderrBytes: stderrBytes,
            stderrSHA256: stderrSHA,
            metric: metric,
            parityDigest: parityDigest,
            certifiedHead: counts,
            error: nil
        )
    }

    private static func fileSize(_ url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.intValue ?? 0
    }
}

private final class ProcessWaiter: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    func signal() {
        semaphore.signal()
    }

    func wait(seconds: Double) -> DispatchTimeoutResult {
        semaphore.wait(timeout: .now() + seconds)
    }
}
