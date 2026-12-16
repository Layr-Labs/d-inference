import Foundation
import Testing

@testable import ProviderBenchmark

@Suite("Teacher-forced KV quantization quality gate")
struct KVQuantizationQualityGateTests {
    private struct RecordSpec {
        var forcedToken: Int
        var argMaxID: Int
        var argMaxLogit: Float = 3
        var forcedLogit: Float = 2
        var logSumExp: Float = 4
        var nll: Float? = nil
        var forcedLogProbability: Float? = nil
        var topTwoMargin: Float? = nil
        var topTwoValues: [Float]? = nil
        var topTwoIDs: [Int] = [5, 2]
        var nanCount: Int = 0
        var infiniteCount: Int = 0
    }

    private func hex(_ character: Character) -> String {
        String(repeating: String(character), count: 64)
    }

    private func record(_ spec: RecordSpec, index: Int, promptLength: Int = 2) -> [String: Any] {
        let nll = spec.nll ?? (spec.logSumExp - spec.forcedLogit)
        let topTwoValues =
            spec.topTwoValues
            ?? [spec.argMaxLogit, spec.argMaxLogit - (spec.topTwoMargin ?? 1)]
        let margin = spec.topTwoMargin ?? (topTwoValues[0] - topTwoValues[1])
        return [
            "index": index,
            "contextLength": promptLength + index,
            "forcedToken": spec.forcedToken,
            "logitDType": "bfloat16",
            "vocabularySize": 16,
            "argMaxID": spec.argMaxID,
            "topTwoIDs": spec.topTwoIDs,
            "argMaxValueBits": spec.argMaxLogit.bitPattern,
            "topTwoValueBits": topTwoValues.map(\.bitPattern),
            "forcedTokenValueBits": spec.forcedLogit.bitPattern,
            "logSumExpBits": spec.logSumExp.bitPattern,
            "forcedLogProbabilityBits": (spec.forcedLogProbability ?? -nll).bitPattern,
            "nllBits": nll.bitPattern,
            "topTwoMarginBits": margin.bitPattern,
            "nanCount": spec.nanCount,
            "infiniteCount": spec.infiniteCount,
        ]
    }

    private func defaultSpecs() -> [RecordSpec] {
        [
            RecordSpec(forcedToken: 2, argMaxID: 5),
            RecordSpec(forcedToken: 3, argMaxID: 6, argMaxLogit: 3.5, forcedLogit: 2.5, logSumExp: 4.5),
            RecordSpec(forcedToken: 4, argMaxID: 7, argMaxLogit: 4, forcedLogit: 3, logSumExp: 5),
        ]
    }

    private func snapshot(_ records: [[String: Any]], top1: [Int]? = nil) -> [String: Any] {
        [
            "top1": top1 ?? records.compactMap { $0["argMaxID"] as? Int },
            "records": records,
        ]
    }

