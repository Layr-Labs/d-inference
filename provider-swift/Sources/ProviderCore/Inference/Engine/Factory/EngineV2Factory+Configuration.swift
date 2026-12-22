// Copyright © 2026 Eigen Labs.
// Production scheduler settings, page dtype, and KV accounting rates.

import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN
import MLXVLM

extension EngineV2Factory {
    public static let soloPrefillStripeKey = "DARKBLOOM_CBV2_SOLO_PREFILL_STRIPE"
    static let qwen4A3BStripeKey = "DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE"
    static let reviewedPrefillStripes: Set<String> = ["0", "2048", "4096", "8192"]

    static func qwen4A3BStripeOverride(modelType: String?, environment: [String: String]) -> String? {
        guard let raw = environment[qwen4A3BStripeKey], reviewedPrefillStripes.contains(raw),
              let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              qwen4DecodeStepsDefaultModelTypes.contains(type) else { return nil }
        return raw
    }
    /// Largest expert-tile-qualified stripe for the top-8 MoE route.
    public static let defaultSoloPrefillStripeTokens = 2048
    /// Dense recurrent prefill can use a larger stripe without MoE tile limits.
    public static let defaultDenseQwenSoloPrefillStripeTokens = 4096
    /// Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) promotes its stripe to a
    /// company-invariant fixed prefill chunk grid (`prefillPartitionIgnoresCompany`).
    /// This controls both the text grid and the minimum step budget.
    public static let defaultQwen4MoESoloPrefillStripeTokens = 4096
    /// Muse Glimmer's prompt grid (`MuseGlimmerTextModel.defaultPrefillChunkAlignment`,
    /// 1,024 tokens): the SDK cuts every prompt of the model at its multiples,
    /// whatever the load (`CBv2ModelCapabilities.prefillChunkAlignment`), and
    /// its complete checkpoints are captured on it. The stripe cuts no such
    /// prompt; it sizes the paged pool's prompt write to one grid cell
    /// (`pagedPrefillChunkTokens`, checked by `validatePrefillGrid`), below the
    /// 2,048-token sliding window.
    public static let museGlimmerSoloPrefillStripeTokens = MuseGlimmerTextModel.defaultPrefillChunkAlignment

    public static let maxPartialPrefillsKey = "DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS"
    public static let alignThreePromptFinishesKey = "DARKBLOOM_QWEN4_ALIGN_THREE_PROMPTS"
    public static let prefillMaxDeferralsKey = "DARKBLOOM_QWEN4_PREFILL_MAX_DEFERRALS"
    public static let defaultMaxConcurrentPartialPrefills: Int? = 1

