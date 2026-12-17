import Foundation

public enum StageProofReceiptValidator {
    public static let identifierPattern = "^[a-z0-9][a-z0-9_.-]*$"
    public static let digestPattern = "^[0-9a-f]{64}$"
    public static let revisionPattern = "^(unrecorded|[0-9a-f]{40})$"
    public static let timestampPattern = "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"

    public static func validate(_ receipt: StageProofReceipt) -> [String] {
        var errors: [String] = []

        if receipt.schema != StageProofSchema.receiptVersion {
            errors.append("schema must equal \(StageProofSchema.receiptVersion)")
        }
        if receipt.harness.name != StageProofSchema.harnessName {
            errors.append("harness.name must equal \(StageProofSchema.harnessName)")
        }
        if !matches(receipt.harness.version, pattern: "^[0-9]+\\.[0-9]+\\.[0-9]+$") {
            errors.append("harness.version must be semantic x.y.z")
        }
        if !matches(receipt.generatedAt, pattern: timestampPattern) || !isRealUTCTimestamp(receipt.generatedAt) {
            errors.append("generatedAt must be a real UTC timestamp formatted yyyy-MM-dd'T'HH:mm:ss'Z'")
        }
        if receipt.environment.platform.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("environment.platform must be non-empty")
        }
        if receipt.environment.architecture.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("environment.architecture must be non-empty")
        }
        if receipt.environment.executionMode != StageProofSchema.offlineExecutionMode {
            errors.append("environment.executionMode must equal \(StageProofSchema.offlineExecutionMode)")
        }
        let lane = receipt.environment.hardwareLane
        if let lane, lane.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("environment.hardwareLane must not be blank")
        }
        if !matches(receipt.sourceRevision, pattern: revisionPattern) {
            errors.append("sourceRevision must be unrecorded or a 40-character lowercase hex SHA")
        }
        if receipt.rollback.defaultOff != true {
            errors.append("rollback.defaultOff must be true")
        }
        if receipt.rollback.importedByExistingTargets != false {
            errors.append("rollback.importedByExistingTargets must be false")
        }
        if receipt.rollback.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("rollback.description must be non-empty")
        }

        if receipt.checks.isEmpty {
            errors.append("checks must not be empty")
        }
        if !receipt.checks.contains(where: { $0.evidenceClass != .twoMacHardware }) {
            errors.append("checks must include at least one local or modeled check")
        }
        var seenCheckIDs = Set<String>()
        for (index, check) in receipt.checks.enumerated() {
            let path = "checks[\(index)]"
            if !matches(check.id, pattern: identifierPattern) {
                errors.append("\(path).id must match \(identifierPattern)")
            }
            if !seenCheckIDs.insert(check.id).inserted {
                errors.append("\(path).id duplicates \(check.id)")
            }
            if check.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append("\(path).title must be non-empty")
            }
            if check.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append("\(path).detail must be non-empty")
            }
            if check.evidenceClass == .twoMacHardware {
                if check.domain != .hardware {
                    errors.append("\(path) hardware check must use the hardware domain")
                }
                if check.status != .unrun && lane == nil {
                    errors.append("\(path) claims \(check.status.rawValue) hardware evidence without environment.hardwareLane")
                }
            } else {
                if check.domain == .hardware {
                    errors.append("\(path) non-hardware evidence must not use the hardware domain")
                }
                if check.status == .unrun {
                    errors.append("\(path) local/modeled check must be pass or fail, not unrun")
                }
            }
        }

        var seenMeasurementIDs = Set<String>()
        for (index, measurement) in receipt.measurements.enumerated() {
            let path = "measurements[\(index)]"
            if !matches(measurement.id, pattern: identifierPattern) {
                errors.append("\(path).id must match \(identifierPattern)")
            }
            if !seenMeasurementIDs.insert(measurement.id).inserted {
                errors.append("\(path).id duplicates \(measurement.id)")
            }
            if !measurement.value.isFinite {
                errors.append("\(path).value must be finite")
            }
            if measurement.unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append("\(path).unit must be non-empty")
            }
            if measurement.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append("\(path).note must be non-empty")
            }
            if measurement.evidenceClass == .twoMacHardware && lane == nil {
                errors.append("\(path) claims hardware measurement without environment.hardwareLane")
            }
        }

        var seenDigestIDs = Set<String>()
        for (index, digest) in receipt.digests.enumerated() {
            let path = "digests[\(index)]"
            if !matches(digest.id, pattern: identifierPattern) {
                errors.append("\(path).id must match \(identifierPattern)")
            }
            if !seenDigestIDs.insert(digest.id).inserted {
                errors.append("\(path).id duplicates \(digest.id)")
            }
            if digest.algorithm != "sha256" {
                errors.append("\(path).algorithm must equal sha256")
            }
            if !matches(digest.hex, pattern: digestPattern) {
                errors.append("\(path).hex must be 64 lowercase hex characters")
            }
            if digest.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append("\(path).description must be non-empty")
            }
            if digest.evidenceClass == .twoMacHardware && lane == nil {
                errors.append("\(path) claims hardware digest without environment.hardwareLane")
            }
        }

        let expectedSummary = StageProofSummary.make(checks: receipt.checks)
        if receipt.summary != expectedSummary {
            errors.append("summary does not match checks (expected \(expectedSummary), found \(receipt.summary))")
        }
        return errors
    }

    public static func decodeAndValidate(_ data: Data) -> (receipt: StageProofReceipt?, errors: [String]) {
        do {
            let receipt = try JSONDecoder().decode(StageProofReceipt.self, from: data)
            let errors = validate(receipt)
            return (receipt, errors)
        } catch {
            return (nil, ["receipt JSON decode failed: \(error)"])
        }
    }

    private static func matches(_ value: String, pattern: String) -> Bool {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(location: 0, length: (value as NSString).length)
        return expression.firstMatch(in: value, options: [], range: range) != nil
    }

    private static func isRealUTCTimestamp(_ value: String) -> Bool {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        formatter.isLenient = false
        guard let date = formatter.date(from: value) else { return false }
        return formatter.string(from: date) == value
    }
}
