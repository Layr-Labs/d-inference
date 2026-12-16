import Foundation

/// Compares a native teacher-forced report with a quantized KV candidate from
/// the same model, input, executable and metallib. The gate is evaluation-only;
/// it changes no serving default and applies no quality policy by itself.
public enum KVQuantizationQualityGate {
    public struct Thresholds: Codable, Equatable, Sendable {
        public let maximumMeanNLLDelta: Double
        public let maximumPositionNLLIncrease: Double
        public let minimumTop1Agreement: Double
        public let maximumForcedTokenLogitError: Double
        public let maximumArgMaxLogitError: Double
        public let maximumLogSumExpError: Double
        public let maximumTopTwoMarginError: Double

        public init(
            maximumMeanNLLDelta: Double,
            maximumPositionNLLIncrease: Double,
            minimumTop1Agreement: Double,
            maximumForcedTokenLogitError: Double,
            maximumArgMaxLogitError: Double,
            maximumLogSumExpError: Double,
            maximumTopTwoMarginError: Double
        ) {
            self.maximumMeanNLLDelta = maximumMeanNLLDelta
            self.maximumPositionNLLIncrease = maximumPositionNLLIncrease
            self.minimumTop1Agreement = minimumTop1Agreement
            self.maximumForcedTokenLogitError = maximumForcedTokenLogitError
            self.maximumArgMaxLogitError = maximumArgMaxLogitError
            self.maximumLogSumExpError = maximumLogSumExpError
            self.maximumTopTwoMarginError = maximumTopTwoMarginError
        }

        /// Initial strict bar. Passing does not establish general model quality.
        public static let qualityNeutral = Thresholds(
            maximumMeanNLLDelta: 0.005,
            maximumPositionNLLIncrease: 0.05,
            minimumTop1Agreement: 1.0,
            maximumForcedTokenLogitError: 0.05,
            maximumArgMaxLogitError: 0.05,
            maximumLogSumExpError: 0.05,
            maximumTopTwoMarginError: 0.05)

        var isValid: Bool {
            [
                maximumMeanNLLDelta, maximumPositionNLLIncrease,
                maximumForcedTokenLogitError, maximumArgMaxLogitError,
                maximumLogSumExpError, maximumTopTwoMarginError,
            ].allSatisfy { $0.isFinite && $0 >= 0 }
                && minimumTop1Agreement.isFinite
                && (0...1).contains(minimumTop1Agreement)
        }
    }

    public enum Verdict: String, Codable, Sendable {
        case pass = "PASS"
        case fail = "FAIL"
        case inconclusive = "INCONCLUSIVE"
    }

    public struct Arm: Codable, Equatable, Sendable {
        public let modelID: String
        public let inputSHA256: String
        public let verifiedModelAggregateSHA256: String
        public let executableSHA256: String
        public let metallibSHA256: String
        public let resolvedBackend: String
        public let kvQuantization: String
        public let kvCheckpointQuantization: String
        public let scoredTokens: Int
    }

    public struct Metrics: Codable, Equatable, Sendable {
        public let scoredTokens: Int
        public let meanNLLReference: Double
        public let meanNLLCandidate: Double
        public let meanNLLDelta: Double
        public let maximumPositionNLLIncrease: Double
        public let top1Matches: Int
        public let top1Agreement: Double
        public let firstTop1DivergenceIndex: Int?
        public let argMaxMatchedTokens: Int
        public let maximumForcedTokenLogitError: Double
        public let maximumArgMaxLogitError: Double
        public let maximumLogSumExpError: Double
        public let maximumTopTwoMarginError: Double
    }

    public struct Result: Encodable, Equatable, Sendable {
        public let schema: Int = 1
        public let scope = "teacher_forced_kv_quantization_quality_gate"
        public let verdict: Verdict
        public let reasons: [String]
        public let reference: Arm
        public let candidate: Arm
        public let metrics: Metrics?
        public let thresholds: Thresholds
        public let limits = [
            "Teacher-forced scores on one fixed input do not certify free generation, task accuracy or broad model quality.",
            "The gate compares observables in the provider report: forced-token logits, matched argmax logits, log-sum-exp, top-two margin, NLL and top-1 predictions.",
            "Full-vocabulary maximum logit error is not exposed by the current teacher-forced diagnostic.",
            "Both reports must come from the same model aggregate, input, executable, metallib and effective Gemma configuration.",
            "The gate validates report fields and cross-report binding; it does not re-hash model weights, executables or inputs.",
        ]
    }

