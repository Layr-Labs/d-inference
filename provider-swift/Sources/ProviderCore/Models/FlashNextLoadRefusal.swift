import Foundation
import MLXLLM
import ProviderCoreFoundation

/// Release builds offer Flash-Next only where its switch (`environmentKey`) is
/// on, on an Ultra with room for the entire resident table. Selection can check
/// the host by ID; a scanned row must fit the load budget.
public struct FlashNextLoadRefusal: LocalizedError, Equatable {
    public static let code = "model_load_refused_unsupported"
    public static var message: String {
        offered
            ? "Flash-Next requires an Ultra with at least 192 GB and a memory-resident quote that fits. SSD offload is disabled."
            : "Flash-Next is unavailable in this version. Select another model."
    }
    public var errorDescription: String? { "\(Self.code): \(Self.message)" }

    /// Exactly `1` offers Flash-Next and `0` refuses it; anything else follows
    /// `offeredByDefault`. No value lifts the hardware, memory or SSD limits.
    public static let environmentKey = "DARKBLOOM_FLASH_NEXT"
    static let offeredByDefault = false

    static func offers(_ raw: String?) -> Bool { raw == "1" || (raw != "0" && offeredByDefault) }

    private static let offeredInProcess = offers(ProcessInfo.processInfo.environment[environmentKey])

    static var offered: Bool {
        #if DEBUG
        if simulateRelease { return simulatedUltra.offered }
        #endif
        return offeredInProcess
    }

    struct SimulatedUltra: Sendable {
        var memoryGb: UInt64 = 128
        var offered = offeredByDefault
    }

    // Tests may tighten the debug build. Neither can relax a release build.
    @TaskLocal static var simulateRelease = false
    @TaskLocal static var simulatedUltra = SimulatedUltra()

    static func supportsHost(tier: ChipTier?, memoryGb: UInt64) -> Bool {
        tier == .ultra && memoryGb >= 192
    }

    private static var host: (tier: ChipTier?, memoryGb: UInt64) {
        #if DEBUG
        if simulateRelease { return (.ultra, simulatedUltra.memoryGb) }
        #endif
        return (EngineV2Factory.servingChipIdentity?.tier, Qwen4NetworkPolicy.processMemoryGb)
    }

    public static var enforced: Bool { ServiceLaunchCheck.enforcedInThisBuild || simulateRelease }

    public static func blocks(_ id: String?, type: String? = nil) -> Bool {
        enforced && Qwen4NetworkPolicy.isFlashNext(modelID: id, modelType: type)
            && !(offered && supportsHost(tier: host.tier, memoryGb: host.memoryGb))
    }

    public static func blocks(_ model: ModelInfo) -> Bool {
        blocks(model.id, type: model.modelType) || (enforced && Qwen4NetworkPolicy.flashNextWithheldReason(
            model, pinsMemoryResidency: true, memoryGb: Double(host.memoryGb)) != nil)
    }

    public static func check(_ id: String?, type: String? = nil) throws {
        if blocks(id, type: type) { throw Self() }
    }

    /// Same padded quote as discovery with zero SSD bytes. Read sizes only;
    /// the watchdog has no serving environment and must not use an SSD quote.
    private static func fits(_ id: String, directory: URL) -> Bool {
        let bytes = ModelScanner.collectWeightFiles(in: directory).sizeBytes
        return AutopilotBuildEligibility.fitsLoadBudget(
            sizeGb: Double(bytes) / 1_073_741_824 * ModelScanner.memoryOverheadFactor,
            memoryGb: Double(host.memoryGb), modelIDs: [id])
    }

    static func checkLoad(_ id: String?, type: String, directory: URL) throws {
        guard enforced, Qwen4NetworkPolicy.isFlashNext(modelID: id, modelType: type) else { return }
        try check(id, type: type)
        guard Qwen4ExpPLEResidency.resolvedMode(forModelType: type) == .memory,
              fits(id ?? Qwen4ModelIdentity.registryModelID, directory: directory) else { throw Self() }
    }

    /// Resolve snapshots without changing the watchdog's global cache or residency.
    /// The caller applies foreground eligibility in the replacement's serving mode.
    public static func onlyRefused(_ selected: [String], config: ProviderConfig, path: URL,
                                   canServe: ([ModelInfo]) -> Bool) -> Bool {
        guard enforced else { return false }
        let directory = try? ConfigManager.modelCacheDirectory(in: config, relativeTo: path)
        let environment = ProcessInfo.processInfo.environment
        var ids = selected
        if ids.isEmpty {
            let root = ModelScanner.resolveCache(configuredDirectory: directory).url
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return false }
            ids = names.filter { $0.hasPrefix("models--") }.map {
                String($0.dropFirst("models--".count)).replacingOccurrences(of: "--", with: "/")
            }
            if Qwen4LocalModelPath.isConfigured(environment: environment) { ids.append(ModelMediaPolicy.ownedQwen4ModelID) }
        }
        // A missing selected Flash-Next ID still needs protection. A missing
        // sibling cannot stand in for a replacement, regardless of list order.
        var includesFlash = false
        var candidates: [(String, URL)] = []
        for id in ids {
            let snapshot = ModelScanner.resolveLocalPath(modelID: id, environment: environment,
                configuredDirectory: directory)
            let type = snapshot.flatMap { ModelScanner.declaredModelType(at: $0) }
            let flash = Qwen4NetworkPolicy.isFlashNext(modelID: id, modelType: type)
            guard let snapshot, let type, ModelScanner.isMLXModel(snapshotDir: snapshot, modelName: id) else {
                if flash && !selected.isEmpty { includesFlash = true }
                continue
            }
            if flash {
                includesFlash = true
                guard !blocks(id, type: type), Qwen4NetworkPolicy.isFlashNext(modelID: nil, modelType: type) else { continue }
            }
            candidates.append((id, snapshot))
        }
        guard includesFlash else { return false }
        let models = Qwen4ExpPLEResidency.$requestedMode.withValue(.memory) {
            candidates.compactMap { ModelScanner.parseModelInfo(snapshotDir: $0.1, modelName: $0.0) }
        }
        return models.isEmpty || !canServe(models)
    }

    /// Direct benchmark loaders bypass the serving factory. Check the actual
    /// declaration too, since a local directory can have an unrelated name.
    public static func checkBenchmark(_ id: String, directory: URL) throws {
        guard enforced else { return }
        try check(id)
        guard let type = ModelScanner.declaredModelType(at: directory) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try checkLoad(id, type: type, directory: directory)
    }
}
