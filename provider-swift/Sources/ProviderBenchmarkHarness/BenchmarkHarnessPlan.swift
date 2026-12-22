import CryptoKit
import Foundation

public enum BenchmarkHarnessError: Error, LocalizedError, Equatable, Sendable {
    case invalidPlan([String])
    case decode(String)
    case encode(String)
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPlan(let issues):
            return "invalid benchmark harness plan: " + issues.joined(separator: "; ")
        case .decode(let message):
            return "cannot decode benchmark harness JSON: " + message
        case .encode(let message):
            return "cannot encode benchmark harness JSON: " + message
        case .io(let message):
            return "benchmark harness I/O failed: " + message
        }
    }
}

public enum BenchmarkHarnessDigest {
    public static func sha256Hex(_ data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    public static func fileSHA256(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while true {
                let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
        } catch {
            return nil
        }
        return hex(hasher.finalize())
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

public enum BenchmarkHarnessJSON {
    public static func canonicalEncoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { formatting.insert(.prettyPrinted) }
        encoder.outputFormatting = formatting
        return encoder
    }

    public static func canonicalData<T: Encodable>(_ value: T, pretty: Bool = false) throws -> Data {
        do {
            return try canonicalEncoder(pretty: pretty).encode(value)
        } catch {
            throw BenchmarkHarnessError.encode(error.localizedDescription)
        }
    }

    public static func canonicalString<T: Encodable>(_ value: T, pretty: Bool = false) throws -> String {
        String(decoding: try canonicalData(value, pretty: pretty), as: UTF8.self)
    }

    public static func decodePlan(from data: Data) throws -> BenchmarkHarnessPlan {
        do {
            return try JSONDecoder().decode(BenchmarkHarnessPlan.self, from: data)
        } catch {
            throw BenchmarkHarnessError.decode(error.localizedDescription)
        }
    }

    public static func decodeReceipt(from data: Data) throws -> BenchmarkHarnessReceipt {
        do {
            return try JSONDecoder().decode(BenchmarkHarnessReceipt.self, from: data)
        } catch {
            throw BenchmarkHarnessError.decode(error.localizedDescription)
        }
    }
}

/// A parsed dotted/indexed path into a JSON value, for example
/// `decode[0].perSequenceTokensPerSecond` or `generatedTokens`.
public struct BenchmarkHarnessJSONPath: Equatable, Sendable {
    enum Component: Equatable, Sendable {
        case key(String)
        case index(Int)
    }

    let components: [Component]

    public init?(_ raw: String) {
        guard !raw.isEmpty else { return nil }
        let chars = Array(raw)
        var index = 0
        var parsed: [Component] = []
        while index < chars.count {
            if chars[index] == "[" {
                guard let (component, next) = Self.parseBracket(chars, from: index) else { return nil }
                parsed.append(component)
                index = next
            } else {
                var key = ""
                while index < chars.count, chars[index] != ".", chars[index] != "[", chars[index] != "]" {
                    key.append(chars[index])
                    index += 1
                }
                guard !key.isEmpty else { return nil }
                parsed.append(.key(key))
                while index < chars.count, chars[index] == "[" {
                    guard let (component, next) = Self.parseBracket(chars, from: index) else { return nil }
                    parsed.append(component)
                    index = next
                }
            }
            if index < chars.count {
                guard chars[index] == "." else { return nil }
                index += 1
                guard index < chars.count else { return nil }
            }
        }
        guard !parsed.isEmpty else { return nil }
        components = parsed
    }

    private static func parseBracket(_ chars: [Character], from start: Int) -> (Component, Int)? {
        var index = start + 1
        var digits = ""
        while index < chars.count, chars[index] != "]" {
            guard chars[index].isASCII, chars[index].isNumber else { return nil }
            digits.append(chars[index])
            index += 1
        }
        guard index < chars.count, chars[index] == "]", !digits.isEmpty, let value = Int(digits) else { return nil }
        return (.index(value), index + 1)
    }

    func value(in root: BenchmarkHarnessJSONValue) -> BenchmarkHarnessJSONValue? {
        var current = root
        for component in components {
            switch (component, current) {
            case (.key(let key), .object(let object)):
                guard let next = object[key] else { return nil }
                current = next
            case (.key(let key), .array(let array)):
                guard let index = Int(key), index >= 0, index < array.count else { return nil }
                current = array[index]
            case (.index(let index), .array(let array)):
                guard index >= 0, index < array.count else { return nil }
                current = array[index]
            default:
                return nil
            }
        }
        return current
    }
}

/// JSON value with a deterministic canonical encoder for parity digests.
public enum BenchmarkHarnessJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([BenchmarkHarnessJSONValue])
    case object([String: BenchmarkHarnessJSONValue])

    public init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer() {
            if container.decodeNil() {
                self = .null
                return
            }
            if let value = try? container.decode(Bool.self) {
                self = .bool(value)
                return
            }
            if let value = try? container.decode(Double.self) {
                self = .number(value)
                return
            }
            if let value = try? container.decode(String.self) {
                self = .string(value)
                return
            }
        }
        if var container = try? decoder.unkeyedContainer() {
            var array: [BenchmarkHarnessJSONValue] = []
            while !container.isAtEnd {
                array.append(try container.decode(BenchmarkHarnessJSONValue.self))
            }
            self = .array(array)
            return
        }
        let container = try decoder.container(keyedBy: BenchmarkHarnessDynamicKey.self)
        var object: [String: BenchmarkHarnessJSONValue] = [:]
        for key in container.allKeys {
            object[key.stringValue] = try container.decode(BenchmarkHarnessJSONValue.self, forKey: key)
        }
        self = .object(object)
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case .bool(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .number(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .string(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .array(let values):
            var container = encoder.unkeyedContainer()
            for value in values { try container.encode(value) }
        case .object(let values):
            var container = encoder.container(keyedBy: BenchmarkHarnessDynamicKey.self)
            for key in values.keys.sorted() {
                guard let dynamicKey = BenchmarkHarnessDynamicKey(stringValue: key) else { continue }
                try container.encode(values[key]!, forKey: dynamicKey)
            }
        }
    }

    var finitePositiveNumber: Double? {
        guard case .number(let value) = self, value.isFinite, value > 0 else { return nil }
        return value
    }
}

private struct BenchmarkHarnessDynamicKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        intValue = nil
    }

