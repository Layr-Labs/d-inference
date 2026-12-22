import Foundation
import MLX

/// A provider runtime capability carried on the registration wire and consumed
/// by catalog eligibility checks. The open value type preserves unknown future
/// capabilities so older providers fail closed for models that require them.
public struct ProviderRuntimeCapability: RawRepresentable, Codable, Hashable, Sendable, Comparable, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.init(rawValue: value)
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public static let modelRevisions = Self(rawValue: "model_revisions_v1")
    public static let appleM5 = Self(rawValue: "apple_m5")
    public static let mlxNAX = Self(rawValue: "mlx_nax")
    /// This build serves GLM-5.3-Flash and the Mac passes
    /// `GLM5NextHardwareRequirement` (M5 Max/Ultra, at least 256 GiB).
    public static let glm5Next = Self(rawValue: "glm5_next_v1")
    /// This build honours the sealed `cache_policy` (`RequestCachePolicy`):
    /// a `memory_only` request never uses the SSD tier. Every build carries it,
    /// in the registration and in the signed attestation alike.
    public static let cachePolicy = Self(rawValue: "cache_policy_v1")
    /// This build serves Muse Glimmer 30B on the network and the Mac passes
    /// `MuseGlimmerHardwareRequirement` (Apple M5 Ultra with at least 96 GiB).
    public static let museGlimmer = Self(rawValue: "muse_glimmer_v1")
    public static let r2Chunks = Self(rawValue: "r2_chunked_downloads")
}

/// Pure, dependency-injected capability detection. Production supplies the
/// already-structured HardwareDetector result plus the live MLX diagnostic and
/// bound metallib hash; tests supply values without touching MLX or the
/// filesystem.
public enum ProviderRuntimeCapabilityDetector {
    public static func detect(
        chipFamily: ChipFamily,
        naxAvailable: @Sendable () -> Bool,
        liveMetallibHash: @Sendable () -> String?
    ) -> Set<ProviderRuntimeCapability> {
        var capabilities: Set<ProviderRuntimeCapability> = ModelDownloader.chunkDownloadsEnabled ? [.r2Chunks] : []
        if chipFamily == .m5 {
            capabilities.insert(.appleM5)
        }
        // Resolve the bound hash first. A missing/failed binding must not run a
        // diagnostic that may initialize MLX against unapproved bytes.
        if let hash = liveMetallibHash(), !hash.isEmpty, naxAvailable() {
            capabilities.insert(.mlxNAX)
        }
        return capabilities
    }

    /// Bind `metallibURL` before the first live GPU diagnostic. Passing nil
    /// selects the production loader-visible colocated metallib.
    public static func detectLive(
        hardware: HardwareInfo,
        metallibURL: URL? = nil
    ) -> Set<ProviderRuntimeCapability> {
        detectLive(
            hardware: hardware,
            metallibURL: metallibURL,
            bindMetallib: { bindRuntimeMetallibForMLX(from: $0) },
            naxAvailable: { GPU.gemma4ExpertQMMDiagnostics().naxAvailable }
        )
    }

    static func detectLive(
        hardware: HardwareInfo,
        metallibURL: URL?,
        bindMetallib: @Sendable (URL?) -> String?,
        naxAvailable: @Sendable () -> Bool
    ) -> Set<ProviderRuntimeCapability> {
        let loadedMetallibHash = bindMetallib(metallibURL)
        return detectPrepared(
            hardware: hardware,
            boundMetallibHash: loadedMetallibHash,
            naxAvailable: naxAvailable
        )
    }

    /// Diagnose a runtime whose metallib was already bound at an earlier
    /// startup boundary. Call once and retain the immutable returned set for
    /// every local gate and registration message.
    public static func detectPrepared(
        hardware: HardwareInfo,
        boundMetallibHash: String?
    ) -> Set<ProviderRuntimeCapability> {
        detectPrepared(
            hardware: hardware,
            boundMetallibHash: boundMetallibHash,
            naxAvailable: { GPU.gemma4ExpertQMMDiagnostics().naxAvailable }
        )
    }