    private func report(
        kvQuantization: String = "native", records: [[String: Any]], top1: [Int]? = nil,
        modelID: String = "target", inputSHA: String? = nil, modelHash: String? = nil,
        executable: String? = nil, metallib: String? = nil, resolvedBackend: String = "paged",
        checkpointQuantization: String = "balanced", cacheMode: String = "off",
        mtpEnabled: Bool = false, concurrency: Int = 1, kvCapacityBytes: Int = 1 << 30,
        status: String = "observed", inconclusiveReasons: [String] = [], schema: Int = 1,
        scope: String = "ordinary_teacher_forced_scores", gemmaPrefill: Bool = true,
        gemmaWeighted: Bool = true, repeated: [String: Any]? = nil, plainTop1: [Int]? = nil,
        activity: [[String: Int]]? = nil, meanNLL: Double? = nil,
        expectedModelHash: String? = nil, promptTokens: [Int]? = nil,
        continuation: [Int]? = nil
    ) -> [String: Any] {
        let primary = snapshot(records, top1: top1)
        let mean =
            records.reduce(0.0) { total, record in
                total + Double(Float(bitPattern: record["nllBits"] as! UInt32))
            } / Double(max(1, records.count))
        let defaultActivity = Array(
            repeating: ["prefillChunks": 1, "decodeForwards": max(0, records.count - 1)],
            count: 3)
        return [
            "schema": schema,
            "scope": scope,
            "status": status,
            "inconclusiveReasons": inconclusiveReasons,
            "input": [
                "modelID": modelID,
                "expectedModelAggregateSHA256": expectedModelHash ?? modelHash ?? hex("b"),
                "promptTokens": promptTokens ?? [1, 0],
                "continuation": continuation ?? records.compactMap { $0["forcedToken"] as? Int },
            ],
            "inputSHA256": inputSHA ?? hex("a"),
            "verifiedModelAggregateSHA256": modelHash ?? hex("b"),
            "executableSHA256": executable ?? hex("c"),
            "metallibSHA256": metallib ?? hex("d"),
            "modelDirectory": "/tmp/model",
            "resolvedBackend": resolvedBackend,
            "kvQuantization": kvQuantization,
            "kvCheckpointQuantization": checkpointQuantization,
            "checkpointBackendLayout": NSNull(),
            "peakMLXMemoryBytes": 1,
            "cacheMode": cacheMode,
            "mtpEnabled": mtpEnabled,
            "concurrency": concurrency,
            "kvCapacityBytes": kvCapacityBytes,
            "productionGrant": [
                "physicalBytes": 1, "capFraction": 0.5, "hardCapBytes": 1, "effectiveCapBytes": 1,
                "operatorReserveBytes": 0, "activationReserveBytes": 0, "targetWeightBytes": 1,
                "assistantWeightBytes": 0, "residentWeightBytes": 1, "ramPrefixAllowanceBytes": 0,
                "slotCount": 1, "fleetBudgetBytes": 1, "grantBytes": 1,
            ],
            "plainTop1": plainTop1 ?? (top1 ?? records.compactMap { $0["argMaxID"] as? Int }),
            "activity": activity ?? defaultActivity,
            "diagnostic": primary,
            "repeatedDiagnostic": repeated ?? primary,
            "meanForcedTokenNLL": meanNLL ?? mean,
            "gemmaOptimizations": [
                "prefill_layer18": gemmaPrefill, "weighted_r1": gemmaWeighted,
            ],
            "limits": [],
        ]
    }

