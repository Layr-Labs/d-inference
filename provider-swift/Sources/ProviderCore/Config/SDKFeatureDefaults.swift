import Foundation
import Logging
import Metal
import MLXLMCommon
import ProviderCoreFoundation
#if canImport(Darwin)
import Darwin
#endif

/// Provider defaults for feature switches the SDK reads from the process
/// environment (`libs/mlx-swift-lm` keeps every one of them opt-in).
///
/// An operator value always wins: a switch the environment (the shell, or the
/// LaunchAgent plist, which forwards each key) sets to a non-empty value is the
/// SDK's to read. For boolean switches `<KEY>=0` is the kill switch and restores 0.10.12's
/// behaviour on every model, and `1` turns a switch on for every model. A switch
/// left unset (or empty) follows this release's evidence, on only where it was
/// measured in its ON state:
///
/// - Per build: the slot factory turns `constraintSpansBuilds`,
///   `grammarMTPBuilds`, `nativeGrammarMTPBuilds`, `penaltyRowBuilds`, `repetitionPenaltyRowBuilds` and
///   `stopStringRowBuilds` on in that engine's
///   `CBv2MTPConfig` (`applyMTPDefaults`), and by model type Qwen4-35B-A3B's
///   grammar MTP (`qwen4GrammarMTPModelTypes`); `NativeReasoningBudget.isEnabled(for:)` admits
///   budgets for `reasoningBudgetFamilies` only.
/// - Process-wide (`onByDefault`, for what the SDK reads with no per-model
///   hook): set in every `darkbloom` process at the `main.swift` entry, before
///   any command runs. A key a `darkbloom` process injected, including a
///   parent's (`injectedMarkerKey`), is never the operator's: it is not written
///   into a service plist (`LaunchAgent.passthroughEnvironment`), so an
///   installed service follows the running release's defaults.
/// - Per start (`shippingProfile`): a start that serves one Qwen4-35B-A3B
///   model on a profiled GPU sets that GPU's measured settings at the same
///   point, over chip defaults for the same keys, recorded in the same marker.
///   That process then loads no other model (`shippingProfileRefusal`). A
///   start that may serve the A3B beside other models gives it the settings
///   that can reach it alone (`sharedShippingProfile`), and loads them all.
public enum SDKFeatureDefaults {
    /// #2090 / SDK #408: Gemma quoted numeric tool arguments typed by the
    /// schema. One process-wide parser switch (`GemmaFunctionParser`).
    static let gemmaQuotedNumbers: [String] = ["DARKBLOOM_GEMMA_SCHEMA_COERCION"]

    /// #2101 / SDK #413: MTP drafting through free Qwen reasoning and text
    /// spans. A build is an exact model id, lowercased (`matches`).
    static let constraintSpansBuilds: Set<String> = ["eigenlabs/qwen3.8-27b-4bit-mtp"]

    /// Constraint spans on the served Inkling 2 Mini identities while its
    /// `auto` tool grammar is on (`InklingAutoToolGrammar`): a tool request's
    /// thoughts and answers draft, its calls do not. That grammar is Inkling
    /// 2's only free-span constraint, so with it off this turns on nothing.
    /// Exact served ids, as `penaltyRowBuilds`.
    static let inklingGrammarSpansBuilds: Set<String> = Inkling2ModelIdentity.servedModelIDs

    /// SDK #409: grammar-aware MTP verification of constrained rows, on a
    /// listed build only where constraint spans are on (measured together).
    static let grammarMTPBuilds: Set<String> = ["eigenlabs/qwen3.8-27b-4bit-mtp"]

    /// Grammar-aware MTP for Qwen4-35B-A3B, by model type (`qwen4_moe`,
    /// `qwen4_moe_text`; Flash-Next's `qwen4_exp` is not among them), where
    /// constraint spans are on (the argument grammar turns them on for these
    /// types): its constrained rows (held tool-call frames, constrained
    /// answers) draft, and each verified position is sampled under the row's
    /// grammar. Its own switch (`qwen4GrammarMTPKey`, in `Qwen4KillSwitches`)
    /// beside the shared `DARKBLOOM_CBV2_MTP_GRAMMAR`: off wins. It is on only
    /// while neither is `0`, and the shared switch's `1` never overrides this
    /// one's `0`. Unset and `1` are the same here (on for these types) and
    /// reach no other model.
    static let qwen4GrammarMTPModelTypes: Set<String> = ToolArgumentGrammar.defaultModelTypes
    static let qwen4GrammarMTPKey = "DARKBLOOM_QWEN4_MTP_GRAMMAR"

    /// Whether the Qwen4 grammar-MTP switch is thrown (`0`, `false`, `no`,
    /// `off`, trimmed, any case: `Qwen4KillSwitches`' spelling) in the slot's
    /// environment or the process's. Either one thrown turns it off.
    static func qwen4GrammarMTPKilled(environment: [String: String],
                                      processEnvironment: [String: String]) -> Bool {
        guard let entry = Qwen4KillSwitches.byKey[qwen4GrammarMTPKey] else { return false }
        return [environment, processEnvironment].contains { $0[qwen4GrammarMTPKey].map(entry.restores) ?? false }
    }