    public enum Failure: Error, CustomStringConvertible, Equatable {
        case unreadable(String)
        case tooLarge(String)
        case malformed(String)

        public var description: String {
            switch self {
            case .unreadable(let path): "cannot read report \(path)"
            case .tooLarge(let path): "report exceeds size bound \(path)"
            case .malformed(let reason): "malformed report: \(reason)"
            }
        }
    }

    private struct Activity: Decodable, Equatable {
        let prefillChunks: Int
        let decodeForwards: Int
    }

    private struct ReportInput: Decodable {
        let modelID: String
        let expectedModelAggregateSHA256: String
        let promptTokens: [Int]
        let continuation: [Int]
    }

    private struct GemmaOptimizations: Decodable, Equatable {
        let prefillLayer18: Bool
        let weightedR1: Bool

        enum CodingKeys: String, CodingKey {
            case prefillLayer18 = "prefill_layer18"
            case weightedR1 = "weighted_r1"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            prefillLayer18 =
                try container.decodeIfPresent(Bool.self, forKey: .prefillLayer18) ?? true
            weightedR1 = try container.decodeIfPresent(Bool.self, forKey: .weightedR1) ?? true
        }
    }

    private struct Record: Decodable, Equatable {
        let index: Int
        let contextLength: Int
        let forcedToken: Int
        let logitDType: String
        let vocabularySize: Int
        let argMaxID: Int
        let topTwoIDs: [Int]
        let argMaxValueBits: UInt32
        let topTwoValueBits: [UInt32]
        let forcedTokenValueBits: UInt32
        let logSumExpBits: UInt32
        let forcedLogProbabilityBits: UInt32
        let nllBits: UInt32
        let topTwoMarginBits: UInt32
        let nanCount: Int
        let infiniteCount: Int

        var isFinite: Bool {
            nanCount == 0 && infiniteCount == 0
                && [
                    argMaxValueBits, forcedTokenValueBits, logSumExpBits,
                    forcedLogProbabilityBits, nllBits, topTwoMarginBits,
                ].allSatisfy { Float(bitPattern: $0).isFinite }
                && topTwoValueBits.allSatisfy { Float(bitPattern: $0).isFinite }
        }
    }

    private struct Snapshot: Decodable, Equatable {
        let top1: [Int]
        let records: [Record]
    }

    private struct Report: Decodable {
        let schema: Int
        let scope: String
        let status: String
        let inconclusiveReasons: [String]
        let input: ReportInput
        let inputSHA256: String
        let verifiedModelAggregateSHA256: String
        let executableSHA256: String
        let metallibSHA256: String
        let resolvedBackend: String
        let kvQuantization: String
        let kvCheckpointQuantization: String
        let cacheMode: String
        let mtpEnabled: Bool
        let concurrency: Int
        let kvCapacityBytes: Int
        let plainTop1: [Int]
        let activity: [Activity]
        let diagnostic: Snapshot
        let repeatedDiagnostic: Snapshot
        let meanForcedTokenNLL: Double?
        let gemmaOptimizations: GemmaOptimizations
    }

    private static let maximumReportBytes = 16 << 20
    private static let liveQuantizedProfiles: Set<String> = ["balanced", "k8v4", "k8v8"]