    private func data(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private func evaluate(
        _ reference: [String: Any], _ candidate: [String: Any],
        thresholds: KVQuantizationQualityGate.Thresholds = .qualityNeutral
    ) throws -> KVQuantizationQualityGate.Result {
        try KVQuantizationQualityGate.evaluate(
            referenceData: try data(reference), candidateData: try data(candidate),
            thresholds: thresholds)
    }

    @Test func identicalScoresPassWithZeroDriftAndDeterministicJSON() throws {
        let records = defaultSpecs().enumerated().map { record($0.element, index: $0.offset) }
        let reference = report(kvQuantization: "native", records: records)
        let candidate = report(kvQuantization: "k8v8", records: records)
        let result = try evaluate(reference, candidate)
        #expect(result.verdict == .pass)
        #expect(result.reasons.isEmpty)
        let metrics = try #require(result.metrics)
        #expect(metrics.scoredTokens == 3)
        #expect(metrics.top1Matches == 3)
        #expect(metrics.top1Agreement == 1)
        #expect(metrics.firstTop1DivergenceIndex == nil)
        #expect(metrics.argMaxMatchedTokens == 3)
        #expect(metrics.meanNLLDelta == 0)
        #expect(metrics.maximumPositionNLLIncrease == 0)
        #expect(metrics.maximumForcedTokenLogitError == 0)
        #expect(metrics.maximumArgMaxLogitError == 0)
        #expect(metrics.maximumLogSumExpError == 0)
        #expect(metrics.maximumTopTwoMarginError == 0)
        #expect(result.reference.kvQuantization == "native")
        #expect(result.candidate.kvQuantization == "k8v8")
        #expect(result.reference.scoredTokens == 3)
        let firstJSON = try KVQuantizationQualityGate.encode(result)
        let secondJSON = try KVQuantizationQualityGate.encode(result)
        #expect(firstJSON == secondJSON)
        #expect(firstJSON.contains("\"verdict\" : \"PASS\""))
        #expect(firstJSON.contains("\"scope\" : \"teacher_forced_kv_quantization_quality_gate\""))
        #expect(KVQuantizationQualityGate.exitCode(.pass) == 0)
        #expect(KVQuantizationQualityGate.exitCode(.fail) == 1)
        #expect(KVQuantizationQualityGate.exitCode(.inconclusive) == 2)
    }

    @Test func thresholdBoundaryIsInclusive() throws {
        let referenceRecords = defaultSpecs().enumerated().map {
            record($0.element, index: $0.offset)
        }
        var specs = defaultSpecs()
        specs[1].logSumExp = 4.53
        specs[1].forcedLogit = 2.51
        let candidateRecords = specs.enumerated().map { record($0.element, index: $0.offset) }
        let reference = report(records: referenceRecords)
        let candidate = report(kvQuantization: "k8v8", records: candidateRecords)
        let measured = try #require(
            try evaluate(reference, candidate).metrics)
        let exact = KVQuantizationQualityGate.Thresholds(
            maximumMeanNLLDelta: measured.meanNLLDelta,
            maximumPositionNLLIncrease: measured.maximumPositionNLLIncrease,
            minimumTop1Agreement: measured.top1Agreement,
            maximumForcedTokenLogitError: measured.maximumForcedTokenLogitError,
            maximumArgMaxLogitError: measured.maximumArgMaxLogitError,
            maximumLogSumExpError: measured.maximumLogSumExpError,
            maximumTopTwoMarginError: measured.maximumTopTwoMarginError)
        let boundary = try evaluate(reference, candidate, thresholds: exact)
        #expect(boundary.verdict == .pass)
        #expect(boundary.reasons.isEmpty)
        let strict = KVQuantizationQualityGate.Thresholds(
            maximumMeanNLLDelta: 0,
            maximumPositionNLLIncrease: 0,
            minimumTop1Agreement: 1,
            maximumForcedTokenLogitError: 0,
            maximumArgMaxLogitError: 0,
            maximumLogSumExpError: 0,
            maximumTopTwoMarginError: 0)
        let rejected = try evaluate(reference, candidate, thresholds: strict)
        #expect(rejected.verdict == .fail)
        let invalid = KVQuantizationQualityGate.Thresholds(
            maximumMeanNLLDelta: .nan,
            maximumPositionNLLIncrease: 0.05,
            minimumTop1Agreement: 1,
            maximumForcedTokenLogitError: 0.05,
            maximumArgMaxLogitError: 0.05,
            maximumLogSumExpError: 0.05,
            maximumTopTwoMarginError: 0.05)
        let invalidResult = try evaluate(reference, candidate, thresholds: invalid)
        #expect(invalidResult.verdict == .inconclusive)
        #expect(invalidResult.metrics == nil)
        #expect(invalidResult.reasons.contains { $0.contains("thresholds") })
    }

    @Test func top1AndNLLAndLogitRegressionsFailWithMetrics() throws {
        let referenceRecords = defaultSpecs().enumerated().map {
            record($0.element, index: $0.offset)
        }
        var specs = defaultSpecs()
        specs[1].argMaxID = 8
        specs[1].argMaxLogit = 4.5
        specs[1].forcedLogit = 2.15
        specs[1].logSumExp = 4.65
        specs[1].topTwoMargin = 1.1
        let candidateRecords = specs.enumerated().map { record($0.element, index: $0.offset) }
        let reference = report(records: referenceRecords)
        let candidate = report(kvQuantization: "balanced", records: candidateRecords)
        let result = try evaluate(reference, candidate)
        #expect(result.verdict == .fail)
        let metrics = try #require(result.metrics)
        #expect(metrics.scoredTokens == 3)
        #expect(metrics.top1Matches == 2)
        #expect(abs(metrics.top1Agreement - 2.0 / 3.0) < 1e-12)
        #expect(metrics.firstTop1DivergenceIndex == 1)
        #expect(metrics.argMaxMatchedTokens == 2)
        #expect(abs(metrics.meanNLLDelta - 0.5 / 3.0) < 1e-6)
        #expect(abs(metrics.maximumPositionNLLIncrease - 0.5) < 1e-6)
        #expect(abs(metrics.maximumForcedTokenLogitError - 0.35) < 1e-5)
        #expect(abs(metrics.maximumLogSumExpError - 0.15) < 1e-5)
        #expect(abs(metrics.maximumTopTwoMarginError - 0.1) < 1e-5)
        #expect(result.reasons.contains { $0.contains("top1 agreement") })
        #expect(result.reasons.contains { $0.contains("mean NLL delta") })
        #expect(result.reasons.contains { $0.contains("maximum position NLL increase") })
        #expect(result.reasons.contains { $0.contains("maximum forced-token logit error") })
        #expect(result.reasons.contains { $0.contains("maximum log-sum-exp error") })
        #expect(result.reasons.contains { $0.contains("maximum top-two margin error") })
    }