    /// Absent means one partial prefill. Positive values override it; zero,
    /// negative, or malformed explicit values restore unlimited interleave.
    public static func maxConcurrentPartialPrefills(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int? {
        guard let raw = environment[maxPartialPrefillsKey] else {
            return defaultMaxConcurrentPartialPrefills
        }
        guard let value = Int(raw), value > 0 else { return nil }
        return value
    }

    /// The bounded first-token forecast is proved only for serialized prefill.
    /// Serving with another cap remains valid, but bypasses that forecast.
    static func prefillDeadlineProjectionSupported(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        maxConcurrentPartialPrefills(environment: environment) == 1
            && !CBv2SchedulerConfig.prefillDecodePolicy(environment: environment).anyEnabled
    }

    /// Arrival-order prefill reaches Qwen4-35B-A3B's own engine only. Its
    /// forecast is bypassed with it (`ProductionBuild.readsPromptsInArrivalOrder`);
    /// other models in the process keep theirs.
    static func arrivalOrderShortPromptTokens(modelType: String?, environment: [String: String]) -> Int? {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              qwen4DecodeStepsDefaultModelTypes.contains(type) else { return nil }
        return CBv2SchedulerConfig.arrivalOrderShortPromptTokens(environment: environment)
    }

    /// Absent selects the model default. An explicit value must exceed the plain
    /// chunk size; zero, malformed, or smaller values disable solo striping.
    public static func soloPrefillStripeTokens(
        abovePlainChunk plainChunk: Int,
        model: (any LanguageModel)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int? {
        let scoped = qwen4A3BStripeOverride(modelType: qwen4ModelType(model), environment: environment)
        guard let raw = scoped ?? environment[soloPrefillStripeKey] else {
            let defaultStripe = defaultSoloPrefillStripeTokens(for: model)
            return defaultStripe > plainChunk ? defaultStripe : nil
        }
        guard let value = Int(raw), value > plainChunk else { return nil }
        return value
    }

    /// The longest prompt write a paged pool built from `scheduler` takes:
    /// its window rings and prefill scratch are sized from it.
    static func pagedPrefillChunkTokens(_ scheduler: CBv2SchedulerConfig) -> Int {
        max(scheduler.prefillChunkSize, scheduler.soloPrefillStripeTokens ?? 0)
    }

    /// A model that cuts prompts on a grid (`CBv2ModelCapabilities.prefillChunkAlignment`)
    /// writes one grid cell at a time, so the paged pool's prompt write must be
    /// a positive multiple of the cell. A plain chunk or stripe that leaves it
    /// otherwise (`DARKBLOOM_CBV2_SOLO_PREFILL_STRIPE=0`, a stripe or chunk off
    /// the grid) refuses the load; the model never serves on other cuts. The
    /// step budget needs no check: a step always carries one cell.
    static func validatePrefillGrid(
        capabilities: CBv2ModelCapabilities, scheduler: CBv2SchedulerConfig
    ) throws {
        guard let alignment = capabilities.prefillChunkAlignment else { return }
        let poolChunk = pagedPrefillChunkTokens(scheduler)
        guard alignment > 0, poolChunk >= alignment, poolChunk % alignment == 0 else {
            throw EngineV2ProductionError.prefillGridUnfit(alignment: alignment, pagedPrefillChunk: poolChunk)
        }
    }

    static func defaultSoloPrefillStripeTokens(
        for model: (any LanguageModel)?
    ) -> Int {
        if isDenseQwen35(model) { return defaultDenseQwenSoloPrefillStripeTokens }
        if model is MuseGlimmerTextModel { return museGlimmerSoloPrefillStripeTokens }
        if isQwen4MoE(model) { return defaultQwen4MoESoloPrefillStripeTokens }
        return defaultSoloPrefillStripeTokens
    }

    /// Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`), excluding Flash-Next
    /// (`qwen4_exp`, `qwen4_exp_text`).
    static func isQwen4MoE(_ model: (any LanguageModel)?) -> Bool {
        guard let type = qwen4ModelType(model)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        else { return false }
        return qwen4DecodeStepsDefaultModelTypes.contains(type)
    }

    /// MoE subclasses the dense target, so exclude it explicitly.
    static func isDenseQwen35(_ model: (any LanguageModel)?) -> Bool {
        model is Qwen35Model && !(model is Qwen35MoEModel)
    }

    public static let prefillChunkKey = "DARKBLOOM_CBV2_PREFILL_CHUNK"
    public static let stepTokenBudgetKey = "DARKBLOOM_CBV2_STEP_TOKENS"
    /// Plain chunk, and therefore the prompt work beside decode rows, for the
    /// family whose busy-engine serving and activation measurements back it
    /// (`usesWidePrefillChunk`).
    public static let widePrefillChunkTokens = 2048
    /// Largest bidirectional block a Gemma 4 request can carry: one image at
    /// the vision family's largest soft-token budget (catalog artifacts use
    /// 280; video frames about 70).
    static let gemma4MaximumMediaBlockTokens = 1120

    /// Prompt geometry resolved once per engine; the paged pool is sized from it.
    public struct PrefillGeometry: Equatable, Sendable {
        public let prefillChunkTokens: Int
        public let maxBatchedTokensPerStep: Int
        public let soloPrefillStripeTokens: Int?
        /// Plain chunk for requests with bidirectional media blocks, when it
        /// is narrower than `prefillChunkTokens`.
        public let bidirectionalMediaPrefillChunkCeiling: Int?
    }

    /// `chipIdentity` nil means an unknown chip (the SDK chunk for the 27B);
    /// serving passes `servingChipIdentity` through `productionSchedulerConfig`.
    public static func prefillGeometry(
        model: (any LanguageModel)?,
        modelID: String? = nil,
        chipIdentity: (family: ChipFamily, tier: ChipTier)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> PrefillGeometry {
        var chunk = prefillChunkTokens(
            model: model, modelID: modelID, chipIdentity: chipIdentity, environment: environment)
        var stripe = soloPrefillStripeTokens(abovePlainChunk: chunk, model: model, environment: environment)
        // A chunk that starts at a bidirectional block covers the whole block,
        // and the paged window rings hold only max(chunk, stripe) tokens
        // (`PagedSequenceKV` preconditions it). Only overrides reach this; the
        // stripe was below the block, so it cannot arm above the raised chunk.
        if isGemma4(model), max(chunk, stripe ?? 0) < gemma4MaximumMediaBlockTokens {
            chunk = gemma4MaximumMediaBlockTokens
            stripe = nil
        }
        // Inkling 2's recurrent checkpoints sit on its fixed prefill grid
        // (`inkling2PrefillChunkTokens`); a solo stripe, an operator override
        // included, is a range wider than one grid chunk and disarms every
        // checkpoint of the request.
        if isInkling2(model) { stripe = nil }
        var budget = stepTokenBudget(abovePlainChunk: chunk, environment: environment)
        // The grid gives the step's first prompt row its whole chunk past the
        // budget, so the SDK budget still makes progress; it keeps one step's
        // prompt tokens at the 2,048 the solo stripe carried before (doubling
        // it would let a chunk and a finishing remainder share a step).
        if isInkling2(model), environment[stepTokenBudgetKey] == nil {
            budget = max(CBv2SchedulerConfig().maxBatchedTokensPerStep, chunk)
        }
        // Submit validation refuses a block longer than the step budget
        // (`CBv2MultimodalPlan.validate`), so the budget must hold one too.
        if isGemma4(model) {
            budget = max(budget, gemma4MaximumMediaBlockTokens)
        }
        // Qwen4-35B-A3B promotes `soloPrefillStripeTokens` to its company-invariant
        // fixed prefill chunk grid (`prefillPartitionIgnoresCompany`,
        // `disarmsSoloStripe`), so the scheduler no longer raises its step budget
        // to the stripe at plan time. Keep `maxBatchedTokensPerStep` at least
        // `max(chunk, stripe)` so the model default and explicit
        // `DARKBLOOM_CBV2_SOLO_PREFILL_STRIPE` overrides (e.g. 8,192) widen the
        // step budget instead of clamping at the 2,048-token SDK default.
        if isQwen4MoE(model) {
            budget = max(budget, max(chunk, stripe ?? 0))
        }
        let sdkChunk = CBv2SchedulerConfig().prefillChunkSize
        return PrefillGeometry(
            prefillChunkTokens: chunk,
            maxBatchedTokensPerStep: budget,
            soloPrefillStripeTokens: stripe,
            bidirectionalMediaPrefillChunkCeiling: chunk > sdkChunk ? sdkChunk : nil)
    }

    /// Gemma 4 only. GPT-OSS and dense Qwen3.5/3.8 also reached the first token
    /// sooner under it, but at eight 32k-token prompts it lifted their
    /// KV-subtracted activation peaks further above their activation floors
    /// (GPT-OSS 3.50 to 3.62 GiB against 3.5; Qwen3.5-9B 5.73 to 6.03 against
    /// 5.5), and floors move only with a platform-coordinated re-measurement.
    /// Nemotron and Bonsai demanded checkpoints split only an armed 2,048-token
    /// stripe; MoE Qwen's peak rises about 2 GiB; Qwen3-VL, Qwen4, MiMo and
    /// other families have no busy-engine measurement of it. Qwen3.8-27B takes
    /// a narrower 1,024-token chunk on the SDK step budget instead
    /// (`usesQwen38PrefillChunk`).
    static func usesWidePrefillChunk(_ model: (any LanguageModel)?) -> Bool {
        isGemma4(model)
    }

    /// `DARKBLOOM_QWEN38_PREFILL_CHUNK`: `0`, `off`, `false` or `no` (trimmed,
    /// case-insensitive) keeps the SDK chunk for Qwen3.8-27B; unset or any
    /// other value keeps its own default.
    public static let qwen38PrefillChunkKey = "DARKBLOOM_QWEN38_PREFILL_CHUNK"
    /// Qwen3.8-27B's plain chunk, and so the prompt work beside decode rows.
    public static let qwen38PrefillChunkTokens = 1024

    /// The exact Qwen3.8-27B builds take ``qwen38PrefillChunkTokens`` on an M5
    /// Ultra (the chip it was measured on) unless the switch is off. On an M5
    /// Max the wider chunk lengthened the pause of requests decoding beside a
    /// prompt more than its first-token gain was worth; other chips are
    /// unmeasured. Every chip but the M5 Ultra, and an unknown chip, keeps the
    /// SDK chunk.
    static func usesQwen38PrefillChunk(
        modelID: String?, chipIdentity: (family: ChipFamily, tier: ChipTier)?,
        environment: [String: String]
    ) -> Bool {
        guard let modelID, ModelRuntimeRequirements.qwen38ConcreteModelIDs.contains(modelID),
            let chipIdentity, chipIdentity.family == .m5, chipIdentity.tier == .ultra
        else { return false }
        guard let raw = environment[qwen38PrefillChunkKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return true }
        return !["0", "off", "false", "no"].contains(raw)
    }

    static func isGemma4(_ model: (any LanguageModel)?) -> Bool {
        model is Gemma4Model || model is Gemma4TextModel || model is MLXVLM.Gemma4
    }

    static func isGPTOSS(_ model: (any LanguageModel)?) -> Bool {
        model is GPTOSSModel
    }

    /// Decode-only steps after each Gemma 4 prompt chunk while other requests
    /// decode (`CBv2SchedulerConfig.decodeStepsBetweenPrefillChunks`). A step
    /// that carries a 2,048-token chunk (`widePrefillChunkTokens`) is far longer
    /// than a decode step, so without them every decoding row waits a whole
    /// chunk per prompt chunk. Chunk geometry is unchanged, and a step without
    /// decode rows is never held, so a request served alone prefills as before.
    public static let gemma4DecodeStepsKey = "DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS"
    static let gemma4DefaultDecodeStepsBetweenChunks = 2
    static let gemma4MaximumDecodeStepsBetweenChunks = 64

    /// `gemma4DecodeStepsKey`, `0`…`gemma4MaximumDecodeStepsBetweenChunks`
    /// (surrounding spaces ignored); unset or blank selects the default. `0`
    /// is the rollback to a chunk in every step; any other value, an off word
    /// included, also rolls back.
    static func gemma4DecodeStepsBetweenChunks(environment: [String: String]) -> Int {
        guard let raw = environment[gemma4DecodeStepsKey]?.trimmingCharacters(in: .whitespaces),
            !raw.isEmpty
        else {
            return gemma4DefaultDecodeStepsBetweenChunks
        }
        guard let steps = Int(raw), (0 ... gemma4MaximumDecodeStepsBetweenChunks).contains(steps)
        else { return 0 }
        return steps
    }

    /// Decode-only steps after each native Qwen4 prompt chunk while other
    /// requests decode (`CBv2SchedulerConfig.decodeStepsBetweenPrefillChunks`).
    /// Without them a short Qwen4-35B-A3B request decoding beside a long prompt
    /// gets one token per chunk step: about 3 tokens/s beside a 441K-token
    /// prompt. With two held steps it gets 20.5 with MTP (8.7 plain), for 8.0 %
    /// more first-token time on the long prompt (5.7 % plain); measured with
    /// the SDK keeping a prefilling row's prompt mirror across decode steps
    /// (`DARKBLOOM_QWEN4_PREFILL_MIRROR_KEEP`, its default). A held step costs
    /// about 10.9 ms with MTP and 6.5-7.0 ms plain.
    /// Chunk geometry is unchanged and a step without decode rows is never
    /// held, so every request's tokens are unchanged and a request served
    /// alone prefills as before. The first-token deadline projection charges
    /// every held step. Qwen4-35B-A3B holds one by default (it held two). The
    /// earlier figures in this comment were measured with two held steps. On a
    /// bench Mac, beside three decoding requests, one held step brought about
    /// 7K- and 15K-token prompts their first token 4.2 % and 5.3 % sooner;
    /// modeled from measured rates, a reply streamed in 500 pieces ran 1.7 %
    /// slower beside the about 7K-token prompt and at least as fast beside the
    /// about 15K-token one. With one held step, beside a very long prompt:
    /// untested (tested prompts were about 7K-15K tokens).
    public static let qwen4DecodeStepsKey = "DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS"
    static let qwen4DefaultDecodeStepsBetweenChunks = 1
    static let qwen4MaximumDecodeStepsBetweenChunks = 64
    /// The types that hold steps when the key is unset: Qwen4-35B-A3B's.
    /// Flash-Next (`qwen4_exp`, `qwen4_exp_text`) keeps a chunk in every step.
    static let qwen4DecodeStepsDefaultModelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]
    private static let qwen4DecodeStepsOnWords: Set<String> = ["on", "true", "yes"]

    /// Explicit opt-in only. The SDK also requires actual A3B capabilities and persistent MTP.
    static let fairShareLayerKey = "DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS"

    static func fairShareDecodePolicy(
        modelType: String?, chipIdentity: (family: ChipFamily, tier: ChipTier)?,
        environment: [String: String]
    ) -> CBv2FairShareDecodePolicy? {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            qwen4DecodeStepsDefaultModelTypes.contains(type),
            let chip = chipIdentity, chip.family == .m5, chip.tier == .ultra || chip.tier == .max,
            environment[fairShareLayerKey] == "1",
            let policy = CBv2FairShareDecodePolicy.resolve(environment: environment),
            policy.targetRoundUs != nil, policy.minDecodeTokens == 1, policy.assumedDraftDepth == 1
        else { return nil }
        return policy
    }

    /// The `model_type` of a loaded native Qwen4 target's text configuration
    /// (`qwen4_moe_text` for Qwen4-35B-A3B, `qwen4_exp_text` for Flash-Next),
    /// the type the SDK's own Qwen4-35B-A3B defaults read; nil for any other
    /// model. The full text checkpoint keeps its text tower private, so its
    /// type is read from that tower (`language_model`).
    static func qwen4ModelType(_ model: (any LanguageModel)?) -> String? {
        guard let model else { return nil }
        switch model {
        case let wrapper as MLXVLM.Qwen4Exp:
            return wrapper.configuration.textConfig.modelType
        case let text as Qwen4ExpTextModel:
            return text.configuration.modelType
        case let full as Qwen4ExpModel:
            return (full.children()[unwrapping: "language_model"] as? Qwen4ExpTextModel)?
                .configuration.modelType
        default:
            return nil
        }
    }

    /// `qwen4DecodeStepsKey` for a native Qwen4 target of `modelType`:
    /// - unset or blank: `qwen4DefaultDecodeStepsBetweenChunks` for
    ///   `qwen4DecodeStepsDefaultModelTypes`, 0 for Flash-Next;
    /// - `0`…`qwen4MaximumDecodeStepsBetweenChunks` (surrounding spaces
    ///   ignored): that many for every Qwen4 type, so `0` is the rollback and
    ///   a positive value extends the hold to Flash-Next;
    /// - `on`, `true` or `yes` (any case): the default for every Qwen4 type;
    /// - anything else, an off word, a negative number or more than the
    ///   maximum included: 0, the rollback.
    ///
    /// Any other `modelType` (nil included) is 0, whatever the key says.
    static func qwen4DecodeStepsBetweenChunks(modelType: String?, environment: [String: String]) -> Int {
        guard Qwen4SupportPolicy.isQwen4ModelType(modelType) else { return 0 }
        guard let raw = environment[qwen4DecodeStepsKey]?.trimmingCharacters(in: .whitespaces),
            !raw.isEmpty
        else {
            let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return qwen4DecodeStepsDefaultModelTypes.contains(type) ? qwen4DefaultDecodeStepsBetweenChunks : 0
        }
        if qwen4DecodeStepsOnWords.contains(raw.lowercased()) { return qwen4DefaultDecodeStepsBetweenChunks }
        guard let steps = Int(raw), (0 ... qwen4MaximumDecodeStepsBetweenChunks).contains(steps)
        else { return 0 }
        return steps
    }

    /// Prompt tokens between those steps: the value of
    /// `SDKFeatureDefaults.sharedHoldSpanKey` in Qwen4-35B-A3B's slot, which
    /// only a process that may serve other models on an M5 Ultra puts there.
    /// Nil holds the steps after every chunk.
    static func qwen4DecodeHoldSpan(modelType: String?, environment: [String: String]) -> Int? {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            qwen4DecodeStepsDefaultModelTypes.contains(type),
            let value = environment[SDKFeatureDefaults.sharedHoldSpanKey],
            SDKFeatureDefaults.sharedHoldSpanValues.contains(value)
        else { return nil }
        return Int(value)
    }

    /// Opt-in decode-only steps after each GPT-OSS prompt chunk while other
    /// requests decode (`CBv2SchedulerConfig.decodeStepsBetweenPrefillChunks`).
    /// GPT-OSS keeps the SDK's 512-token chunk beside decode rows; a chunk step
    /// is longer than a decode step, so without held steps every decoding row
    /// waits a whole chunk per prompt chunk. Chunk geometry is unchanged, and
    /// a step without decode rows is never held, so a request served alone
    /// prefills as before. Off by default (0) until GPT-OSS held-step and
    /// deadline-admission measurements exist.
    public static let gptossDecodeStepsKey = "DARKBLOOM_GPTOSS_DECODE_STEPS_BETWEEN_CHUNKS"
    static let gptossDefaultDecodeStepsBetweenChunks = 0
    static let gptossMaximumDecodeStepsBetweenChunks = 64

    /// `gptossDecodeStepsKey`, `0`…`gptossMaximumDecodeStepsBetweenChunks`
    /// (surrounding spaces ignored); unset, blank or `0` selects the default 0
    /// (a chunk in every step); 1…64 opts in; any other value, an off word
    /// included, also selects 0.
    static func gptossDecodeStepsBetweenChunks(environment: [String: String]) -> Int {
        guard let raw = environment[gptossDecodeStepsKey]?.trimmingCharacters(in: .whitespaces),
            !raw.isEmpty
        else {
            return gptossDefaultDecodeStepsBetweenChunks
        }
        guard let steps = Int(raw), (0 ... gptossMaximumDecodeStepsBetweenChunks).contains(steps)
        else { return 0 }
        return steps
    }

    /// Inkling 2's plain chunk, and so its prefill grid. With MLX's own prefill
    /// products (the SDK default) its prefill bits depend on the chunk
    /// partition, so the engine keeps a fixed chunk grid of the scheduler's
    /// chunk and captures recurrent checkpoints only where every prompt range
    /// was exactly one grid chunk (`Inkling2CBv2.cbv2Capabilities`). Under the
    /// SDK's 512-token chunk with the default 2,048-token solo stripe, the first
    /// range of every prompt was a stripe of four grid chunks and no checkpoint
    /// was ever captured. 2,048 is the grid the SDK's Inkling prefill, prefix
    /// restore and load warm-up were measured on; boundaries fall at 2,048,
    /// 4,096, 6,144, ... and the prompt end is never exported.
    public static let inkling2PrefillChunkTokens = 2048

    static func isInkling2(_ model: (any LanguageModel)?) -> Bool {
        model is Inkling2Model || model is MLXVLM.Inkling2VLM
    }

    /// Absent selects the family default. A positive explicit value applies to
    /// every model (Gemma 4 raises it to cover a media block, `prefillGeometry`);
    /// zero, negative, or malformed values restore the SDK chunk.
    static func prefillChunkTokens(
        model: (any LanguageModel)?, modelID: String? = nil,
        chipIdentity: (family: ChipFamily, tier: ChipTier)? = nil, environment: [String: String]
    ) -> Int {
        let sdkChunk = CBv2SchedulerConfig().prefillChunkSize
        guard let raw = environment[prefillChunkKey] else {
            if isInkling2(model) { return inkling2PrefillChunkTokens }
            if usesWidePrefillChunk(model) { return widePrefillChunkTokens }
            if usesQwen38PrefillChunk(
                modelID: modelID, chipIdentity: chipIdentity, environment: environment)
            {
                return qwen38PrefillChunkTokens
            }
            return sdkChunk
        }
        guard let value = Int(raw), value > 0 else { return sdkChunk }
        return value
    }

    /// Absent selects twice the plain chunk, never below the SDK budget, so a
    /// full chunk and a finishing row's remainder fit beside decode rows (the
    /// scheduler trims a remainder that would overrun it, e.g. under decode
    /// rows at Qwen3.8-27B's 1,024 / 2,048). An
    /// explicit value must cover the plain chunk; smaller, zero, negative, or
    /// malformed values restore the SDK budget, raised to the plain chunk.
    static func stepTokenBudget(
        abovePlainChunk plainChunk: Int, environment: [String: String]
    ) -> Int {
        let sdkBudget = CBv2SchedulerConfig().maxBatchedTokensPerStep
        guard let raw = environment[stepTokenBudgetKey] else {
            let (doubled, overflow) = plainChunk.multipliedReportingOverflow(by: 2)
            return max(sdkBudget, overflow ? Int.max : doubled)
        }
        guard let value = Int(raw), value >= plainChunk else {
            return max(sdkBudget, plainChunk)
        }
        return value
    }

    /// One scheduler config sizes the paged pool and runs the engine. Keeping it
    /// on the backend preparation prevents chunk geometry from drifting.
    static func productionSchedulerConfig(
        maxConcurrentRequests: Int,
        model: (any LanguageModel)? = nil,
        modelID: String? = nil,
        performanceProfile: ServingPerformanceProfile? = nil,
        chipIdentity: (family: ChipFamily, tier: ChipTier)? = servingChipIdentity,
        environment: [String: String]
    ) -> CBv2SchedulerConfig {
        let geometry = prefillGeometry(
            model: model, modelID: modelID, chipIdentity: chipIdentity, environment: environment)
        var config = CBv2SchedulerConfig(
            maxConcurrentRequests: nativeConcurrentRequestLimit(
                requested: maxConcurrentRequests, model: model, environment: environment),
            maxBatchedTokensPerStep: geometry.maxBatchedTokensPerStep,
            prefillChunkSize: geometry.prefillChunkTokens,
            soloPrefillStripeTokens: geometry.soloPrefillStripeTokens)
        // The SDK initializes these fields from the process. Use the same supplied
        // environment as the deadline projection, including explicit off values.
        let policy = CBv2SchedulerConfig.prefillDecodePolicy(environment: environment)
        config.decodePriorityEnabled = policy.decodePriorityEnabled
        config.prefillDecodeMaxRows = policy.prefillDecodeMaxRows
        config.prefillDecodeBudget = policy.prefillDecodeBudget
        config.decodeFixedCost = policy.decodeFixedCost ?? 41
        config.decodeRowCost = policy.decodeRowCost ?? 16
        config.prefillTokenCost = policy.prefillTokenCost ?? 1
        // Paged span-bearing chunks attend unblocked, so bidirectional media keeps the SDK chunk.
        config.bidirectionalMediaPrefillChunkCeiling = geometry.bidirectionalMediaPrefillChunkCeiling
        config.mixedStepPrefillTokenCap = MixedPrefillPolicy.resolve(
            modelID: modelID, profile: performanceProfile, environment: environment,
            requiresNarrowingFloor: isGemma4(model))
        config.maxConcurrentPartialPrefills =
            Self.maxConcurrentPartialPrefills(environment: environment)
        config.arrivalOrderShortPromptTokens = Self.arrivalOrderShortPromptTokens(
            modelType: qwen4ModelType(model), environment: environment)
        if isGemma4(model) {
            config.decodeStepsBetweenPrefillChunks = gemma4DecodeStepsBetweenChunks(environment: environment)
        }
        if let qwen4Type = qwen4ModelType(model) {
            config.fairShareDecodePolicy = fairShareDecodePolicy(
                modelType: qwen4Type, chipIdentity: chipIdentity, environment: environment)
            config.decodeStepsBetweenPrefillChunks = qwen4DecodeStepsBetweenChunks(
                modelType: qwen4Type, environment: environment)
            config.decodeHoldSpanTokens = qwen4DecodeHoldSpan(modelType: qwen4Type, environment: environment)
        } else if model is Qwen35Model, environment["DARKBLOOM_QWEN35_DECODE_INTERLEAVE"] != "0" {
            // The SDK owns both the decode hold and its deadline projection.
            config.decodeStepsBetweenPrefillChunks = 4
        }
        if isGPTOSS(model) {
            config.decodeStepsBetweenPrefillChunks = gptossDecodeStepsBetweenChunks(environment: environment)
        }
        if let limit = calibratedPrefillTokenLimit(model: model) {
            // Calibrated W4A4/FP8 workspace is a hard execution bound, not a
            // throughput preference. Environment/profile overrides cannot widen it.
            let limit = max(1, limit)
            config.prefillChunkSize = min(config.prefillChunkSize, limit)
            config.soloPrefillStripeTokens = nil
            config.mixedStepPrefillTokenCap = min(config.mixedStepPrefillTokenCap ?? limit, limit)
        }
        if environment[alignThreePromptFinishesKey] == "1",
            let chipIdentity, chipIdentity.family == .m5, chipIdentity.tier == .ultra,
            let native = model as? any Qwen4ExpMTPTargeting,
            Self.supportsThreePromptFinishes(native.qwen4ExpTextTarget.configuration),
            let target = model as? any CBv2Qwen4BatchCapabilityConfiguring,
            target.cbv2Qwen4BatchesByDefault, target.cbv2Qwen4BatchedAttentionEnabled,
            config.maxConcurrentRequests >= 3, config.maxConcurrentPartialPrefills == 3,
            config.maxBatchedTokensPerStep == 6208
        {
            config.alignThreePromptFinishes = true
            config.allowSecondPromptDeferral = Self.allowsSecondPromptDeferral(environment)
        }
        if environment[fairTailTrioKey] == "1",
            let native = model as? any Qwen4ExpMTPTargeting,
            let target = model as? any CBv2Qwen4BatchCapabilityConfiguring,
            target.cbv2Qwen4BatchesByDefault, target.cbv2Qwen4BatchedAttentionEnabled,
            target.cbv2Qwen4MaximumBatchRows >= 3
        {
            configureFairTails(
                native.qwen4ExpTextTarget.configuration, chip: chipIdentity,
                config: &config, environment: environment)
        }
        if environment["DARKBLOOM_CBV2_CANONICAL_PREFILL"] != "0", qwen4ModelType(model) == nil {
            var gridEnvironment = environment
            if model != nil, gridEnvironment[canonicalPrefillGridKey] == nil {
                gridEnvironment[canonicalPrefillGridKey] = String(min(config.prefillChunkSize, 512))
            }
            if let grid = canonicalPrefillGridTokens(scheduler: config, environment: gridEnvironment) {
                config.canonicalPrefillGridTokens = grid
                config.canonicalBoundaryRule = canonicalBoundaryRule(environment: environment)
            }
        }
        return config
    }

    /// Opt-in. Every text prompt chunk ends at a multiple of this many tokens
    /// (`CBv2SchedulerConfig.canonicalPrefillGridTokens`), so a prompt that
    /// extends an earlier one is cut into the same chunks. Unset keeps today's
    /// chunking.
    public static let canonicalPrefillGridKey = "DARKBLOOM_CBV2_CANONICAL_PREFILL_GRID"
    /// Optional with the grid: the message-boundary rule as
    /// `OPEN;CLOSE[|CLOSE…]`, each a comma-separated token id list. Unset, the
    /// slot reads the rule from its chat template (`TemplateBoundaryRule`).
    public static let canonicalBoundariesKey = "DARKBLOOM_CBV2_CANONICAL_BOUNDARIES"
    public static let turnContinuationKey = "DARKBLOOM_CBV2_TURN_CONTINUATION"
    /// The paged attention query block; a grid cell is a whole number of them.
    static let canonicalPrefillGridQuantumTokens = 128

    /// A prompt row waits for a step that holds its whole cell, so the grid
    /// must fit beside decode rows: at most the plain chunk, half the step
    /// budget, and a positive mixed-step cap. Any other value keeps today's
    /// chunking.
    static func canonicalPrefillGridTokens(
        scheduler: CBv2SchedulerConfig, environment: [String: String]
    ) -> Int? {
        guard let raw = environment[canonicalPrefillGridKey],
            let grid = Int(raw.trimmingCharacters(in: .whitespaces)), grid > 0,
            grid.isMultiple(of: canonicalPrefillGridQuantumTokens),
            grid <= scheduler.prefillChunkSize,
            grid <= scheduler.maxBatchedTokensPerStep / 2
        else { return nil }
        if let cap = scheduler.mixedStepPrefillTokenCap, cap > 0, grid > cap { return nil }
        return grid
    }

    /// A malformed value gives no rule, never a partial one.
    static func canonicalBoundaryRule(environment: [String: String]) -> CBv2CanonicalBoundaryRule? {
        guard let raw = environment[canonicalBoundariesKey] else { return nil }
        func tokenIDs(_ text: Substring) -> [Int]? {
            let ids = text.split(separator: ",", omittingEmptySubsequences: false).map {
                Int($0.trimmingCharacters(in: .whitespaces))
            }
            guard ids.allSatisfy({ ($0 ?? -1) >= 0 }) else { return nil }
            return ids.compactMap { $0 }
        }
        let parts = raw.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count == 2, let open = tokenIDs(parts[0]) else { return nil }
        let closes = parts[1].split(separator: "|", omittingEmptySubsequences: false).map(tokenIDs)
        guard closes.allSatisfy({ $0 != nil }) else { return nil }
        return CBv2CanonicalBoundaryRule(open: open, close: closes.compactMap { $0 })
    }

    static func allowsSecondPromptDeferral(_ environment: [String: String]) -> Bool {
        environment[alignThreePromptFinishesKey] == "1" && environment[prefillMaxDeferralsKey] == "2"
    }

    static func supportsThreePromptFinishes(_ text: Qwen4ExpTextConfiguration) -> Bool {
        qwen4DecodeStepsDefaultModelTypes.contains(text.modelType)
            && text.hiddenSize == 2048 && text.hiddenLayers == 40
            && text.numExperts == 256 && text.numExpertsPerTok == 8
            && text.moeIntermediateSize == 512 && text.sharedExpertIntermediateSize == 512
    }

    static let fairTailTrioKey = "DARKBLOOM_QWEN4_FAIR_TAIL_TRIO"
    static let fairTailProgressKey = "DARKBLOOM_QWEN4_FAIR_TAIL_PROGRESS"

    /// For both launch modes the SDK checks the live grid, persistent MTP and
    /// one mixed-prefill layer before scheduling any joined tails.
    static func configureFairTails(
        _ text: Qwen4ExpTextConfiguration, chip: (family: ChipFamily, tier: ChipTier)?,
        config: inout CBv2SchedulerConfig, environment: [String: String]
    ) {
        let joint = fairTailTrioAllowed(text, chip: chip, config: config, environment: environment)
        config.joinFairShareTails = joint
        config.fairTailProgress = joint && environment[fairTailProgressKey] == "1"
    }

    static func fairTailTrioAllowed(
        _ text: Qwen4ExpTextConfiguration, chip: (family: ChipFamily, tier: ChipTier)?,
        config: CBv2SchedulerConfig, environment: [String: String]
    ) -> Bool {
        guard environment[fairTailTrioKey] == "1",
            let chip, chip.family == .m5, chip.tier == .ultra,
            environment[CBv2FairShareDecodePolicy.switchKey] == "1",
            environment[fairShareLayerKey] == "1",
            let policy = fairShareDecodePolicy(
                modelType: text.modelType, chipIdentity: chip, environment: environment),
            config.fairShareDecodePolicy == policy,
            !config.alignThreePromptFinishes, !config.decodePriorityEnabled,
            config.prefillDecodeBudget == nil, config.prefillDecodeMaxRows == nil,
            config.multiDecodeHoldCap == nil, config.prefillHoldWaitersCap == nil,
            config.maxPrefillRowsPerStep == nil, !config.finishingPromptsClaimUnderFixedGrid,
            config.prefillSliceLayers == 0, (environment["DARKBLOOM_QWEN4_PREFILL_SLICE_LAYERS"] ?? "0") == "0",
            !config.enablePrefixCache, environment["DARKBLOOM_PREFIX_CACHE"] == "0",
            environment["DARKBLOOM_PREFIX_CACHE_MEMORY"] == "0",
            environment["DARKBLOOM_QWEN4_COLD_GRID_JOIN"] == nil,
            environment[maxPartialPrefillsKey] == "3", config.maxConcurrentPartialPrefills == 3,
            config.maxConcurrentRequests >= 3,
            environment[stepTokenBudgetKey] == "6208", config.maxBatchedTokensPerStep == 6208,
            max(config.prefillChunkSize, config.soloPrefillStripeTokens ?? 0) == 2048,
            (environment["DARKBLOOM_QWEN4_COMPANY_INVARIANT_PREFILL"] ?? "1") == "1",
            (environment["DARKBLOOM_QWEN4_MULTIROW"] ?? "1") == "1",
            (environment[qwen4BatchedQSAEnvKey] ?? "1") == "1"
        else { return false }
        return supportsThreePromptFinishes(text)
            && text.mtpNumHiddenLayers == 1 && text.hcCount == 4
            && text.attentionHeads == 16 && text.kvHeads == 2 && text.headDim == 256
            && text.vocabularySize == 248_320 && !text.tieWordEmbeddings
            && text.indexerNHeads == 4 && text.indexerKVHeads == 1
            && text.indexerHeadDim == 128 && text.indexerBudget == 2048 && text.indexerCompressRatio == 4
    }

    /// The single source of GLM step geometry; the paged backend's query bound,
    /// the engine's step-scratch envelope and the scheduler all derive from it.
    /// The native engine prices one worst-case step at setup and refuses
    /// activation when it exceeds the post-load envelope (about 56.8 GB on a
    /// 256 GiB host, shared with KV). A prefill-sized paged row reads its
    /// latent history once per DSA layer instead of retaining ~46 MB of
    /// selected latents per query token. The price is a setup amount for the
    /// step geometry plus a rate per context token of each request
    /// (`GLM5NextStepScratch`), which the engine charges for the history its
    /// pool can hold (GLM5NextStepPriceTests); the provider caps running rows
    /// to what that check admits (`glm5NextActivatableRows`).
    static let glm5NextMaximumPrefillChunkTokens = 2048
    static let glm5NextMaximumStepTokens = 2048
    /// Narrows both GLM limits for a test whose small fixture context must
    /// still span a chunk boundary; it can never widen them.
    #if DEBUG
    @TaskLocal static var glm5NextStepTokensForTesting: Int?
    #endif

    /// Installs the GLM chunk and step limits, bounded by the context; the
    /// generic 512-token default chunk is not GLM's geometry. Solo stripes,
    /// including an operator override, are always disabled.
    static func glm5NextServingScheduler(_ base: CBv2SchedulerConfig, context: Int)
        -> CBv2SchedulerConfig
    {
        var scheduler = base
        #if DEBUG
        let narrowed = max(1, glm5NextStepTokensForTesting ?? Int.max)
        #else
        let narrowed = Int.max
        #endif
        scheduler.prefillChunkSize = min(context, glm5NextMaximumPrefillChunkTokens, narrowed)
        scheduler.maxBatchedTokensPerStep = min(context, glm5NextMaximumStepTokens, narrowed)
        scheduler.soloPrefillStripeTokens = nil
        scheduler.soloPrefillStripeMediaCeiling = nil
        // The grid was checked against the chunk and step replaced above.
        scheduler.canonicalPrefillGridTokens = nil
        scheduler.canonicalBoundaryRule = nil
        return scheduler
    }

    /// Decode-only steps after each GLM prompt chunk while other requests decode
    /// (`CBv2SchedulerConfig.decodeStepsBetweenPrefillChunks`). A 2,048-token
    /// chunk step takes about a second on an M5 Ultra, so without them a
    /// decoding request gets about one token per chunk while another request
    /// prefills. A step without decode rows is never held, so a request served
    /// alone prefills exactly as before. The first-token deadline projection
    /// charges every held step.
    public static let glm5NextDecodeStepsKey = "DARKBLOOM_GLM_DECODE_STEPS_BETWEEN_CHUNKS"
    static let glm5NextDefaultDecodeStepsBetweenChunks = 8
    static let glm5NextMaximumDecodeStepsBetweenChunks = 64

    /// `glm5NextDecodeStepsKey`, `0`…`glm5NextMaximumDecodeStepsBetweenChunks`;
    /// unset or blank selects the default. A malformed or out-of-range value
    /// fails the load rather than silently serving another interleave.
    static func glm5NextDecodeStepsBetweenChunks(environment: [String: String]) throws -> Int {
        guard let raw = environment[glm5NextDecodeStepsKey]?.trimmingCharacters(in: .whitespaces),
            !raw.isEmpty
        else {
            return glm5NextDefaultDecodeStepsBetweenChunks
        }
        guard let steps = Int(raw), (0 ... glm5NextMaximumDecodeStepsBetweenChunks).contains(steps)
        else {
            throw EngineV2ProductionError.invalidDecodeStepsBetweenChunks(
                key: glm5NextDecodeStepsKey, value: raw,
                maximum: glm5NextMaximumDecodeStepsBetweenChunks)
        }
        return steps
    }

    /// Names every native reason the protected GLM engine stayed inactive, with
    /// the step geometry it was priced at, so a refused load (for example a
    /// step-scratch `capacityExhausted(needed:available:)`) is diagnosable from
    /// the error and logs. Nil when the engine activated its issued tuple.
    static func glm5NextActivationRefusal(
        mtpInactiveReason: String?, pagedAttentionWorkInactiveReason: String?,
        nativeCompletionFault: String?, scheduler: CBv2SchedulerConfig
    ) -> String? {
        let reasons = [
            mtpInactiveReason.map { "mtp: \($0)" },
            pagedAttentionWorkInactiveReason.map { "paged attention work: \($0)" },
            nativeCompletionFault.map { "native completion fault: \($0)" },
        ].compactMap { $0 }
        guard !reasons.isEmpty else { return nil }
        return "GLM protected engine did not activate its issued tuple: "
            + reasons.joined(separator: "; ")
            + " [max_concurrent_requests=\(scheduler.maxConcurrentRequests)"
            + " step_tokens=\(scheduler.maxBatchedTokensPerStep)"
            + " prefill_chunk_tokens=\(scheduler.prefillChunkSize)]"
    }

    /// Calibrated ModelOpt workspace bound of a Nemotron target, if it has one.
    static func calibratedPrefillTokenLimit(model: (any LanguageModel)?) -> Int? {
        (model as? NemotronHModel)?.calibratedPrefillTokenLimit
            ?? (model as? NemotronSuperRecurrentAdapter)?.calibratedPrefillTokenLimit
            ?? (model as? NemotronSuperMTPTextTarget)?.calibratedPrefillTokenLimit
    }

    static let qwen4BatchedQSAEnvKey = "DARKBLOOM_QWEN4_BATCHED_QSA"

    /// Install the serving policy on the exact target before backend probes
    /// and admission. Prepared models may have been constructed under a
    /// different process environment than this provider's injected policy.
    static func configureNativeQwen4Batching(
        model: any LanguageModel, environment: [String: String]
    ) throws {
        if let limit = calibratedPrefillTokenLimit(model: model), limit <= 0 {
            throw CBv2KVError.backendIneligible(reason: "calibrated Nemotron workspace cannot fit one token")
        }
        guard let target = model as? any CBv2Qwen4BatchCapabilityConfiguring else { return }
        let enabled = qwen4BatchingRequested(target: target, environment: environment)
        do {
            try target.cbv2InstallQwen4BatchedAttention(enabled: enabled)
        } catch {
            throw CBv2KVError.backendIneligible(reason: "Qwen4 batching policy is already sealed for this target")
        }
        guard target.cbv2Qwen4BatchedAttentionEnabled == enabled else {
            throw CBv2KVError.backendIneligible(reason: "Qwen4 batching capability could not be installed")
        }
    }

    /// An explicit `DARKBLOOM_QWEN4_BATCHED_QSA` wins: exactly `1` batches,
    /// any other value keeps one row. Unset, the target's own default
    /// applies: exact multirow targets (35B-A3B) batch, Flash-Next keeps one
    /// row. `DARKBLOOM_QWEN4_MULTIROW=0` turns the SDK default off.
    static func qwen4BatchingRequested(
        target: (any CBv2Qwen4BatchCapabilityConfiguring)?, environment: [String: String]
    ) -> Bool {
        if let raw = environment[qwen4BatchedQSAEnvKey] { return raw == "1" }
        return target?.cbv2Qwen4BatchesByDefault ?? false
    }

    static func nativeConcurrentRequestLimit(
        requested: Int,
        model: (any LanguageModel)?,
        environment: [String: String]
    ) -> Int {
        let qwen4 = model is Qwen4ExpModel || model is Qwen4ExpTextModel || model is MLXVLM.Qwen4Exp
        guard qwen4 else { return max(1, requested) }
        let target = model as? any CBv2Qwen4BatchCapabilityConfiguring
        let installedLimit = target?.cbv2Qwen4MaximumBatchRows ?? 1
        return qwen4BatchingRequested(target: target, environment: environment)
            ? min(max(1, requested), installedLimit) : 1
    }

    /// Qwen4 remains single-row unless the native batched-QSA candidate is
    /// explicitly enabled. The provider's outer 1...8 policy still bounds the
    /// requested cap; enabling this candidate does not qualify concurrent serving.
    static func nativeConcurrentRequestLimit(
        requested: Int,
        qwen4: Bool,
        environment: [String: String]
    ) -> Int {
        guard qwen4 else { return max(1, requested) }
        return environment[qwen4BatchedQSAEnvKey] == "1"
            ? min(max(1, requested), CBv2Qwen4BatchPolicy.maximumCandidateRows) : 1
    }

    static let pagedPoolDTypeEnvKey = "DARKBLOOM_CBV2_PAGED_KV_DTYPE"

    /// Paged measurement override: empty/unset means float16; float32 doubles page
    /// bytes. Invalid values throw so a control arm cannot silently run as fp16.
    /// Only resolved-paged builds read this setting; contiguous builds ignore it.
    static func pagedPoolDType(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> DType {
        guard let raw = environment[pagedPoolDTypeEnvKey] else { return .float16 }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "float16": return .float16
        case "float32": return .float32
        default: throw EngineV2ProductionError.invalidPagedPoolDType(raw)
        }
    }

    /// Use the same dtype spelling in configuration and benchmark artifacts.
    static func pagedPoolDTypeName(_ dtype: DType) -> String {
        switch dtype {
        case .float16: return "float16"
        case .float32: return "float32"
        default: return "\(dtype)"
        }
    }

    static let legacyRequestTimeoutEnvKey = "DARKBLOOM_CBV2_LEGACY_REQUEST_TIMEOUT"

    /// Emergency rollback to a single request-lifetime deadline. Only affirmative
    /// values arm it; absence or malformed values retain monotonic phase leases.
    static func legacyRequestTimeoutEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[legacyRequestTimeoutEnvKey] else { return false }
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "1", "true", "yes", "on": return true
        default: return false
        }
    }