    static func detectPrepared(
        hardware: HardwareInfo,
        boundMetallibHash: String?,
        naxAvailable: @Sendable () -> Bool,
        metalDeviceName: () -> String? = MuseGlimmerHardwareRequirement.liveMetalDeviceName
    ) -> Set<ProviderRuntimeCapability> {
        detect(
            chipFamily: hardware.chipFamily,
            naxAvailable: naxAvailable,
            liveMetallibHash: { boundMetallibHash }
        ).union([.modelRevisions, .cachePolicy])
            .union(GLM5NextHardwareRequirement.refusal(hardware: hardware) == nil ? [.glm5Next] : [])
            .union(MuseGlimmerModelPolicy.enabled && MuseGlimmerHardwareRequirement.refusal(hardware: hardware, metalDeviceName: metalDeviceName) == nil
                ? [.museGlimmer] : [])
    }
}

public struct ModelRuntimeEligibility: Sendable, Equatable {
    public let modelID: String
    public let required: Set<ProviderRuntimeCapability>
    public let available: Set<ProviderRuntimeCapability>

    public var missing: Set<ProviderRuntimeCapability> {
        required.subtracting(available)
    }

    public var isEligible: Bool { missing.isEmpty }
}

public struct ModelRuntimeIneligibleError: Error, LocalizedError, Sendable, Equatable {
    public static let permanentFailureMarker =
        "permanently ineligible on this provider"

    public let eligibility: ModelRuntimeEligibility
    public let localRefusalReason: String?

    public init(eligibility: ModelRuntimeEligibility, localRefusalReason: String? = nil) {
        self.eligibility = eligibility
        self.localRefusalReason = localRefusalReason
    }

    public var errorDescription: String? {
        if let localRefusalReason {
            return "Model '\(eligibility.modelID)' is \(Self.permanentFailureMarker): \(localRefusalReason)"
        }
        let missing = eligibility.missing.sorted().map(\.rawValue).joined(separator: ", ")
        let reason = eligibility.missing.contains(.museGlimmer)
            ? " (it requires an \(MuseGlimmerHardwareRequirement.metalDeviceName) with at least \(MuseGlimmerHardwareRequirement.minimumMemoryGiB) GB unified memory)" : ""
        return "Model '\(eligibility.modelID)' is \(Self.permanentFailureMarker): missing runtime capabilities [\(missing)]"
            + reason
    }
}

/// Shared defense-in-depth evaluator. Catalog requirements are unioned with an
/// embedded exact-ID rule so an old/missing catalog or offline path cannot make
/// the concrete Qwen build eligible. Matching is deliberately case-sensitive.
public enum ModelRuntimeRequirements {
    public static let qwen38ConcreteModelID = "EigenLabs/Qwen3.8-27B-4bit"
    /// Every concrete Qwen3.8-27B build carrying the same target bytes. The
    /// embedded-MTP publication is the pinned target plus its inline head, so
    /// it inherits the target's hardware invariant verbatim — a new build id
    /// must never dodge the gate by renaming.
    public static let qwen38ConcreteModelIDs: Set<String> = [
        qwen38ConcreteModelID,
        "EigenLabs/Qwen3.8-27B-4bit-mtp",
    ]
    public static let qwen38RequiredCapabilities: Set<ProviderRuntimeCapability> = [
        .appleM5, .mlxNAX,
    ]
    /// The coordinator catalog build and the local qualification download.
    public static let glm5NextModelIDs: Set<String> = [
        GLM5NextCoordinatorServing.catalogModelID, GLM5NextLocalQualification.modelID,
    ]
    public static let glm5NextRequiredCapabilities: Set<ProviderRuntimeCapability> = [
        .appleM5, .mlxNAX, .glm5Next,
    ]
    /// Muse Glimmer's catalog identity and local Hugging Face downloads: the
    /// engine runs no other (`MuseGlimmerModelPolicy.matches`).
    public static let museGlimmerModelIDs: Set<String> = MuseGlimmerModelPolicy.allModelIDs
    /// Network serving of Muse Glimmer requires Apple M5 + NAX + M5 Ultra >=96 GiB
    /// (`muse_glimmer_v1`). Local-only execution uses the separate non-wire
    /// `MuseGlimmerLocalHardwareRequirement` check (`isLocalEligible`).
    public static let museGlimmerRequiredCapabilities: Set<ProviderRuntimeCapability> = [
        .appleM5, .mlxNAX, .museGlimmer,
    ]

