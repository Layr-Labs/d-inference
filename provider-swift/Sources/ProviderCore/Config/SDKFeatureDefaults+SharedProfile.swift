// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import ProviderCoreFoundation

/// The Qwen4-35B-A3B shipping profile in a process that serves other models
/// too (several models, `--all`, Autopilot). Each setting reaches the A3B
/// alone, so every other model runs as it does without the profile:
///
/// - `.process`: read on Qwen4 model paths only, once per process. Set at start
///   and hidden from other families' slots (`slotEnvironment`), whose cache
///   identity would otherwise change with a setting they never read.
/// - `.slot`: read by the provider for every slot. Given to the A3B's slot.
/// - `.engine`: read by the SDK for every MTP engine. Set on the A3B's
///   (`applySharedProfile`).
/// - `.aloneOnly`: reaches every model in the process, or does nothing for the
///   A3B under this profile. Set only where the A3B is served alone.
extension SDKFeatureDefaults.ServedModels {
    /// Whether the A3B is among the models, or may join them.
    var mayServeA3B: Bool { isOpen || named.contains { SDKFeatureDefaults.isA3B($0) } }
}

extension SDKFeatureDefaults {
    enum ShippingScope: Sendable { case process, slot, engine, aloneOnly }

    static let slotShippingKeys: Set<String> = [
        EngineV2Factory.maxPartialPrefillsKey, EngineV2Factory.stepTokenBudgetKey,
        EngineV2Factory.qwen4A3BStripeKey, EngineV2Factory.qwen4DecodeStepsKey,
        "DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL",
    ]

    static let plainAccountingKey = "DARKBLOOM_CBV2_MTP_ACCOUNTING"
    static let deferredCommitKey = "DARKBLOOM_MTP_DEFER_RECURRENT_COMMIT"
    static let engineShippingKeys: Set<String> = [plainAccountingKey, deferredCommitKey]

    /// The settings a shared process leaves at their defaults: MLX's float32
    /// products and the wired limit reach every model; the cold-cost refresh is
    /// read only by the adaptive depth policy, which the profile's fixed depth
    /// replaces; the fixed-depth gate's `0` is its unset value; the four for
    /// prompts over 2,048 tokens gain nothing with the shared 4,096-token chunk.
    static let aloneOnlyShippingKeys: Set<String> = [
        "MLX_ENABLE_TF32", "DARKBLOOM_QWEN4_WIRED_LIMIT", "DARKBLOOM_CBV2_MTP_COLD_REFRESH",
        "DARKBLOOM_CBV2_MTP_FIXED_DEPTH_GATE",
        "DARKBLOOM_QWEN4_PREFILL_SHORT_RANGE_AHEAD", "DARKBLOOM_QWEN4_PROMPT_PAIR",
        "DARKBLOOM_QWEN4_PROMPT_PAIR_BESIDE", "DARKBLOOM_QWEN4_PROMPT_PAIR_IMAGES",
    ]

    /// How many tokens of one prompt the A3B reads between the steps its
    /// writing requests get to themselves, in a shared process on an M5 Ultra
    /// (`CBv2SchedulerConfig.decodeHoldSpanTokens`): `4096`, the default, or
    /// `2048`, after every prompt chunk. Read from the process and carried to
    /// the A3B's slot only (`slotEnvironment`), so setting it changes no other
    /// model.
    public static let sharedHoldSpanKey = "DARKBLOOM_QWEN4_SHARED_HOLD_SPAN"
    static let sharedHoldSpanValues: Set<String> = ["2048", "4096"]
    static let sharedHoldSpanDefault = "4096"

    /// The A3B's step budget in a shared process, in tokens, and with it its
    /// prompt chunk (`sharedStepChunks`). `4096`, the default, reads one
    /// 4,096-token chunk and nothing beside it, as in 0.11.0: a prompt of up to
    /// 4,096 tokens is read in one step, so a busy second model gets no step in
    /// between, and the short rest of a longer one never waits for another
    /// prompt's chunk. `4160` reads the same chunk and leaves 64 tokens for the
    /// requests already writing, `2112` does so with a 2,048-token chunk; `6208`, the profile's own value for the
    /// model served alone, holds three of those. Read once, at start, and hidden
    /// from every slot (`slotEnvironment`), so setting it changes no other model.
    public static let sharedStepTokensKey = "DARKBLOOM_QWEN4_SHARED_STEP_TOKENS"
    static let sharedStepChunks = ["2112": "2048", "4096": "4096", "4160": "4096", "6208": "2048"]
    static var sharedStepTokensValues: Set<String> { Set(sharedStepChunks.keys) }
    static let sharedStepTokensDefault = "4096"

