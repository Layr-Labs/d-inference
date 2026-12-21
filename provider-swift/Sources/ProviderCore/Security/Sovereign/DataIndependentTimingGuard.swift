import CSovereignHardware
import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum DataIndependentTimingError: Error, Sendable, Equatable {
    case unsupportedHardware
    case activationReadbackFailed
}

public enum DataIndependentTimingGuard {
    public static var isHardwareSupported: Bool { sovereign_dit_supported() }
    public static var isActive: Bool { sovereign_dit_read() == 1 }

    /// DIT belongs to the calling thread. The closure runs synchronously so it
    /// cannot suspend while DIT is set or restore it on a different thread.
    public static func withDataIndependentTiming<T>(_ body: () throws -> T) rethrows -> T {
        let previous = sovereign_dit_enter()
        defer { sovereign_dit_leave(previous) }
        return try body()
    }

    public static func withEnforcedDataIndependentTiming<T>(_ body: () throws -> T) throws -> T {
        guard isHardwareSupported else { throw DataIndependentTimingError.unsupportedHardware }
        var previous: UInt64 = 0
        let active = sovereign_dit_enter_verified(&previous)
        defer { sovereign_dit_leave(previous) }
        guard active else { throw DataIndependentTimingError.activationReadbackFailed }
        return try body()
    }
}

public func withDataIndependentTiming<T>(_ body: () throws -> T) rethrows -> T {
    try DataIndependentTimingGuard.withDataIndependentTiming(body)
}

public enum AppleSiliconGeneration: Int, Sendable, Equatable, Comparable {
    case unknown, m1, m2, m3, m4, m5, m6

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var wireName: String { self == .unknown ? "unknown" : "M\(rawValue)" }
    public var meetsConfidentialFloor: Bool { self >= .m3 }
}

public struct SiliconGenerationAssessment: Sendable, Equatable {
    public let hardwareModel: String
    public let cpuBrandString: String
    public let generation: AppleSiliconGeneration
    public let featDITSupported: Bool
    public let refusalReason: String?

    public var isConfidentialEligible: Bool { refusalReason == nil }
}

public enum AppleSiliconFloorEvaluator {
    public static func generationFromBrandString(_ brandString: String) -> AppleSiliconGeneration {
        let words = brandString.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.contains(where: { $0.contains("virtual") }),
              words.first == "apple", words.count >= 2, words[1].first == "m",
              let number = Int(words[1].dropFirst()) else { return .unknown }
        return AppleSiliconGeneration(rawValue: number) ?? .unknown
    }

    public static func generationFromHardwareModel(_ hardwareModel: String) -> AppleSiliconGeneration {
        let model = hardwareModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = model.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2, let minor = Int(parts[1]), minor > 0 else { return .unknown }
        switch parts[0] {
        case "MacBookAir10", "MacBookPro17", "MacBookPro18", "Macmini9", "iMac21": return .m1
        default: break
        }
        guard parts[0].hasPrefix("Mac"), let major = Int(parts[0].dropFirst(3)), major >= 13 else {
            return .unknown
        }
        return AppleSiliconGeneration(rawValue: min(major - 12, 6)) ?? .unknown
    }

    public static func evaluate(
        hardwareModel: String, cpuBrandString: String, featDITSupported: Bool
    ) -> SiliconGenerationAssessment {
        let model = generationFromHardwareModel(hardwareModel)
        let brand = generationFromBrandString(cpuBrandString)
        let generation = min(model, brand)
        let refusal: String?
        if !generation.meetsConfidentialFloor {
            refusal = "Confidential serving requires Apple M3 or newer."
        } else if !featDITSupported {
            refusal = "Confidential serving requires ARM FEAT_DIT."
        } else {
            refusal = nil
        }
        return SiliconGenerationAssessment(
            hardwareModel: hardwareModel, cpuBrandString: cpuBrandString, generation: generation,
            featDITSupported: featDITSupported, refusalReason: refusal)
    }

    public static func detectLive() -> SiliconGenerationAssessment {
        evaluate(
            hardwareModel: sysctlString("hw.model") ?? "",
            cpuBrandString: sysctlString("machdep.cpu.brand_string") ?? "",
            featDITSupported: DataIndependentTimingGuard.isHardwareSupported)
    }

    public static func localOSBuild() -> String? { sysctlString("kern.osversion") }

    private static func sysctlString(_ key: String) -> String? {
        #if canImport(Darwin)
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(key, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        #else
        return nil
        #endif
    }
}