    public static func readBounded(_ url: URL) throws -> Data {
        let resolved = url.resolvingSymlinksInPath()
        guard let facts = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
            facts.isRegularFile == true, let size = facts.fileSize
        else { throw Failure.unreadable(url.path) }
        guard size <= maximumReportBytes else { throw Failure.tooLarge(url.path) }
        guard let handle = try? FileHandle(forReadingFrom: resolved) else {
            throw Failure.unreadable(url.path)
        }
        defer { try? handle.close() }
        var data = Data()
        do {
            while let part = try handle.read(
                upToCount: maximumReportBytes + 1 - data.count), !part.isEmpty
            {
                data.append(part)
                guard data.count <= maximumReportBytes else {
                    throw Failure.tooLarge(url.path)
                }
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.unreadable(url.path)
        }
        return data
    }

    public static func evaluate(
        referenceURL: URL, candidateURL: URL, thresholds: Thresholds = .qualityNeutral
    ) throws -> Result {
        let reference = try readBounded(referenceURL)
        let candidate = try readBounded(candidateURL)
        return try evaluate(referenceData: reference, candidateData: candidate, thresholds: thresholds)
    }

    public static func evaluate(
        referenceData: Data, candidateData: Data, thresholds: Thresholds = .qualityNeutral
    ) throws -> Result {
        let reference = try decode(referenceData, role: "reference")
        let candidate = try decode(candidateData, role: "candidate")
        let referenceArm = arm(reference)
        let candidateArm = arm(candidate)
        var structural: [String] = []
        if !thresholds.isValid {
            structural.append(
                "thresholds must be finite and nonnegative with top-1 agreement in 0...1")
        }

        validate(reference, role: "reference", expectNative: true, reasons: &structural)
        validate(candidate, role: "candidate", expectNative: false, reasons: &structural)
        validatePair(reference, candidate, reasons: &structural)

        guard structural.isEmpty else {
            return Result(
                verdict: .inconclusive, reasons: structural, reference: referenceArm,
                candidate: candidateArm, metrics: nil, thresholds: thresholds)
        }

        let metrics = measure(reference, candidate)
        var failed: [String] = []
        if metrics.meanNLLDelta > thresholds.maximumMeanNLLDelta {
            failed.append(
                "mean NLL delta \(format(metrics.meanNLLDelta)) exceeds \(format(thresholds.maximumMeanNLLDelta))"
            )
        }
        if metrics.maximumPositionNLLIncrease > thresholds.maximumPositionNLLIncrease {
            failed.append(
                "maximum position NLL increase \(format(metrics.maximumPositionNLLIncrease)) exceeds \(format(thresholds.maximumPositionNLLIncrease))"
            )
        }
        if metrics.top1Agreement < thresholds.minimumTop1Agreement {
            failed.append(
                "top1 agreement \(format(metrics.top1Agreement)) is below \(format(thresholds.minimumTop1Agreement))"
            )
        }
        if metrics.maximumForcedTokenLogitError > thresholds.maximumForcedTokenLogitError {
            failed.append(
                "maximum forced-token logit error \(format(metrics.maximumForcedTokenLogitError)) exceeds \(format(thresholds.maximumForcedTokenLogitError))"
            )
        }
        if metrics.maximumArgMaxLogitError > thresholds.maximumArgMaxLogitError {
            failed.append(
                "maximum matched argmax logit error \(format(metrics.maximumArgMaxLogitError)) exceeds \(format(thresholds.maximumArgMaxLogitError))"
            )
        }
        if metrics.maximumLogSumExpError > thresholds.maximumLogSumExpError {
            failed.append(
                "maximum log-sum-exp error \(format(metrics.maximumLogSumExpError)) exceeds \(format(thresholds.maximumLogSumExpError))"
            )
        }
        if metrics.maximumTopTwoMarginError > thresholds.maximumTopTwoMarginError {
            failed.append(
                "maximum top-two margin error \(format(metrics.maximumTopTwoMarginError)) exceeds \(format(thresholds.maximumTopTwoMarginError))"
            )
        }
        return Result(
            verdict: failed.isEmpty ? .pass : .fail, reasons: failed, reference: referenceArm,
            candidate: candidateArm, metrics: metrics, thresholds: thresholds)
    }

    public static func encode(_ result: Result) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(result), as: UTF8.self)
    }

    public static func exitCode(_ verdict: Verdict) -> Int32 {
        switch verdict {
        case .pass: return 0
        case .fail: return 1
        case .inconclusive: return 2
        }
    }

    private static func decode(_ data: Data, role: String) throws -> Report {
        do {
            return try JSONDecoder().decode(Report.self, from: data)
        } catch {
            throw Failure.malformed("\(role) report does not match the teacher-forced schema")
        }
    }

    private static func arm(_ report: Report) -> Arm {
        Arm(
            modelID: report.input.modelID, inputSHA256: report.inputSHA256,
            verifiedModelAggregateSHA256: report.verifiedModelAggregateSHA256,
            executableSHA256: report.executableSHA256, metallibSHA256: report.metallibSHA256,
            resolvedBackend: report.resolvedBackend, kvQuantization: report.kvQuantization,
            kvCheckpointQuantization: report.kvCheckpointQuantization,
            scoredTokens: report.diagnostic.records.count)
    }

    private static func validate(
        _ report: Report, role: String, expectNative: Bool, reasons: inout [String]
    ) {
        func reject(_ condition: Bool, _ message: String) {
            if condition { reasons.append("\(role) report \(message)") }
        }
        reject(report.schema != 1, "schema is \(report.schema), expected 1")
        reject(report.scope != "ordinary_teacher_forced_scores", "scope is \(report.scope)")
        reject(report.status != "observed", "status is \(report.status)")
        if !report.inconclusiveReasons.isEmpty {
            reasons.append(
                "\(role) report is inconclusive: \(report.inconclusiveReasons.joined(separator: "; "))")
        }
        reject(report.cacheMode != "off", "cacheMode is \(report.cacheMode)")
        reject(report.mtpEnabled, "has MTP enabled")
        reject(report.concurrency != 1, "concurrency is \(report.concurrency)")
        reject(report.resolvedBackend != "paged", "resolvedBackend is \(report.resolvedBackend)")
        if expectNative {
            reject(
                report.kvQuantization != "native",
                "kvQuantization is \(report.kvQuantization), expected native")
        } else {
            reject(
                report.kvQuantization == "native"
                    || !liveQuantizedProfiles.contains(report.kvQuantization),
                "kvQuantization is \(report.kvQuantization), expected balanced, k8v4 or k8v8")
        }
        reject(report.input.modelID.isEmpty, "modelID is empty")
        reject(report.input.modelID.utf8.count > 512, "modelID exceeds 512 bytes")
        reject(
            report.input.expectedModelAggregateSHA256 != report.verifiedModelAggregateSHA256,
            "input expected model hash differs from verified model hash")
        for (name, value) in [
            ("inputSHA256", report.inputSHA256),
            ("verifiedModelAggregateSHA256", report.verifiedModelAggregateSHA256),
            ("executableSHA256", report.executableSHA256),
            ("metallibSHA256", report.metallibSHA256),
        ] {
            reject(!isSHA256(value), "\(name) is not 64 lowercase hexadecimal characters")
        }
        reject(report.kvCapacityBytes <= 0, "kvCapacityBytes is not positive")

        let snapshot = report.diagnostic
        let count = snapshot.records.count
        reject(!(1...256).contains(count), "has \(count) scored tokens, expected 1...256")
        guard count > 0 else { return }
        let promptTokens = report.input.promptTokens
        let continuation = report.input.continuation
        reject(
            !(1...32_768).contains(promptTokens.count),
            "input promptTokens count is out of bounds")
        reject(
            !(1...256).contains(continuation.count),
            "input continuation count is out of bounds")
        reject(
            continuation.count != count,
            "input continuation count differs from scored tokens")
        guard (1...32_768).contains(promptTokens.count), continuation.count == count else {
            return
        }
        let promptLength = promptTokens.count
        let vocabulary = snapshot.records[0].vocabularySize
        reject(!(2...1_048_576).contains(vocabulary), "vocabularySize is out of bounds")
        reject(
            promptTokens.contains { $0 < 0 || $0 >= vocabulary },
            "input promptTokens are out of bounds")
        reject(
            continuation.contains { $0 < 0 || $0 >= vocabulary },
            "input continuation is out of bounds")
        reject(report.plainTop1.count != count, "plainTop1 count differs from scored tokens")
        reject(snapshot.top1.count != count, "diagnostic top1 count differs from scored tokens")
        guard snapshot.top1.count == count, report.plainTop1.count == count else { return }
        reject(
            snapshot.top1.contains { $0 < 0 || $0 >= vocabulary },
            "top1 is out of bounds")
        reject(report.repeatedDiagnostic != snapshot, "does not repeat diagnostic records bit for bit")
        reject(report.plainTop1 != snapshot.top1, "plain and diagnostic top1 differ")
        for (index, record) in snapshot.records.enumerated() {
            reject(record.index != index, "record \(index) has index \(record.index)")
            reject(
                record.contextLength != promptLength + index,
                "record \(index) has discontinuous contextLength")
            reject(
                record.forcedToken != continuation[index],
                "record \(index) forcedToken differs from input continuation")
            reject(
                record.vocabularySize != vocabulary,
                "record \(index) has a different vocabularySize")
            reject(
                record.logitDType != snapshot.records[0].logitDType,
                "record \(index) has a different logitDType")
            reject(
                record.forcedToken < 0 || record.forcedToken >= vocabulary,
                "forcedToken is out of bounds")
            reject(
                record.argMaxID < 0 || record.argMaxID >= vocabulary,
                "argMaxID is out of bounds")
            reject(
                record.topTwoIDs.count != 2 || record.topTwoValueBits.count != 2,
                "topTwo geometry is invalid")
            reject(
                record.topTwoIDs.contains { $0 < 0 || $0 >= vocabulary },
                "topTwoIDs are out of bounds")
            if record.topTwoIDs.count == 2 {
                reject(record.topTwoIDs[0] == record.topTwoIDs[1], "topTwoIDs are not distinct")
            }
            reject(
                record.argMaxID != snapshot.top1[index], "independent diagnostic argmax differs from top1")
            reject(!record.isFinite, "contains nonfinite score evidence")
            validateConsistency(record, reject: reject)
        }
        reject(report.activity.count != 3, "activity has \(report.activity.count) entries")
        if let first = report.activity.first {
            reject(first.prefillChunks <= 0, "prefill activity is not positive")
            reject(
                !report.activity.allSatisfy { $0 == first && $0.decodeForwards == count - 1 },
                "plain and diagnostic forward activity differs or is incomplete")
        }
        let mean =
            report.diagnostic.records.reduce(0.0) {
                $0 + Double(Float(bitPattern: $1.nllBits))
            } / Double(count)
        guard let reportedMean = report.meanForcedTokenNLL, reportedMean.isFinite else {
            reasons.append("\(role) report lacks a finite meanForcedTokenNLL")
            return
        }
        reject(abs(reportedMean - mean) > 1e-9, "meanForcedTokenNLL differs from record NLL values")
    }

    private static func validateConsistency(
        _ record: Record, reject: (Bool, String) -> Void
    ) {
        let argMaxValue = Float(bitPattern: record.argMaxValueBits)
        let forcedValue = Float(bitPattern: record.forcedTokenValueBits)
        let logSumExp = Float(bitPattern: record.logSumExpBits)
        let forcedLogProbability = Float(bitPattern: record.forcedLogProbabilityBits)
        let nll = Float(bitPattern: record.nllBits)
        let margin = Float(bitPattern: record.topTwoMarginBits)
        reject(nll < 0, "has negative NLL")
        guard record.topTwoValueBits.count == 2 else { return }
        let topTwo = record.topTwoValueBits.map { Float(bitPattern: $0) }
        reject(
            !close(argMaxValue, topTwo[0]),
            "argMax value differs from topTwo[0]")
        reject(
            topTwo[1] > topTwo[0] && !close(topTwo[0], topTwo[1]),
            "topTwo values are not ordered descending")
        reject(
            !close(margin, topTwo[0] - topTwo[1]),
            "topTwo margin differs from topTwo values")
        reject(
            !close(forcedLogProbability, forcedValue - logSumExp),
            "forced log probability differs from logit normalizer")
        reject(
            !close(nll, logSumExp - forcedValue),
            "NLL differs from logit normalizer")
        reject(
            !close(nll, -forcedLogProbability),
            "NLL differs from forced log probability")
        reject(
            logSumExp < argMaxValue && !close(logSumExp, argMaxValue),
            "log-sum-exp is below argmax logit")
    }

    private static func close(_ lhs: Float, _ rhs: Float) -> Bool {
        lhs.isFinite && rhs.isFinite
            && abs(lhs - rhs) <= 1e-5 * max(1, abs(lhs), abs(rhs))
    }

    private static func validatePair(
        _ reference: Report, _ candidate: Report, reasons: inout [String]
    ) {
        func reject(_ condition: Bool, _ message: String) {
            if condition { reasons.append("report pair \(message)") }
        }
        reject(reference.input.modelID != candidate.input.modelID, "uses different model IDs")
        reject(reference.inputSHA256 != candidate.inputSHA256, "uses different teacher-forced inputs")
        reject(
            reference.verifiedModelAggregateSHA256 != candidate.verifiedModelAggregateSHA256,
            "uses different model aggregates")
        reject(reference.executableSHA256 != candidate.executableSHA256, "uses different executables")
        reject(reference.metallibSHA256 != candidate.metallibSHA256, "uses different metallibs")
        reject(
            reference.resolvedBackend != candidate.resolvedBackend, "uses different resolved backends")
        reject(
            reference.kvCheckpointQuantization != candidate.kvCheckpointQuantization,
            "uses different checkpoint KV quantization")
        reject(reference.kvCapacityBytes != candidate.kvCapacityBytes, "uses different KV capacities")
        reject(
            reference.gemmaOptimizations != candidate.gemmaOptimizations,
            "uses different Gemma optimization settings")
        if candidate.kvQuantization == reference.kvQuantization {
            reasons.append("report pair selects the same live KV quantization in both arms")
        }
        let referenceRecords = reference.diagnostic.records
        let candidateRecords = candidate.diagnostic.records
        guard referenceRecords.count == candidateRecords.count else {
            reasons.append("report pair scores different token counts")
            return
        }
        reject(reference.activity != candidate.activity, "runs different forward activity")
        for index in referenceRecords.indices {
            let referenceRecord = referenceRecords[index]
            let candidateRecord = candidateRecords[index]
            reject(
                referenceRecord.contextLength != candidateRecord.contextLength
                    || referenceRecord.forcedToken != candidateRecord.forcedToken,
                "scores a different forced context at position \(index)")
            reject(
                referenceRecord.vocabularySize != candidateRecord.vocabularySize
                    || referenceRecord.logitDType != candidateRecord.logitDType,
                "uses different logit geometry at position \(index)")
        }
    }

    private static func measure(_ reference: Report, _ candidate: Report) -> Metrics {
        let referenceRecords = reference.diagnostic.records
        let candidateRecords = candidate.diagnostic.records
        let count = referenceRecords.count
        var referenceNLL = 0.0
        var candidateNLL = 0.0
        var maximumPositionNLLIncrease = -Double.infinity
        var maximumForcedTokenLogitError = 0.0
        var maximumArgMaxLogitError = 0.0
        var maximumLogSumExpError = 0.0
        var maximumTopTwoMarginError = 0.0
        var top1Matches = 0
        var argMaxMatches = 0
        var firstDivergence: Int?
        for index in 0..<count {
            let referenceRecord = referenceRecords[index]
            let candidateRecord = candidateRecords[index]
            let referenceNLLValue = Double(Float(bitPattern: referenceRecord.nllBits))
            let candidateNLLValue = Double(Float(bitPattern: candidateRecord.nllBits))
            referenceNLL += referenceNLLValue
            candidateNLL += candidateNLLValue
            maximumPositionNLLIncrease = max(
                maximumPositionNLLIncrease, candidateNLLValue - referenceNLLValue)
            maximumForcedTokenLogitError = max(
                maximumForcedTokenLogitError,
                abs(
                    Double(Float(bitPattern: candidateRecord.forcedTokenValueBits))
                        - Double(Float(bitPattern: referenceRecord.forcedTokenValueBits))))
            maximumLogSumExpError = max(
                maximumLogSumExpError,
                abs(
                    Double(Float(bitPattern: candidateRecord.logSumExpBits))
                        - Double(Float(bitPattern: referenceRecord.logSumExpBits))))
            maximumTopTwoMarginError = max(
                maximumTopTwoMarginError,
                abs(
                    Double(Float(bitPattern: candidateRecord.topTwoMarginBits))
                        - Double(Float(bitPattern: referenceRecord.topTwoMarginBits))))
            if reference.diagnostic.top1[index] == candidate.diagnostic.top1[index] {
                top1Matches += 1
            } else if firstDivergence == nil {
                firstDivergence = index
            }
            if referenceRecord.argMaxID == candidateRecord.argMaxID {
                argMaxMatches += 1
                maximumArgMaxLogitError = max(
                    maximumArgMaxLogitError,
                    abs(
                        Double(Float(bitPattern: candidateRecord.argMaxValueBits))
                            - Double(Float(bitPattern: referenceRecord.argMaxValueBits))))
            }
        }
        let meanReference = referenceNLL / Double(count)
        let meanCandidate = candidateNLL / Double(count)
        return Metrics(
            scoredTokens: count, meanNLLReference: meanReference, meanNLLCandidate: meanCandidate,
            meanNLLDelta: meanCandidate - meanReference,
            maximumPositionNLLIncrease: maximumPositionNLLIncrease, top1Matches: top1Matches,
            top1Agreement: Double(top1Matches) / Double(count),
            firstTop1DivergenceIndex: firstDivergence, argMaxMatchedTokens: argMaxMatches,
            maximumForcedTokenLogitError: maximumForcedTokenLogitError,
            maximumArgMaxLogitError: maximumArgMaxLogitError,
            maximumLogSumExpError: maximumLogSumExpError,
            maximumTopTwoMarginError: maximumTopTwoMarginError)
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.6g", value)
    }
}