    /// Clamp negative capacity to zero and bound the admission ceiling by physical RAM.
    static func clampKVBytesCapacity(
        _ kvBytesCapacity: Int,
        physicalBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        let physicalCap = Int(min(physicalBytes, UInt64(Int.max)))
        return min(max(0, kvBytesCapacity), physicalCap)
    }

    /// Fallback for callers without observed native types; production slots
    /// always supply them. GPT-OSS contiguous owning-full rows are charged as
    /// fp32 by adding their fp16 byte rate once, which over-reserves bf16 rows.
    /// Other contiguous rows retain the nominal rate; overflow saturates safely.
    static func nativeKVBytesPerToken(
        nominalFP16BytesPerToken: Int,
        fp16FullKVBytesPerToken: Int,
        fullRowsUseFP32: Bool
    ) -> Int {
        guard nominalFP16BytesPerToken > 0 else { return 0 }
        guard fullRowsUseFP32 else { return nominalFP16BytesPerToken }
        guard fp16FullKVBytesPerToken >= 0 else { return Int.max }
        let (nativeRate, overflow) = nominalFP16BytesPerToken.addingReportingOverflow(
            fp16FullKVBytesPerToken)
        return overflow ? Int.max : nativeRate
    }

    /// Paged fp32 doubles every row, including sliding windows. This differs from
    /// the full-row-only contiguous adjustment and must reach advertised budgets.
    /// The two adjustments are mutually exclusive on a resolved production backend.
    static func processKVBytesPerToken(
        nominalFP16BytesPerToken: Int,
        fp16FullKVBytesPerToken: Int,
        fullRowsUseFP32: Bool,
        pagedPoolDType: String?
    ) -> Int {
        let base = nativeKVBytesPerToken(
            nominalFP16BytesPerToken: nominalFP16BytesPerToken,
            fp16FullKVBytesPerToken: fp16FullKVBytesPerToken,
            fullRowsUseFP32: fullRowsUseFP32)
        guard pagedPoolDType == pagedPoolDTypeName(.float32) else { return base }
        let (doubled, overflow) = base.multipliedReportingOverflow(by: 2)
        return overflow ? Int.max : doubled
    }
}

extension EngineV2Factory.PrefillGeometry {
    /// The geometry a built scheduler configuration carries.
    init(scheduler: CBv2SchedulerConfig) {
        self.init(
            prefillChunkTokens: scheduler.prefillChunkSize,
            maxBatchedTokensPerStep: scheduler.maxBatchedTokensPerStep,
            soloPrefillStripeTokens: scheduler.soloPrefillStripeTokens,
            bidirectionalMediaPrefillChunkCeiling: scheduler.bidirectionalMediaPrefillChunkCeiling)
    }
}
