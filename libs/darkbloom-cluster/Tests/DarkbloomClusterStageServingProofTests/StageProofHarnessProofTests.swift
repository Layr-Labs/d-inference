import CryptoKit
import DarkbloomClusterStageServing
import Foundation
import Testing
@testable import DarkbloomClusterStageServingProof

@Suite("ARCH-05 stage-serving proof harness and receipt schema")
struct StageProofHarnessProofTests {
    private let fixedNow = Date(timeIntervalSince1970: 1_767_225_600)
    private let fixedRevision = String(repeating: "a", count: 40)

    private var schemaURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Schema/\(StageProofSchema.schemaFileName)")
    }

    private func schemaData() throws -> Data {
        try Data(contentsOf: schemaURL)
    }

    private func validReceipt() -> StageProofReceipt {
        StageProofHarness().run(now: fixedNow, sourceRevision: fixedRevision)
    }

    private func withoutElapsed(_ receipt: StageProofReceipt) -> StageProofReceipt {
        var copy = receipt
        copy.measurements.removeAll { $0.id == "harness_elapsed_ms" }
        return copy
    }

    @Test func harnessEmitsPassingLocalProofWithBlockingUnrunHardware() throws {
        let receipt = validReceipt()
        #expect(StageProofReceiptValidator.validate(receipt).isEmpty)
        #expect(receipt.schema == "arch05.stage-serving-proof.receipt/v1")
        #expect(receipt.sourceRevision == fixedRevision)
        #expect(receipt.environment.executionMode == "offline_single_process")
        #expect(receipt.environment.hardwareLane == nil)
        #expect(receipt.rollback.defaultOff)
        #expect(!receipt.rollback.importedByExistingTargets)
        #expect(receipt.summary.localProofVerdict == .pass)
        #expect(receipt.summary.hardwareProofVerdict == .unrun)
        #expect(!receipt.summary.promotionReady)
        #expect(receipt.summary.checksFailed == 0)
        #expect(receipt.summary.checksUnrun == 6)
        #expect(receipt.summary.checksTotal == receipt.checks.count)
        #expect(receipt.summary.checksPassed + receipt.summary.checksFailed + receipt.summary.checksUnrun
                == receipt.summary.checksTotal)
        #expect(receipt.summary.blockingUnrunCheckIDs.count == 6)
        #expect(receipt.summary.blockingUnrunCheckIDs.allSatisfy { $0.hasPrefix("hardware.") })

        let domains = Set(receipt.checks.map(\.domain))
        #expect(domains == Set(StageProofDomain.allCases))
        #expect(receipt.checks.contains { $0.evidenceClass == .executedLocalCPU && $0.status == .pass })
        #expect(receipt.checks.contains { $0.evidenceClass == .modeled && $0.status == .pass })
        #expect(receipt.checks.filter { $0.evidenceClass == .twoMacHardware }
            .allSatisfy { $0.status == .unrun && $0.domain == .hardware })
        #expect(receipt.checks.filter { $0.evidenceClass != .twoMacHardware }
            .allSatisfy { $0.status == .pass })
        for cut in 1..<StageReferenceConfig().layers {
            #expect(receipt.checks.contains { $0.id == "reference.cut_\(cut)_bit_exact" && $0.status == .pass })
        }
        let handoffChecks = receipt.checks.filter { $0.domain == .handoff }
        #expect(handoffChecks.count >= 5)
        #expect(handoffChecks.allSatisfy { $0.status == .pass && $0.evidenceClass == .executedLocalCPU })

        let soloMax = try #require(receipt.measurements.first { $0.id == "qwen4_solo_max_context_tokens_32gib" })
        let pairMax = try #require(receipt.measurements.first { $0.id == "qwen4_pair_max_context_tokens_32gib" })
        #expect(soloMax.value == 449_092)
        #expect(soloMax.evidenceClass == .modeled)
        #expect(pairMax.value == 1_048_576)
        #expect(pairMax.value > soloMax.value)
        #expect(receipt.measurements.allSatisfy { $0.value.isFinite })
        #expect(receipt.measurements.allSatisfy { $0.evidenceClass != .twoMacHardware })
        #expect(receipt.digests.count >= 2)
        #expect(receipt.digests.allSatisfy { $0.algorithm == "sha256" && $0.hex.count == 64 })

        let json = try StageProofJSON.encode(receipt)
        let decoded = try JSONDecoder().decode(StageProofReceipt.self, from: json)
        #expect(decoded == receipt)
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let environment = try #require(object["environment"] as? [String: Any])
        #expect(environment["hardwareLane"] is NSNull)
    }

    @Test func emittedReceiptMatchesCheckedInJSONSchemaAndSchemaRejectsMutations() throws {
        let json = try StageProofJSON.encode(validReceipt())
        let schema = try schemaData()
        let schemaObject = try #require(JSONSerialization.jsonObject(with: schema) as? [String: Any])
        #expect(schemaObject["$id"] as? String == "urn:darkbloom:d-inference:arch05-stage-serving-proof-receipt:v1")
        #expect(schemaObject["additionalProperties"] as? Bool == false)
        let errors = try StageProofJSONSchema.validate(instanceData: json, schemaData: schema)
        #expect(errors.isEmpty, "schema errors: \(errors)")

        let base = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])

        var missingSummary = base
        missingSummary.removeValue(forKey: "summary")
        let missingErrors = try StageProofJSONSchema.validate(
            instanceData: JSONSerialization.data(withJSONObject: missingSummary), schemaData: schema)
        #expect(missingErrors.contains { $0.contains("missing required property summary") })

        var wrongVersion = base
        wrongVersion["schema"] = "arch05.stage-serving-proof.receipt/v999"
        let versionErrors = try StageProofJSONSchema.validate(
            instanceData: JSONSerialization.data(withJSONObject: wrongVersion), schemaData: schema)
        #expect(!versionErrors.isEmpty)

        var extraProperty = base
        extraProperty["promotionClaim"] = true
        let extraErrors = try StageProofJSONSchema.validate(
            instanceData: JSONSerialization.data(withJSONObject: extraProperty), schemaData: schema)
        #expect(extraErrors.contains { $0.contains("unexpected property promotionClaim") })

        var badCheck = base
        var checks = try #require(badCheck["checks"] as? [[String: Any]])
        checks[0]["status"] = "maybe"
        badCheck["checks"] = checks
        let statusErrors = try StageProofJSONSchema.validate(
            instanceData: JSONSerialization.data(withJSONObject: badCheck), schemaData: schema)
        #expect(statusErrors.contains { $0.contains("checks[0].status") })

        var badCount = base
        var summary = try #require(badCount["summary"] as? [String: Any])
        summary["checksTotal"] = "many"
        badCount["summary"] = summary
        let countErrors = try StageProofJSONSchema.validate(
            instanceData: JSONSerialization.data(withJSONObject: badCount), schemaData: schema)
        #expect(countErrors.contains { $0.contains("summary.checksTotal") })

        var hardwareNull = base
        var environment = try #require(hardwareNull["environment"] as? [String: Any])
        environment["hardwareLane"] = 42
        hardwareNull["environment"] = environment
        let laneErrors = try StageProofJSONSchema.validate(
            instanceData: JSONSerialization.data(withJSONObject: hardwareNull), schemaData: schema)
        #expect(laneErrors.contains { $0.contains("environment.hardwareLane") })
    }

    @Test func harnessDigestsMatchIndependentReferenceComputation() throws {
        let receipt = validReceipt()
        let config = StageReferenceConfig()

        let prefillPrompt = [3, 11, 4, 27, 9]
        let prefillLogits = try StageReferenceSoloModel(config: config).prefill(prefillPrompt)
        var prefillData = Data()
        for word in prefillLogits.map(\.bitPattern) {
            var bigEndian = word.bigEndian
            withUnsafeBytes(of: &bigEndian) { prefillData.append(contentsOf: $0) }
        }
        let prefillHex = SHA256.hash(data: prefillData).map { String(format: "%02x", $0) }.joined()
        let prefillDigest = try #require(receipt.digests.first { $0.id == "reference.cut3_prefill_logits_sha256" })
        #expect(prefillDigest.hex == prefillHex)
        #expect(prefillDigest.evidenceClass == .executedLocalCPU)

        let fallbackTokens = try StageReferenceSoloModel(config: config).generate(prompt: [7, 3, 9, 1], outputs: 12)
        var tokenData = Data()
        for token in fallbackTokens {
            var bigEndian = UInt32(token).bigEndian
            withUnsafeBytes(of: &bigEndian) { tokenData.append(contentsOf: $0) }
        }
        let tokenHex = SHA256.hash(data: tokenData).map { String(format: "%02x", $0) }.joined()
        let tokenDigest = try #require(receipt.digests.first { $0.id == "reference.fallback_token_trace_sha256" })
        #expect(tokenDigest.hex == tokenHex)
        #expect(tokenDigest.evidenceClass == .executedLocalCPU)

        let elapsed = try #require(receipt.measurements.first { $0.id == "harness_elapsed_ms" })
        #expect(elapsed.value >= 0 && elapsed.value.isFinite)
        #expect(elapsed.evidenceClass == .executedLocalCPU)
    }

    @Test func harnessRunIsDeterministicApartFromTimestampAndElapsedTime() throws {
        let first = withoutElapsed(validReceipt())
        let second = withoutElapsed(validReceipt())
        #expect(first == second)

        let later = withoutElapsed(StageProofHarness().run(now: fixedNow.addingTimeInterval(3600),
                                                           sourceRevision: fixedRevision))
        #expect(later.generatedAt != first.generatedAt)
        var normalized = later
        normalized.generatedAt = first.generatedAt
        #expect(normalized == first)
    }

    @Test func validatorRejectsHardwareClaimsWithoutLaneAndAcceptsCompleteLaneReceipt() throws {
        var noLane = validReceipt()
        guard let hardwareIndex = noLane.checks.firstIndex(where: { $0.evidenceClass == .twoMacHardware }) else {
            Issue.record("no hardware check in receipt")
            return
        }
        noLane.checks[hardwareIndex].status = .pass
        noLane.summary = StageProofSummary.make(checks: noLane.checks)
        let noLaneErrors = StageProofReceiptValidator.validate(noLane)
        #expect(noLaneErrors.contains { $0.contains("without environment.hardwareLane") })

        var laneReceipt = validReceipt()
        laneReceipt.environment.hardwareLane = "t3-hw-test-lane"
        for index in laneReceipt.checks.indices where laneReceipt.checks[index].evidenceClass == .twoMacHardware {
            laneReceipt.checks[index].status = .pass
            laneReceipt.checks[index].detail = "lane pass fixture"
        }
        laneReceipt.summary = StageProofSummary.make(checks: laneReceipt.checks)
        let laneErrors = StageProofReceiptValidator.validate(laneReceipt)
        #expect(laneErrors.isEmpty, "lane receipt errors: \(laneErrors)")
        #expect(laneReceipt.summary.promotionReady)
        #expect(laneReceipt.summary.hardwareProofVerdict == .pass)

        var staleSummary = laneReceipt
        staleSummary.summary.checksPassed -= 1
        let staleErrors = StageProofReceiptValidator.validate(staleSummary)
        #expect(staleErrors.contains { $0.contains("summary does not match checks") })
    }

    @Test func validatorRejectsDuplicatesBadDigestsAndRollbackRegressions() throws {
        var duplicate = validReceipt()
        duplicate.checks.append(try #require(duplicate.checks.first))
        let duplicateErrors = StageProofReceiptValidator.validate(duplicate)
        #expect(duplicateErrors.contains { $0.contains("duplicates") })
        #expect(duplicateErrors.contains { $0.contains("summary does not match checks") })

        var badDigest = validReceipt()
        if !badDigest.digests.isEmpty { badDigest.digests[0].hex = "ABC" }
        let digestErrors = StageProofReceiptValidator.validate(badDigest)
        #expect(digestErrors.contains { $0.contains("64 lowercase hex") })

        var badMeasurement = validReceipt()
        if !badMeasurement.measurements.isEmpty { badMeasurement.measurements[0].value = .infinity }
        let measurementErrors = StageProofReceiptValidator.validate(badMeasurement)
        #expect(measurementErrors.contains { $0.contains("finite") })

        var badRevision = validReceipt()
        badRevision.sourceRevision = "not-a-sha"
        let revisionErrors = StageProofReceiptValidator.validate(badRevision)
        #expect(revisionErrors.contains { $0.contains("sourceRevision") })

        var badRollback = validReceipt()
        badRollback.rollback.defaultOff = false
        badRollback.rollback.importedByExistingTargets = true
        let rollbackErrors = StageProofReceiptValidator.validate(badRollback)
        #expect(rollbackErrors.contains { $0.contains("rollback.defaultOff") })
        #expect(rollbackErrors.contains { $0.contains("rollback.importedByExistingTargets") })

        var badTimestamp = validReceipt()
        badTimestamp.generatedAt = "2026-02-30T99:99:99Z"
        let timestampErrors = StageProofReceiptValidator.validate(badTimestamp)
        #expect(timestampErrors.contains { $0.contains("generatedAt") })

        var unrunLocal = validReceipt()
        if let index = unrunLocal.checks.firstIndex(where: { $0.evidenceClass != .twoMacHardware }) {
            unrunLocal.checks[index].status = .unrun
        }
        unrunLocal.summary = StageProofSummary.make(checks: unrunLocal.checks)
        let unrunErrors = StageProofReceiptValidator.validate(unrunLocal)
        #expect(unrunErrors.contains { $0.contains("must be pass or fail, not unrun") })
    }

    @Test func commandWritesReceiptValidatesAndFailsClosedOnPromotionGate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let run = StageProofCommand.run(arguments: [], now: fixedNow)
        #expect(run.exitCode == 0)
        #expect(run.stderr.isEmpty)
        let runReceipt = try JSONDecoder().decode(StageProofReceipt.self, from: run.stdout)
        #expect(withoutElapsed(runReceipt) == withoutElapsed(StageProofHarness().run(now: fixedNow)))
        #expect(runReceipt.generatedAt == StageProofJSON.timestamp(fixedNow))
        #expect(runReceipt.sourceRevision == "unrecorded")

        let gated = StageProofCommand.run(arguments: ["--require-promotion"], now: fixedNow)
        #expect(gated.exitCode == 2)
        #expect(gated.stderr.contains("promotion gate not met"))
        let gatedReceipt = try JSONDecoder().decode(StageProofReceipt.self, from: gated.stdout)
        #expect(!gatedReceipt.summary.promotionReady)
        #expect(StageProofCommand.run(arguments: ["--require-hardware"], now: fixedNow).exitCode == 2)

        let outputURL = directory.appendingPathComponent("receipt.json")
        let written = StageProofCommand.run(arguments: ["--output", outputURL.path,
                                                        "--source-revision", "unrecorded"], now: fixedNow)
        #expect(written.exitCode == 0)
        #expect(written.stdout.isEmpty)
        let fileData = try Data(contentsOf: outputURL)
        let fileReceipt = try JSONDecoder().decode(StageProofReceipt.self, from: fileData)
        #expect(fileReceipt.sourceRevision == "unrecorded")
        #expect(StageProofReceiptValidator.validate(fileReceipt).isEmpty)
        let schemaErrors = try StageProofJSONSchema.validate(instanceData: fileData, schemaData: try schemaData())
        #expect(schemaErrors.isEmpty, "\(schemaErrors)")

        let validate = StageProofCommand.run(arguments: ["--validate", outputURL.path])
        #expect(validate.exitCode == 0)
        #expect(validate.stderr.isEmpty)
        let validateGated = StageProofCommand.run(arguments: ["--validate", outputURL.path, "--require-promotion"])
        #expect(validateGated.exitCode == 2)

        var laneReceipt = fileReceipt
        laneReceipt.environment.hardwareLane = "t3-hw-test-lane"
        for index in laneReceipt.checks.indices where laneReceipt.checks[index].evidenceClass == .twoMacHardware {
            laneReceipt.checks[index].status = .pass
            laneReceipt.checks[index].detail = "lane pass fixture"
        }
        laneReceipt.summary = StageProofSummary.make(checks: laneReceipt.checks)
        let laneURL = directory.appendingPathComponent("lane-receipt.json")
        try StageProofJSON.encode(laneReceipt).write(to: laneURL)
        let laneValidate = StageProofCommand.run(arguments: ["--validate", laneURL.path, "--require-promotion"])
        #expect(laneValidate.exitCode == 0)
        #expect(laneValidate.stderr.isEmpty)

        var broken = fileReceipt
        if let index = broken.checks.firstIndex(where: { $0.evidenceClass == .twoMacHardware }) {
            broken.checks[index].status = .pass
            broken.summary = StageProofSummary.make(checks: broken.checks)
        }
        let brokenURL = directory.appendingPathComponent("broken-receipt.json")
        try StageProofJSON.encode(broken).write(to: brokenURL)
        let brokenValidate = StageProofCommand.run(arguments: ["--validate", brokenURL.path])
        #expect(brokenValidate.exitCode == 1)
        #expect(brokenValidate.stderr.contains("hardwareLane"))

        #expect(StageProofCommand.run(arguments: ["--help"]).exitCode == 0)
        #expect(StageProofCommand.run(arguments: ["--bogus"]).exitCode == 1)
        #expect(StageProofCommand.run(arguments: ["--source-revision", "xyz"]).exitCode == 1)
        #expect(StageProofCommand.run(arguments: ["--validate", directory.appendingPathComponent("missing.json").path]).exitCode == 1)
    }
}