    /// The values a shared process takes instead of the profile's: its step
    /// budget and prompt chunk, and one decode-only step per hold span (`sharedHoldSpanKey`)
    /// where the A3B served alone has two per chunk.
    static func sharedShippingValues(environment: [String: String]) -> [String: String] {
        let asked = environment[sharedStepTokensKey] ?? ""
        let budget = sharedStepTokensValues.contains(asked) ? asked : sharedStepTokensDefault
        return [EngineV2Factory.stepTokenBudgetKey: budget,
                EngineV2Factory.qwen4A3BStripeKey: sharedStepChunks[budget] ?? "2048",
                EngineV2Factory.qwen4DecodeStepsKey: "1"]
    }

    /// Where a profile setting is applied in a shared process. A key that is
    /// neither listed nor named for Qwen4 stays out of shared processes.
    static func shippingScope(_ key: String) -> ShippingScope {
        if slotShippingKeys.contains(key) { return .slot }
        if engineShippingKeys.contains(key) { return .engine }
        if aloneOnlyShippingKeys.contains(key) { return .aloneOnly }
        let qwen4Only = key.hasPrefix("DARKBLOOM_QWEN4_") || key.hasPrefix("MLXFAST_QWEN4_")
            || key == "DARKBLOOM_CBV2_SHARED_INDEX_RAMP"
            || key == "DARKBLOOM_CBV2_TOPK_ROWS" || key == "DARKBLOOM_CBV2_FILTERED_DRAW"
        return qwen4Only ? .process : .aloneOnly
    }

    /// Qwen4 builds other than the A3B whose answers are proven under the
    /// profile's `.process` settings, which they share. Where one that is not
    /// listed could load, no start takes the shared form: a shared process
    /// refuses no model, so nothing is displaced for one it would refuse.
    /// Flash-Next loads only where its own switch is on (`FlashNextLoadRefusal`),
    /// so its entry changes nothing while this release refuses it.
    static let shippingProfileCompanions: Set<Qwen4ModelIdentity.Build> = [.flashNext]

    /// Whether this process could load a Flash-Next that is not a proven companion.
    static var unprovenFlashNextLoads: Bool {
        !shippingProfileCompanions.contains(.flashNext)
            && !FlashNextLoadRefusal.blocks(Qwen4ModelIdentity.registryModelID)
    }

    /// Whether a model is the A3B: its ID, and its type where that is known.
    static func isA3B(_ modelID: String, modelType: String? = nil) -> Bool {
        let build = Qwen4ModelIdentity.Build.qwen4MoE35BA3B
        return Qwen4ModelIdentity.build(for: modelID) == build
            && (modelType == nil || modelType == build.modelType || modelType == build.modelType + "_text")
    }

    /// The shared form of `settings`, for a start that may serve the A3B beside
    /// other models.
    static func sharedShippingProfile(
        serving served: ServedModels, gpuName: String, settings: [String: String],
        environment: [String: String]
    ) -> ShippingProfile {
        ShippingProfile(
            name: "Qwen4-35B-A3B\(served.only == nil ? " beside other models" : ""), \(gpuName)",
            model: served.named.first { isA3B($0) } ?? Qwen4ModelIdentity.qwen4MoERegistryModelID,
            settings: settings.filter { shippingScope($0.key) == .process },
            slotSettings: settings.filter { [.slot, .engine].contains(shippingScope($0.key)) }
                .merging(sharedShippingValues(environment: environment).filter { settings[$0.key] != nil }) { $1 },
            isShared: true)
    }