    public static func requiredCapabilities(
        for modelID: String,
        modelType: String? = nil,
        catalogRequirements: [ProviderRuntimeCapability]? = nil
    ) -> Set<ProviderRuntimeCapability> {
        var required = Set(catalogRequirements ?? [])
        if qwen38ConcreteModelIDs.contains(modelID) {
            required.formUnion(qwen38RequiredCapabilities)
        }
        if glm5NextModelIDs.contains(modelID) {
            required.formUnion(glm5NextRequiredCapabilities)
        }
        if museGlimmerModelIDs.contains(modelID) || MuseGlimmerModelPolicy.isModelType(modelType) {
            required.formUnion(museGlimmerRequiredCapabilities)
        }
        return required
    }

    public static func evaluate(
        modelID: String,
        modelType: String? = nil,
        catalogRequirements: [ProviderRuntimeCapability]? = nil,
        available: Set<ProviderRuntimeCapability>
    ) -> ModelRuntimeEligibility {
        ModelRuntimeEligibility(
            modelID: modelID,
            required: requiredCapabilities(
                for: modelID, modelType: modelType, catalogRequirements: catalogRequirements),
            available: available)
    }

    public static func isEligible(
        modelID: String,
        modelType: String? = nil,
        catalogRequirements: [ProviderRuntimeCapability]? = nil,
        available: Set<ProviderRuntimeCapability>
    ) -> Bool {
        !FlashNextLoadRefusal.blocks(modelID, type: modelType) && evaluate(
            modelID: modelID,
            modelType: modelType,
            catalogRequirements: catalogRequirements,
            available: available).isEligible
    }

    public static func isLocalOnly(
        modelID: String,
        modelType: String? = nil,
        catalogEntry: CatalogModel? = nil,
        localOnlyModelIDs: Set<String> = []
    ) -> Bool {
        _ = modelType
        return catalogEntry?.isLocalOnly == true
            || localOnlyModelIDs.contains(modelID)
    }

    /// Separate local-only eligibility check (`--local` / Desktop Studio /
    /// local-only downloads). For Muse Glimmer, applies the non-wire
    /// `MuseGlimmerLocalHardwareRequirement` (Apple Silicon >=48 GiB) instead
    /// of the network `muse_glimmer_v1` M5 Ultra attestation gate, while still
    /// honoring any explicit catalog `requiredProviderCapabilities` so unknown
    /// future capabilities fail closed.
    public static func localEligibilityRefusal(
        modelID: String,
        modelType: String? = nil,
        catalogRequirements: [ProviderRuntimeCapability]? = nil,
        hardware: HardwareInfo? = nil,
        available: Set<ProviderRuntimeCapability>? = nil
    ) -> String? {
        if FlashNextLoadRefusal.blocks(modelID, type: modelType) { return FlashNextLoadRefusal.message }
        if museGlimmerModelIDs.contains(modelID) || MuseGlimmerModelPolicy.isModelType(modelType) {
            guard MuseGlimmerModelPolicy.enabled else { return "Muse Glimmer is disabled" }
            // DARKBLOOM_LOCAL_CATALOG=0 restores network requirements locally.
            // Keep local-only exclusions active on all network routes during rollback.
            if ProcessInfo.processInfo.environment["DARKBLOOM_LOCAL_CATALOG"] == "0",
               available?.contains(.museGlimmer) != true {
                return "Local Muse eligibility disabled"
            }
            // Network-only Muse attestation capabilities (`apple_m5`, `mlx_nax`,
            // `muse_glimmer_v1`) do not gate local serving; local Muse eligibility
            // is governed by `MuseGlimmerLocalHardwareRequirement` (>=48 GiB Apple
            // Silicon) plus any non-Muse catalog requirements when live daemon
            // capabilities are known.
            let catalogRequired = Set(catalogRequirements ?? [])
                .subtracting(museGlimmerRequiredCapabilities)
            if available == nil && !catalogRequired.isEmpty { return "Catalog capabilities unavailable" }
            if let available {
                let missingCatalog = catalogRequired.subtracting(available)
                if !missingCatalog.isEmpty {
                    let eligibility = ModelRuntimeEligibility(
                        modelID: modelID, required: catalogRequired, available: available)
                    return ModelRuntimeIneligibleError(eligibility: eligibility).localizedDescription
                }
            }
            if let hardware {
                return MuseGlimmerLocalHardwareRequirement.refusal(hardware: hardware)
            }
            if available?.contains(.museGlimmer) == true {
                return nil
            }
            return "Muse Glimmer 30B requires an Apple Silicon Mac with at least \(MuseGlimmerLocalHardwareRequirement.minimumMemoryGiB) GB unified memory"
        }
        guard let available else {
            return nil
        }
        let eligibility = evaluate(
            modelID: modelID,
            modelType: modelType,
            catalogRequirements: catalogRequirements,
            available: available)
        return eligibility.isEligible
            ? nil
            : ModelRuntimeIneligibleError(eligibility: eligibility).localizedDescription
    }