    @Test func logitErrorFailsEvenWhenTop1Agrees() throws {
        let referenceRecords = defaultSpecs().enumerated().map {
            record($0.element, index: $0.offset)
        }
        var specs = defaultSpecs()
        specs[0].forcedLogit = 2.25
        let candidateRecords = specs.enumerated().map { record($0.element, index: $0.offset) }
        let result = try evaluate(
            report(records: referenceRecords),
            report(kvQuantization: "k8v4", records: candidateRecords))
        #expect(result.verdict == .fail)
        let metrics = try #require(result.metrics)
        #expect(metrics.top1Agreement == 1)
        #expect(metrics.firstTop1DivergenceIndex == nil)
        #expect(abs(metrics.maximumForcedTokenLogitError - 0.25) < 1e-5)
        #expect(result.reasons.contains { $0.contains("forced-token logit error") })
    }

    @Test func mismatchedIdentityOrControlsAreInconclusive() throws {
        let records = defaultSpecs().enumerated().map { record($0.element, index: $0.offset) }
        let baseReference = report(records: records)
        let baseCandidate = report(kvQuantization: "k8v8", records: records)
        let cases: [(String, [String: Any], [String: Any])] = [
            (
                "input", baseReference, report(kvQuantization: "k8v8", records: records, inputSHA: hex("e"))
            ),
            (
                "model", baseReference,
                report(kvQuantization: "k8v8", records: records, modelHash: hex("e"))
            ),
            (
                "executable", baseReference,
                report(kvQuantization: "k8v8", records: records, executable: hex("e"))
            ),
            (
                "metallib", baseReference,
                report(kvQuantization: "k8v8", records: records, metallib: hex("e"))
            ),
            (
                "backend", baseReference,
                report(kvQuantization: "k8v8", records: records, resolvedBackend: "contiguous")
            ),
            (
                "checkpoint", baseReference,
                report(kvQuantization: "k8v8", records: records, checkpointQuantization: "native")
            ),
            (
                "capacity", baseReference,
                report(kvQuantization: "k8v8", records: records, kvCapacityBytes: 1)
            ),
            (
                "gemma", baseReference,
                report(kvQuantization: "k8v8", records: records, gemmaPrefill: false)
            ),
            ("candidate-native", baseReference, report(kvQuantization: "native", records: records)),
            ("unknown-profile", baseReference, report(kvQuantization: "k4v4", records: records)),
            ("reference-non-native", report(kvQuantization: "k8v8", records: records), baseCandidate),
            (
                "status", baseReference,
                report(kvQuantization: "k8v8", records: records, status: "inconclusive")
            ),
            (
                "reasons", baseReference,
                report(kvQuantization: "k8v8", records: records, inconclusiveReasons: ["bad"])
            ),
            ("schema", baseReference, report(kvQuantization: "k8v8", records: records, schema: 2)),
            ("scope", baseReference, report(kvQuantization: "k8v8", records: records, scope: "other")),
            ("cache", baseReference, report(kvQuantization: "k8v8", records: records, cacheMode: "on")),
            ("mtp", baseReference, report(kvQuantization: "k8v8", records: records, mtpEnabled: true)),
            (
                "concurrency", baseReference,
                report(kvQuantization: "k8v8", records: records, concurrency: 2)
            ),
            ("empty", baseReference, report(kvQuantization: "k8v8", records: [])),
            (
                "tampered-mean", baseReference, report(kvQuantization: "k8v8", records: records, meanNLL: 0)
            ),
            (
                "plain-top1", baseReference,
                report(kvQuantization: "k8v8", records: records, plainTop1: [0, 0, 0])
            ),
            (
                "repeated", baseReference,
                report(
                    kvQuantization: "k8v8", records: records,
                    repeated: snapshot([record(defaultSpecs()[0], index: 0)]))
            ),
            (
                "activity", baseReference,
                report(
                    kvQuantization: "k8v8", records: records,
                    activity: [
                        [
                            "prefillChunks": 1, "decodeForwards": 2,
                        ],
                        [
                            "prefillChunks": 1, "decodeForwards": 3,
                        ],
                        [
                            "prefillChunks": 1, "decodeForwards": 2,
                        ],
                    ])
            ),
            (
                "model-id", baseReference,
                report(kvQuantization: "k8v8", records: records, modelID: "other")
            ),
        ]
        for (name, reference, candidate) in cases {
            let result = try evaluate(reference, candidate)
            #expect(result.verdict == .inconclusive, Comment(rawValue: name))
            #expect(result.metrics == nil, Comment(rawValue: name))
            #expect(!result.reasons.isEmpty, Comment(rawValue: name))
        }

        var nonfinite = defaultSpecs()
        nonfinite[0].nanCount = 1
        let nonfiniteResult = try evaluate(
            baseReference,
            report(
                kvQuantization: "k8v8",
                records: nonfinite.enumerated().map { record($0.element, index: $0.offset) }))
        #expect(nonfiniteResult.verdict == .inconclusive)

        var changedForced = defaultSpecs()
        changedForced[0].forcedToken = 9
        let contextResult = try evaluate(
            baseReference,
            report(
                kvQuantization: "k8v8",
                records: changedForced.enumerated().map { record($0.element, index: $0.offset) }))
        #expect(contextResult.verdict == .inconclusive)
        #expect(contextResult.reasons.contains { $0.contains("different forced context") })

        let wrongArgMax = report(
            kvQuantization: "k8v8",
            records: records,
            top1: [1, 1, 1])
        let argMaxResult = try evaluate(baseReference, wrongArgMax)
        #expect(argMaxResult.verdict == .inconclusive)
        #expect(argMaxResult.reasons.contains { $0.contains("independent diagnostic argmax differs from top1") })
    }