    init?(intValue: Int) {
        stringValue = String(intValue)
        self.intValue = intValue
    }
}

public struct BenchmarkHarnessPlan: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public struct Arm: Codable, Equatable, Sendable {
        public enum Workload: String, Codable, Sendable {
            case generic, gemma4FullProjection, gemma4CertifiedHead
        }
        /// Omitted for legacy generic comparisons. Only a declared, pinned
        /// certified arm can supply activation evidence.
        public var workload: Workload?
        public var executable: String
        public var arguments: [String]
        public var environment: [String: String]?
        public var expectedExecutableSHA256: String?

        public init(
            executable: String,
            arguments: [String] = [],
            environment: [String: String]? = nil,
            expectedExecutableSHA256: String? = nil,
            workload: Workload? = nil
        ) {
            self.workload = workload
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.expectedExecutableSHA256 = expectedExecutableSHA256
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            executable = try container.decode(String.self, forKey: .executable)
            arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
            environment = try container.decodeIfPresent([String: String].self, forKey: .environment)
            expectedExecutableSHA256 = try container.decodeIfPresent(String.self, forKey: .expectedExecutableSHA256)
            workload = try container.decodeIfPresent(Workload.self, forKey: .workload)
        }
    }

    public struct Metric: Codable, Equatable, Sendable {
        public var name: String
        public var path: String
        public var unit: String?
        public var higherIsBetter: Bool

        public init(name: String, path: String, unit: String? = nil, higherIsBetter: Bool = true) {
            self.name = name
            self.path = path
            self.unit = unit
            self.higherIsBetter = higherIsBetter
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            path = try container.decode(String.self, forKey: .path)
            unit = try container.decodeIfPresent(String.self, forKey: .unit)
            higherIsBetter = try container.decodeIfPresent(Bool.self, forKey: .higherIsBetter) ?? true
        }
    }

    public struct Parity: Codable, Equatable, Sendable {
        public var name: String
        public var path: String

        public init(name: String = "parity", path: String) {
            self.name = name
            self.path = path
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decodeIfPresent(String.self, forKey: .name) ?? "parity"
            path = try container.decode(String.self, forKey: .path)
        }
    }

    public struct ArtifactPin: Codable, Equatable, Sendable {
        public var name: String
        public var path: String
        public var sha256: String

        public init(name: String, path: String, sha256: String) {
            self.name = name
            self.path = path
            self.sha256 = sha256
        }
    }

    public var schemaVersion: Int
    public var name: String
    public var baseline: Arm
    public var candidate: Arm
    public var metric: Metric
    public var parity: Parity?
    public var blocks: Int
    public var timeoutSeconds: Double
    public var minSpeedup: Double
    public var minPairedBlocks: Int
    public var requireTokenParity: Bool
    public var artifacts: [ArtifactPin]
    public var environment: [String: String]
    public var sourceSHA: String?

    public init(
        name: String,
        baseline: Arm,
        candidate: Arm,
        metric: Metric,
        parity: Parity? = nil,
        blocks: Int = 2,
        timeoutSeconds: Double = 300,
        minSpeedup: Double = 1,
        minPairedBlocks: Int = 2,
        requireTokenParity: Bool = true,
        artifacts: [ArtifactPin] = [],
        environment: [String: String] = [:],
        sourceSHA: String? = nil,
        schemaVersion: Int = BenchmarkHarnessPlan.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.name = name
        self.baseline = baseline
        self.candidate = candidate
        self.metric = metric
        self.parity = parity
        self.blocks = blocks
        self.timeoutSeconds = timeoutSeconds
        self.minSpeedup = minSpeedup
        self.minPairedBlocks = minPairedBlocks
        self.requireTokenParity = requireTokenParity
        self.artifacts = artifacts
        self.environment = environment
        self.sourceSHA = sourceSHA
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        name = try container.decode(String.self, forKey: .name)
        baseline = try container.decode(Arm.self, forKey: .baseline)
        candidate = try container.decode(Arm.self, forKey: .candidate)
        metric = try container.decode(Metric.self, forKey: .metric)
        parity = try container.decodeIfPresent(Parity.self, forKey: .parity)
        blocks = try container.decodeIfPresent(Int.self, forKey: .blocks) ?? 2
        timeoutSeconds = try container.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? 300
        minSpeedup = try container.decodeIfPresent(Double.self, forKey: .minSpeedup) ?? 1
        minPairedBlocks = try container.decodeIfPresent(Int.self, forKey: .minPairedBlocks) ?? 2
        requireTokenParity = try container.decodeIfPresent(Bool.self, forKey: .requireTokenParity) ?? true
        artifacts = try container.decodeIfPresent([ArtifactPin].self, forKey: .artifacts) ?? []
        environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        sourceSHA = try container.decodeIfPresent(String.self, forKey: .sourceSHA)
    }

    /// ABBA per block: baseline, candidate, candidate, baseline.
    public func executionOrder() -> [String] {
        guard (1...64).contains(blocks) else { return [] }
        var order: [String] = []
        order.reserveCapacity(blocks * 4)
        for _ in 0..<blocks {
            order.append(contentsOf: ["baseline", "candidate", "candidate", "baseline"])
        }
        return order
    }

    public var expectedRuns: Int { (1...64).contains(blocks) ? blocks * 4 : 0 }

    func recordedEnvironment(for arm: Arm) -> [String: String] {
        environment.merging(arm.environment ?? [:]) { _, value in value }
    }

    public func validationIssues() -> [String] {
        var issues: [String] = []
        if schemaVersion != Self.currentSchemaVersion {
            issues.append("schemaVersion must be \(Self.currentSchemaVersion), got \(schemaVersion)")
        }
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("name must not be empty")
        }
        Self.validateArm(baseline, label: "baseline", issues: &issues)
        Self.validateArm(candidate, label: "candidate", issues: &issues)
        for (label, arm) in [("baseline", baseline), ("candidate", candidate)]
        where arm.workload == .gemma4FullProjection {
            let key = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD"
            if recordedEnvironment(for: arm)[key] != "0" {
                issues.append("\(label) full projection requires explicit \(key)=0")
            }
        }
        if metric.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("metric.name must not be empty")
        }
        if BenchmarkHarnessJSONPath(metric.path) == nil {
            issues.append("metric.path is not a valid JSON path: \(metric.path)")
        }
        if let unit = metric.unit, unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("metric.unit must not be empty when present")
        }
        if let parity {
            if parity.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("parity.name must not be empty")
            }
            if BenchmarkHarnessJSONPath(parity.path) == nil {
                issues.append("parity.path is not a valid JSON path: \(parity.path)")
            }
        } else if requireTokenParity {
            issues.append("requireTokenParity is true but parity is not configured")
        }
        if !(1...64).contains(blocks) {
            issues.append("blocks must be between 1 and 64, got \(blocks)")
        }
        if !timeoutSeconds.isFinite || timeoutSeconds <= 0 || timeoutSeconds > 86400 {
            issues.append("timeoutSeconds must be finite and in (0, 86400]")
        }
        if !minSpeedup.isFinite || minSpeedup <= 0 {
            issues.append("minSpeedup must be finite and greater than 0")
        }
        if minPairedBlocks < 1 || minPairedBlocks > max(1, blocks) {
            issues.append("minPairedBlocks must be between 1 and blocks, got \(minPairedBlocks)")
        }
        var artifactNames = Set<String>()
        for artifact in artifacts {
            if artifact.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("artifact name must not be empty")
            } else if !artifactNames.insert(artifact.name).inserted {
                issues.append("duplicate artifact pin name: \(artifact.name)")
            }
            if !artifact.path.hasPrefix("/") || artifact.path.contains("\0") {
                issues.append("artifact \(artifact.name) path must be absolute")
            }
            if !Self.isLowercaseHex(artifact.sha256, count: 64) {
                issues.append("artifact \(artifact.name) sha256 must be 64 lowercase hex characters")
            }
        }
        for (key, value) in environment.sorted(by: { $0.key < $1.key }) {
            if !Self.isValidEnvironmentKey(key) {
                issues.append("environment key is invalid: \(key)")
            }
            if value.contains("\0") {
                issues.append("environment value for \(key) contains NUL")
            }
        }
        if let sourceSHA, !Self.isLowercaseHex(sourceSHA, count: 40), !Self.isLowercaseHex(sourceSHA, count: 64) {
            issues.append("sourceSHA must be 40 or 64 lowercase hex characters")
        }
        return issues
    }

    public func sha256Hex() throws -> String {
        BenchmarkHarnessDigest.sha256Hex(try BenchmarkHarnessJSON.canonicalData(self))
    }

    public func inspection() throws -> BenchmarkHarnessPlanOutline {
        let issues = validationIssues()
        guard issues.isEmpty else { throw BenchmarkHarnessError.invalidPlan(issues) }
        return BenchmarkHarnessPlanOutline(
            planSHA256: try sha256Hex(),
            executionOrder: executionOrder(),
            expectedRuns: expectedRuns,
            plan: self
        )
    }

    private static func validateArm(_ arm: Arm, label: String, issues: inout [String]) {
        if (arm.workload ?? .generic) != .generic && arm.expectedExecutableSHA256 == nil {
            issues.append("\(label) Gemma qualification requires expectedExecutableSHA256")
        }
        if !arm.executable.hasPrefix("/") || arm.executable.contains("\0") {
            issues.append("\(label).executable must be an absolute path")
        }
        for argument in arm.arguments where argument.contains("\0") {
            issues.append("\(label).arguments must not contain NUL")
        }
        if let expected = arm.expectedExecutableSHA256, !isLowercaseHex(expected, count: 64) {
            issues.append("\(label).expectedExecutableSHA256 must be 64 lowercase hex characters")
        }
        for (key, value) in (arm.environment ?? [:]).sorted(by: { $0.key < $1.key }) {
            if !isValidEnvironmentKey(key) {
                issues.append("\(label).environment key is invalid: \(key)")
            }
            if value.contains("\0") {
                issues.append("\(label).environment value for \(key) contains NUL")
            }
        }
    }

    private static func isValidEnvironmentKey(_ key: String) -> Bool {
        let scalars = Array(key.unicodeScalars)
        guard let first = scalars.first else { return false }
        func alpha(_ scalar: Unicode.Scalar) -> Bool {
            (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || scalar.value == 95
        }
        guard alpha(first) else { return false }
        return scalars.dropFirst().allSatisfy { alpha($0) || ($0.value >= 48 && $0.value <= 57) }
    }

    private static func isLowercaseHex(_ value: String, count: Int) -> Bool {
        guard value.count == count else { return false }
        return value.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
        }
    }
}

public struct BenchmarkHarnessPlanOutline: Codable, Equatable, Sendable {
    public let planSHA256: String
    public let executionOrder: [String]
    public let expectedRuns: Int
    public let plan: BenchmarkHarnessPlan
}