    public static func isLocalEligible(
        modelID: String,
        modelType: String? = nil,
        catalogRequirements: [ProviderRuntimeCapability]? = nil,
        hardware: HardwareInfo? = nil,
        available: Set<ProviderRuntimeCapability>? = nil
    ) -> Bool {
        localEligibilityRefusal(
            modelID: modelID,
            modelType: modelType,
            catalogRequirements: catalogRequirements,
            hardware: hardware,
            available: available) == nil
    }

    public static func requireLocalEligible(
        modelID: String,
        modelType: String? = nil,
        catalogRequirements: [ProviderRuntimeCapability]? = nil,
        hardware: HardwareInfo? = nil,
        available: Set<ProviderRuntimeCapability>
    ) throws {
        try FlashNextLoadRefusal.check(modelID, type: modelType)
        if museGlimmerModelIDs.contains(modelID) || MuseGlimmerModelPolicy.isModelType(modelType) {
            let catalogRequired = Set(catalogRequirements ?? [])
                .subtracting(museGlimmerRequiredCapabilities)
            let missingCatalog = catalogRequired.subtracting(available)
            if !missingCatalog.isEmpty {
                let eligibility = ModelRuntimeEligibility(
                    modelID: modelID, required: catalogRequired, available: available)
                throw ModelRuntimeIneligibleError(eligibility: eligibility)
            }
            if let refusal = localEligibilityRefusal(
                modelID: modelID,
                modelType: modelType,
                catalogRequirements: catalogRequirements,
                hardware: hardware,
                available: available)
            {
                let eligibility = ModelRuntimeEligibility(
                    modelID: modelID, required: [.museGlimmer], available: available)
                throw ModelRuntimeIneligibleError(
                    eligibility: eligibility, localRefusalReason: refusal)
            }
            return
        }
        let eligibility = evaluate(
            modelID: modelID,
            modelType: modelType,
            catalogRequirements: catalogRequirements,
            available: available)
        if !eligibility.isEligible {
            throw ModelRuntimeIneligibleError(eligibility: eligibility)
        }
    }

    public static func isNetworkEligible(
        modelID: String,
        modelType: String? = nil,
        catalogEntry: CatalogModel? = nil,
        catalogRequirements: [ProviderRuntimeCapability]? = nil,
        localOnlyModelIDs: Set<String> = [],
        available: Set<ProviderRuntimeCapability>
    ) -> Bool {
        guard !isLocalOnly(
            modelID: modelID,
            modelType: modelType,
            catalogEntry: catalogEntry,
            localOnlyModelIDs: localOnlyModelIDs)
        else {
            return false
        }
        return isEligible(
            modelID: modelID,
            modelType: modelType,
            catalogRequirements: catalogRequirements ?? catalogEntry?.requiredProviderCapabilities,
            available: available)
    }

    public static func requireEligible(
        modelID: String,
        modelType: String? = nil,
        catalogRequirements: [ProviderRuntimeCapability]? = nil,
        available: Set<ProviderRuntimeCapability>
    ) throws {
        try FlashNextLoadRefusal.check(modelID, type: modelType)
        let eligibility = evaluate(
            modelID: modelID,
            modelType: modelType,
            catalogRequirements: catalogRequirements,
            available: available)
        guard eligibility.isEligible else {
            throw ModelRuntimeIneligibleError(eligibility: eligibility)
        }
    }
}