    /// Stop-string MTP rows for Qwen4-35B-A3B, by model type (`qwen4_moe`,
    /// `qwen4_moe_text`; Flash-Next's `qwen4_exp` is not among them): rows with
    /// `stop` strings draft, and the round's finalize confirms committed tokens
    /// one at a time through the row's detokenizer, ending the row at the first
    /// match as ordinary decode does (the SDK's `stopStringSpeculation`). Its
    /// own switch (`qwen4StopStringMTPKey`, in `Qwen4KillSwitches`): `0` keeps
    /// these rows target-only for Qwen4 alone. The process-wide
    /// `DARKBLOOM_MTP_STOP_STRING_ROWS=0` still wins inside the SDK. Unset and
    /// `1` are the same here (on for these types) and reach no other model.
    static let qwen4StopStringMTPModelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]
    static let qwen4StopStringMTPKey = "DARKBLOOM_QWEN4_MTP_STOP_STRINGS"

    /// Whether the Qwen4 stop-string MTP switch is thrown (`0`, `false`, `no`,
    /// `off`, trimmed, any case) in the slot's environment or the process's.
    static func qwen4StopStringMTPKilled(environment: [String: String],
                                         processEnvironment: [String: String]) -> Bool {
        guard let entry = Qwen4KillSwitches.byKey[qwen4StopStringMTPKey] else { return false }
        return [environment, processEnvironment].contains { $0[qwen4StopStringMTPKey].map(entry.restores) ?? false }
    }

    static func qwen4StopStringMTPOn(modelType: String?, environment: [String: String],
                                     processEnvironment: [String: String]) -> Bool {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              qwen4StopStringMTPModelTypes.contains(type) else { return false }
        return !qwen4StopStringMTPKilled(environment: environment, processEnvironment: processEnvironment)
    }

    /// `DARKBLOOM_GEMMA_MTP_JSON_DRAFTS`: `1` lets the JSON answers of
    /// `gemma-4-26b-qat-4bit` draft (`GemmaJSONAnswerConstraint`) while two or
    /// more requests write, their masks drawn in the verify step; `2` lets one
    /// that writes alone draft too, whose plain step rounds differently from a
    /// verify step (`CBv2MTPConfig.constrainedRowsDraftOnlyInCompany`), so it
    /// counts only with the exact rounds of `gemmaExactJSONKey`; without them it
    /// drafts nothing and the load line names it. Only
    /// constraints with a pure preview take part
    /// (`constrainedSpeculationNeedsPreview`): a tool grammar's row stays
    /// target-only. An operator's `DARKBLOOM_CBV2_MTP_GRAMMAR` wins. Off by
    /// default; read once per process.
    enum GemmaJSONDrafts { case off, inCompany, always, refused }
    static let gemmaJSONDraftsKey = "DARKBLOOM_GEMMA_MTP_JSON_DRAFTS"
    /// Read by the SDK, which takes exactly `1` (`Gemma4CBv2MTPDrafter.exactJSONKey`).
    static let gemmaExactJSONKey = "DARKBLOOM_GEMMA4_MTP_EXACT_JSON"
    static let gemmaJSONDraftsRefusal = "\(gemmaJSONDraftsKey)=2 IGNORED, it needs \(gemmaExactJSONKey)=1"
    static let gemmaJSONDrafts: GemmaJSONDrafts = gemmaJSONDraftsSetting(
        ProcessInfo.processInfo.environment[gemmaJSONDraftsKey],
        exact: ProcessInfo.processInfo.environment[gemmaExactJSONKey])
    static func gemmaJSONDraftsSetting(_ value: String?, exact: String?) -> GemmaJSONDrafts {
        switch value?.trimmingCharacters(in: .whitespaces) {
        case "1": .inCompany
        case "2": exact == "1" ? .always : .refused
        default: .off
        }
    }

    /// Exact catalog model id for Qwen 3.6 35B-A3B (`qwen3_5_moe` +
    /// `Qwen35InlineMTPAssistant`).
    static let qwen36CatalogModelID = "qwen3.6-35b-a3b-vl-mtp-mxfp8"

    /// Opt-in (default OFF pending M5 GPU parity/throughput qualification)
    /// per-build MTP gates for `qwen3.6-35b-a3b-vl-mtp-mxfp8`:
    /// - `qwen36StopStringMTPKey`: sets `CBv2MTPConfig.stopStringSpeculation`
    ///   (global `DARKBLOOM_MTP_STOP_STRING_ROWS=0` still wins in the SDK).
    ///   Works alongside Qwen 3.6's card default `presence_penalty = 1.5` on
    ///   unconstrained rows (`penaltyRowBuilds` already covers Qwen 3.6).
    /// - `qwen36ConstraintSpansKey`: sets `CBv2MTPConfig.freeSpanSpeculation`
    ///   unless global `DARKBLOOM_CONSTRAINT_SPANS` is set (`0` still wins).
    /// - `qwen36GrammarMTPKey`: sets `CBv2MTPConfig.constrainedSpeculation`
    ///   where `freeSpanSpeculation` is on and global `DARKBLOOM_CBV2_MTP_GRAMMAR`
    ///   is unset (`0` still wins). Note: in the pinned SDK (`90b372e05`),
    ///   `EngineLoopV2.mtpPenaltiesEligible` still excludes constrained rows
    ///   carrying non-zero presence/frequency penalty, so constrained Qwen 3.6
    ///   rows draft when `presence_penalty == 0` until the SDK lifts that gate.
    static let qwen36StopStringMTPKey = "DARKBLOOM_QWEN36_MTP_STOP_STRINGS"
    static let qwen36ConstraintSpansKey = "DARKBLOOM_QWEN36_MTP_CONSTRAINT_SPANS"
    static let qwen36GrammarMTPKey = "DARKBLOOM_QWEN36_MTP_GRAMMAR"

    private static let qwen36OptInOnWords: Set<String> = ["1", "true", "yes", "on"]

    /// Whether an explicit Qwen 3.6 opt-in key is enabled for `modelId`.
    /// Default OFF when unset or empty; only exact `qwen36CatalogModelID`
    /// matches. Slot `environment` takes precedence over `processEnvironment`
    /// when non-empty so an explicit slot-level `0`/`off` overrides a process
    /// opt-in.
    static func qwen36OptInEnabled(
        _ key: String, modelId: String,
        environment: [String: String], processEnvironment: [String: String]
    ) -> Bool {
        guard modelId == qwen36CatalogModelID else { return false }
        for source in [environment, processEnvironment] {
            if let raw = source[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !raw.isEmpty {
                return qwen36OptInOnWords.contains(raw)
            }
        }
        return false
    }

    /// SDK #409 on a native page bank, which has no constraint spans:
    /// GLM-5.3-Flash, measured without them, under both of its ids (the
    /// coordinator's catalog id and the local opt-in's repository).
    static let nativeGrammarMTPBuilds: Set<String> = [
        GLM5NextCoordinatorServing.catalogModelID.lowercased(),
        GLM5NextLocalQualification.modelID.lowercased(),
    ]

    /// SDK penalty-aware MTP verification: rows with a presence/frequency
    /// penalty speculate with exact acceptance on the catalog Qwen 3.5/3.6
    /// builds (card default presence 1.5), the catalog Gemma 4 26B QAT
    /// build and the served Inkling 2 Mini identities (requests that send a
    /// penalty). Repetition penalty rows follow `repetitionPenaltyRowBuilds`.
    /// The SDK's process kill switch `DARKBLOOM_MTP_PENALTY_ROWS=0` still wins.
    /// Exact catalog ids (case-sensitive, like `qwen35CardModelTypes`).
    static let penaltyRowBuilds: Set<String> = Set(
        [EngineV2SamplingDefaults.qwen35NineBModelID, MTPAcceptancePolicy.gemmaQATModelID]
    ).union(MTPAcceptancePolicy.qwen35CatalogMoEModelIDs).union(Inkling2ModelIdentity.servedModelIDs)

    /// SDK repetition-penalty MTP rows: rows with `repetition_penalty != 1`
    /// speculate with exact acceptance on the same builds as presence/frequency
    /// rows (every one drafts with target-prefix acceptance). The verifier
    /// penalizes each draft position over the last `repetitionContextSize`
    /// tokens of prompt, confirmed output and the drafts before it, as ordinary
    /// decode does. The SDK's process kill switch
    /// `DARKBLOOM_MTP_REPETITION_PENALTY_ROWS=0` still wins. Exact catalog ids.
    static let repetitionPenaltyRowBuilds: Set<String> = penaltyRowBuilds

    /// SDK stop-string MTP rows: rows with `stop` strings speculate on the
    /// catalog Gemma 4 26B QAT build and the served Inkling 2 Mini identities;
    /// the round's finalize confirms committed tokens one at a time through
    /// the row's detokenizer (Inkling's answer-channel stop scope included)
    /// and ends the row at the first match (ordinary decode semantics). The
    /// SDK's process kill switch `DARKBLOOM_MTP_STOP_STRING_ROWS=0` still
    /// wins. Exact catalog ids.
    static let stopStringRowBuilds: Set<String> = Set([MTPAcceptancePolicy.gemmaQATModelID])
        .union(Inkling2ModelIdentity.servedModelIDs)

    /// SDK logprob MTP rows: rows that request logprobs speculate on Inkling 2
    /// Mini, whose verify windows are row-exact, so each committed token's
    /// logprobs (taken from the verify window) equal drafter-off's bit for
    /// bit. The SDK applies it only under exact acceptance on a
    /// `.rectangularExact` target. The SDK's process kill switch
    /// `DARKBLOOM_MTP_LOGPROB_ROWS=0` still wins. Exact served ids.
    static let logprobRowBuilds: Set<String> = Inkling2ModelIdentity.servedModelIDs

    /// SDK logit-bias MTP rows: rows with a `logit_bias` speculate on Inkling 2
    /// Mini. Every verify position adds the row's bias before its other
    /// transforms, as ordinary decode does, so committed tokens equal
    /// drafter-off's; such rows accept exactly. The SDK's process kill switch
    /// `DARKBLOOM_MTP_LOGIT_BIAS_ROWS=0` still wins. Exact served ids.
    static let logitBiasRowBuilds: Set<String> = Inkling2ModelIdentity.servedModelIDs

    /// #2099 / SDK #411: `reasoning.max_tokens` budgets, per family.
    static let reasoningBudgetFamilies: Set<NativeReasoningBudget.Family> = [.nemotronSuper, .mimoV26]

    /// The process-wide switches. With a budget family listed, the budget
    /// switch is set too, so every engine accepts budget rows; only
    /// `NativeReasoningBudget.isEnabled(for:)` admits a request's budget.
    public static let onByDefault: [String] =
        gemmaQuotedNumbers + (reasoningBudgetFamilies.isEmpty ? [] : [NativeReasoningBudget.environmentKey])
        + gemmaReopenedThoughts + finishingPromptLane + topKFirst + qwen4DecodeTextPositions
        + qualifiedProviderDefaults

    // Promote independently after paired parity, performance and rollback proof.
    // Only enabled entries enter the launch plan. The feature readers retain
    // their model, negotiation, vocabulary and checkpoint eligibility checks.
    // Keep retired keys here with false so older parents' marked values can be cleared.
    static let providerPromotions: [String: Bool] = [
        "DARKBLOOM_COMPACT_FRAMING": false,

        "DARKBLOOM_CORESIDENCY_MM": false,

        "DARKBLOOM_GEMMA4_NATIVE_ENCODER": false,

        "DARKBLOOM_GPTOSS_DECODE_STEPS_BETWEEN_CHUNKS": false,

        "DARKBLOOM_HARDWARE_TELEMETRY": false,

        "DARKBLOOM_PREFIX_CACHE_SSD_DUPLICATE_IDENTITY_CACHE": false,

        "DARKBLOOM_PREFIX_CHECKPOINT_GENERATED": false,

        "DARKBLOOM_QWEN4_DETOK_BATCH": false,

        "DARKBLOOM_QWEN4_NEAR_END_CHECKPOINT": false,

        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD": false,
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW": false,
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE": false,

        "DARKBLOOM_UNIFIED_MEMORY_BUDGET": false,
    ]
    static let qualifiedProviderDefaults = providerPromotions.compactMap { $0.value ? $0.key : nil }.sorted()

    /// #2089 / SDK #407: reopened Gemma 4 thoughts go to reasoning and stray
    /// closes are absorbed. One process-wide parser switch
    /// (`StreamingGemma4ReasoningParser`), with no per-model hook.
    static let gemmaReopenedThoughts: [String] = ["DARKBLOOM_GEMMA_REOPENED_THOUGHTS"]

    /// SDK #565: a waiting text prompt whose remainder fits the step's chunk is
    /// admitted beside a prompt that is mid-prefill
    /// (`CBv2SchedulerConfig.finishingPromptsPassPartialCap`), on every engine
    /// without a fixed prefill chunk grid; the SDK reads it once per process.
    /// Measured on Gemma 4 (M5 Ultra): a short prompt's first token behind a
    /// long prefill 4.26 -> 0.80 s, the long prompt's +1.6 %. Greedy output can
    /// differ at near-ties when prompts share a step (2 of 17 there), the same
    /// class as arrival-timing variation.
    static let finishingPromptLane: [String] = ["DARKBLOOM_CBV2_FINISHING_PROMPT_LANE"]

    /// SDK #564: a sampled row whose top-k is at most 1,024 sorts only its
    /// candidates (`LogitsPipelineV2.topKFirstEnabled`); the SDK reads it once
    /// per process. Measured on M5 Ultra: Gemma 4 sampled decode +1.7 % with
    /// identical greedy and seeded output, Inkling 2 Mini +1-2 %.
    static let topKFirst: [String] = ["DARKBLOOM_CBV2_TOPK_FIRST"]

    /// SDK #590: Qwen4-35B-A3B decode steps of requests that carry positions
    /// (an image or a video anywhere in the prompt, an earlier turn's
    /// included) pass them in the canonical text form instead of broadcast to
    /// three M-RoPE planes (`EngineLoopV2.qwen4DecodeTextPositions`); the SDK
    /// reads it once per process. Measured in our tests (3 repeats):
    /// such rows decode 2.9-4.2x faster at 1-3 running, mixed batches 2.3-2.7x,
    /// with identical tokens; text-only batches unchanged. `0` restores the
    /// broadcast form.
    static let qwen4DecodeTextPositions: [String] = ["DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS"]

    /// Inkling 2 Mini's DSpark drafter runs each row's draft block over its own
    /// context instead of padding every row's context to the longest
    /// (`Inkling2DSparkDrafter.rowBlocksEnabled`); the SDK reads it once per
    /// process and it touches no other model. Measured on an M5 Ultra (live
    /// 0.10.20, drained): four rows with 32K-token prompts decode 1.16x per
    /// row (19.2 -> 22.2 tok/s; run-to-run noise 0.02); a lone long prompt
    /// and four short ones are unchanged (1.02x, 1.00x). On by default as part
    /// of the small drafter (`inklingDrafterSettings`).
    static let inklingRowBlocks: [String] = ["DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS"]

    /// Gemma 4's checked M5 decode kernels (`DARKBLOOM_GEMMA4_FUSED_NORMS`, read
    /// once per process by the SDK: norm chains, the paged attention prologue,
    /// expert routing, GeGLU and the expert sum) together with early layer
    /// submission for the Gemma 4 26B QAT engine (`DARKBLOOM_GEMMA_LAYER_SUBMIT`,
    /// which `GemmaLayerSubmission` limits to that build on M5 Ultra, Max or Pro).
    /// Measured together on an M5 Ultra (the signed 0.10.21 release, drained,
    /// 3 interleaved starts each, a chat mix at 1, 2 and 4 streams): median
    /// decode 1.27x at one stream, 1.13x at two and 1.09x at four; time to
    /// first token no slower (1 to 3 % lower); greedy output identical, seeded sampled output
    /// identical. Max qualifies the fused kernels without early layer submission.
    private static let gemmaFusedNorms = "DARKBLOOM_GEMMA4_FUSED_NORMS"
    static let gemmaFusedDecode = [gemmaFusedNorms, "DARKBLOOM_GEMMA_LAYER_SUBMIT"]

    /// Retained in `injectableKeys` so a child spawned by a 0.10.26 parent
    /// (which injected `=2` on M5 Max/Ultra) strips the inherited value while
    /// preserving an operator's explicit override. With batched cohort prefold,
    /// 16-row exact-divisor TileQMV, prefix draft logits, and load-time warmup
    /// (`mlx-swift-lm` #596), concurrent Qwen4-35B-A3B MTP (`B=1...4`) beats
    /// plain decode on M5 Max (+14.6% to +38.1% Dec 4; +14.6% to +41.6% Dec 7
    /// oQ4e) with bit-identical tokens, so no chip caps it below the SDK default.
    static let qwen4CohortRowsKey = "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS"

    /// Gemma 4's row-mapped prompt kernel for experts stored in groups of 32
    /// (`DARKBLOOM_GEMMA4_NAX_GROUP32`, read once per process by the SDK), the
    /// layout of every expert in the 26B QAT build; without it only groups of 64
    /// take that kernel. Measured on an M5 Ultra (signed 0.11.0, assistant
    /// attached, prefix caches off, two starts each way): first token 7 to 9 %
    /// sooner on lone prompts of 800 to 12,000 tokens; whole request 1 to 5 %
    /// faster alone, 3 % with two 2,700-token prompts at once and 5 % with four.
    /// Greedy output of 30 lone prompts identical, and the kernel's bytes match the
    /// stock route (`Gemma4RowMappedNAXGroup32ProductionParityTests`).
    static let gemmaGroup32Experts = "DARKBLOOM_GEMMA4_NAX_GROUP32"

    /// Inkling 2's prepared prompt projections read the prompt's length at run
    /// time instead of compiling a kernel for each one (SDK-read, once per
    /// process). Outputs have the same bits. Off on an M3 Ultra only, whose
    /// kernel list was recorded without it.
    static let inklingAnyPromptLengthKey = "DARKBLOOM_INKLING2_PREP_ANY_LENGTH"

    /// A restored prompt's byte planes joined by the element
    /// (`SSDLosslessChunkCodec.joinPlanes`); the provider reads it for each
    /// model's store. Measured on an M5 Ultra (Qwen4-35B-A3B, file not in
    /// memory, off/on/on/off): first token 129 to 99 ms with 4,096 restored
    /// tokens, 196 to 137 with 12,288, a third sooner from 45,056 on (Gemma 4 a
    /// tenth with 162,816, else level); answers identical.
    static let fastRestorePlanes = SSDPrefixCachePolicy.fastPlanesFlag

    /// A start that serves nobody yet reads its models sooner (`StartupWeightReading`,
    /// read by the provider): the next model's files while the model before it
    /// checks itself, and 16 arrays at a time instead of 4.
    static let startupReadsSooner = [StartupWeightReading.earlyReadKey, StartupWeightReading.manyReadersKey]

    /// A start that serves Darkbloom is ready sooner after an update: each chosen
    /// model is read in full once, a listed file is checked by its parts, and
    /// `tokenizer.json` is read with yyjson. Read by the provider. No check is left out.
    /// Off unless asked for: the kernel list beside that read (`RegistrationRead`), which
    /// makes the read itself longer. Without it `StartupModelReads` does nothing, and a
    /// start that serves Darkbloom keeps weights only from a read its load makes itself.
    static let startupReadsOnce = [
        StartupReadOnce.environmentKey, StartupModelReads.environmentKey,
        StartupWeightReading.weightsInPlaceKey, KnownWeightFiles.environmentKey, FastTokenizerJSON.environmentKey,
    ]

    static let m5UltraOnly: [String] =
        gemmaFusedDecode + [gemmaGroup32Experts] + [inklingAnyPromptLengthKey]
            + [fastRestorePlanes] + startupReadsSooner + startupReadsOnce

    /// Inkling 2's small output head while it checks drafts of a request with
    /// thinking off, whose thought opener is banned by a logit bias. Read by
    /// Inkling 2's own files alone; tokens are unchanged.
    static let inklingBannedTokenHeadKey = "DARKBLOOM_INKLING2_CERTIFIED_BAN"

    /// What an M3 Ultra adds to every chip's switches.
    static let m3UltraOnly: [String] = [inklingBannedTokenHeadKey]

    /// Inkling 2's speed settings on every chip but the two Ultras, whose kernel
    /// lists were recorded with the settings `chipScopedOnByDefault` gives them.
    /// Which Macs may serve Inkling 2 is decided by the catalog's `min_ram_gb`.
    static let inklingOnOtherChips: [String] =
        inklingDrafterKeys + [inklingAnyPromptLengthKey, inklingBannedTokenHeadKey]

    /// Inkling 2's draft count by a fixed price table instead of measured time. The
    /// prices are the two Ultras' and it never goes below two drafts, so a chip whose
    /// speed nobody measured goes on measuring, down to none where drafts do not pay.
    /// The small head beside a ban goes with it: the engine offers the head to a round
    /// with drafts only while their count is fixed.
    static let inklingFixedCount: Set<String> = [
        Inkling2MTPProfilePolicy.fixedDraftKey, "DARKBLOOM_INKLING2_ADAPTIVE_DEPTH", inklingBannedTokenHeadKey,
    ]

    /// `0` gives Inkling 2 its full output layer. A repair, so
    /// `DARKBLOOM_FASTER_0113=0` leaves it on.
    static let inklingOutputHeadKey = "DARKBLOOM_INKLING2_CERTIFIED_HEAD"

    /// Inkling 2's joined layer step with 32 outputs in a threadgroup, which adds up
    /// inside one SIMD group. With 8 or 16 it stores matrix products in threadgroup
    /// memory and reads them behind a SIMD-group barrier, an order Metal's rules do
    /// not promise. An M5 has given the same words that way; other chips start with this.
    /// A repair, so `DARKBLOOM_FASTER_0113=0` leaves it on; `0` takes it back.
    static let inklingLayerOutputsKey = "DARKBLOOM_INKLING2_MIXDOWN_OUTS"
    static let inklingLayerOutputs = "32"

    /// Inkling 2's small drafter loads its attention's matrices from the cache itself
    /// instead of copying them into threadgroup memory first. A repair for the same
    /// chips; only drafts could differ, and every draft is verified exactly.
    static let inklingDrafterDirectKey = "DARKBLOOM_INKLING2_DSPARK_SDPA_DIRECT"
    static let inklingBeforeM5 = [inklingLayerOutputsKey, inklingDrafterDirectKey]

    /// `keys` for a GPU without a 64-bit atomic maximum. The small output head's
    /// programs need one, and Apple's compiler refuses to build them without it.
    /// Inkling 2 takes the full output layer instead, and its rounds the draft count
    /// that measured time picks: the fixed one belongs to the small head.
    static func withoutAtomicMaximum64(_ keys: [String]) -> [String] {
        keys.filter { !inklingFixedCount.contains($0) } + [inklingOutputHeadKey]
    }

    /// Whether the GPU has a 64-bit atomic maximum: from an M2 on (Apple's Metal
    /// Feature Set Tables, family Apple8). Any other chip's GPU is asked. No answer
    /// means no: the full output layer runs everywhere.
    static func hasAtomicMaximum64(chipName: String, gpu: () -> Bool?) -> Bool {
        switch parseChipIdentity(chipName).0 {
        case .m2, .m3, .m4, .m5, .m6: return true
        case .m1, .unknown: return gpu() ?? false
        }
    }

    /// One shipping-profile setting: the value the profile sets and the value
    /// an operator sets to roll that one key back, which reaches an installed
    /// service wherever it differs from the value. A rollback reproduces the
    /// key's unset behaviour given the rest of the profile unless its entry says
    /// otherwise; one equal to the value marks a key the profile pins at a value
    /// that behaves as unset.
    struct ShippingSetting: Sendable, Equatable {
        let key: String
        let value: String
        let rollback: String
    }

    /// Qwen4-35B-A3B on M5 Ultra: the measured three-prompt overlap policy
    /// (three partial prefills on the 2,048 grid in 6,208-token steps) with
    /// its kernel, MTP and scheduling settings, the wide sparse selector with
    /// key-major three-row scores and deferred recurrent commits; the copy
    /// head keeps the SDK default (no wait). Both prefix caches stay at their
    /// defaults; the measurement turned them off only to keep runs repeatable.
    /// An operator's value for any key wins over the profile. Prompt replay
    /// comes from the SDK's default, never from
    /// `DARKBLOOM_QWEN4_MTP_SKIP_PROMPT_REPLAY`: any value of that key turns
    /// off three-row drafts. The n-gram table keeps the SDK's per-type
    /// residency, so `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` and the `provider.toml`
    /// residency map still decide it. Union arms join after their own
    /// measurement.
    static let qwen4A3BUltraSettings: [ShippingSetting] = [
        // Long prompts one at a time in arrival order, short ones first; `0`
        // reads up to three side by side.
        ShippingSetting(key: "DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_CBV2_FILTERED_DRAW", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS", value: "3", rollback: "1"),
        ShippingSetting(key: "DARKBLOOM_CBV2_MTP_ACCOUNTING", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_CBV2_MTP_COLD_REFRESH", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_CBV2_MTP_FIXED_DEPTH_GATE", value: "0", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_CBV2_SHARED_INDEX_RAMP", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_CBV2_STEP_TOKENS", value: "6208", rollback: "2048"),
        ShippingSetting(key: "DARKBLOOM_CBV2_TOPK_ROWS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_MTP_DEFER_RECURRENT_COMMIT", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE", value: "2048", rollback: "4096"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_ATTENTION_PLACES", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_CACHE_ATTENTION", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_CACHE_ATTENTION_ALONE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_COHORT_MIXER_ROWS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_COHORT_ONE_WINDOW", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_COHORT_WINDOW_ROWS", value: "9", rollback: "4"),
        // Two turns per 2,048 chunk where the A3B is served alone, as in 0.11.0:
        // with one, a short request beside a 40,000-token prompt finished later.
        // Beside other models it takes one (`sharedShippingValues`).
        ShippingSetting(key: "DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS", value: "2", rollback: "1"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_DENSE_WINDOW_1K", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_DRAFT_LIST_FUSED", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_DRAFT_RESCORE_FAST", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_DRAFT_RESCORE_FUSED", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_DRAFT_RESCORE_PANEL", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_DRAFT_RESCORE_TILES", value: "0", rollback: "0"),
        // The SDK's readers disagree on unset (some take it as on, others as
        // off), so no value reproduces it; `0` turns every reader off.
        ShippingSetting(key: "DARKBLOOM_QWEN4_EXACT_SHARED_GATE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_FINAL_HC_ROWS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_FUSED_OUTPUT_SUMS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_GDN_MULTIROW_DEFERRED", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_GDN_W23_VEC", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_HC_DOWN_16K", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_HC_FOLD_OPT", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_HC_PAIR_FIXED", value: "1", rollback: "0"),
        // The SDK takes this path only at exactly `1`; unset and `0` leave it off.
        ShippingSetting(key: "DARKBLOOM_QWEN4_HC_PREFILL_NAX", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_HC_PREFILL_NAX_RACE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_HOST_INDEX_INTEGERS", value: "1", rollback: "0"),
        // The first word of a request with seven photos about 80 ms sooner, same features.
        ShippingSetting(key: "DARKBLOOM_QWEN4_IMAGE_PIPELINE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_INDEX_QUERY_NARROW_SG1", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_JOINT_INDEX", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_JOINT_KV", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MAGIC_PROMPT_EXPERT", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MIXED_LONG_ROWS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MOE_DOWN_SB", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MOE_FRONT_WORDS_COMPACT", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MOE_ROUTE_ONCE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_BY_DRAFTER", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_COHORT_DRAFT_LISTS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_COHORT_SECOND_DRAFT", value: "0.65,0", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_COHORT_SMALL_PLAN_CAP", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_COPY_PACK", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_COPY_REALIGN_CONTIGUOUS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_COPY_REALIGN_LONG_MIN", value: "28", rollback: "28"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_COPY_STEP", value: "5", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_COPY_STEP_ALONE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_COPY_STEP_MATCH", value: "4", rollback: "6"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_DENSE_HISTORY", value: "16384", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_DEPTH_POLICY", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_DRAFTS_SUBMITTED_ONCE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_DRAFT_PICK", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_FIXED_DEPTH", value: "3", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_FUSE_EMBED_NORMS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_FUSE_FC_LOWGPR", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_FUSE_FINAL_HC_RESIDUAL", value: "1", rollback: "0"),
        // A request that follows a grammar (tool call, JSON answer) drafts in a
        // group of three or more too; `0` stops drafts for the whole group.
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_GRAMMAR_STEP_MASKS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_HISTORY_IN_TURN", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_NEXT_STATE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_PAIR_DEDUP_HEAVY_FIRST", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_PAIR_FILL", value: "2", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_PAIR_FILL_AFTER", value: "1", rollback: "0"),
        // Unset, the SDK leads by 19 layers and starts all but two of the lead's
        // layers beside the round: 19 of the profile's 21.
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_PAIR_LEAD", value: "21", rollback: "19"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_PAIR_LEAD_BESIDE", value: "18", rollback: "19"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_PAIR_LEAD_LATE", value: "1", rollback: "1"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_PAIR_LEAD_WEAVE_EVERY", value: "3", rollback: "2"),
        // No exact rescoring, pinned against a later SDK default; `8`
        // restores the overlap measurement's rescoring.
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_RESCORE_K", value: "0", rollback: "8"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_MTP_ROUTE_ONCE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PACKED_HEAD_COMPACT", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PACKED_HEAD_GROUPS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PACKED_HEAD_R1", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PAIR_QSA_8X3X2", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PAIR_QSA_SUMS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PFMOE_AHEAD", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PFMOE_AHEAD_DOWN", value: "1ec", rollback: "1ec"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PFMOE_AHEAD_UP", value: "3ec", rollback: "3ec"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PFMOE_AHEAD_V2", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PFMOE_REGFAST_VEC", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PFMOE_REG_FAST_WIDE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PFMOE_SPLIT_EARLY", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PFMOE_WIDE_EARLY", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PLANE_HEAD_COHORT", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PLANE_HEAD_FP16", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PLANE_HEAD_PAIR8", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PLANE_V3_F16", value: "1", rollback: "0"),
        // Prompts over 2,048 tokens, only measured together: the prompt pair
        // alone is slower from 4,097 to 6,143 tokens.
        ShippingSetting(key: "DARKBLOOM_QWEN4_PREFILL_SHORT_RANGE_AHEAD", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PROMPT_PAIR", value: "1", rollback: "0"),
        // The longest last piece, in tokens, also read together while other
        // requests write. Their one shared step grows by it, about 0.05 s here.
        ShippingSetting(key: "DARKBLOOM_QWEN4_PROMPT_PAIR_BESIDE", value: "640", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PROMPT_PAIR_IMAGES", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PROMPT_ROOM_MS", value: "200", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PROMPT_TAIL_1ROW_COALESCED", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_PROMPT_TAIL_1ROW_ROLL2", value: "1", rollback: "0"),
        // Key-major scores for three-row plans (`Qwen4ExpWideSelect.keyMajorRequested`): needs the
        // wide selector at exactly `1` and neither `DARKBLOOM_QWEN4_PLAIN_LONGCTX_STACK` nor
        // `DARKBLOOM_QWEN4_QSA_BLOCK_BITMAP`; one-row decode is unchanged.
        ShippingSetting(key: "DARKBLOOM_QWEN4_QSA_B3_K_FIRST", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_QSA_PAIR8_SDPA", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_QSA_POOLED_KEY_KERNEL", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_QSA_QK_FAST", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_QSA_ROWS_WIDE_BN", value: "8", rollback: "32"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT_W4", value: "race", rollback: "0"),
        // Eight-key subtiles for the decode wide scorer (more warps at long
        // context, same score bits); `32` is the parent kernel.
        ShippingSetting(key: "DARKBLOOM_QWEN4_QSA_WIDE_BN", value: "8", rollback: "32"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_RECURRENT_SPEC_CACHE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_RESCORE_CONF", value: "stock", rollback: "stock"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK", value: "1", rollback: "1"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SELECTED_KV_VIEWS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SELECT_TILES", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SHORT_ATTENTION_CODE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SINGLE_DEDUP_FRONT", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SINGLE_TAIL_TGP", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SMALL_MIXER_2", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SMALL_MIXER_3", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SPACING_IN_TEXT", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SPARSE_BATCH_OPT", value: "pipe", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_VERIFY_FIRST_MIXER_SUBMIT", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_VERIFY_TILE8_W23_OUT", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_VISION_ROTATED_QKV", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_WAVE6_KERNEL_PINS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_WAVE6_PREFOLD_HEAD_SKIP", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_WEIGHT_WARM_FOUR_ONLY", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_QWEN4_WIRED_LIMIT", value: "1", rollback: "0"),
        ShippingSetting(key: "MLXFAST_QWEN4_HC_PAIRS", value: "1", rollback: "1"),
        ShippingSetting(key: "MLXFAST_QWEN4_HC_SHORT_HOST", value: "1", rollback: "1"),
        ShippingSetting(key: "MLXFAST_QWEN4_HC_WINDOW", value: "1", rollback: "1"),
        ShippingSetting(key: "MLXFAST_QWEN4_ROUTER_MT", value: "1", rollback: "1"),
        ShippingSetting(key: "MLX_ENABLE_TF32", value: "0", rollback: "1"),
    ]

    /// The Qwen4-35B-A3B profile's settings that reach any other model in the
    /// same process: MLX reads `MLX_ENABLE_TF32` once for every float32
    /// product; the SDK reads the MTP keys once for every MTP engine; the
    /// provider reads the step budget and partial-prefill cap for every slot;
    /// the wired limit stays installed once the A3B loads. The rest are read
    /// on Qwen4 paths only, except `DARKBLOOM_CBV2_MTP_FIXED_DEPTH_GATE`, whose
    /// profile value `0` is the SDK's unset. A refusal names the ones its
    /// process set (`shippingProfileRefusal`).
    static let processWideShippingKeys: [String] = [
        "DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS", "DARKBLOOM_CBV2_MTP_ACCOUNTING", "DARKBLOOM_CBV2_MTP_COLD_REFRESH",
        "DARKBLOOM_CBV2_STEP_TOKENS", "DARKBLOOM_MTP_DEFER_RECURRENT_COMMIT", "DARKBLOOM_QWEN4_WIRED_LIMIT",
        "MLX_ENABLE_TF32",
    ]

    // Populate each architecture independently after its parity and speed gates.
    // Applied at process start (`apply`), before SDK process snapshots, never in
    // a slot initializer that would mutate the environment of other resident models.
    static let shippingProfiles: [String: [String: String]] = [
        "applegpu_g17d": Dictionary(uniqueKeysWithValues: qwen4A3BUltraSettings.map { ($0.key, $0.value) }), // M5 Ultra
        "applegpu_g17s": m5MaxSettings, // M5 Max
    ]

    /// Each setting a shipping profile sets, by key.
    static let shippingSettings: [String: ShippingSetting] =
        Dictionary(uniqueKeysWithValues: qwen4A3BUltraSettings.map { ($0.key, $0) })

    /// The whole-profile switch, read at process start: exactly `0` applies no
    /// Qwen4-35B-A3B shipping profile; unset or `1` applies the one that
    /// matches. Other spellings are not read, and the LaunchAgent forwards only
    /// `0` and `1`.
    public static let shippingProfileKey = "DARKBLOOM_QWEN4_SHIPPING_PROFILE"

    static let inklingBoundedPrefillDefault = false
    static let inklingBoundedPrefillKey = "DARKBLOOM_INKLING2_BOUNDED_PREFILL"

    /// Keys an earlier release's shipping profile set and this one no longer
    /// does. Keep a key here when it leaves every profile, so a parent's marked
    /// value is still cleared, as `providerPromotions` keeps retired keys.
    static let retiredShippingKeys: Set<String> = []

    /// Every key a shipping profile of this release or an earlier one may set.
    /// A key named in a parent's marker is the release's at any value: a
    /// profile value differs across releases (an in-place update re-execs
    /// with the old process's environment), and an operator value is never
    /// marked. So the child drops it and decides the profile again.
    static let shippingProfileKeys: Set<String> =
        Set(shippingSettings.keys).union([inklingBoundedPrefillKey]).union(retiredShippingKeys)

    /// A shipping profile this serving process applies at start.
    public struct ShippingProfile: Sendable, Equatable {
        /// What it was measured for, for the startup line.
        public let name: String
        /// The one model the start serves, which the profile was decided for.
        public let model: String
        /// Every process-wide setting, before operator values are taken out (`plan`).
        public let settings: [String: String]
        /// The settings given to the A3B's own slot and engine in a shared
        /// process, before operator values are taken out.
        var slotSettings: [String: String] = [:]
        /// Whether the process may serve other models too (`sharedShippingProfile`).
        var isShared = false
    }

    /// The shipping profile `apply` applied: the model it was decided for and
    /// the settings it set, operator values excluded.
    struct AppliedShippingProfile: Sendable, Equatable {
        let name: String
        let model: String
        let settings: [String: String]
        var slotSettings: [String: String] = [:]
        var isShared = false

        /// Whether the process loads only `model`'s build (`shippingProfileRefusal`): false for a shared profile, and
        /// when operator values kept every setting.
        var limitsLoads: Bool { !isShared && !settings.isEmpty }
    }

    /// The models a single-Mac `darkbloom start` serves (`servedModels`).
    struct ServedModels: Equatable {
        /// The models it names or saved; empty: every model on this Mac.
        var named: [String]
        /// Whether it may serve models it does not name: every model, or an Autopilot set.
        var isOpen = false
        /// False for a start that installs a service, which serves nothing itself.
        var isServing = true

        /// The one model it was asked to serve; nil unless that is provably one. A selection that also names a
        /// model this release refuses is several: its owner may switch to others, so it takes the shared form.
        var only: String? { !isOpen && named.count == 1 ? named[0] : nil }
    }

    /// What a `start`'s config file says about the models it serves.
    struct SavedServing: Equatable {
        /// `[backend] enabled_models`; empty when unset.
        var enabledModels: [String] = []
        /// Saved Autopilot consent (`ModelAutopilotSettings.hasConsent`).
        var autopilotConsent = false
    }

    /// The system GPU's name and architecture.
    static func systemDevice() -> (name: String, architecture: String)? {
        guard let gpu = MTLCreateSystemDefaultDevice() else { return nil }
        return (gpu.name, gpu.architecture.name)
    }

    /// The models a single-Mac `darkbloom start` argv serves, resolved as the
    /// start resolves them, for its shipping profile:
    /// - launchd's network child (`--foreground` without `--local`) serves its
    ///   config's `[backend] enabled_models` over the `--model`s baked into its
    ///   job once the file names that key (`pinnedSelection`,
    ///   `LaunchAgent.usesPinnedModelSelection`), so a relaunch after
    ///   `darkbloom switch` decides for the models it serves;
    /// - otherwise a serving start (`--foreground`, `--local --here`) serves
    ///   its `--model`s, else with `--all` every model, else the saved
    ///   selection, else every model (`advertisedModels`);
    /// - a network start with saved Autopilot consent also serves its Autopilot
    ///   set, every verified catalog build in its cache: never one model;
    /// - a start that installs a service serves nothing itself: its
    ///   `--model`s, for its startup line; the service decides again.
    /// nil for any other command, a cluster member or session, `--model=`, a
    /// `--model` without a value, and a config `saved` cannot read.
    static func servedModels(arguments: [String], saved: () -> SavedServing?,
                             pinnedSelection: () -> Bool = { false }) -> ServedModels? {
        guard LaunchAgent.isSingleMacStartJob(arguments),
              !arguments.contains(where: {
                  $0.hasPrefix("--model=") || $0.hasPrefix("--distributed=") || $0.hasPrefix("--cluster-member=")
              }) else { return nil }
        let flags = arguments.indices.filter { arguments[$0] == "--model" }
        guard flags.allSatisfy({ $0 + 1 < arguments.count }) else { return nil }
        let named = flags.map { arguments[$0 + 1] }
        let local = arguments.contains("--local")
        guard arguments.contains("--foreground") || (local && arguments.contains("--here")) else {
            return named.isEmpty ? nil : ServedModels(named: named, isServing: false)
        }
        guard let saved = saved() else { return nil }
        // Empty: every model on this Mac.
        let served = LaunchAgent.effectiveModels(named: named, saved: saved.enabledModels,
            all: arguments.contains("--all"), pinned: !local && pinnedSelection())
        return ServedModels(named: served, isOpen: served.isEmpty || (!local && saved.autopilotConsent))
    }

    /// The config a `start` argv names (`--config` or `-c`, else the default
    /// path); nil when it spells the path in a form this reader does not parse.
    static func startConfigPath(arguments: [String]) -> URL? {
        guard !arguments.contains(where: { $0.hasPrefix("--config=") || ($0.hasPrefix("-c") && $0 != "-c" && !$0.hasPrefix("--")) })
        else { return nil }
        let named = arguments.indices.compactMap { i -> String? in
            ["--config", "-c"].contains(arguments[i]) && i + 1 < arguments.count ? arguments[i + 1] : nil
        }.last
        if let named { return URL(fileURLWithPath: (named as NSString).expandingTildeInPath) }
        return try? ConfigManager.defaultConfigPath()
    }

    /// What the config at `path` says about the models a start serves; the
    /// defaults when no file exists; nil when the file cannot be read.
    static func savedServing(at path: URL) -> SavedServing? {
        guard FileManager.default.fileExists(atPath: path.path) else { return SavedServing() }
        guard let config = try? ConfigManager.load(from: path) else { return nil }
        return SavedServing(enabledModels: config.backend.enabledModels,
                            autopilotConsent: config.backend.modelAutopilot.hasConsent)
    }

    /// The shipping profile a process started with `arguments` applies: the
    /// measured Qwen4-35B-A3B settings for this GPU when the start serves that
    /// model on a profiled M5 Ultra or Max, all of them when it serves it alone
    /// (`servedModels`) and those that reach it alone when it may serve others
    /// (`sharedShippingProfile`), unless `DARKBLOOM_QWEN4_KERNEL_PROFILE` is
    /// set or `shippingProfileKey` is `0`. A shared profile also needs that no
    /// Qwen4 model it is not proven for could load: `unprovenFlashNextLoads`,
    /// and `servesOtherQwen4` for the named models, or for every model (an
    /// empty list) where the start may serve others.
    /// Pure given its inputs; `device` is read only when everything else matches.
    static func shippingProfile(
        arguments: [String], environment: [String: String],
        saved: () -> SavedServing? = { SavedServing() },
        pinnedSelection: () -> Bool = { false },
        profiles: [String: [String: String]] = shippingProfiles,
        inklingBoundedPrefill: Bool = inklingBoundedPrefillDefault,
        unprovenFlashNextLoads: Bool = unprovenFlashNextLoads,
        servesOtherQwen4: ([String]) -> Bool = { _ in false },
        device: () -> (name: String, architecture: String)? = systemDevice
    ) -> ShippingProfile? {
        guard let served = servedModels(arguments: arguments, saved: saved, pinnedSelection: pinnedSelection)
        else { return nil }
        if let model = served.only, Inkling2ModelIdentity.isServedModelID(model) {
            return inklingBoundedPrefill
                ? ShippingProfile(name: model, model: model, settings: [inklingBoundedPrefillKey: "1"]) : nil
        }
        guard environment[shippingProfileKey] != "0",
              profiles.values.contains(where: { !$0.isEmpty }),
              served.mayServeA3B, served.only != nil || served.isServing,
              environment["DARKBLOOM_QWEN4_KERNEL_PROFILE"] == nil,
              let gpu = device() else { return nil }
        switch (gpu.name, gpu.architecture) {
        case ("Apple M5 Ultra", "applegpu_g17d"), ("Apple M5 Max", "applegpu_g17s"): break
        default: return nil
        }
        let isMax = gpu.name == "Apple M5 Max"
        guard let profile = profiles[gpu.architecture], !profile.isEmpty,
              !isMax || environment[m5MaxProfileKey] != "0" else { return nil }
        let settings = puttingBack(profile, in: environment)
        guard let model = served.only, !isMax else {
            // An open start may take in any model on this Mac, a saved Autopilot set's included.
            return unprovenFlashNextLoads || servesOtherQwen4(served.isOpen ? [] : served.named) ? nil
                : sharedShippingProfile(
                    serving: served, gpuName: gpu.name, settings: settings, environment: environment)
        }
        return ShippingProfile(name: "Qwen4-35B-A3B, \(gpu.name)", model: model, settings: settings)
    }

    /// The profile this process applies, from its own argv, config,
    /// environment and GPU. launchd is asked whether it runs this process only
    /// for a network child whose config names `[backend] enabled_models`.
    public static func launchShippingProfile() -> ShippingProfile? {
        let arguments = CommandLine.arguments
        let configPath = startConfigPath(arguments: arguments)
        return shippingProfile(
            arguments: arguments, environment: ProcessInfo.processInfo.environment,
            saved: { configPath.flatMap(savedServing(at:)) },
            pinnedSelection: {
                configPath.map {
                    LaunchAgent.usesPinnedModelSelection(configPath: $0, launchManaged: LaunchAgent.isCurrentProcessJobOnce)
                } ?? false
            },
            servesOtherQwen4: { named in
                let directory = configPath.flatMap { path in
                    (try? ConfigManager.load(from: path)).flatMap {
                        try? ConfigManager.modelCacheDirectory(in: $0, relativeTo: path)
                    }
                }
                return servesOtherQwen4(named: named, cacheDirectory: directory)
            })
    }

    /// Whether a start serving `candidate` alone would take the profile decided
    /// for `model`: the same ID, or another ID of the same qualified Qwen4 build.
    static func takesSameShippingProfile(_ candidate: String, as model: String) -> Bool {
        guard candidate != model else { return true }
        guard let build = Qwen4ModelIdentity.build(for: candidate) else { return false }
        return Qwen4ModelIdentity.build(for: model) == build
    }

    /// The first of `modelIDs` that `applied` refuses (`shippingProfileRefusal`), without its reason or log line;
    /// nil when it refuses none.
    static func modelRefusedByShippingProfile(_ modelIDs: [String], applied: AppliedShippingProfile?) -> String? {
        guard let applied, applied.limitsLoads else { return nil }
        return modelIDs.first { !takesSameShippingProfile($0, as: applied.model) }
    }

    /// Why this process refuses `modelIDs` (one load, or a `darkbloom switch`
    /// selection), naming the first that does not take the profile: it applied
    /// a shipping profile at start for the one model it served, measured for
    /// that model alone, and the profile's settings are process-wide (MLX, the
    /// SDK and every slot read them; `processWideShippingKeys`), so any other
    /// model would run under them. The start decides again for a new
    /// selection. nil when this process applied none (none matched,
    /// `shippingProfileKey` is `0`, or operator values kept every setting) or
    /// each ID takes the same profile (`takesSameShippingProfile`), or it
    /// applied a shared one, which refuses no model. The reason,
    /// also the serve log's line, names keys and never their values.
    static func shippingProfileRefusal(
        loading modelIDs: [String], applied: AppliedShippingProfile? = appliedProfile
    ) -> String? {
        guard let applied, let other = modelRefusedByShippingProfile(modelIDs, applied: applied) else { return nil }
        let keys = processWideShippingKeys.filter { applied.settings[$0] != nil }
        let reason = "'\(other)' does not load in this process: it started with the shipping profile (\(applied.name)) "
            + "for \(applied.model) alone, whose settings apply process-wide ("
            + (keys.isEmpty ? "\(applied.settings.count) settings" : keys.joined(separator: ", "))
            + "). To serve '\(other)', start again naming the models to serve (`\(BuildEnvironment.current.cliName) "
            + "start --model ...`), which decides the profile for them; \(shippingProfileKey)=0 turns it off."
        slotLogger.warning("\(reason)")
        return reason
    }

    /// The startup line naming the shipping profile `apply` applied: how many
    /// settings are built in, and which keys the operator's values kept.
    static func shippingProfileLine(name: String, applied: Int, operatorKeys: [String]) -> String {
        "Shipping profile (\(name)): \(applied) built-in settings; \(operatorKeys.count) left to operator values"
            + (operatorKeys.isEmpty ? "" : " (\(operatorKeys.joined(separator: ", ")))")
    }

    static func defaultValue(for key: String) -> String {
        if key == inklingLayerOutputsKey { return inklingLayerOutputs }
        return inklingDrafterValues[key] ?? (key == qwen4CohortRowsKey ? "2" : key == inklingOutputHeadKey ? "0" : "1")
    }

    // The SDK still owns architecture eligibility and per-kind sparse self-checks.
    // In particular, Max qualification excludes index capacity and layer submission.
    private static let m5MaxDefaults = [
        gemmaFusedNorms,
        "DARKBLOOM_QWEN4_SPARSE_ROWS_BATCH", "DARKBLOOM_QWEN4_SPARSE_ROWS_SELECT_BATCH",
        "DARKBLOOM_QWEN4_QSA_SELECTOR_V2", "DARKBLOOM_QWEN4_QSA_GATHER_V2",
        "DARKBLOOM_QWEN4_MIRROR_BOUNDED", "DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH",
    ]

    /// `m3Ultra` is `m3UltraOnly` unless a test passes a list.
    static func chipScopedOnByDefault(chipName: String, m3Ultra: [String] = m3UltraOnly) -> [String] {
        let measuring = inklingOnOtherChips.filter { !inklingFixedCount.contains($0) }
        switch parseChipIdentity(chipName) {
        case (.m5, .ultra): return onByDefault + m5UltraOnly + inklingDrafterKeys
        case (.m3, .ultra): return onByDefault + m3Ultra + inklingDrafterKeys + inklingBeforeM5
        case (.m5, .max): return onByDefault + m5MaxDefaults + inklingOnOtherChips
        case (.m5, _): return onByDefault + measuring
        default: return onByDefault + measuring + inklingBeforeM5
        }
    }

    /// The running Mac's list: `onByDefault` plus its chip's switches
    /// (`machdep.cpu.brand_string`) and what its GPU cannot run. `apply` sets these.
    public static var resolvedOnByDefault: [String] {
        startOnByDefault(
            chipName: MTPAutomaticVerificationPolicy.resolvedChipName(nil),
            gpuHasAtomicMaximum64: { MTLCreateSystemDefaultDevice()?.supportsFamily(.apple8) })
    }

    static func startOnByDefault(chipName: String, gpuHasAtomicMaximum64: () -> Bool?) -> [String] {
        let keys = chipScopedOnByDefault(chipName: chipName)
        return hasAtomicMaximum64(chipName: chipName, gpu: gpuHasAtomicMaximum64) ? keys : withoutAtomicMaximum64(keys)
    }

    static let constraintSpansKey = "DARKBLOOM_CONSTRAINT_SPANS"

    /// The load line for the switches `applyMTPDefaults` turned on for one
    /// slot, with the slot's model type: a type-covered default (constraint
    /// spans for the argument grammar's types, `qwen4_moe` among them) names
    /// no build, so the process-wide banner (`summary`) cannot show it.
    static func slotLine(modelId: String, modelType: String?, on: [String]) -> String {
        "engine_v2: \(modelId) SDK feature defaults on: \(on.joined(separator: ", "))"
            + (modelType.map { " (model type \($0))" } ?? "")
    }

    /// The serve log (stderr, as the layer-submission line): its copy of
    /// `slotLine`, and a shipping-profile refusal (`shippingProfileRefusal`).
    /// The slot factory's own info sink is the unified log on the local server,
    /// where an info line is not kept and its text is private.
    static let slotLogger = Logging.Logger(label: "darkbloom.SDKFeatureDefaults")

    static func logSlotLine(_ line: String) {
        slotLogger.info("\(line)")
    }
    static let grammarMTPKey = "DARKBLOOM_CBV2_MTP_GRAMMAR"

    /// Inherited by child processes and never forwarded to a plist: the keys a
    /// `darkbloom` process injected, so a `darkbloom` child (the desktop app's
    /// workers, a cluster service's parts) does not take them for the operator's.
    public static let injectedMarkerKey = "DARKBLOOM_SDK_DEFAULTS_INJECTED"

    /// Every key this mechanism may set process-wide, whatever a release
    /// lists; a marker naming any other key is not trusted.
    static let injectableKeys: Set<String> = Set([
        "DARKBLOOM_GEMMA_SCHEMA_COERCION", NativeReasoningBudget.environmentKey, "DARKBLOOM_GEMMA_REOPENED_THOUGHTS",
        "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE", "DARKBLOOM_CBV2_TOPK_FIRST", "DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS",
        // Still recognized when a parent running 0.10.26 (M5 Max/Ultra cohort cap=2)
        // or a build with the M5 Ultra row-block default passes it marked.
        qwen4CohortRowsKey,
        "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS",
    ]).union(m5UltraOnly).union(m3UltraOnly).union(m5MaxDefaults).union(providerPromotions.keys)
        .union(inklingDrafterKeys).union([inklingOutputHeadKey]).union(inklingBeforeM5)

    /// The keys a parent `darkbloom` injected: named in `environment`'s marker
    /// and still set, injectable at the release value, or a shipping-profile
    /// key at any value (`shippingProfileKeys`), as are the hold span and the
    /// wired residency a shared process gives the A3B's slot (`slotEnvironment`).
    static func inherited(_ environment: [String: String],
                          profileKeys: Set<String> = shippingProfileKeys) -> Set<String> {
        Set((environment[injectedMarkerKey] ?? "").split(separator: ",").map(String.init)).filter { key in
            guard let value = environment[key] else { return false }
            return (injectableKeys.contains(key) && value == defaultValue(for: key)) || profileKeys.contains(key)
                || key == sharedHoldSpanKey || key == Qwen4WiredResidency.environmentKey
        }
    }

    /// Whether `key`'s value is the release's (this process's, or a parent's
    /// per the marker, so a process that never ran `apply` knows too), not the
    /// operator's.
    static func isInjected(_ key: String, in environment: [String: String],
                           injected: Set<String> = injectedKeys) -> Bool {
        injected.contains(key) || inherited(environment).contains(key)
    }

    /// Whether `key` follows this release's default: unset, empty (what the
    /// LaunchAgent drops, so foreground and service agree) or injected.
    static func followsDefault(_ key: String, in environment: [String: String],
                               injected: Set<String> = injectedKeys) -> Bool {
        (environment[key]?.isEmpty ?? true) || isInjected(key, in: environment, injected: injected)
    }

    /// Whether `modelId` is exactly one of `builds` (lowercased model ids): a
    /// default never reaches another quantization, a fine-tune or a local path.
    static func matches(_ builds: Set<String>, modelId: String) -> Bool {
        builds.contains(modelId.lowercased())
    }

    /// The per-build MTP defaults for one engine. `config` holds the SDK's
    /// reading of the environment (the operator's value; off when unset); a
    /// switch left unset, in the slot's environment and in the process's (what
    /// the SDK read), is turned on for the listed builds only, grammar MTP only
    /// where constraint spans are on (measured together) except on the native
    /// builds, which have none. Constraint spans also turn on for the served
    /// Inkling 2 builds while `inklingGrammarSpans` (its `auto` tool grammar's
    /// switch). Grammar MTP also turns on, by model type, for Qwen4-35B-A3B
    /// (`qwen4GrammarMTPModelTypes`) where constraint spans are on, unless
    /// its own switch is thrown, which also clears an operator's shared `1`
    /// for those types. Returns the switches it turned on, for the load log.
    @discardableResult
    static func applyMTPDefaults(
        to config: inout CBv2MTPConfig, modelId: String, environment: [String: String],
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        spansBuilds: Set<String> = constraintSpansBuilds, grammarBuilds: Set<String> = grammarMTPBuilds,
        nativeGrammarBuilds: Set<String> = nativeGrammarMTPBuilds,
        penaltyBuilds: Set<String> = penaltyRowBuilds,
        repetitionPenaltyBuilds: Set<String> = repetitionPenaltyRowBuilds,
        stopStringBuilds: Set<String> = stopStringRowBuilds,
        logprobBuilds: Set<String> = logprobRowBuilds,
        logitBiasBuilds: Set<String> = logitBiasRowBuilds,
        inklingGrammarSpans: Bool = InklingAutoToolGrammar.enabled,
        gemmaGrammarSpans: Bool = GemmaAutoToolGrammar.enabled,
        gemmaJSONDrafts: GemmaJSONDrafts = gemmaJSONDrafts,
        modelType: String? = nil,
        argumentGrammar: ToolArgumentGrammar.Setting = ToolArgumentGrammar.current
    ) -> [String] {
        func unset(_ key: String) -> Bool {
            followsDefault(key, in: environment, injected: [])
                && followsDefault(key, in: processEnvironment, injected: [])
        }
        var on: [String] = []
        if unset(constraintSpansKey),
           matches(spansBuilds, modelId: modelId)
               || (inklingGrammarSpans && inklingGrammarSpansBuilds.contains(modelId))
               // A held tool request's reasoning and text draft; its call frames decode target-only.
               || ToolArgumentGrammar.covers(modelType: modelType, setting: argumentGrammar)
               // Gemma 4's `auto` tool grammar (`GemmaAutoToolGrammar`, off by
               // default): its thoughts and answers draft, its calls do not.
               || GemmaAutoToolGrammar.covers(modelType: modelType, enabled: gemmaGrammarSpans)
               // Qwen 3.6 explicit opt-in (default OFF until M5 GPU qual).
               || qwen36OptInEnabled(
                   qwen36ConstraintSpansKey, modelId: modelId,
                   environment: environment, processEnvironment: processEnvironment) {
            config.freeSpanSpeculation = true
            on.append(constraintSpansKey)
        }
        // Qwen4-35B-A3B by model type; its own switch at `0` wins over the
        // shared switch, whose value the SDK already read into `config`.
        let qwen4Grammar = ToolArgumentGrammar.covers(
            modelType: modelType, setting: .models(qwen4GrammarMTPModelTypes))
        let qwen4GrammarKilled = qwen4Grammar
            && qwen4GrammarMTPKilled(environment: environment, processEnvironment: processEnvironment)
        let qwen36Grammar = qwen36OptInEnabled(
            qwen36GrammarMTPKey, modelId: modelId,
            environment: environment, processEnvironment: processEnvironment)
        if unset(grammarMTPKey), !qwen4GrammarKilled,
           (config.freeSpanSpeculation && (matches(grammarBuilds, modelId: modelId) || qwen4Grammar || qwen36Grammar))
               || matches(nativeGrammarBuilds, modelId: modelId) {
            config.constrainedSpeculation = true
            on.append(grammarMTPKey)
        }
        if gemmaJSONDrafts == .refused, modelId == MTPAcceptancePolicy.gemmaQATModelID {
            on.append(gemmaJSONDraftsRefusal)
        } else if gemmaJSONDrafts != .off, modelId == MTPAcceptancePolicy.gemmaQATModelID, unset(grammarMTPKey) {
            config.constrainedSpeculation = true
            config.constrainedSpeculationNeedsPreview = true
            config.constrainedRowsDraftOnlyInCompany = gemmaJSONDrafts == .inCompany
            on.append(gemmaJSONDraftsKey)
        }
        if qwen4GrammarKilled { config.constrainedSpeculation = false }
        // Unlike its neighbours this default ignores the operator's value: the
        // SDK reads `DARKBLOOM_MTP_PENALTY_ROWS` itself as a kill switch only
        // (`CBv2MTPConfig.effectivePenaltySpeculation`); it cannot widen the builds.
        if penaltyBuilds.contains(modelId) {
            config.penaltySpeculation = true
            if CBv2MTPConfig.envPenaltySpeculation { on.append(MTPPenaltyRows.environmentKey) }
        }
        // Same kill-switch-only shape (`CBv2MTPConfig.effectiveRepetitionPenaltySpeculation`).
        if repetitionPenaltyBuilds.contains(modelId) {
            config.repetitionPenaltySpeculation = true
            if CBv2MTPConfig.envRepetitionPenaltySpeculation {
                on.append(MTPRepetitionPenaltyRows.environmentKey)
            }
        }
        // Same kill-switch-only shape (`CBv2MTPConfig.effectiveStopStringSpeculation`).
        // Qwen4-35B-A3B by model type, under its own switch (`qwen4StopStringMTPKey`);
        // Qwen 3.6 by explicit opt-in (`qwen36StopStringMTPKey`, default OFF).
        if stopStringBuilds.contains(modelId)
            || qwen4StopStringMTPOn(modelType: modelType, environment: environment, processEnvironment: processEnvironment)
            || qwen36OptInEnabled(
                qwen36StopStringMTPKey, modelId: modelId,
                environment: environment, processEnvironment: processEnvironment) {
            config.stopStringSpeculation = true
            if CBv2MTPConfig.envStopStringSpeculation {
                on.append(MTPStopStringRows.environmentKey)
            }
        }
        // Same kill-switch-only shape (`CBv2MTPConfig.effectiveLogprobSpeculation`).
        if logprobBuilds.contains(modelId) {
            config.logprobSpeculation = true
            if CBv2MTPConfig.envLogprobSpeculation { on.append(MTPLogprobRows.environmentKey) }
        }
        // Same kill-switch-only shape (`CBv2MTPConfig.effectiveLogitBiasSpeculation`).
        if logitBiasBuilds.contains(modelId) {
            config.logitBiasSpeculation = true
            if CBv2MTPConfig.envLogitBiasSpeculation { on.append(MTPLogitBiasRows.environmentKey) }
        }
        return on
    }

    /// Whether logprob rows draft under `config` as the round driver runs it
    /// beside a drafter that requires `drafterMode`, with the mode and
    /// acceptance that decide it, for the load log.
    static func logprobRowsSummary(
        _ config: CBv2MTPConfig, drafterMode: CBv2MTPVerificationMode?
    ) -> String {
        let running = config.requiring(drafterMode)
        let acceptance = running.acceptance == .exact ? "exact" : "typical"
        return (running.effectiveLogprobSpeculation ? "on" : "off")
            + " (verification \(running.verificationMode.rawValue), acceptance \(acceptance))"
    }

    /// The keys to set for `environment`: every listed key it leaves unset or
    /// empty (an empty value is what the LaunchAgent drops, so it means unset).
    public static func projection(
        onByDefault: [String] = onByDefault, environment: [String: String]
    ) -> [String: String] {
        onByDefault.reduce(into: [:]) { out, key in
            if environment[key]?.isEmpty ?? true { out[key] = defaultValue(for: key) }
        }
    }

    /// What `apply` changes in a process environment.
    struct Plan: Equatable {
        var set: [String: String] = [:]
        var unset: [String] = []
        /// The switches this release turned on, not the operator; sorted.
        var injected: [String] = []
        /// The shipping-profile keys an operator's value kept; sorted.
        var operatorShippingKeys: [String] = []
    }

    /// A key a parent `darkbloom` injected (`inherited`: named in its marker,
    /// value still the release default, or any value of a shipping-profile
    /// key) counts as unset, so this release decides it again: re-set
    /// and recorded as injected if listed, unset if not. Every listed key the
    /// environment leaves unset or empty is turned on; the marker names them.
    /// A shipping profile's setting fills each key the operator left unset or
    /// empty, over a chip default for the same key, and is recorded as
    /// injected too; any operator value, a rollback included, wins over both.
    static func plan(
        onByDefault: [String] = onByDefault, shippingProfile: [String: String] = [:],
        environment: [String: String], profileKeys: Set<String> = shippingProfileKeys
    ) -> Plan {
        let fromParent = inherited(environment, profileKeys: profileKeys)
        var operatorEnvironment = environment
        for key in fromParent { operatorEnvironment[key] = nil }
        var changes = Plan(set: projection(
            onByDefault: leavingOut(onByDefault, in: operatorEnvironment), environment: operatorEnvironment))
        for (key, value) in shippingProfile {
            if operatorEnvironment[key]?.isEmpty ?? true {
                changes.set[key] = value
            } else {
                changes.operatorShippingKeys.append(key)
            }
        }
        changes.operatorShippingKeys.sort()
        changes.injected = changes.set.keys.sorted()
        changes.unset = fromParent.subtracting(changes.injected).sorted()
        if !changes.injected.isEmpty {
            changes.set[injectedMarkerKey] = changes.injected.joined(separator: ",")
        } else if environment[injectedMarkerKey] != nil {
            changes.unset.append(injectedMarkerKey)
        }
        return changes
    }

    /// Apply the plan to this process and remember what it injected, the
    /// shipping profile this start serves (`launchShippingProfile`) included.
    /// Returns the keys it turned on.
    @discardableResult
    public static func apply(
        onByDefault: [String] = resolvedOnByDefault,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        shippingProfile: ShippingProfile? = launchShippingProfile()
    ) -> [String] {
        let changes = plan(onByDefault: onByDefault, shippingProfile: shippingProfile?.settings ?? [:],
                           environment: environment)
        for (key, value) in changes.set { setenv(key, value, 1) }
        for key in changes.unset { unsetenv(key) }
        injected.add(changes.injected)
        if let shippingProfile {
            let (applied, operatorKeys) = applied(shippingProfile, changes: changes, environment: environment)
            appliedShippingProfile.record(applied, line: shippingProfileLine(
                name: applied.name, applied: applied.settings.count + applied.slotSettings.count,
                operatorKeys: operatorKeys))
        }
        return changes.injected
    }

    /// `profile` less the operator's values, and the keys those kept, for a
    /// process that held `environment` and takes `changes`. The A3B's own
    /// settings are never set in the process: an operator's value there is
    /// every model's, and wins for the A3B too.
    static func applied(
        _ profile: ShippingProfile, changes: Plan, environment: [String: String]
    ) -> (profile: AppliedShippingProfile, operatorKeys: [String]) {
        let slot = plan(onByDefault: [], shippingProfile: profile.slotSettings, environment: environment)
        return (AppliedShippingProfile(
            name: profile.name, model: profile.model,
            settings: profile.settings.filter { changes.set[$0.key] == $0.value },
            slotSettings: profile.slotSettings.filter { slot.set[$0.key] == $0.value }, isShared: profile.isShared),
            (changes.operatorShippingKeys + slot.operatorShippingKeys).sorted())
    }

    /// The startup line naming the shipping profile this process applied; nil when none.
    public static var appliedShippingProfileLine: String? { appliedShippingProfile.line }

    /// The `start` / `benchmark` line naming what is on by default (and for
    /// which builds or families); nil if nothing.
    public static func summary(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        injected: Set<String> = injectedKeys
    ) -> String? {
        summary(environment: environment, injected: injected,
                shippingProfile: appliedShippingProfile.settings,
                spansBuilds: constraintSpansBuilds, grammarBuilds: grammarMTPBuilds,
                nativeGrammarBuilds: nativeGrammarMTPBuilds,
                penaltyBuilds: CBv2MTPConfig.envPenaltySpeculation ? penaltyRowBuilds : [],
                repetitionPenaltyBuilds: CBv2MTPConfig.envRepetitionPenaltySpeculation
                    ? repetitionPenaltyRowBuilds : [],
                stopStringBuilds: CBv2MTPConfig.envStopStringSpeculation ? stopStringRowBuilds : [],
                logprobBuilds: CBv2MTPConfig.envLogprobSpeculation ? logprobRowBuilds : [],
                logitBiasBuilds: CBv2MTPConfig.envLogitBiasSpeculation ? logitBiasRowBuilds : [])
    }

    static func summary(environment: [String: String], injected: Set<String>,
                        shippingProfile applied: [String: String] = [:],
                        spansBuilds: Set<String>, grammarBuilds: Set<String>,
                        nativeGrammarBuilds: Set<String> = [],
                        penaltyBuilds: Set<String> = [],
                        repetitionPenaltyBuilds: Set<String> = [],
                        stopStringBuilds: Set<String> = [],
                        logprobBuilds: Set<String> = [],
                        logitBiasBuilds: Set<String> = []) -> String? {
        var on = injected.sorted().map { key in
            if [qwen4CohortRowsKey, inklingBannedTokenHeadKey, inklingOutputHeadKey].contains(key)
                || inklingBeforeM5.contains(key) || inklingDrafterValues[key] != nil {
                return "\(key)=\(defaultValue(for: key))"
            }
            // A built-in shipping-profile setting, with its value.
            if let value = applied[key] { return "\(key)=\(value)" }
            return key == NativeReasoningBudget.environmentKey
                ? "\(key) (\(reasoningBudgetFamilies.map { "\($0)" }.sorted().joined(separator: ", ")))" : key
        }
        for (key, builds, scope) in [(constraintSpansKey, spansBuilds, ""),
                                     (grammarMTPKey, grammarBuilds, ", where constraint spans are on"),
                                     (grammarMTPKey, nativeGrammarBuilds, ", native, no spans")]
        where !builds.isEmpty && followsDefault(key, in: environment, injected: []) {
            on.append("\(key) (\(builds.sorted().joined(separator: ", "))\(scope))")
        }
        if !penaltyBuilds.isEmpty {
            on.append("\(MTPPenaltyRows.environmentKey) (\(penaltyBuilds.sorted().joined(separator: ", ")))")
        }
        if !repetitionPenaltyBuilds.isEmpty {
            on.append(
                "\(MTPRepetitionPenaltyRows.environmentKey) (\(repetitionPenaltyBuilds.sorted().joined(separator: ", ")))")
        }
        if !stopStringBuilds.isEmpty {
            on.append(
                "\(MTPStopStringRows.environmentKey) (\(stopStringBuilds.sorted().joined(separator: ", ")))")
        }
        if !logprobBuilds.isEmpty {
            on.append("\(MTPLogprobRows.environmentKey) (\(logprobBuilds.sorted().joined(separator: ", ")))")
        }
        if !logitBiasBuilds.isEmpty {
            on.append("\(MTPLogitBiasRows.environmentKey) (\(logitBiasBuilds.sorted().joined(separator: ", ")))")
        }
        return on.isEmpty ? nil : "SDK feature defaults on: \(on.joined(separator: "; "))"
    }

    /// Keys this process set itself (not the operator's): never persisted.
    public static var injectedKeys: Set<String> { injected.all }

    /// The shipping profile this process applied at start; nil when none.
    static var appliedProfile: AppliedShippingProfile? { appliedShippingProfile.profile }

    private static let injected = InjectedKeys()
    private static let appliedShippingProfile = AppliedShippingProfileRecord()

    private final class AppliedShippingProfileRecord: @unchecked Sendable {
        private let lock = NSLock()
        private var applied: AppliedShippingProfile?
        private var startupLine: String?
        func record(_ profile: AppliedShippingProfile, line: String) {
            lock.lock(); applied = profile; startupLine = line; lock.unlock()
        }
        var profile: AppliedShippingProfile? { lock.lock(); defer { lock.unlock() }; return applied }
        var settings: [String: String] { profile?.settings ?? [:] }
        var line: String? { lock.lock(); defer { lock.unlock() }; return startupLine }
    }

    private final class InjectedKeys: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: Set<String> = []
        func add(_ new: some Sequence<String>) { lock.lock(); keys.formUnion(new); lock.unlock() }
        var all: Set<String> { lock.lock(); defer { lock.unlock() }; return keys }
    }
}
