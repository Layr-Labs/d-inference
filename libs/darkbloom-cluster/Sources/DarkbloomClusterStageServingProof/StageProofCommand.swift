import Foundation

public struct StageProofCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: String
}

public enum StageProofCommand {
    public static let usage = """
    Usage: arch05-stage-proof-harness [options]

    Runs the offline ARCH-05 two-Mac layer-stage serving proof matrix and writes
    a versioned JSON receipt. Hardware checks are always emitted as UNRUN by
    this offline harness.

    Options:
      --output <path>            Write the receipt JSON to <path> instead of stdout
      --source-revision <sha>    40-character lowercase git SHA or unrecorded (default)
      --validate <path>          Decode and validate an existing receipt JSON file
      --require-promotion        Exit 2 unless local and two-Mac hardware proofs are all complete
      --require-hardware         Alias for --require-promotion
      --help                     Show this help
    """

    public static func run(arguments: [String], now: Date = Date()) -> StageProofCommandResult {
        var outputPath: String?
        var sourceRevision = StageProofSchema.unrecordedRevision
        var validatePath: String?
        var requirePromotion = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            func value() -> String? {
                guard index + 1 < arguments.count else { return nil }
                index += 1
                return arguments[index]
            }
            switch argument {
            case "--help", "-h":
                return StageProofCommandResult(exitCode: 0, stdout: Data((usage + "\n").utf8), stderr: "")
            case "--output":
                guard let path = value(), !path.isEmpty else {
                    return failure("--output needs a path")
                }
                outputPath = path
            case "--source-revision":
                guard let revision = value(), !revision.isEmpty else {
                    return failure("--source-revision needs a value")
                }
                guard matches(revision, pattern: StageProofReceiptValidator.revisionPattern) else {
                    return failure("--source-revision must be unrecorded or a 40-character lowercase hex SHA")
                }
                sourceRevision = revision
            case "--validate":
                guard let path = value(), !path.isEmpty else {
                    return failure("--validate needs a path")
                }
                validatePath = path
            case "--require-promotion", "--require-hardware":
                requirePromotion = true
            default:
                return failure("unknown argument \(argument)")
            }
            index += 1
        }

        if let validatePath {
            if outputPath != nil {
                return failure("--validate cannot be combined with --output")
            }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: validatePath)) else {
                return failure("cannot read receipt \(validatePath)")
            }
            let (receipt, errors) = StageProofReceiptValidator.decodeAndValidate(data)
            guard errors.isEmpty, let receipt else {
                return StageProofCommandResult(exitCode: 1, stdout: Data(),
                                               stderr: errors.joined(separator: "\n") + "\n")
            }
            if requirePromotion && !receipt.summary.promotionReady {
                let detail = "promotion gate not met: local=\(receipt.summary.localProofVerdict.rawValue) hardware=\(receipt.summary.hardwareProofVerdict.rawValue) blockingUnrun=\(receipt.summary.blockingUnrunCheckIDs.joined(separator: ","))"
                return StageProofCommandResult(exitCode: 2, stdout: Data(), stderr: detail + "\n")
            }
            return StageProofCommandResult(exitCode: 0, stdout: Data(), stderr: "")
        }

        let receipt = StageProofHarness().run(now: now, sourceRevision: sourceRevision)
        let errors = StageProofReceiptValidator.validate(receipt)
        guard errors.isEmpty else {
            return failure("generated receipt failed validation:\n" + errors.joined(separator: "\n"))
        }
        let data: Data
        do {
            data = try StageProofJSON.encode(receipt)
        } catch {
            return failure("receipt encoding failed: \(error)")
        }
        if let outputPath {
            do {
                let url = URL(fileURLWithPath: outputPath)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                return failure("cannot write receipt \(outputPath): \(error)")
            }
        }
        if receipt.summary.localProofVerdict != .pass {
            let failed = receipt.checks.filter { $0.status == .fail }.map(\.id).joined(separator: ",")
            return StageProofCommandResult(
                exitCode: 1, stdout: outputPath == nil ? data : Data(),
                stderr: "local proof failed: \(failed)\n")
        }
        if requirePromotion && !receipt.summary.promotionReady {
            let detail = "promotion gate not met: local=\(receipt.summary.localProofVerdict.rawValue) hardware=\(receipt.summary.hardwareProofVerdict.rawValue) blockingUnrun=\(receipt.summary.blockingUnrunCheckIDs.joined(separator: ","))"
            return StageProofCommandResult(exitCode: 2, stdout: outputPath == nil ? data : Data(),
                                           stderr: detail + "\n")
        }
        return StageProofCommandResult(exitCode: 0, stdout: outputPath == nil ? data : Data(), stderr: "")
    }

    private static func failure(_ message: String) -> StageProofCommandResult {
        StageProofCommandResult(exitCode: 1, stdout: Data(), stderr: message + "\n" + usage + "\n")
    }

    private static func matches(_ value: String, pattern: String) -> Bool {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(location: 0, length: (value as NSString).length)
        return expression.firstMatch(in: value, options: [], range: range) != nil
    }
}
