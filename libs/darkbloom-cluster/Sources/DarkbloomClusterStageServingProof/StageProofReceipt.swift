import CryptoKit
import Foundation

public enum StageProofSchema {
    public static let receiptVersion = "arch05.stage-serving-proof.receipt/v1"
    public static let harnessName = "arch05-stage-proof-harness"
    public static let harnessVersion = "1.0.0"
    public static let schemaFileName = "arch05-stage-serving-proof-receipt.schema.json"
    public static let offlineExecutionMode = "offline_single_process"
    public static let unrecordedRevision = "unrecorded"
}

public enum StageProofStatus: String, Codable, Sendable, CaseIterable {
    case pass
    case fail
    case unrun
}

public enum StageProofEvidenceClass: String, Codable, Sendable, CaseIterable {
    /// Deterministic arithmetic executed in this process on local CPU state.
    case executedLocalCPU = "executed_local_cpu"
    /// The model's placement, scheduler or capacity arithmetic over modeled rates.
    case modeled
    /// Requires an assigned two-Mac hardware proof lane.
    case twoMacHardware = "two_mac_hardware"
}

public enum StageProofDomain: String, Codable, Sendable, CaseIterable {
    case geometry
    case handoff
    case reference
    case placement
    case scheduler
    case fallback
    case hardware
}

public enum StageProofVerdict: String, Codable, Sendable {
    case pass
    case fail
    case unrun
}

public struct StageProofHarnessIdentity: Codable, Equatable, Sendable {
    public var name: String
    public var version: String
}

public struct StageProofEnvironment: Codable, Equatable, Sendable {
    public var platform: String
    public var architecture: String
    public var executionMode: String
    /// Non-nil only when a receipt was produced by or for an assigned two-Mac
    /// hardware lane. This offline harness always leaves it nil.
    public var hardwareLane: String?

    private enum CodingKeys: String, CodingKey {
        case platform, architecture, executionMode, hardwareLane
    }

    public init(platform: String, architecture: String, executionMode: String, hardwareLane: String?) {
        self.platform = platform
        self.architecture = architecture
        self.executionMode = executionMode
        self.hardwareLane = hardwareLane
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        platform = try container.decode(String.self, forKey: .platform)
        architecture = try container.decode(String.self, forKey: .architecture)
        executionMode = try container.decode(String.self, forKey: .executionMode)
        hardwareLane = try container.decodeIfPresent(String.self, forKey: .hardwareLane)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(platform, forKey: .platform)
        try container.encode(architecture, forKey: .architecture)
        try container.encode(executionMode, forKey: .executionMode)
        if let hardwareLane {
            try container.encode(hardwareLane, forKey: .hardwareLane)
        } else {
            try container.encodeNil(forKey: .hardwareLane)
        }
    }
}

public struct StageProofRollback: Codable, Equatable, Sendable {
    public var defaultOff: Bool
    public var importedByExistingTargets: Bool
    public var description: String
}

public struct StageProofCheck: Codable, Equatable, Sendable {
    public var id: String
    public var domain: StageProofDomain
    public var title: String
    public var status: StageProofStatus
    public var evidenceClass: StageProofEvidenceClass
    public var detail: String
}

public struct StageProofMeasurement: Codable, Equatable, Sendable {
    public var id: String
    public var value: Double
    public var unit: String
    public var evidenceClass: StageProofEvidenceClass
    public var note: String
}

public struct StageProofDigest: Codable, Equatable, Sendable {
    public var id: String
    public var algorithm: String
    public var hex: String
    public var evidenceClass: StageProofEvidenceClass
    public var description: String
}

public struct StageProofSummary: Codable, Equatable, Sendable {
    public var checksTotal: Int
    public var checksPassed: Int
    public var checksFailed: Int
    public var checksUnrun: Int
    public var localProofVerdict: StageProofVerdict
    public var hardwareProofVerdict: StageProofVerdict
    public var promotionReady: Bool
    public var blockingUnrunCheckIDs: [String]

    public static func make(checks: [StageProofCheck]) -> StageProofSummary {
        let passed = checks.filter { $0.status == .pass }.count
        let failed = checks.filter { $0.status == .fail }.count
        let unrun = checks.filter { $0.status == .unrun }.count
        let local = checks.filter { $0.evidenceClass != .twoMacHardware }
        let hardware = checks.filter { $0.evidenceClass == .twoMacHardware }
        let localVerdict: StageProofVerdict = local.isEmpty || local.contains { $0.status == .fail } ? .fail : .pass
        let hardwareVerdict: StageProofVerdict
        if hardware.contains(where: { $0.status == .fail }) {
            hardwareVerdict = .fail
        } else if !hardware.isEmpty && hardware.allSatisfy({ $0.status == .pass }) {
            hardwareVerdict = .pass
        } else {
            hardwareVerdict = .unrun
        }
        let blocking = hardware.filter { $0.status != .pass }.map(\.id).sorted()
        return StageProofSummary(
            checksTotal: checks.count, checksPassed: passed, checksFailed: failed, checksUnrun: unrun,
            localProofVerdict: localVerdict, hardwareProofVerdict: hardwareVerdict,
            promotionReady: localVerdict == .pass && hardwareVerdict == .pass && blocking.isEmpty,
            blockingUnrunCheckIDs: blocking)
    }
}

public struct StageProofReceipt: Codable, Equatable, Sendable {
    public var schema: String
    public var generatedAt: String
    public var harness: StageProofHarnessIdentity
    public var environment: StageProofEnvironment
    public var sourceRevision: String
    public var rollback: StageProofRollback
    public var summary: StageProofSummary
    public var checks: [StageProofCheck]
    public var measurements: [StageProofMeasurement]
    public var digests: [StageProofDigest]
}

public enum StageProofJSON {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    public static func measure(_ value: Double, unit: String, evidence: StageProofEvidenceClass, note: String,
                               id: String) -> StageProofMeasurement {
        StageProofMeasurement(id: id, value: value, unit: unit, evidenceClass: evidence, note: note)
    }

    public static func sha256Hex(_ data: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func wordData(_ words: [UInt32]) -> Data {
        var data = Data(capacity: words.count * 4)
        for word in words {
            data.append(UInt8((word >> 24) & 0xff))
            data.append(UInt8((word >> 16) & 0xff))
            data.append(UInt8((word >> 8) & 0xff))
            data.append(UInt8(word & 0xff))
        }
        return data
    }

    public static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: date)
    }
}
