import Foundation
import Logging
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
    /// and four short ones are unchanged (1.02x, 1.00x). Not on by default on
    /// any chip in this release (`m5UltraOnly` does not list it); an operator's
    /// `1` still turns it on, through the LaunchAgent passthrough.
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

    static let m5UltraOnly: [String] = gemmaFusedDecode

    private static func defaultValue(for key: String) -> String {
        key == qwen4CohortRowsKey ? "2" : "1"
    }

    // The SDK still owns architecture eligibility and per-kind sparse self-checks.
    // In particular, Max qualification excludes index capacity and layer submission.
    private static let m5MaxDefaults = [
        gemmaFusedNorms,
        "DARKBLOOM_QWEN4_SPARSE_ROWS_BATCH", "DARKBLOOM_QWEN4_SPARSE_ROWS_SELECT_BATCH",
        "DARKBLOOM_QWEN4_QSA_SELECTOR_V2", "DARKBLOOM_QWEN4_QSA_GATHER_V2",
        "DARKBLOOM_QWEN4_MIRROR_BOUNDED", "DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH",
    ]

    static func chipScopedOnByDefault(chipName: String) -> [String] {
        switch parseChipIdentity(chipName) {
        case (.m5, .ultra): return onByDefault + m5UltraOnly
        case (.m5, .max): return onByDefault + m5MaxDefaults
        default: return onByDefault
        }
    }

    /// The running Mac's list: `onByDefault` plus its chip's switches
    /// (`machdep.cpu.brand_string`). `apply` turns these on.
    public static var resolvedOnByDefault: [String] {
        chipScopedOnByDefault(chipName: MTPAutomaticVerificationPolicy.resolvedChipName(nil))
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

    /// The serve log's copy of `slotLine` (stderr, as the layer-submission line).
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
    ]).union(m5UltraOnly).union(m5MaxDefaults)

    /// The keys a parent `darkbloom` injected: named in `environment`'s marker,
    /// injectable, with the release value still present.
    static func inherited(_ environment: [String: String]) -> Set<String> {
        Set((environment[injectedMarkerKey] ?? "").split(separator: ",").map(String.init))
            .filter { injectableKeys.contains($0) && environment[$0] == defaultValue(for: $0) }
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
    }

    /// A key a parent `darkbloom` injected (named in its marker, value still
    /// the release default) counts as unset, so this release's list decides it again: re-set
    /// and recorded as injected if listed, unset if not. Every listed key the
    /// environment leaves unset or empty is turned on; the marker names them.
    static func plan(onByDefault: [String] = onByDefault, environment: [String: String]) -> Plan {
        let fromParent = inherited(environment)
        var operatorEnvironment = environment
        for key in fromParent { operatorEnvironment[key] = nil }
        var changes = Plan(set: projection(onByDefault: onByDefault, environment: operatorEnvironment))
        changes.injected = changes.set.keys.sorted()
        changes.unset = fromParent.subtracting(changes.injected).sorted()
        if !changes.injected.isEmpty {
            changes.set[injectedMarkerKey] = changes.injected.joined(separator: ",")
        } else if environment[injectedMarkerKey] != nil {
            changes.unset.append(injectedMarkerKey)
        }
        return changes
    }

    /// Apply the plan to this process and remember what it injected.
    /// Returns the keys it turned on.
    @discardableResult
    public static func apply(
        onByDefault: [String] = resolvedOnByDefault,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let changes = plan(onByDefault: onByDefault, environment: environment)
        for (key, value) in changes.set { setenv(key, value, 1) }
        for key in changes.unset { unsetenv(key) }
        injected.add(changes.injected)
        return changes.injected
    }

    /// The `start` / `benchmark` line naming what is on by default (and for
    /// which builds or families); nil if nothing.
    public static func summary(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        injected: Set<String> = injectedKeys
    ) -> String? {
        summary(environment: environment, injected: injected,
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
                        spansBuilds: Set<String>, grammarBuilds: Set<String>,
                        nativeGrammarBuilds: Set<String> = [],
                        penaltyBuilds: Set<String> = [],
                        repetitionPenaltyBuilds: Set<String> = [],
                        stopStringBuilds: Set<String> = [],
                        logprobBuilds: Set<String> = [],
                        logitBiasBuilds: Set<String> = []) -> String? {
        var on = injected.sorted().map { key in
            if key == qwen4CohortRowsKey { return "\(key)=\(defaultValue(for: key))" }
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

    private static let injected = InjectedKeys()

    private final class InjectedKeys: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: Set<String> = []
        func add(_ new: some Sequence<String>) { lock.lock(); keys.formUnion(new); lock.unlock() }
        var all: Set<String> { lock.lock(); defer { lock.unlock() }; return keys }
    }
}