    /// Whether a start's local models include a Qwen4 checkpoint under another
    /// name, which the profile was never measured with: `named`, or every model
    /// in the cache when it is empty. True also when that cannot be read, so
    /// such a start keeps the defaults.
    static func servesOtherQwen4(
        named: [String], cacheDirectory directory: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        var ids = named
        if ids.isEmpty {
            let root = ModelScanner.resolveCache(configuredDirectory: directory).url
            guard FileManager.default.fileExists(atPath: root.path) else { return false }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return true }
            ids = names.filter { $0.hasPrefix("models--") }
                .map { String($0.dropFirst("models--".count)).replacingOccurrences(of: "--", with: "/") }
        }
        return ids.contains { id in
            guard Qwen4ModelIdentity.build(for: id) == nil,
                  let snapshot = ModelScanner.resolveLocalPath(
                      modelID: id, environment: environment, configuredDirectory: directory),
                  ModelScanner.isMLXModel(snapshotDir: snapshot, modelName: id),
                  // Not a download that left only its metadata, which nothing serves.
                  ModelScanner.collectWeightFiles(in: snapshot).sizeBytes > 0 else { return false }
            return ModelScanner.declaredModelType(at: snapshot).map(Qwen4SupportPolicy.isQwen4ModelType) ?? true
        }
    }

    // MARK: - Per slot and engine

    /// The least memory an M5 Ultra needs to hold every loaded model resident by
    /// default beside other models. macOS can't swap held memory out, and with 96 GB
    /// the owner's other programs would miss it; measured with 256 and 512 GB.
    static let sharedResidencyMemory: UInt64 = 256 << 30

    /// The environment a slot is built from. In a shared process the A3B's adds
    /// its `.slot` settings, marked as built in, and another family's leaves out
    /// every `.process` setting; otherwise it is `environment` unchanged. Only
    /// that A3B's slot sees `sharedHoldSpanKey`, and no slot `sharedStepTokensKey`, which the
    /// profile already carries. On an M5 Ultra with `sharedResidencyMemory` that slot also
    /// holds standing wired residency unless the process says otherwise (`Qwen4WiredResidency`).
    static func slotEnvironment(
        _ environment: [String: String], modelID: String, modelType: String?,
        applied: AppliedShippingProfile? = appliedProfile, onByDefault: @autoclosure () -> [String] = resolvedOnByDefault,
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> [String: String] {
        var slot = environment
        let holdSpan = slot.removeValue(forKey: sharedHoldSpanKey) ?? ""
        slot[sharedStepTokensKey] = nil
        guard let applied, applied.isShared else { return slot }
        var marked = Set((environment[injectedMarkerKey] ?? "").split(separator: ",").map(String.init))
        if isA3B(modelID, modelType: modelType) {
            for (key, value) in applied.slotSettings where shippingScope(key) == .slot {
                slot[key] = value
                marked.insert(key)
            }
            // An M5 Max has engine settings only and reads 4,096 tokens a chunk.
            if applied.slotSettings.keys.contains(where: { shippingScope($0) == .slot }) {
                slot[sharedHoldSpanKey] = sharedHoldSpanValues.contains(holdSpan) ? holdSpan : sharedHoldSpanDefault
                marked.insert(sharedHoldSpanKey)
                // Beside other models nothing else keeps the weights resident
                // (the profile's wired limit is for the A3B alone), and macOS
                // lets go of them after about 1 s without work.
                if physicalMemory >= sharedResidencyMemory, (slot[Qwen4WiredResidency.environmentKey] ?? "").isEmpty {
                    slot[Qwen4WiredResidency.environmentKey] = "1"
                    marked.insert(Qwen4WiredResidency.environmentKey)
                }
            }
        } else if !Qwen4SupportPolicy.isQwen4ModelType(modelType) {
            // As without the profile: a chip default for the same key stays.
            let defaults = Set(onByDefault())
            for key in applied.settings.keys {
                slot[key] = defaults.contains(key) ? defaultValue(for: key) : nil
                if !defaults.contains(key) { marked.remove(key) }
            }
        }
        slot[injectedMarkerKey] = marked.isEmpty ? nil : marked.sorted().joined(separator: ",")
        return slot
    }

    /// A type for a loaded model known not to be a Qwen4 one, whatever its ID.
    static let otherFamilyType = "other"

    /// The process's own environment as a slot of `modelID` sees it
    /// (`slotEnvironment`): what its cache identity records.
    static func processEnvironment(modelID: String, modelType: String) -> [String: String] {
        slotEnvironment(ProcessInfo.processInfo.environment, modelID: modelID, modelType: modelType)
    }

    /// The A3B engine's `.engine` settings in a shared process, and its load
    /// line, with the hold span of its slot's `environment`; nil, changing
    /// nothing, for every other engine and process.
    static func applySharedProfile(
        to config: inout CBv2MTPConfig, modelID: String, modelType: String?, environment: [String: String] = [:],
        applied: AppliedShippingProfile? = appliedProfile
    ) -> String? {
        guard let applied, applied.isShared, !applied.slotSettings.isEmpty,
              isA3B(modelID, modelType: modelType) else { return nil }
        if let value = applied.slotSettings[plainAccountingKey] { config.countsPlainEmissions = value == "1" }
        if let value = applied.slotSettings[deferredCommitKey] { config.defersRecurrentCommits = value == "1" }
        let shown = applied.slotSettings.merging(environment.filter { $0.key == sharedHoldSpanKey }) { $1 }
        return "engine_v2: \(modelID) shipping profile settings for this model: "
            + shown.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    }
}