    @Test func malformedReportsAndInputsAreInconclusiveWithoutTrapping() throws {
        let baseRecords = defaultSpecs().enumerated().map { record($0.element, index: $0.offset) }
        let baseReference = report(records: baseRecords)
        var malformed: [(String, [String: Any], [String: Any])] = []

        let twoRecords = Array(defaultSpecs().prefix(2)).enumerated().map {
            record($0.element, index: $0.offset)
        }
        var overflowRecords = twoRecords
        overflowRecords[0]["contextLength"] = Int.max
        overflowRecords[1]["contextLength"] = Int.max
        malformed.append(
            (
                "contextLength-overflow",
                report(kvQuantization: "k8v8", records: overflowRecords), baseReference
            ))

        var specs = defaultSpecs()
        specs[1].argMaxID = 99
        specs[1].topTwoIDs = [99, 2]
        malformed.append(
            (
                "out-of-vocabulary-argmax",
                report(
                    kvQuantization: "k8v8",
                    records: specs.enumerated().map { record($0.element, index: $0.offset) }),
                baseReference
            ))

        specs = defaultSpecs()
        specs[0].nll = -1
        malformed.append(
            (
                "negative-nll",
                report(
                    kvQuantization: "k8v8",
                    records: specs.enumerated().map { record($0.element, index: $0.offset) }),
                baseReference
            ))

        specs = defaultSpecs()
        specs[0].forcedLogProbability = 1
        malformed.append(
            (
                "inconsistent-forced-log-probability",
                report(
                    kvQuantization: "k8v8",
                    records: specs.enumerated().map { record($0.element, index: $0.offset) }),
                baseReference
            ))

        specs = defaultSpecs()
        specs[0].nll = 2.5
        malformed.append(
            (
                "inconsistent-nll",
                report(
                    kvQuantization: "k8v8",
                    records: specs.enumerated().map { record($0.element, index: $0.offset) }),
                baseReference
            ))

        specs = defaultSpecs()
        specs[0].topTwoValues = [3, 2]
        specs[0].topTwoMargin = 1.5
        malformed.append(
            (
                "inconsistent-top-two-margin",
                report(
                    kvQuantization: "k8v8",
                    records: specs.enumerated().map { record($0.element, index: $0.offset) }),
                baseReference
            ))

        specs = defaultSpecs()
        specs[0].topTwoValues = [3.5, 2.5]
        malformed.append(
            (
                "inconsistent-argmax-value",
                report(
                    kvQuantization: "k8v8",
                    records: specs.enumerated().map { record($0.element, index: $0.offset) }),
                baseReference
            ))

        specs = defaultSpecs()
        specs[0].logSumExp = 2.5
        malformed.append(
            (
                "log-sum-exp-below-argmax",
                report(
                    kvQuantization: "k8v8",
                    records: specs.enumerated().map { record($0.element, index: $0.offset) }),
                baseReference
            ))

        specs = defaultSpecs()
        specs[0].topTwoIDs = [5, 5]
        malformed.append(
            (
                "duplicate-top-two-ids",
                report(
                    kvQuantization: "k8v8",
                    records: specs.enumerated().map { record($0.element, index: $0.offset) }),
                baseReference
            ))

        malformed.append(
            (
                "input-continuation-mismatch",
                report(kvQuantization: "k8v8", records: baseRecords, continuation: [2, 3, 5]),
                baseReference
            ))
        malformed.append(
            (
                "input-prompt-length-mismatch",
                report(kvQuantization: "k8v8", records: baseRecords, promptTokens: [1]),
                baseReference
            ))
        malformed.append(
            (
                "input-prompt-token-out-of-vocabulary",
                report(kvQuantization: "k8v8", records: baseRecords, promptTokens: [1, 99]),
                baseReference
            ))
        malformed.append(
            (
                "input-continuation-token-out-of-vocabulary",
                report(kvQuantization: "k8v8", records: baseRecords, continuation: [2, 3, 99]),
                baseReference
            ))
        malformed.append(
            (
                "input-empty-prompt",
                report(kvQuantization: "k8v8", records: baseRecords, promptTokens: []),
                baseReference
            ))
        malformed.append(
            (
                "short-top1-array",
                report(kvQuantization: "k8v8", records: baseRecords, top1: [5]),
                baseReference
            ))

        for (name, candidate, reference) in malformed {
            let result = try evaluate(reference, candidate)
            #expect(result.verdict == .inconclusive, Comment(rawValue: name))
            #expect(result.metrics == nil, Comment(rawValue: name))
            #expect(!result.reasons.isEmpty, Comment(rawValue: name))
        }
    }

