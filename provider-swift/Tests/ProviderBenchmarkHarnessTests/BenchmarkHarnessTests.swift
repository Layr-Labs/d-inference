import Foundation
import Testing
@testable import ProviderBenchmarkHarness

@Suite("benchmark harness")
struct BenchmarkHarnessTests {
    private let fixedHost = BenchmarkHarnessHost(
        operatingSystemVersion: "TestOS 1",
        osBuild: "TEST",
        architecture: "arm64",
        chip: "Test Chip",
        physicalMemoryBytes: 1024,
        logicalCPUCount: 2,
        loadAverage: [0.1, 0.2, 0.3]
    )

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("benchmark-harness-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private let script = """
        if [ -n "${HARNESS_PARENT_SECRET:-}" ]; then exit 9; fi
        printf '{"tps":%s,"tokens":%s}\\n' "$HARNESS_TPS" "$HARNESS_TOKENS_JSON"
        printf '%s\\n' "$HARNESS_ARM" >> "$ORDER_LOG"
        """

    private func makePlan(
        orderLog: URL,
        baselineTPS: String = "100",
        candidateTPS: String = "105",
        baselineTokens: String = "[1,2,3]",
        candidateTokens: String = "[1,2,3]",
        metricName: String = "tps",
        metricPath: String = "tps",
        higherIsBetter: Bool = true,
        minSpeedup: Double = 1.04,
        blocks: Int = 2,
        timeoutSeconds: Double = 10,
        artifacts: [BenchmarkHarnessPlan.ArtifactPin] = [],
        expectedExecutableSHA256: String? = nil
    ) -> BenchmarkHarnessPlan {
        BenchmarkHarnessPlan(
            name: "unit-plan",
            baseline: BenchmarkHarnessPlan.Arm(
                executable: "/bin/sh",
                arguments: ["-c", script],
                environment: [
                    "HARNESS_ARM": "baseline",
                    "HARNESS_TPS": baselineTPS,
                    "HARNESS_TOKENS_JSON": baselineTokens,
                ],
                expectedExecutableSHA256: expectedExecutableSHA256
            ),
            candidate: BenchmarkHarnessPlan.Arm(
                executable: "/bin/sh",
                arguments: ["-c", script],
                environment: [
                    "HARNESS_ARM": "candidate",
                    "HARNESS_TPS": candidateTPS,
                    "HARNESS_TOKENS_JSON": candidateTokens,
                ],
                expectedExecutableSHA256: expectedExecutableSHA256
            ),
            metric: BenchmarkHarnessPlan.Metric(
                name: metricName, path: metricPath, unit: "tok/s", higherIsBetter: higherIsBetter
            ),
            parity: BenchmarkHarnessPlan.Parity(name: "tokens", path: "tokens"),
            blocks: blocks,
            timeoutSeconds: timeoutSeconds,
            minSpeedup: minSpeedup,
            minPairedBlocks: 2,
            requireTokenParity: true,
            artifacts: artifacts,
            environment: ["ORDER_LOG": orderLog.path, "HARNESS_TPS": "1"]
        )
    }

    private func fixedRun(_ plan: BenchmarkHarnessPlan) throws -> BenchmarkHarnessReceipt {
        try BenchmarkHarnessRunner.run(plan: plan, host: fixedHost, generatedAt: "2026-12-16T00:00:00Z")
    }

    @Test func promotedCertifiedHeadRequiresDeclaredShapeAndEvidence() throws {
        let rows = "DARKBLOOM_BENCHMARK_CERTIFIED_HEAD_ROWS"
        let master = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD"
        let b3 = [CertifiedHeadCounts(rows: 3, offers: 4, successes: 4, fallbacks: 0)]
        let plan = makePlan(orderLog: URL(fileURLWithPath: "/unused"))
        func accepts(_ counts: [CertifiedHeadCounts]?, _ env: [String: String],
                     _ workload: BenchmarkHarnessPlan.Arm.Workload = .gemma4CertifiedHead) -> Bool {
            var arm = plan.candidate
            arm.environment = env
            arm.workload = workload
            return CertifiedHeadCounts.accepts(counts, plan: plan, arm: arm)
        }
        #expect(!accepts(nil, [:]))
        #expect(!accepts(nil, [master: ""]))
        #expect(!accepts(nil, [rows: "3"]))
        #expect(!accepts(b3, [:]))
        #expect(!accepts(b3, [rows: "1"]))
        #expect(accepts(b3, [rows: "3"]))
        #expect(accepts(nil, [:], .generic))
        #expect(accepts(nil, [master: "0"], .gemma4FullProjection))
        for key in [master, master + "_MULTI_ROW", master + "_TEMPERATURE"] {
            #expect(!accepts(nil, [key: "1"], .generic))
            #expect(!accepts(b3, [key: "1"]))
        }
    }

    @Test func fullProjectionRequiresExplicitZeroAfterArmOverrides() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD"
        var plan = makePlan(orderLog: dir.appendingPathComponent("baseline"))
        #expect(plan.validationIssues().isEmpty)
        plan.baseline.workload = .gemma4FullProjection
        plan.baseline.expectedExecutableSHA256 = BenchmarkHarnessDigest.fileSHA256(URL(fileURLWithPath: plan.baseline.executable))
        // This fixture models a promoted child: absent and empty both select certification.
        plan.baseline.arguments = ["-c", "test \"${DARKBLOOM_GEMMA4_CERTIFIED_HEAD:-1}\" = 0 || exit 8\n" + script]
        #expect(plan.validationIssues().contains { $0.contains("full projection requires explicit") })
        #expect(throws: BenchmarkHarnessError.self) { try fixedRun(plan) }
        plan.environment[key] = "0"
        #expect(plan.validationIssues().isEmpty)
        for invalid in ["", "1", "off", " 0"] {
            plan.baseline.environment?[key] = invalid
            #expect(plan.validationIssues().contains { $0.contains("full projection requires explicit") })
        }
        plan.environment[key] = "1"
        plan.baseline.environment?[key] = "0"
        plan.candidate.environment?[key] = "0"
        let receipt = try fixedRun(plan)
        #expect(receipt.verdict == "PASS")
        #expect(BenchmarkHarnessReceiptVerifier.verify(receipt).valid)
        for invalid in [nil, "", "1"] as [String?] {
            var changed = receipt
            changed.plan.environment[key] = nil
            changed.plan.baseline.environment?[key] = invalid
            let result = BenchmarkHarnessReceiptVerifier.verify(changed)
            #expect(!result.valid)
            #expect(result.issues.contains { $0.contains("full projection requires explicit") })
        }
    }

    @Test func mixedChildDefaultsUseOnlyPinnedArmPolicyForOfflineVerification() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var plan = makePlan(orderLog: dir.appendingPathComponent("implicit"))
        plan.baseline.workload = .gemma4FullProjection
        plan.baseline.environment?["DARKBLOOM_GEMMA4_CERTIFIED_HEAD"] = "0"
        plan.candidate.workload = .gemma4CertifiedHead
        plan.candidate.executable = "/bin/bash"
        #expect(plan.validationIssues().count == 2)
        plan.baseline.expectedExecutableSHA256 = BenchmarkHarnessDigest.fileSHA256(URL(fileURLWithPath: plan.baseline.executable))
        plan.candidate.expectedExecutableSHA256 = BenchmarkHarnessDigest.fileSHA256(URL(fileURLWithPath: plan.candidate.executable))
        let missing = try fixedRun(plan)
        #expect(missing.verdict == "FAIL")
        #expect(missing.runs.last?.error?.contains("certified-head") == true)
        plan.candidate.environment?["DARKBLOOM_BENCHMARK_CERTIFIED_HEAD_ROWS"] = "3"
        let declared = try fixedRun(plan)
        #expect(declared.verdict == "FAIL")
        plan.candidate.arguments = ["-c", #"printf '%s' '{"tps":105,"tokens":[1,2,3],"certifiedHead":[{"rows":3,"offers":4,"successes":4,"fallbacks":0}]}'"#]
        var receipt = try fixedRun(plan)
        #expect(receipt.verdict == "PASS")
        #expect(BenchmarkHarnessReceiptVerifier.verify(receipt).valid)
        let encoded = try JSONEncoder().encode(receipt)
        let offline = try JSONDecoder().decode(BenchmarkHarnessReceipt.self, from: encoded)
        #expect(offline.plan.candidate.workload == .gemma4CertifiedHead)
        #expect(offline.plan.baseline.workload == .gemma4FullProjection)
        #expect(BenchmarkHarnessReceiptVerifier.verify(offline).valid)
        var wrongPin = offline
        wrongPin.plan.candidate.executable = offline.plan.baseline.executable
        #expect(BenchmarkHarnessReceiptVerifier.verify(wrongPin).issues.contains { $0.contains("preflight executable") })
        receipt.runs[1].certifiedHead = nil
        let verification = BenchmarkHarnessReceiptVerifier.verify(receipt)
        #expect(verification.issues.contains { $0.contains("lacks successful certified-head evidence") })
    }

    @Test func certifiedHeadQualificationRequiresSuccessfulMeasuredShape() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var plan = makePlan(orderLog: dir.appendingPathComponent("order"))
        plan.candidate.workload = .gemma4CertifiedHead
        plan.candidate.expectedExecutableSHA256 = BenchmarkHarnessDigest.fileSHA256(URL(fileURLWithPath: plan.candidate.executable))
        plan.candidate.environment?["DARKBLOOM_GEMMA4_CERTIFIED_HEAD"] = "1"
        plan.candidate.environment?["DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW"] = "1"
        plan.candidate.environment?["DARKBLOOM_BENCHMARK_CERTIFIED_HEAD_ROWS"] = "3"
        let scope = "DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE"
        plan.candidate.environment?[scope] = "0"
        let missing = try fixedRun(plan)
        #expect(missing.runs.last?.error?.contains("certified-head") == true)
        let success = #"{"rows":3,"offers":4,"successes":4,"fallbacks":0}"#
        func output(_ row: String) -> [String] {
            ["-c", "printf '%s' '{\"tps\":105,\"tokens\":[1,2,3],\"certifiedHead\":[\(row)]}'"]
        }
        for row in [#"{"rows":1,"offers":4,"successes":4,"fallbacks":0}"#,
                    #"{"rows":3,"offers":4,"successes":3,"fallbacks":1}"#,
                    #"{"rows":3,"offers":0,"successes":0,"fallbacks":0}"#, "{}"] {
            plan.candidate.arguments = output(row)
            let failed = try fixedRun(plan)
            #expect(failed.runs.last?.error?.contains("certified-head") == true)
        }
        plan.candidate.arguments = output(success)
        plan.candidate.environment?[scope] = "1"
        let framed = try fixedRun(plan)
        #expect(framed.runs.last?.succeeded == false)
        plan.candidate.environment?[scope] = "0"
        var receipt = try fixedRun(plan)
        #expect(receipt.runs.count == 8)
        #expect(BenchmarkHarnessReceiptVerifier.verify(receipt).valid)
        receipt.runs[1].certifiedHead = nil
        #expect(!BenchmarkHarnessReceiptVerifier.verify(receipt).valid)
    }

    @Test func digestKnownVectorAndCanonicalPlanStability() throws {
        #expect(BenchmarkHarnessDigest.sha256Hex("abc")
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("abc.txt")
        try Data("abc".utf8).write(to: file)
        #expect(BenchmarkHarnessDigest.fileSHA256(file)
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(BenchmarkHarnessDigest.fileSHA256(dir.appendingPathComponent("missing")) == nil)

        let first = """
            {"name":"stable","baseline":{"executable":"/bin/sh"},"candidate":{"executable":"/bin/sh"},
             "metric":{"name":"tps","path":"tps"},"parity":{"path":"tokens"}}
            """
        let second = """
            {"parity":{"name":"parity","path":"tokens"},"metric":{"path":"tps","higherIsBetter":true,"name":"tps"},
             "candidate":{"executable":"/bin/sh","arguments":[],"environment":null},"baseline":{"executable":"/bin/sh"},
             "name":"stable","blocks":2,"minSpeedup":1.0,"minPairedBlocks":2,"requireTokenParity":true,
             "timeoutSeconds":300,"artifacts":[],"environment":{},"schemaVersion":1}
            """
        let planA = try BenchmarkHarnessJSON.decodePlan(from: Data(first.utf8))
        let planB = try BenchmarkHarnessJSON.decodePlan(from: Data(second.utf8))
        #expect(planA.validationIssues().isEmpty)
        #expect(planA == planB)
        #expect(try planA.sha256Hex() == planB.sha256Hex())
        let outline = try planA.inspection()
        #expect(outline.executionOrder == [
            "baseline", "candidate", "candidate", "baseline",
            "baseline", "candidate", "candidate", "baseline",
        ])
        #expect(outline.expectedRuns == 8)
        #expect(outline.planSHA256 == (try planA.sha256Hex()))

        let nested = try JSONDecoder().decode(
            BenchmarkHarnessJSONValue.self,
            from: Data("{\"decode\":[{\"perSequenceTokensPerSecond\":12.5}],\"tokens\":[1,2,3],\"one\":1,\"is\":true}".utf8)
        )
        #expect(BenchmarkHarnessJSONPath("decode[0].perSequenceTokensPerSecond")?.value(in: nested)?.finitePositiveNumber == 12.5)
        #expect(BenchmarkHarnessJSONPath("decode.0.perSequenceTokensPerSecond")?.value(in: nested)?.finitePositiveNumber == 12.5)
        #expect(BenchmarkHarnessJSONPath("tokens[1]")?.value(in: nested) == .number(2))
        #expect(BenchmarkHarnessJSONPath("one")?.value(in: nested) == .number(1))
        #expect(BenchmarkHarnessJSONPath("is")?.value(in: nested)?.finitePositiveNumber == nil)
        for invalid in ["", ".tps", "tps.", "decode[]", "decode[-1]", "decode[0", "decode[0]x", "a..b"] {
            #expect(BenchmarkHarnessJSONPath(invalid) == nil)
        }
    }

    @Test func planValidationRejectsInvalidInputs() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let orderLog = dir.appendingPathComponent("order.log")
        let valid = makePlan(orderLog: orderLog)
        #expect(valid.validationIssues().isEmpty)

        var noParity = valid
        noParity.parity = nil
        #expect(noParity.validationIssues().contains("requireTokenParity is true but parity is not configured"))
        noParity.requireTokenParity = false
        #expect(noParity.validationIssues().isEmpty)

        var badMetricPath = valid
        badMetricPath.metric.path = "decode..value"
        #expect(badMetricPath.validationIssues().contains { $0.contains("metric.path") })

        var noBlocks = valid
        noBlocks.blocks = 0
        #expect(noBlocks.validationIssues().contains { $0.contains("blocks") })
        var tooManyPaired = valid
        tooManyPaired.minPairedBlocks = 3
        #expect(tooManyPaired.validationIssues().contains { $0.contains("minPairedBlocks") })
        var badSpeedup = valid
        badSpeedup.minSpeedup = 0
        #expect(badSpeedup.validationIssues().contains { $0.contains("minSpeedup") })
        var badTimeout = valid
        badTimeout.timeoutSeconds = .infinity
        #expect(badTimeout.validationIssues().contains { $0.contains("timeoutSeconds") })
        var relativeExecutable = valid
        relativeExecutable.baseline.executable = "bin/sh"
        #expect(relativeExecutable.validationIssues().contains { $0.contains("baseline.executable") })
        var badEnv = valid
        badEnv.environment["BAD-KEY"] = "1"
        #expect(badEnv.validationIssues().contains { $0.contains("environment key") })
        var badExpected = valid
        badExpected.candidate.expectedExecutableSHA256 = String(repeating: "A", count: 64)
        #expect(badExpected.validationIssues().contains { $0.contains("expectedExecutableSHA256") })
        var badArtifacts = valid
        badArtifacts.artifacts = [
            BenchmarkHarnessPlan.ArtifactPin(name: "weights", path: "relative", sha256: "abc"),
            BenchmarkHarnessPlan.ArtifactPin(name: "weights", path: "/tmp/weights", sha256: String(repeating: "g", count: 64)),
        ]
        let artifactIssues = badArtifacts.validationIssues()
        #expect(artifactIssues.contains { $0.contains("duplicate artifact pin name") })
        #expect(artifactIssues.contains { $0.contains("path must be absolute") })
        #expect(artifactIssues.contains { $0.contains("sha256 must be 64 lowercase hex") })
        var badSource = valid
        badSource.sourceSHA = "not-a-sha"
        #expect(badSource.validationIssues().contains { $0.contains("sourceSHA") })

        do {
            _ = try badMetricPath.inspection()
            Issue.record("invalid plan produced an inspection")
        } catch let error as BenchmarkHarnessError {
            guard case .invalidPlan(let issues) = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
            #expect(issues.contains { $0.contains("metric.path") })
        }
        #expect(throws: BenchmarkHarnessError.self) {
            _ = try BenchmarkHarnessRunner.run(plan: badMetricPath)
        }
        #expect(!FileManager.default.fileExists(atPath: orderLog.path))
        do {
            _ = try BenchmarkHarnessJSON.decodePlan(from: Data("not json".utf8))
            Issue.record("accepted invalid JSON")
        } catch let error as BenchmarkHarnessError {
            guard case .decode = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        }
    }

    @Test func abbaReceiptPassesAndVerifies() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        setenv("HARNESS_PARENT_SECRET", "must-not-inherit", 1)
        defer { unsetenv("HARNESS_PARENT_SECRET") }
        let orderLog = dir.appendingPathComponent("order.log")
        let plan = makePlan(orderLog: orderLog)
        let receipt = try fixedRun(plan)

        let lines = try String(contentsOf: orderLog, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(lines == [
            "baseline", "candidate", "candidate", "baseline",
            "baseline", "candidate", "candidate", "baseline",
        ])
        #expect(receipt.verdict == "PASS")
        #expect(receipt.gates.allSatisfy { $0.passed })
        #expect(receipt.gates.map(\.name) == ["execution", "artifacts", "tokenParity", "speed"])
        #expect(receipt.generatedAt == "2026-12-16T00:00:00Z")
        #expect(receipt.host == fixedHost)
        #expect(receipt.preflight.count == 2)
        #expect(receipt.preflight.allSatisfy { $0.kind == "executable" && $0.matched })
        #expect(receipt.runs.count == 8)
        #expect(receipt.runs.map(\.metric) == [100, 105, 105, 100, 100, 105, 105, 100])
        #expect(receipt.runs.map(\.arm) == plan.executionOrder())
        #expect(receipt.runs.allSatisfy { $0.exitCode == 0 && !$0.timedOut && $0.error == nil })
        #expect(receipt.runs.allSatisfy { $0.executableSHA256 == receipt.preflight[0].actualSHA256 })
        #expect(receipt.runs.allSatisfy { ($0.stdoutSHA256?.count ?? 0) == 64 && $0.stdoutBytes > 0 })
        #expect(receipt.blocks.count == 2)
        #expect(receipt.blocks.allSatisfy { abs($0.improvement - 1.05) < 1e-12 })
        let summary = try #require(receipt.summary)
        #expect(summary.metricName == "tps")
        #expect(summary.metricUnit == "tok/s")
        #expect(summary.pairedBlocks == 2)
        #expect(summary.baselineMedian == 100)
        #expect(summary.candidateMedian == 105)
        #expect(abs(summary.medianImprovement - 1.05) < 1e-12)
        #expect(abs(summary.minImprovement - 1.05) < 1e-12)
        #expect(abs(summary.maxImprovement - 1.05) < 1e-12)
        #expect(receipt.planSHA256 == (try plan.sha256Hex()))
        #expect(receipt.receiptSHA256?.count == 64)

        let verification = BenchmarkHarnessReceiptVerifier.verify(receipt)
        #expect(verification.valid)
        #expect(verification.verdict == "PASS")
        #expect(verification.issues.isEmpty)
        #expect(verification.receiptSHA256 == receipt.receiptSHA256)

        let pretty = try BenchmarkHarnessJSON.canonicalString(receipt, pretty: true)
        let roundTrip = try BenchmarkHarnessJSON.decodeReceipt(from: Data(pretty.utf8))
        #expect(roundTrip == receipt)
        #expect(BenchmarkHarnessReceiptVerifier.verify(roundTrip).valid)
    }

    @Test func speedGateFailsRegressionAndLowerIsBetterInverts() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let slowLog = dir.appendingPathComponent("slow.log")
        let slow = makePlan(orderLog: slowLog, baselineTPS: "100", candidateTPS: "99", minSpeedup: 1.0)
        let slowReceipt = try fixedRun(slow)
        #expect(slowReceipt.verdict == "FAIL")
        #expect(slowReceipt.gates.first { $0.name == "speed" }?.passed == false)
        #expect(slowReceipt.gates.filter { $0.name != "speed" }.allSatisfy { $0.passed })
        let slowVerification = BenchmarkHarnessReceiptVerifier.verify(slowReceipt)
        #expect(slowVerification.valid)
        #expect(slowVerification.verdict == "FAIL")

        let latencyLog = dir.appendingPathComponent("latency.log")
        let latency = makePlan(
            orderLog: latencyLog,
            baselineTPS: "100",
            candidateTPS: "90",
            metricName: "firstTokenMilliseconds",
            higherIsBetter: false,
            minSpeedup: 1.1
        )
        let latencyReceipt = try fixedRun(latency)
        #expect(latencyReceipt.verdict == "PASS")
        let latencySummary = try #require(latencyReceipt.summary)
        #expect(abs(latencySummary.medianImprovement - (100.0 / 90.0)) < 1e-12)
        #expect(BenchmarkHarnessReceiptVerifier.verify(latencyReceipt).valid)
    }

    @Test func tokenParityMismatchFails() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let orderLog = dir.appendingPathComponent("parity.log")
        let plan = makePlan(
            orderLog: orderLog,
            baselineTokens: "[1,2,3]",
            candidateTokens: "[1,2,4]"
        )
        let receipt = try fixedRun(plan)
        #expect(receipt.verdict == "FAIL")
        let parity = try #require(receipt.gates.first { $0.name == "tokenParity" })
        #expect(!parity.passed)
        #expect(parity.detail.contains("distinct tokens digests"))
        #expect(receipt.gates.first { $0.name == "speed" }?.passed == true)
        let verification = BenchmarkHarnessReceiptVerifier.verify(receipt)
        #expect(verification.valid)
        #expect(verification.verdict == "FAIL")
    }

    @Test func timeoutAbortsAndProducesVerifiableFailure() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let orderLog = dir.appendingPathComponent("timeout.log")
        let plan = BenchmarkHarnessPlan(
            name: "timeout",
            baseline: BenchmarkHarnessPlan.Arm(executable: "/bin/sh", arguments: ["-c", "exec sleep 5"]),
            candidate: BenchmarkHarnessPlan.Arm(executable: "/bin/sh", arguments: ["-c", "exec sleep 5"]),
            metric: BenchmarkHarnessPlan.Metric(name: "tps", path: "tps"),
            parity: BenchmarkHarnessPlan.Parity(path: "tokens"),
            blocks: 1,
            timeoutSeconds: 0.2,
            minSpeedup: 1,
            minPairedBlocks: 1,
            requireTokenParity: true,
            environment: ["ORDER_LOG": orderLog.path]
        )
        let started = ProcessInfo.processInfo.systemUptime
        let receipt = try fixedRun(plan)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        #expect(elapsed < 4)
        #expect(receipt.runs.count == 1)
        let run = try #require(receipt.runs.first)
        #expect(run.timedOut)
        #expect(run.succeeded == false)
        #expect(run.error?.contains("timed out") == true)
        #expect(receipt.verdict == "FAIL")
        #expect(receipt.gates.first { $0.name == "execution" }?.passed == false)
        #expect(BenchmarkHarnessReceiptVerifier.verify(receipt).valid)
    }

    @Test func nonzeroExitAndInvalidStdoutAbortExecution() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let nonzeroPlan = BenchmarkHarnessPlan(
            name: "nonzero",
            baseline: BenchmarkHarnessPlan.Arm(
                executable: "/bin/sh",
                arguments: ["-c", "printf '{\"tps\":100,\"tokens\":[1,2,3]}'; exit 3"]
            ),
            candidate: BenchmarkHarnessPlan.Arm(executable: "/bin/sh", arguments: ["-c", "exec true"]),
            metric: BenchmarkHarnessPlan.Metric(name: "tps", path: "tps"),
            parity: BenchmarkHarnessPlan.Parity(path: "tokens"),
            blocks: 1,
            timeoutSeconds: 5,
            minSpeedup: 1,
            minPairedBlocks: 1,
            requireTokenParity: true
        )
        let nonzero = try fixedRun(nonzeroPlan)
        #expect(nonzero.runs.count == 1)
        #expect(nonzero.runs[0].exitCode == 3)
        #expect(nonzero.runs[0].error == "exit 3")
        #expect(nonzero.verdict == "FAIL")
        #expect(BenchmarkHarnessReceiptVerifier.verify(nonzero).valid)

        for (script, expectedFragment) in [
            ("printf 'not-json'", "stdout is not valid JSON"),
            ("printf '{\"tps\":true,\"tokens\":[1,2,3]}'", "metric tps missing"),
            ("printf '{\"tps\":0,\"tokens\":[1,2,3]}'", "metric tps missing"),
            ("printf '{\"tps\":100}'", "tokens missing"),
        ] {
            let plan = BenchmarkHarnessPlan(
                name: "parse",
                baseline: BenchmarkHarnessPlan.Arm(executable: "/bin/sh", arguments: ["-c", script]),
                candidate: BenchmarkHarnessPlan.Arm(executable: "/bin/sh", arguments: ["-c", script]),
                metric: BenchmarkHarnessPlan.Metric(name: "tps", path: "tps"),
                parity: BenchmarkHarnessPlan.Parity(name: "tokens", path: "tokens"),
                blocks: 1,
                timeoutSeconds: 5,
                minSpeedup: 1,
                minPairedBlocks: 1,
                requireTokenParity: true
            )
            let receipt = try fixedRun(plan)
            #expect(receipt.runs.count == 1)
            #expect(receipt.runs[0].error?.contains(expectedFragment) == true)
            #expect(receipt.verdict == "FAIL")
            #expect(BenchmarkHarnessReceiptVerifier.verify(receipt).valid)
        }
    }

    @Test func artifactAndExecutablePinsFailClosed() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let artifact = dir.appendingPathComponent("weights.bin")
        try Data("weights".utf8).write(to: artifact)
        let artifactSHA = BenchmarkHarnessDigest.sha256Hex(Data("weights".utf8))
        let orderLog = dir.appendingPathComponent("pins.log")

        let mismatched = makePlan(
            orderLog: orderLog,
            artifacts: [BenchmarkHarnessPlan.ArtifactPin(
                name: "weights", path: artifact.path, sha256: String(repeating: "0", count: 64)
            )]
        )
        let mismatchReceipt = try fixedRun(mismatched)
        #expect(mismatchReceipt.runs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: orderLog.path))
        #expect(mismatchReceipt.verdict == "FAIL")
        let artifactGate = try #require(mismatchReceipt.gates.first { $0.name == "artifacts" })
        #expect(!artifactGate.passed)
        #expect(artifactGate.detail.contains("artifact:weights"))
        let mismatchVerification = BenchmarkHarnessReceiptVerifier.verify(mismatchReceipt)
        #expect(mismatchVerification.valid)
        #expect(mismatchVerification.verdict == "FAIL")

        let shSHA = try #require(BenchmarkHarnessDigest.fileSHA256(URL(fileURLWithPath: "/bin/sh")))
        let matched = makePlan(
            orderLog: orderLog,
            artifacts: [BenchmarkHarnessPlan.ArtifactPin(name: "weights", path: artifact.path, sha256: artifactSHA)],
            expectedExecutableSHA256: shSHA
        )
        let matchedReceipt = try fixedRun(matched)
        #expect(matchedReceipt.verdict == "PASS")
        #expect(matchedReceipt.preflight.count == 3)
        #expect(matchedReceipt.preflight.allSatisfy { $0.matched })
        #expect(BenchmarkHarnessReceiptVerifier.verify(matchedReceipt).valid)

        let badExpected = makePlan(
            orderLog: dir.appendingPathComponent("bad-exec.log"),
            expectedExecutableSHA256: String(repeating: "0", count: 64)
        )
        let badExpectedReceipt = try fixedRun(badExpected)
        #expect(badExpectedReceipt.runs.isEmpty)
        #expect(badExpectedReceipt.verdict == "FAIL")
        #expect(BenchmarkHarnessReceiptVerifier.verify(badExpectedReceipt).valid)

        let missingExecutable = BenchmarkHarnessPlan(
            name: "missing",
            baseline: BenchmarkHarnessPlan.Arm(executable: "/nonexistent/benchmark-harness-missing"),
            candidate: BenchmarkHarnessPlan.Arm(executable: "/bin/sh", arguments: ["-c", "exec true"]),
            metric: BenchmarkHarnessPlan.Metric(name: "tps", path: "tps"),
            parity: BenchmarkHarnessPlan.Parity(path: "tokens"),
            blocks: 1,
            timeoutSeconds: 5,
            minSpeedup: 1,
            minPairedBlocks: 1
        )
        let missingReceipt = try fixedRun(missingExecutable)
        #expect(missingReceipt.runs.isEmpty)
        #expect(missingReceipt.preflight[0].actualSHA256 == nil)
        #expect(!missingReceipt.preflight[0].matched)
        #expect(missingReceipt.verdict == "FAIL")
        #expect(BenchmarkHarnessReceiptVerifier.verify(missingReceipt).valid)
    }

    @Test func nestedMetricPathIsExtracted() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let orderLog = dir.appendingPathComponent("nested.log")
        let nestedScript = """
            printf '{"decode":[{"perSequenceTokensPerSecond":%s}],"generatedTokens":[7,8,9]}\\n' "$HARNESS_TPS"
            printf '%s\\n' "$HARNESS_ARM" >> "$ORDER_LOG"
            """
        let plan = BenchmarkHarnessPlan(
            name: "nested",
            baseline: BenchmarkHarnessPlan.Arm(
                executable: "/bin/sh",
                arguments: ["-c", nestedScript],
                environment: ["HARNESS_TPS": "10", "HARNESS_ARM": "baseline"]
            ),
            candidate: BenchmarkHarnessPlan.Arm(
                executable: "/bin/sh",
                arguments: ["-c", nestedScript],
                environment: ["HARNESS_TPS": "12", "HARNESS_ARM": "candidate"]
            ),
            metric: BenchmarkHarnessPlan.Metric(
                name: "decode_tps", path: "decode[0].perSequenceTokensPerSecond", higherIsBetter: true
            ),
            parity: BenchmarkHarnessPlan.Parity(name: "tokens", path: "generatedTokens"),
            blocks: 1,
            timeoutSeconds: 5,
            minSpeedup: 1.1,
            minPairedBlocks: 1,
            requireTokenParity: true,
            environment: ["ORDER_LOG": orderLog.path]
        )
        let receipt = try fixedRun(plan)
        #expect(receipt.verdict == "PASS")
        #expect(receipt.runs.map(\.metric) == [10, 12, 12, 10])
        #expect(receipt.summary?.pairedBlocks == 1)
        #expect(BenchmarkHarnessReceiptVerifier.verify(receipt).valid)
    }

    @Test func changedCandidateIsRejectedBeforeItsTurn() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let candidate = dir.appendingPathComponent("candidate")
        try "#!/bin/sh\nexit 9\n".write(to: candidate, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: candidate.path)
        var plan = makePlan(orderLog: dir.appendingPathComponent("order.log"))
        plan.baseline.arguments = ["-c", "echo '# changed' >> \"$1\"\n" + script, "baseline", candidate.path]
        plan.candidate.executable = candidate.path
        let receipt = try fixedRun(plan)
        #expect(receipt.runs.count == 2)
        #expect(receipt.runs.last?.error == "executable changed after preflight")
        #expect(receipt.runs.last?.exitCode == nil)
        #expect(BenchmarkHarnessReceiptVerifier.verify(receipt).valid)
    }

    @Test func tamperedReceiptIsRejected() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = makePlan(orderLog: dir.appendingPathComponent("tamper.log"))
        let receipt = try fixedRun(plan)
        #expect(BenchmarkHarnessReceiptVerifier.verify(receipt).valid)

        var alteredMetric = receipt
        let first = alteredMetric.runs[0]
        alteredMetric.runs[0] = BenchmarkHarnessRun(
            index: first.index,
            block: first.block,
            position: first.position,
            arm: first.arm,
            executable: first.executable,
            executableSHA256: first.executableSHA256,
            exitCode: first.exitCode,
            timedOut: first.timedOut,
            durationMilliseconds: first.durationMilliseconds,
            stdoutBytes: first.stdoutBytes,
            stdoutSHA256: first.stdoutSHA256,
            stderrBytes: first.stderrBytes,
            stderrSHA256: first.stderrSHA256,
            metric: 999,
            parityDigest: first.parityDigest,
            error: first.error
        )
        let metricVerification = BenchmarkHarnessReceiptVerifier.verify(alteredMetric)
        #expect(!metricVerification.valid)
        #expect(metricVerification.issues.contains("blocks do not match runs"))
        #expect(metricVerification.issues.contains("summary does not match runs"))
        #expect(metricVerification.issues.contains("gates do not match runs"))
        #expect(metricVerification.issues.contains("receiptSHA256 does not match canonical receipt contents"))

        var alteredVerdict = receipt
        alteredVerdict.verdict = "FAIL"
        let verdictVerification = BenchmarkHarnessReceiptVerifier.verify(alteredVerdict)
        #expect(!verdictVerification.valid)
        #expect(verdictVerification.issues.contains("verdict does not match gates"))

        var alteredDigest = receipt
        alteredDigest.receiptSHA256 = String(repeating: "0", count: 64)
        let digestVerification = BenchmarkHarnessReceiptVerifier.verify(alteredDigest)
        #expect(!digestVerification.valid)
        #expect(digestVerification.issues.contains("receiptSHA256 does not match canonical receipt contents"))

        var missingDigest = receipt
        missingDigest.receiptSHA256 = nil
        let missingVerification = BenchmarkHarnessReceiptVerifier.verify(missingDigest)
        #expect(!missingVerification.valid)
        #expect(missingVerification.issues.contains("missing receiptSHA256"))

        var alteredPreflight = receipt
        let check = alteredPreflight.preflight[0]
        alteredPreflight.preflight[0] = BenchmarkHarnessPreflightCheck(
            kind: check.kind,
            name: check.name,
            path: check.path,
            expectedSHA256: check.expectedSHA256,
            actualSHA256: check.actualSHA256,
            matched: false
        )
        let preflightVerification = BenchmarkHarnessReceiptVerifier.verify(alteredPreflight)
        #expect(!preflightVerification.valid)
        #expect(preflightVerification.issues.contains { $0.contains("inconsistent matched flag") })
    }
}