    @Test func malformedAndBoundedFilesFailClosed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let good = root.appendingPathComponent("good.json")
        let records = defaultSpecs().enumerated().map { record($0.element, index: $0.offset) }
        try data(report(records: records)).write(to: good)
        let link = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: good)
        #expect(try KVQuantizationQualityGate.readBounded(link) == (try Data(contentsOf: good)))
        #expect(
            throws: KVQuantizationQualityGate.Failure.malformed(
                "reference report does not match the teacher-forced schema")
        ) {
            try KVQuantizationQualityGate.evaluate(
                referenceData: Data("{}".utf8),
                candidateData: try data(report(kvQuantization: "k8v8", records: records)))
        }
        let bad = root.appendingPathComponent("bad.json")
        try Data("{not json".utf8).write(to: bad)
        #expect(throws: KVQuantizationQualityGate.Failure.self) {
            try KVQuantizationQualityGate.evaluate(referenceURL: bad, candidateURL: good)
        }
        #expect(throws: KVQuantizationQualityGate.Failure.self) {
            try KVQuantizationQualityGate.readBounded(root)
        }
        let large = root.appendingPathComponent("large.json")
        FileManager.default.createFile(atPath: large.path, contents: nil)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64((16 << 20) + 1))
        try handle.close()
        #expect(throws: KVQuantizationQualityGate.Failure.tooLarge(large.path)) {
            try KVQuantizationQualityGate.readBounded(large)
        }
        let output = try KVQuantizationQualityGate.evaluate(
            referenceURL: good, candidateURL: good)
        #expect(output.verdict == .inconclusive)
    }
}
