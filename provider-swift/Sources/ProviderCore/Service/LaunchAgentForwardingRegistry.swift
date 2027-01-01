// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import ProviderAppAttest
import ProviderHardwareTelemetry

/// The single catalog of every operator environment switch a LaunchAgent
/// forwards from the installing shell into an installed job, the job that
/// receives it and the exact value contract.
///
/// `LaunchAgent` and `WatchdogAgent` derive their allowlists and forwarding
/// behavior from this registry. The parity tests in
/// `LaunchAgentForwardingRegistryTests` prove every entry's foreground and
/// installed-plist behavior, every reviewed value and off word, and fail when
/// a switch escapes the registry or the documentation reference.
public enum LaunchAgentForwardingRegistry {

    // MARK: - Forwarding rules

    public enum Destination: String, Sendable, Equatable {
        /// The installed provider service (`LaunchAgent.passthroughEnvironment`).
        case providerService
        /// The crash-recovery watchdog job.
        case watchdog
    }

    public enum Rule: Sendable, Equatable {
        /// Any non-empty value is forwarded unchanged; unset and empty are dropped.
        case exactValue
        /// Any value, including an explicit empty one, is forwarded unchanged.
        case verbatim
        /// Only these exact reviewed values are forwarded; every other value is dropped.
        case exactValues(Set<String>)
        /// Only a value that restores the earlier Qwen4 path is forwarded (`Qwen4KillSwitches`).
        case restoringQwen4
        /// Only reviewed values for an explicit opt-in outside the restore-only list.
        case qwen4ReviewedArm
        /// Only a normalized value accepted by `Qwen4NetworkPolicy` is forwarded.
        case qwen4NetworkPolicy
        /// Forwarded unchanged unless `provider.toml` projected the key in this
        /// process; never by a build without Qwen4 SSD offload (a release build).
        case qwen4NgramResidency
        /// Forwarded as the canonical `SystemMemory.AvailabilityPolicy` value.
        case canonicalAvailability
        /// The exact single-Mac mixed-prefill entry, resolved by
        /// `LaunchAgent.makeServicePlist` for a single-Mac provider service
        /// plist; `providerEnvironment` leaves it out.
        case singleMacMixedPrefill
        /// Forwarded as a validated canonical decimal integer within the
        /// switch's accepted range (`CapacityHeartbeatThrottle`,
        /// `PrefixCachePolicy.statsIntervalEnvironmentFlag`).
        case boundedInteger(ClosedRange<Int>)
    }

    public struct Entry: Sendable, Equatable {
        public let key: String
        public let destination: Destination
        public let rule: Rule

        init(key: String, destination: Destination, rule: Rule) {
            self.key = key
            self.destination = destination
            self.rule = rule
        }
    }

    /// An SDK switch that changes no result, so it is not part of a checkpoint identity.
    static let gemmaVisionFastPathKey = "DARKBLOOM_GEMMA_VISION_FAST_PATH"
    /// Another one (`QwenImagePipeline.environmentKey`): the order of the work, not its results.
    static let qwen4ImagePipelineKey = "DARKBLOOM_QWEN4_IMAGE_PIPELINE"
    /// And one for Qwen4's vision tower (`QwenVisionRotatedQKV` in the SDK).
    static let qwenVisionLayoutKey = "DARKBLOOM_QWEN4_VISION_ROTATED_QKV"

    // Preserve even an explicit empty value: SDK parsing and serving profile
    // selection must see the same environment as a foreground launch.
    static let exactInferenceOverrides: [String] = [
        "DARKBLOOM_QWEN4_KERNEL_PROFILE", "DARKBLOOM_QWEN4_KERNEL_DISABLE",
        "DARKBLOOM_GEMMA4_MTP_COLUMNS_AS_ROWS",
        "DARKBLOOM_GEMMA4_MTP_DRAFTER_FUSED",
        "DARKBLOOM_GEMMA4_MULTIROW_QMV",
        "DARKBLOOM_QWEN35_VISION_FAST_PATH",
        "DARKBLOOM_QWEN4_GDN_DEFERRED_STATE",
        "DARKBLOOM_QWEN4_GDN_MULTIROW_DEFERRED",
        "DARKBLOOM_QWEN4_GDN_PREFILL_WINDOW",
        "DARKBLOOM_QWEN4_GDN_PREWORK_SLIDING",
        "DARKBLOOM_QWEN4_METAL_KERNEL_CACHE",
        "DARKBLOOM_QWEN4_MOE_FLASHNEXT_FOLDS",
        "DARKBLOOM_QWEN4_MOE_PREFILL_GROUPED",
        "DARKBLOOM_QWEN4_MOE_PREFILL_ROW_ROUTER",
        "DARKBLOOM_QWEN4_PFMOE_ROUTER",
        "DARKBLOOM_QWEN4_QSA_SELECTOR_FORWARD",
        "DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT_VSTAGE",
        "DARKBLOOM_QWEN4_ROUTER_PREFILL",
        // Even an empty master vetoes the individual diagnostics.
        "DARKBLOOM_GEMMA4_MTP_RECT_VERIFY",
        "DARKBLOOM_QWEN_MTP_BATCHED_ATTENTION",
        // Qwen4-35B-A3B's near-prompt-end demanded checkpoint cut under its
        // fixed prefill grid (`EngineV2Factory.qwen4NearEndCheckpointKey`).
        EngineV2Factory.qwen4NearEndCheckpointKey,
        // Wave-4 SDK switches (mlx-swift-lm PRs #612-#618): the operator's exact
        // value, no provider default. Default-on keys take their off words;
        // default-off opt-ins take their on words.
        "DARKBLOOM_QWEN35_A3B_ROW_OWNED_ROUTER",
        "DARKBLOOM_QWEN4_MOE_NAX_GATEUP_BM128",
        "DARKBLOOM_QWEN3VL_FUSED_SDPA_72",
        "DARKBLOOM_GLM5NEXT_ABSORBED_VALUE_BF16",
        "DARKBLOOM_DEEPSEEK_V4_SPARSE_GATHER_1D",
        "DARKBLOOM_DEEPSEEK_INDEXER_NAX",
        "DARKBLOOM_RESIDUAL_RMS_NORM_M4",
        "DARKBLOOM_GEMMA4_MTP_BATCHED_ATTENTION",
        "DARKBLOOM_NEMOTRON35_MTP_BATCHED_ATTENTION",
        "DARKBLOOM_PAGED_MTP_MULTI_QUERY",
        // Exact `1` opt-ins; their independent SDK master switches still win.
        "DARKBLOOM_CBV2_PAGED_ROWS_SDPA_PARTITION",
        "DARKBLOOM_QWEN4_QSA_DECODE_QK_DC32",
        "DARKBLOOM_QWEN4_QSA_INDEXER_NAX_SKIP_MASKED",
    ]

    // Match the SDK's exact comparisons. In particular, a present 0 can veto
    // a competing variant whose reader requires an absent key.
    static let sweepRules: [String: Rule] = {
        let binary = Rule.exactValues(["0", "1"])
        return [
            "DARKBLOOM_QWEN4_SKIP_FINAL_SUFFIX_MIRROR": binary,
            "DARKBLOOM_QWEN4_FAIR_TAIL_TRIO": binary,
            "DARKBLOOM_QWEN4_FAIR_TAIL_PROGRESS": binary,
            "DARKBLOOM_QWEN4_QSA_B3_K_FIRST": binary,
            "DARKBLOOM_QWEN4_B3_SCORE3": binary,
            "DARKBLOOM_QWEN4_B3_RANK3": binary,
            "DARKBLOOM_QWEN4_B3_ADAPTIVE_TOPK": binary,
            "DARKBLOOM_QWEN4_B3_EXPERT_REUSE": binary,
            "DARKBLOOM_QWEN4_B3_EXPERT_DOWN": binary,
            "DARKBLOOM_QWEN4_B3_GDN3": binary,
            "DARKBLOOM_QWEN4_B3_LONG_TOPK": .exactValues(["0", "wide", "p4", "simd", "both"]),
            "DARKBLOOM_QWEN4_B3_GATEUP_REUSE": binary,
            "DARKBLOOM_QWEN4_HC_FOLD3_WIDTH": .exactValues(["0", "3", "6"]),
            "DARKBLOOM_QWEN4_MTP_ACCEPT3": binary,
            "DARKBLOOM_QWEN4_MTP_HEAD6": binary,
            "DARKBLOOM_QWEN4_MTP_B3_PROJECT_ONE": binary,
            "DARKBLOOM_QWEN4_MTP_B3_COLD_PREFOLD": binary,
            "DARKBLOOM_QWEN4_MTP_B3_PARALLEL_IDS": binary,
            "DARKBLOOM_QWEN4_MTP_FIXED_DEPTH": .exactValues(["0", "3"]),
            "DARKBLOOM_QWEN4_MTP_DRAFT_PICK": binary,
            // The SDK reads `1`, `true`, `yes` or `on` as carry-only drafts (no
            // assistant prompt replay) and any other present value as full
            // replay, so both forwarded values choose a policy whatever the SDK
            // default is.
            "DARKBLOOM_QWEN4_MTP_SKIP_PROMPT_REPLAY": binary,
            // The SDK default does not wait for the prefolded first draft;
            // `1` waits, for debugging or to restore the measured waiting head.
            "DARKBLOOM_QWEN4_MTP_COPY_HEAD_WAIT": binary,
            // On unless an off word: `1` keeps the SDK's aligned prompt tails
            // and each off word rolls them back.
            "DARKBLOOM_QWEN4_PREFILL_TAIL_ALIGN": .exactValues(["0", "1", "false", "no", "off"]),
            // On unless an off word: `1` asks the memory ledger whether a short
            // prompt fits before it goes ahead of a long one, and each off word
            // asks for the largest growth step per token again.
            "DARKBLOOM_CBV2_ARRIVAL_ORDER_LEDGER_ROOM": .exactValues(["0", "1", "false", "no", "off"]),
            // On unless an off word: turns an answer that has just begun gets
            // after each piece of a long prompt; 2...32 sets how many.
            "DARKBLOOM_CBV2_ARRIVAL_ORDER_FIRST_TURNS": .exactValues(Set((0 ... 32).map(String.init)).union(["false", "no", "off"])),
            // Milliseconds an idle engine holds a lone first step for prompts
            // still being prepared; `0` turns the hold off.
            "DARKBLOOM_CBV2_PREP_HOLD_MAX_MS": .boundedInteger(0...10_000),
            // Milliseconds Qwen4-35B-A3B holds its next prompt piece back for
            // each waiting Gemma 4 26B prompt (`EngineNeighborRules`); `0` is off.
            "DARKBLOOM_QWEN4_PROMPT_ROOM_MS": .boundedInteger(0...1_000),
            // `1` draws Qwen4's JSON answers after the step while Gemma 4 26B
            // has requests on the same Mac; `0` is off.
            "DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY": binary,
            // On unless an off word: `1` leaves a short-tail burst to prompt
            // tail alignment, and each off word holds whenever peers prepare.
            "DARKBLOOM_CBV2_PREP_HOLD_DEFER_TO_TAIL_ALIGN": .exactValues(["0", "1", "false", "no", "off"]),
            "DARKBLOOM_QWEN4_PLANE_HEAD_PAIR8": binary,
            // `1` sends a lone request's second draft before the engine's work
            // between two rounds; off unless set.
            "DARKBLOOM_QWEN4_MTP_SECOND_DRAFT_FIRST": binary,
            // `1` lets a short text answer write its first tokens while image
            // jobs beside it wait; 16...2048 sets how many. Off unless set.
            "DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST": .exactValues(Set((16 ... 2_048).map(String.init)).union(["0", "1"])),
            // Milliseconds after which waiting jobs join one step; `0`: never.
            "DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST_BREATH_MS": .exactValues(Set((50 ... 1_000).map(String.init)).union(["0"])),
            // Percent of its writing time a job waits at most.
            "DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST_JOB_SHARE": .boundedInteger(1...25),
            // `0` times Qwen4 kernels at load on a Mac whose GPU has a built-in
            // table of kernel choices (M5 Ultra); unset or `1` uses the table.
            "DARKBLOOM_QWEN4_KERNEL_CHOICE_TABLE": binary,
            // Probes per GPU wait in the load-time bit checks; `1` waits after
            // each one. Every probe runs at any value.
            "DARKBLOOM_QWEN4_CHECK_BATCH": .boundedInteger(1...64),
            // Committed ids a draft list carries past its leading rows: `64` is
            // the SDK default; `2048` keeps long-prompt drafts on the list
            // instead of scoring the whole head.
            "DARKBLOOM_QWEN4_MTP_LIST_IDS": .exactValues(["64", "2048"]),
            // MLX reads it once per process: `0` keeps float32 math exact (the
            // Qwen4-35B-A3B shipping profile's value), `1` allows TF32 (the MLX
            // default). A serving start keeps exactly these values.
            "MLX_ENABLE_TF32": binary,
            // `0` leaves an M5 Max without its Qwen4-35B-A3B speed settings
            // (`SDKFeatureDefaults.m5MaxSettings`).
            SDKFeatureDefaults.m5MaxProfileKey: binary,
            // Exact rescoring of the best 4-bit draft candidates: `0` is the
            // SDK default for Qwen4-35B-A3B (off); `8` rescores eight.
            "DARKBLOOM_QWEN4_MTP_RESCORE_K": .exactValues(["0", "8"]),
            "MLXFAST_QWEN4_HC_PAIRS": binary,
            // Read by the provider at process start: `0` applies no shipping
            // profile (`SDKFeatureDefaults.shippingProfileKey`).
            SDKFeatureDefaults.shippingProfileKey: binary,
            // And `0` turns off every speed setting that 0.11.3 added.
            SDKFeatureDefaults.faster0113Key: binary,
            // Prompt tokens between Qwen4-35B-A3B's decode-only steps beside
            // other models.
            SDKFeatureDefaults.sharedHoldSpanKey: .exactValues(SDKFeatureDefaults.sharedHoldSpanValues),
            // Qwen4-35B-A3B's step budget beside other models.
            SDKFeatureDefaults.sharedStepTokensKey: .exactValues(SDKFeatureDefaults.sharedStepTokensValues),
            // On in the SDK unless exactly `0`, which checks GLM-5.3-Flash
            // weights in 1 MiB chunks on one core. Every byte is checked
            // either way.
            "DARKBLOOM_GLM5NEXT_PARALLEL_LOAD_CHECKS": binary,
            // On unless exactly `0`, which reads GLM-5.3-Flash's files once to
            // verify them and again to load them; `keep-cache` also leaves the
            // files in the file cache.
            GLM5NextManagedLoad.ReadMode.environmentKey: .exactValues(GLM5NextManagedLoad.ReadMode.values),
            // `1` offers Flash-Next where it fits, `0` refuses it.
            FlashNextLoadRefusal.environmentKey: binary,
            // `1` lets a Flash-Next load set the kernel choices it shares with
            // Qwen4-35B-A3B; the SDK leaves them alone by default.
            "DARKBLOOM_QWEN4_EXP_SHARED_PREPARE": binary,
            // On unless exactly `0`, which reads a model's files in full
            // before and after a local-only load.
            VerifiedLocalLoad.environmentKey: binary,
            // On unless exactly `0`, which compiles each GPU kernel when a
            // model load first uses it.
            KernelWarmup.environmentKey: binary,
            // On unless exactly `0`: Inkling 2's kernel list instead of its
            // practice texts.
            KernelWarmup.inkling2Key: binary,
            // On unless exactly `0`, which reads a load's files as before:
            // fewer at once and around the file cache.
            VerifiedReadMode.environmentKey: binary,
            // Off unless exactly `1`, which checks a weight file this build
            // knows by its parts.
            KnownWeightFiles.environmentKey: binary,
            // On unless exactly `0`, which starts each step of an engine build
            // when the build reaches it.
            EarlyEnginePreparation.environmentKey: binary,
            // Off unless exactly `1`: what a start reads sooner, and in how
            // many threads, while nobody is served, and whether the first
            // model's load takes its weights from the read that verified them.
            StartupWeightReading.earlyReadKey: binary,
            StartupWeightReading.manyReadersKey: binary,
            StartupWeightReading.weightsInPlaceKey: binary,
            // Off unless exactly `1`: a load of the start takes the full read
            // made for the registration instead of making a second one.
            StartupReadOnce.environmentKey: binary,
            // Off unless exactly `1`, and only with the one above: the service
            // makes that read, its first model's kernel list beside it.
            RegistrationRead.environmentKey: binary,
            // Off unless exactly `1`, and only with both above: each model
            // loads as soon as it is read.
            StartupModelReads.environmentKey: binary,
            // Off unless exactly `1`: a captured `tokenizer.json` is read with
            // yyjson straight into the tokenizer's configuration.
            FastTokenizerJSON.environmentKey: binary,
            // On unless exactly `0`, which decodes base64 media character by
            // character.
            FastBase64Media.environmentKey: binary,
            // `1` prepares Qwen4's media on a GPU stream of its own, `0` on the
            // engine's; unset, the GPU decides (on for an M5 Ultra only).
            FastImagePreparation.environmentKey: binary,
            // `1` prepares the next image once the image prompt before it is
            // read, `0` right away; unset, the GPU decides (M5 Ultra only).
            ImagePromptsInTurn.environmentKey: binary,
            // `1` evaluates the images of a Gemma 4 request one at a time, `0`
            // in one run; unset, the GPU decides (on for an M5 Ultra only).
            GemmaImageByImage.environmentKey: binary,
            // On unless exactly `0`, which leaves Core Image's GPU code to be
            // compiled on the first request with an image.
            ImageResizeWarmup.environmentKey: binary,
            // On unless exactly `0`, which leaves a damaged folder for compiled
            // GPU programs as it is.
            CoreImageProgramFolder.repairKey: binary,
            // `1` prepares a Gemma 4 image with tables made once per image, `0`
            // in every block; unset, the GPU decides (on for an M5 Ultra only).
            gemmaVisionFastPathKey: binary,
            "DARKBLOOM_CBV2_FAIR_SHARE_DECODE": .exactValues(["0", "1", "true", "false", "yes", "no", "on", "off"]),
            "DARKBLOOM_CBV2_FAIR_SHARE_MIN_TOKENS": .boundedInteger(1...8),
            "DARKBLOOM_CBV2_FAIR_SHARE_TARGET_ROUND_US": .boundedInteger(1000...1_000_000),
            "DARKBLOOM_CBV2_FAIR_SHARE_DECODE_FIXED_US": .boundedInteger(0...1_000_000),
            "DARKBLOOM_CBV2_FAIR_SHARE_DECODE_ROW_US": .boundedInteger(0...1_000_000),
            "DARKBLOOM_CBV2_FAIR_SHARE_DRAFT_DEPTH": .boundedInteger(0...8),
            "DARKBLOOM_CBV2_FAIR_SHARE_CONTEXT_NS": .boundedInteger(0...1000),
            "DARKBLOOM_CBV2_FAIR_SHARE_PREFILL_TOKEN_US": .boundedInteger(1...100_000),
            "DARKBLOOM_CBV2_FAIR_SHARE_SLICE_OVERHEAD_US": .boundedInteger(0...100_000),
            "DARKBLOOM_CBV2_FAIR_SHARE_MAX_STALL_ROUNDS": .boundedInteger(1...1_000_000),
            "DARKBLOOM_CBV2_FAIR_SHARE_SHORT_GRACE_US": .boundedInteger(0...100_000),
        ]
    }()

    /// Keys forwarded under a rule other than `.exactValue`.
    static let specialRules: [String: Rule] = {
        var rules: [String: Rule] = [
            EngineV2Factory.qwen4A3BStripeKey: .exactValues(EngineV2Factory.reviewedPrefillStripes),
            "DARKBLOOM_GEMMA4_NAX_ROW_MAP": .verbatim,
            ToolSchemaNormalization.passthroughEnvironmentKey: .verbatim,
            SystemMemory.availabilityEnvironmentKey: .canonicalAvailability,
            Qwen4NgramResidency.environmentKey: .qwen4NgramResidency,
            AppAttestWorkerSelection.qualificationEnvironment: .exactValues(["1"]),
            GemmaOptimizationEnvironment.safeR1Key:
                .exactValues([GemmaOptimizationEnvironment.drainedSafeR1Value]),
            MixedPrefillPolicy.modelKey: .singleMacMixedPrefill,
            CapacityHeartbeatThrottle.environmentKey: .boundedInteger(150...2000),
            PrefixCachePolicy.statsIntervalEnvironmentFlag: .boundedInteger(0...86400),
        ]
        for key in exactInferenceOverrides {
            rules[key] = .verbatim
        }
        rules.merge(sweepRules) { _, sweep in sweep }
        return rules
    }()

    static let qwen4NetworkPolicyKeys = [Qwen4NetworkPolicy.tiersKey, Qwen4NetworkPolicy.concurrencyKey]

    /// The watchdog job's allowlist. The watchdog never runs inference; its
    /// recovery kickstarts the existing provider job, which keeps the provider
    /// service's own environment.
    public static let watchdogKeys = [
        "DARKBLOOM_NO_UPDATE_CHECK",
        DeveloperSwitch.daemonStateFile.environmentKey,
        DeveloperSwitch.watchdogState.environmentKey,
        DeveloperSwitch.kvBackendGuard.environmentKey,
        // Recovery must refuse exactly the selections the provider refuses.
        FlashNextLoadRefusal.environmentKey,
    ]

    /// Every provider-service switch this registry classifies, each exactly once.
    public static let providerServiceEntries: [Entry] = {
        var seen = Set<String>()
        var entries: [Entry] = []
        func append(_ key: String, _ rule: Rule) {
            guard seen.insert(key).inserted else { return }
            entries.append(Entry(key: key, destination: .providerService, rule: rule))
        }
        for key in providerServiceKeys {
            append(key, installedArmKeys.contains(key)
                ? .qwen4ReviewedArm : (specialRules[key] ?? shippingProfileRules[key] ?? .exactValue))
        }
        for entry in Qwen4KillSwitches.all {
            append(entry.key, .restoringQwen4)
        }
        for key in qwen4NetworkPolicyKeys {
            append(key, .qwen4NetworkPolicy)
        }
        for key in [AppAttestWorkerSelection.qualificationEnvironment,
                    GemmaOptimizationEnvironment.safeR1Key, MixedPrefillPolicy.modelKey,
                    CapacityHeartbeatThrottle.environmentKey,
                    PrefixCachePolicy.statsIntervalEnvironmentFlag] {
            append(key, specialRules[key] ?? .exactValue)
        }
        return entries
    }()

    public static let watchdogEntries: [Entry] =
        watchdogKeys.map { Entry(key: $0, destination: .watchdog, rule: .exactValue) }

    /// Every forwarded switch in both jobs.
    public static let entries: [Entry] = providerServiceEntries + watchdogEntries

    public static func entry(for key: String, destination: Destination = .providerService) -> Entry? {
        entries.first { $0.key == key && $0.destination == destination }
    }

    // MARK: - Forwarded keys

    /// Env vars passed through from the installing shell into the launchd plist's
    /// `EnvironmentVariables`. Kept to a small allowlist so the daemon's
    /// environment stays predictable; only non-empty values are forwarded.
    /// `DARKBLOOM_CBV2_PAGED_KV`: same rationale for
    /// the paged KV backend's fleet kill switch (default-ON for GPT-OSS
    /// slots — see `EngineV2KVBackendPolicy`).
    /// `DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS`: the tighten-only automatic
    /// rectangular cap override is the operator's lever to REDUCE speculative
    /// verification work short of disabling MTP entirely; it must survive
    /// install/restart like the kill switches.
    /// `DARKBLOOM_CONSTRAINT_SPANS`: opt-in drafting through free Qwen
    /// reasoning/text spans; the SDK snapshots it when constructing an engine.
    /// `DARKBLOOM_CONSTRAINT_SPAN_BUDGET`: `0` lets accepted drafts run past
    /// the token where the output budget ends such a span.
    /// `DARKBLOOM_CBV2_MTP_GRAMMAR`: grammar-aware MTP verification of
    /// constrained rows (SDK-read, per engine); `0` keeps them target-only.
    /// `DARKBLOOM_KV_BACKEND_GUARD`: the crash-loop guard's record-path
    /// override (`KVBackendGuardStore.pathEnvKey`). The guard has one writer
    /// (the launchd watchdog — same key in `WatchdogAgent.passthroughEnvKeys`)
    /// and several readers (the launchd daemon's engine factory, a
    /// shell-invoked `status`/`doctor --clear-backend-guard`); a shell-set
    /// override that did not reach the launchd jobs would split them across
    /// two files — the watchdog tripping one path while the daemon and the
    /// operator's clear verb read another.
    /// `DARKBLOOM_MLX_CACHE_LIMIT_GB` / `DARKBLOOM_MLX_MEMORY_RESERVE_GB`:
    /// the `MLXMemoryGuard` operator knobs (buffer-pool cap and whole-machine
    /// memory ceiling reserve). The daemon is where they matter — a shell
    /// export that did not reach launchd would silently no-op in the normal
    /// `darkbloom start` deployment, leaving the advertised recovery lever
    /// (e.g. raising the cache cap after the 8 GiB default) foreground-only.
    /// `DARKBLOOM_R2_CDN_URL`: the model CDN override. The daemon downloads and
    /// prefetches models, so the override must reach the launchd job. Like the
    /// guard's path, only a debug build reads it (`LocationOverride`).
    /// `DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS`: the production cap defaults to
    /// one; exact `0` is the immediate rollback to unlimited interleave.
    /// `DARKBLOOM_CBV2_PREFILL_CHUNK` / `DARKBLOOM_CBV2_STEP_TOKENS`: `512` and
    /// `2048` roll Gemma 4 back to the SDK prompt geometry; `2048` and `4096`
    /// opt another family into the wide one.
    /// `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE`: `2048` selects the narrower
    /// Qwen4-35B-A3B grid, which the M5 Ultra shipping profile applies at
    /// serving-process start and `4096` rolls back. A step budget alone cannot
    /// change its stripe.
    /// `DARKBLOOM_PREFILL_DEADLINE_MODE`: the operator's `off` / `enforce`
    /// admission-mode control. All must persist in the provider job because
    /// launchd restarts (including watchdog recovery) reuse this plist.
    /// `DARKBLOOM_TTFT_ADMISSION_FIXES`: the deadline-admission estimator
    /// corrections are on by default; their rollback must reach the job too.
    /// `DARKBLOOM_TTFT_REFUSAL_PROBE`: the refusal streak's idle probe is on by
    /// default; its own `0` rollback must reach the job too.
    /// `DARKBLOOM_TTFT_RATE_FLOOR`: the contended fallback's floor is on by
    /// default; its `0` rollback (0.10.24's admission, no file) must reach the job.
    /// `DARKBLOOM_TTFT_NATIVE_PREFILL_EVIDENCE`: GLM's and MiMo's long-prompt
    /// prefill estimate is on by default; its `0` rollback must reach the job.
    /// `DARKBLOOM_TTFT_IDLE_CACHE_SWEEP`, `DARKBLOOM_TTFT_SEGMENT_RETENTION`
    /// and `DARKBLOOM_TTFT_SEGMENT_HOST_ZEROS`: the idle-gated cache sweep and
    /// retained, host-zeroed paged KV segments are on by default; each
    /// rollback must reach the provider job too.
    /// `DARKBLOOM_TTFT_MEDIA_PREP_STREAM`: Qwen 3.5-family media preparation
    /// runs on its own GPU stream by default; its rollback must reach the job.
    /// `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM`: off by default; an on word moves
    /// Gemma 4 media preparation to its own GPU stream too.
    /// `DARKBLOOM_MIMO_PERSISTENT_WIRED_RESIDENCY`: native MiMo standing
    /// residency is on by default; exact `0` / `false` / `no` / `off` is the
    /// rollback, which must reach the launchd provider job to take effect.
    /// `DARKBLOOM_GLM_PERSISTENT_WIRED_RESIDENCY`: the same default-on standing
    /// residency for a published GLM engine, with the same rollback values.
    /// `DARKBLOOM_QWEN4_WIRED_RESIDENCY`: the same standing residency for a
    /// Qwen4-35B-A3B slot, on by default beside other models on an M5 Ultra with
    /// 256 GB or more, off elsewhere; an on word and the rollback `0` must both reach the job.
    /// `DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS`: that residency's idle heartbeat,
    /// 1000 ms by default; `0` is its rollback.
    /// `DARKBLOOM_MIMO_COMPLETE_PREFIX`: model-scoped SSD prefix caching is
    /// on by default for the supported MiMo identities; preserve its opt-out
    /// in the provider job independently of the global cache kill switch.
    /// `DARKBLOOM_PREFIX_CACHE_SSD_INCREMENTAL_CHECKPOINTS`: eligible complete
    /// checkpoints are written as deltas by default; the rollback to complete
    /// files must reach the job.
    /// `DARKBLOOM_PREFIX_CACHE_PARALLEL_STAGE`: checkpoint restores read
    /// and authenticate chunks ahead of the copy by default; the rollback to
    /// the sequential stage must reach the job.
    /// `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION`: a donor's
    /// terminal follows its complete-checkpoint write by default; the opt-in
    /// to answer first must reach the job to apply to an installed provider.
    /// `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES`: on by default since 0.10.20
    /// (`0`, `false`, `no` or `off` turns it off); on, a fleet-novel prompt that
    /// declares tools or continues a conversation still writes its complete
    /// checkpoints (`FollowUpCheckpointAdmission`).
    /// `DARKBLOOM_PREFIX_CACHE_SSD_WRITE_ORDER`: the write budget goes to likely
    /// reuse first by default; the rollback (`0`) must reach the job.
    /// `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW`: new checkpoints wait in memory
    /// (opt-in); the switch, the size (`_HOLD_MAX_MB`) and the smaller minimum
    /// (`_HOLD_SMALL`) must reach the job.
    /// `DARKBLOOM_PREFIX_CACHE_SSD_COVERED_WRITES`: on by default for Gemma 4
    /// 26B; the rollback (`0`) must reach the job.
    /// `DARKBLOOM_TTFT_GDN_BLOCKED`: the SDK keeps a four-row Qwen GDN prompt
    /// kernel wherever its parity probe finds it bit-exact, which says nothing
    /// about speed; the stock-kernel rollback must reach the job. Spelled out
    /// because its reader (`GatedDeltaPrefill.mode`) is internal to `MLXLMCommon`.
    /// `MiMoV26DecodeDefaults.environmentKeys`: the MiMo short-forward decode
    /// kernels (fused norms, distinct-expert MXFP4, FP32 router GEMV) are on by
    /// default in the SDK; their per-kernel rollbacks use the same values.
    /// `DARKBLOOM_MIMO_RECTANGULAR_VERIFY` and
    /// `MiMoV26DecodeDefaults.verifyEnvironmentKeys`: exact rectangular MTP
    /// verification is the MiMo default; each rollback must reach the job.
    /// `DARKBLOOM_TTFT_PROMPT_CACHE` and its `_MB` / `_VERIFY` knobs: scoped
    /// prompt-token reuse is on by default; `0` / `false` / `off` / `no` is
    /// the rollback.
    /// `DARKBLOOM_STRICT_TOOL_GRAMMAR` / `DARKBLOOM_STRICT_TOOL_GRAMMAR_ALL_TOOLS`:
    /// `strict` Qwen 3.5-family calls follow their schemas in the sampler, by
    /// default on the MoE builds and Qwen 3.8 (`on` adds the 9B, an off word
    /// restores unconstrained calls, a list picks the builds); `on` for the
    /// second extends it to calls of tools that are not `strict`.
    /// `DARKBLOOM_TTFT_TEMPLATE_LOOPS=0` renders cached prompts with the
    /// template as served. `DARKBLOOM_TTFT_COLD_LOAD_RELEASE=0` restores the
    /// fully serial FIFO.
    /// `DARKBLOOM_GEMMA_JSON_ANSWERS`: Gemma 4 JSON `response_format` answers
    /// are grammar-constrained by default; `off` restores prompt-only answers.
    /// `DARKBLOOM_JSON_ANSWERS_MEDIA`: JSON `response_format` answers to requests
    /// with images or video take the same grammar on the media path (Gemma 4
    /// and the Qwen-family JSON-answer models), by default; `0` keeps them
    /// prompt-only.
    /// `DARKBLOOM_GEMMA_PROMPT_CONTRACT_V2`: the provider advertises Gemma 4
    /// prompt contract 2 and renders it when a coordinator request asks, by
    /// default; `off` stops advertising it and renders version 1 everywhere.
    /// `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE`: Qwen JSON answers constrain client
    /// schemas outside the subset by default; `off` restores their decline.
    /// `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE_VALIDATE_WIDENED`: widened Qwen
    /// answers are checked against the caller's schema when `1`, off by default.
    /// `DARKBLOOM_QWEN_JSON_WHITESPACE_CAP` / `DARKBLOOM_QWEN_JSON_TOOL_FREE_CHOICES`:
    /// Qwen JSON answers cap whitespace outside strings and end a closed value
    /// with its terminator, and a request with a tool-free `tool_choice` is
    /// constrained, by default; each `0` rollback must reach the job.
    /// `DARKBLOOM_QWEN_JSON_ANSWER_RESERVE`: a Qwen JSON answer's thought ends
    /// with 64 to 256 tokens left for the answer by default; its `0` rollback
    /// must reach the job. `DARKBLOOM_BONSAI9B_JSON_ANSWERS`: the Bonsai 2 9B's
    /// JSON answers are grammar-constrained by default; its `0` rollback must
    /// reach the job. `DARKBLOOM_QWEN4_JSON_ANSWERS`: Qwen4-35B-A3B's JSON
    /// answers are grammar-constrained by default (`1` adds Flash-Next); its `0`
    /// rollback must reach the job. `DARKBLOOM_LOCAL_NONCOMPLIANCE_CODE`: the
    /// local API's refusal of a broken answer or a second call carries code
    /// `tool_noncompliance` by default; its `0` rollback must reach the job.
    /// `DARKBLOOM_TOOLSCHEMA_REF_RESOLVE_MODELS`: the local API's tool-schema
    /// `$ref` resolution per model; `off` keeps the repair's string typing.
    /// `DARKBLOOM_TTFT_SHAPE_WARMUP`: the load-time shape warmup is on by
    /// default; its `0` rollback must reach the job too.
    /// `DARKBLOOM_CALIBRATION_FAST_RETRY`: an interrupted first calibration
    /// bootstrap retries at the next idle gap by default; its `0` rollback
    /// must reach the job.
    /// `DARKBLOOM_GLM_RECTANGULAR_VERIFY`: rectangular adaptive MTP verification
    /// is the GLM default; its serial-target rollback must reach the job.
    /// `DARKBLOOM_GLM_JSON_ANSWERS`: GLM JSON `response_format` answers are
    /// grammar-constrained by default; its `0` rollback must reach the job.
    /// `DARKBLOOM_GLM_JSON_SCHEMA_MISS=release`: a GLM JSON answer whose value
    /// misses its schema at a natural stop is exposed instead of refused.
    /// `DARKBLOOM_LENGTH_FINISH_AT_LIMIT` / `DARKBLOOM_STRICT_CALLS_AS_GENERATED`:
    /// an answer cut at the token limit ends as `length`, and a streamed
    /// `strict` call that fails its check after the start leaves as generated,
    /// by default; `0`, `off` or `false` restores each refusal.
    /// `DARKBLOOM_REFUSE_FAILED_STREAMED_CALLS`: a streamed call whose frame
    /// fails after it started is refused by default; an off word restores
    /// closing it with the arguments it sent.
    /// `DARKBLOOM_LENGTH_FINISH_WITH_CALLS`: a response the token limit ended
    /// after whole calls finishes `length` by default for an Inkling 2 `auto`
    /// request with declared tools; an on or off word sets it for all.
    /// `DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS`: an on word adds Gemma 4
    /// `auto` requests with declared tools to that default; off by default.
    /// `DARKBLOOM_QWEN_CALL_END_GUARD`: Qwen 3.5–3.8 admit no end of turn while
    /// a call frame is open, by default; an off word samples as before.
    /// `DARKBLOOM_MEDIA_ON_EVERY_ROLE`: media in a system, assistant or tool
    /// message is rendered where the chat template renders it, by default; an
    /// off word keeps only user-message media again.
    /// `DARKBLOOM_GLM_REFERENCE_TOOL_HISTORY`: GLM-5.3-Flash serves history
    /// tool-call arguments and tool schemas in shapes vLLM and the OpenAI API
    /// accept, by default; an off word restores refusing inexact numbers,
    /// repeated keys and tool-call markers in arguments.
    /// `DARKBLOOM_GLM_DECODE_STEPS_BETWEEN_CHUNKS`,
    /// `DARKBLOOM_NEMOTRON_SUPER_DECODE_STEPS_BETWEEN_CHUNKS`,
    /// `DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS` and
    /// `DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS`: GLM, the Super owner,
    /// Gemma 4 and Qwen4-35B-A3B run decode-only steps between prompt chunks by
    /// default; `0` is each rollback.
    /// `DARKBLOOM_TTFT_TRACE` (diagnostic): off by default; an on word logs each
    /// streamed local request's first-token path.
    /// `DARKBLOOM_LOCAL_HEAD_HOLD_WAKE`: on by default, releasing a held local
    /// response head at its first token; `0` waits for the hold's next look.
    /// `DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE`: off by default; an on word has Only
    /// me's lifecycle loop write its state files only on change or every 2 s.
    /// `DARKBLOOM_NEMOTRON_SUPER_FIRST_CONTENT_REFUSAL`: Super refuses at once a
    /// coordinator request its measured pace cannot answer before the forwarded
    /// first-content deadline, by default; an off word starts every request.
    /// `DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_VIDEO`: a Super video request takes
    /// one of the owner's two media rows by default; an off word keeps a video
    /// exclusive with other media again.
    /// `DARKBLOOM_TTFT_STREAM_TOOL_CALLS` / `DARKBLOOM_TTFT_THINK_CONTENT_SEED`:
    /// incremental `auto` tool calls and the plain-tail Qwen content seed are
    /// on by default; exact `0` is each rollback.
    /// `DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS`: forced Gemma 4, Qwen 3.5–3.8,
    /// GPT-OSS, MiMo V2.6, Nemotron 3.5 and Bonsai 2 calls stream to a client
    /// that streams by default; an off word withholds them all again, and
    /// `DARKBLOOM_TTFT_STREAM_FORCED_QWEN_TOOL_CALLS` or
    /// `DARKBLOOM_TTFT_STREAM_FORCED_GPTOSS_TOOL_CALLS` one family's.
    /// `DARKBLOOM_TTFT_STREAM_NATIVE_TOOL_CALLS`: MiMo V2.6, Nemotron 3.5 and Bonsai 2
    /// calls (`auto` and forced) stream to a client that streams by default;
    /// an off word withholds them again.
    /// `DARKBLOOM_TTFT_STREAM_GLM_TOOL_CALLS`: GLM-5.3-Flash calls (`auto` and
    /// forced) stream to a client that streams by default; an off word
    /// withholds them until the end of generation again.
    /// `DARKBLOOM_MAX_IMAGES_PER_REQUEST`: one image cap for every model instead
    /// of the per-model defaults (Qwen 64, Gemma 24, others 16); `16` restores
    /// the earlier cap.
    /// `DARKBLOOM_GEMMA4_NAX_ROW_MAP`: eligible Gemma expert prefill uses the
    /// row-mapped NAX route by default; exact `0` restores its original graph.
    /// `DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS` and `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD`
    /// (SDK-read, once per process): Gemma 4's MTP rounds commit by operation
    /// count and its feed-forward (QAT-lattice experts included) runs as a
    /// compiled trace, by default; `0` restores each one's previous path.
    /// `DARKBLOOM_GEMMA4_CB_OPS` (SDK-read, once per process): operations per
    /// command buffer for Gemma 4's decode steps and short MTP rounds (100 by
    /// default; `0` keeps MLX's defaults).
    /// `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED` (SDK-read, once per
    /// process): that trace also covers decode and verification steps of 8 to
    /// 16 rows; `0` keeps those rows eager. Outputs are the same.
    /// `DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE`,
    /// `DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS`, `DARKBLOOM_GEMMA4_PARALLEL_ARGMAX`,
    /// `DARKBLOOM_GEMMA4_IDLE_WAKE` (`_LONG_BACKOFF`, `_COALESCE`) and
    /// `DARKBLOOM_CBV2_STEP_HOTPATH` (SDK-read, once per process, all default
    /// off): T3-CB's Gemma 4 CBv2 decode scaling opt-ins and the shared CBv2
    /// step metadata cache; an on value enables each, unset keeps the parent.
    /// `DARKBLOOM_GEMMA4_MTP_DRAFTS_AHEAD` (SDK-read, once per process): exact
    /// `1` sends Gemma 4's next drafts off behind the running round.
    /// `DARKBLOOM_GEMMA4_MTP_WIDE_WINDOWS` (SDK-read, once per process): exact
    /// `1` keeps its verify windows of 8 to 11 rows on the programs of small steps.
    /// `DARKBLOOM_GEMMA4_MTP_ROUND_COSTS` (SDK-read, once per process): numbers such as
    /// `1.60,1.83` stand for the measured round costs of a request that decodes alone.
    /// `DARKBLOOM_GEMMA4_MTP_ROUND_COST_FACTORS` (SDK-read, once per process): numbers
    /// such as `1.05,1.04` multiply those measured costs instead; `1.05/1.06,1.04` tells
    /// requests at temperature 0 from those that draw their tokens.
    /// `DARKBLOOM_GEMMA4_MTP_EXACT_JSON` (SDK-read, once per process): exact `1`
    /// verifies the drafts of a JSON answer that writes alone with the bits of plain steps.
    /// `DARKBLOOM_CERTIFIED_TOKENS` (default on; an off word restores the
    /// parent decoding for every model): the seam-wide certified-token rollback.
    /// `DARKBLOOM_GEMMA4_NAX_GROUP32`: the Gemma 4 row-mapped NAX group32
    /// tile, on by default on M5 Ultra; `0` keeps the parent kernel.
    /// `DARKBLOOM_GEMMA4_PREFILL_BLOCK_GROUP` (SDK-read, once per process): how
    /// many equal attention blocks of Gemma 4's prompts go to the GPU in one launch,
    /// 4 by default on M5 Ultra, 1 on other chips; `0` sends each on its own. Outputs keep their bits.
    /// `DARKBLOOM_GEMMA4_FUSED_EXPERT_REDUCTION` (SDK-read, once per process): Gemma
    /// 4's prompts reduce their expert rows in one launch, by default on M5 Ultra
    /// only; `0` restores the three passes, `1` turns it on for other M5 chips. Outputs keep their bits.
    /// `DARKBLOOM_GEMMA4_FUSED_NORMS` (SDK-read, once per process): exact `1`
    /// opts Gemma 4's decode-shaped forwards into the checked M5 kernels (norm
    /// chains, paged attention prologue, expert routing, GeGLU, expert sum);
    /// unset or anything else keeps the reference path. Outputs keep their
    /// bits. `DARKBLOOM_GEMMA4_FUSED_ATTENTION_PROLOGUE`,
    /// `DARKBLOOM_GEMMA4_FUSED_ROUTING`, `DARKBLOOM_EXACT_GEGLU` and
    /// `DARKBLOOM_GEMMA4_FUSED_EXPERT_SUM` (SDK-read): exact `0` keeps that one
    /// component unfused while the opt-in is on.
    /// `DARKBLOOM_GEMMA4_JOINED_READS`, `DARKBLOOM_GEMMA4_EXPERT_FRONT`,
    /// `DARKBLOOM_GEMMA4_EXPERT_DOWN` and `DARKBLOOM_CBV2_TOPP_DRAW` (SDK-read,
    /// once per process): exact `1` runs Gemma 4's decode layers in fewer launches
    /// and draws under top-p without sorting the vocabulary; off otherwise.
    /// `DARKBLOOM_CBV2_TOPP_VERIFY` does the last for the steps that check drafts.
    /// `DARKBLOOM_GEMMA4_FEWER_LAUNCHES_FROM_ROWS` (SDK-read, once per process), 1 to 8: the
    /// fewest requests in a step that takes the first three; `2` leaves a request alone
    /// without them, `0` and `1` every step with them.
    /// Outputs keep their bits.
    /// `DARKBLOOM_QWEN_MTP_MAX_BATCH` (SDK-read, at model load): Qwen 3.5-family
    /// decode rows that may speculate together, 1 to 8 (unset = 1, today's
    /// path). `DARKBLOOM_QWEN_MTP_ROW_WIDTHS`, `DARKBLOOM_QWEN_MTP_COHORT_DRAFTS`
    /// and `DARKBLOOM_QWEN_MTP_VERIFY_SORT_MIN`: its rollbacks.
    /// `DARKBLOOM_QWEN35_DECODE_COMMAND_BUFFERS` (SDK-read, once per process):
    /// the Qwen 3.5 family's plain decode steps commit by operation count by
    /// default; `0`, `off`, `false` or `no` restores MLX's command buffers.
    /// Outputs are the same.
    /// `DARKBLOOM_LOOP_GUARD` / `DARKBLOOM_LOOP_EXIT_THINKING`: the loop guard
    /// and its exit from a repeating Gemma 4 thought are on by default; `0`
    /// turns each off, a list of `model_type`s replaces its default list.
    /// `DARKBLOOM_GPTOSS_FINAL_EXIT`: GPT-OSS's exit for a request without tools
    /// (into the final channel) is on by default; `0`, `off` or `false` keeps it
    /// to tool requests.
    /// `DARKBLOOM_QWEN35_9B_PRESENCE_PENALTY`: Qwen3.5-9B keeps the card's
    /// presence penalty by default; its `0` rollback must reach the job.
    /// `DARKBLOOM_GLM_TOOL_TEXT_FALLBACK`: unparsed `auto` GLM tool output is
    /// text by default; exact `0` restores the 500.
    /// `DARKBLOOM_INKLING_UNDECLARED_CALL_TEXT`: an Inkling 2 call frame in the
    /// answer to an `auto` request that declares no tools is text by default;
    /// exact `0` restores its refusal.
    /// `DARKBLOOM_INKLING_MTP_MAX_DRAFT`: Inkling 2's most drafts per MTP round
    /// (1 to 7, default 7); tokens are unaffected.
    /// `DARKBLOOM_INKLING_MTP_COUPLED`: Inkling 2's coupled drafting (off by
    /// default; `1` turns it on, `0` off); tokens are unaffected.
    /// `DARKBLOOM_GEMMA4_MTP_COUPLED`: Gemma 4's coupled drafting (off by
    /// default; `1` turns it on, `0` off); tokens are unaffected.
    /// `DARKBLOOM_QWEN36_MTP_STOP_STRINGS`, `DARKBLOOM_QWEN36_MTP_CONSTRAINT_SPANS`,
    /// `DARKBLOOM_QWEN36_MTP_GRAMMAR`: Qwen 3.6 (`qwen3.6-35b-a3b-vl-mtp-mxfp8`)
    /// per-build MTP opt-in gates (default off pending M5 GPU qualification;
    /// global `DARKBLOOM_MTP_STOP_STRING_ROWS=0`, `DARKBLOOM_CONSTRAINT_SPANS=0`,
    /// `DARKBLOOM_CBV2_MTP_GRAMMAR=0` kill switches still win).
    /// `DARKBLOOM_QWEN36_DEMANDED_SHORT_CHECKPOINT`,
    /// `DARKBLOOM_QWEN36_DEMANDED_LATEST_CHECKPOINT`: `Qwen35MoEModel` opt-in
    /// gates for demanded short and end-of-prompt SSD checkpoints
    /// (`EngineV2Factory`, default off pending M5 GPU qualification).
    /// `DARKBLOOM_GEMMA_LAYER_SUBMIT`: early layer submission for the Gemma 4
    /// 26B QAT engine on an M5 Ultra only (`GemmaLayerSubmission`), off by
    /// default; an on word sets that engine's stride to 1, `0` is the kill
    /// switch. Tokens are unaffected.
    /// `DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING` (SDK-read, `GrammarOnlyToolParsing`):
    /// the GLM, Gemma and MiMo parsers return calls that break only their
    /// schema; `0`, `off`, `false` or `no` restores their refusals.
    /// `DARKBLOOM_INKLING_FORCED_TOOLS`: Inkling 2 frames forced tool calls in
    /// the sampler by default; an off word restores prompt-forced calls alone.
    /// `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR`: on by default; an off word stops holding
    /// Inkling 2 `auto` calls to a declared name and its schema in the sampler
    /// (`InklingAutoToolGrammar`).
    /// `DARKBLOOM_INKLING_REPEAT_CALL_GUARD`: on by default; an off word lets
    /// an Inkling 2 call identical to the one before it through again
    /// (`InklingRepeatCallGuard`).
    /// `DARKBLOOM_INKLING_THINKING_OFF_ANSWER_PREFILL`: an Inkling 2 request
    /// that turns thinking off with no tools in its prompt answers at once by
    /// default; an off word turns that off on this Mac, whatever the
    /// coordinator's `answer_prefill` hint says.
    /// `DARKBLOOM_INKLING_THINKING_OFF_TOOLS_ANSWER_PREFILL`: auto tools start
    /// at the native message boundary; `1` restores immediate text prefill.
    /// `DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL`: on by default since
    /// 0.10.20 (an off word turns it off); on, a thinking-off Inkling 2 request
    /// with a forced call calls at once (its prompt ends with an empty thought).
    /// `DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL`: on by default since
    /// 0.10.20 (an off word turns it off); on, an Inkling 2 request that declined its reasoning
    /// (`reasoning.exclude` true or `include_reasoning` false) is served as
    /// thinking off, so it answers at once.
    /// `DARKBLOOM_INKLING_THOUGHT_BUDGET`: off unless set; a positive number of
    /// tokens is the most an Inkling 2 row may think before the provider ends
    /// the thought and the model answers (`InklingThoughtBudget`).
    /// `DARKBLOOM_INKLING_MAX_TOKENS_CAP`: off unless set; a positive number
    /// of tokens is the most an Inkling 2 row's engine request asks for, so a
    /// longer row ends there as `length` (`InklingMaxTokensCap`).
    /// `DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD`: an Inkling 2 request with tools
    /// holds its withheld-reasoning heartbeat until its first call or answer
    /// byte by default (`InklingToolHeartbeatHold`); an off word sends it at once.
    /// `DARKBLOOM_INKLING_AUTO_CALL_CHECK`: an Inkling 2 `auto` call is checked
    /// against the request's declaration until the response starts by default
    /// (`InklingAutoCallCheck`); an off word returns it as generated.
    /// `DARKBLOOM_INKLING_TOOL_REASONING_HOLD`: off by default; an on word makes
    /// an Inkling 2 `auto` request with tools hold its visible thought until its
    /// first call or answer byte (`InklingToolReasoningHold`).
    /// `DARKBLOOM_INKLING_AUTO_CALL_RETRY`: off by default; an on word serves an
    /// Inkling 2 `auto` request whose call was refused before anything left once
    /// more on the same Mac, its call framed (`InklingAutoCallRetry`).
    /// `DARKBLOOM_GEMMA_AUTO_CALL_RETRY`: on by default (`0` turns it off); it serves a
    /// Gemma 4 `auto` request whose call was refused before anything left once
    /// more on the same Mac, its call held to its schema by Gemma's tool
    /// grammar (`GemmaAutoCallRetry`).
    /// `DARKBLOOM_GEMMA_AUTO_CALL_CHECK`: a Gemma 4 `auto` call is checked the
    /// same way, and leaves whole, by default (`GemmaAutoCallCheck`); an off
    /// word streams it and returns it as generated.
    /// `DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR`: off by default; an on word holds a
    /// Gemma 4 `auto` call to its declarations in the sampler once it opens,
    /// thoughts and answers free (`GemmaAutoToolGrammar`).
    /// `DARKBLOOM_TOOL_CONSTRAINT_MASKS`: off by default; an on word lets the
    /// forced and no-tool call grammars cache their masks and keep chained
    /// decode (`ToolConstraintMasks`).
    /// `DARKBLOOM_TOOL_ARGUMENT_NULLS`: the call parser reads a schema's JSON
    /// `null` as null (`ToolArgumentNulls`); unset, on for Qwen 3.6 and Qwen 3.5
    /// 35B only; a set value decides for every model.
    /// `DARKBLOOM_TOOL_ARGUMENT_FORMATS`: off by default; an on word makes the
    /// tool-call check assert a string argument's `format` (date-time, date,
    /// time, email, uuid, ipv4, uri) as OpenRouter's validator does.
    /// `DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS`: a Gemma 4 request's tool-call
    /// checks assert `format` and a non-literal `pattern` by default, whatever
    /// the two global switches say (`GemmaToolArgumentChecks`); an off word
    /// keeps Gemma 4 on the global switches.
    /// `DARKBLOOM_TOOL_SCHEMA_TYPELESS_NULL`: off unless exactly `1`; then a
    /// typeless `enum` / `const` holding null compiles for a forced tool
    /// choice as the type its values share (`TypelessNullToolSchemas`).
    /// `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH`: off unless exactly `1`; then a body
    /// whose tool schemas the ingress repair leaves the same JSON keeps the
    /// caller's bytes instead of a re-encode (`ToolSchemaNormalization`).
    /// `DARKBLOOM_GEMMA_TOOL_REASONING_HOLD`: a Gemma 4 `auto` request with tools
    /// holds its thought until the first byte past it by default
    /// (`InklingToolReasoningHold.Mode.gemmaThoughtText`); an off word streams
    /// it at once.
    /// `DARKBLOOM_GPTOSS_FORCED_TOOLS`: GPT-OSS forced tool calls are on by
    /// default; an off word (`off`, `false`, `0`, `none`, `no`, `disabled`)
    /// refuses them and stops advertising them.
    /// `DARKBLOOM_GPTOSS_TOOL_CALL_RECOVERY`: a whole declared GPT-OSS call
    /// written as the answer or inside the analysis is returned as a call by
    /// default (`GPTOSSToolCallRecovery`); `0`, `off`, `false` or `no` returns
    /// it as generated.
    /// `DARKBLOOM_HARMONY_AUTO_TOOL_GRAMMAR`: GPT-OSS `auto` calls follow a
    /// declared name and that function's schema in the sampler by default; an
    /// off word restores calls as generated.
    /// `DARKBLOOM_HARMONY_AUTO_TOOL_WIDEN`: that grammar also holds a schema
    /// outside the subset as written (nullable `anyOf`, a root `$schema`,
    /// value limits) to its structure by default; an off word keeps those
    /// arguments as generated.
    /// `DARKBLOOM_HARMONY_JSON_ANSWERS`: GPT-OSS answers to a JSON
    /// `response_format` hold the final message to the format in the sampler
    /// by default; an off word restores prompt-only answers.
    /// `DARKBLOOM_GLM_MEDIA_GEOMETRY_RESERVATION`: GLM's media memory
    /// reservation is priced from each image's and video's geometry by
    /// default; `0`, `false`, `no` or `off` restores the processor's ceilings.
    /// `DARKBLOOM_GLM_LONG_VIDEO_FIT`: GLM shrinks the frames of a clip past
    /// its prepared-pixel cap by default; `0`, `false`, `no` or `off`
    /// restores the refusal.
    /// `DARKBLOOM_GLM_LONG_VIDEO_SAMPLING`: a GLM Mac samples a clip past its
    /// decoded-frame cap down to the frames the cap holds by default; `0`,
    /// `false`, `no` or `off` restores the refusal.
    /// `DARKBLOOM_QWEN_VIDEO_MAX_FRAMES` / `_MAX_TOKENS`: the Qwen builds'
    /// video frame cap and visual-token budget (`8` / `1024` is the earlier size).
    /// `DARKBLOOM_QWEN4_VIDEO_BUDGET`: Qwen4-35B-A3B's clips take those caps by
    /// default; `0` keeps the checkpoint's own sampling (up to 768 frames).
    /// `DARKBLOOM_QWEN4_NATIVE_ENCODER`: Qwen4-35B-A3B prompts come from the
    /// SDK's native encoder by default; `0` restores the compat template.
    /// `DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE`: that encoder reuses a scope's
    /// earlier long segments' token IDs by default; `0` tokenizes every segment.
    /// `DARKBLOOM_QWEN4_IMAGE_GEOMETRY_RESERVATION`: a native Qwen4 image's KV
    /// reservation is its own visual tokens by default; `0` restores the flat 1,024.
    /// `DARKBLOOM_QWEN4_IMAGE_TOKENS`: an opt-in per-image visual-token cap for
    /// Qwen4-35B-A3B still images (`MediaIngest.qwen4ImageMaxTokens`); unset or
    /// `0` keeps each image at the checkpoint's own size (the default).
    /// `DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS`: Qwen4-35B-A3B requests that
    /// carry positions pass them to their decode steps in the text form (SDK
    /// `EngineLoopV2.qwen4DecodeTextPositions`, read once per process); on by
    /// default (`SDKFeatureDefaults`), `0` turns it off. An operator's value is
    /// forwarded at its value; the release's own `1` never is.
    /// The SDK's native Qwen4 kill switches (`Qwen4KillSwitches.all`) are
    /// forwarded by `passthroughEnvironment` only at a restoring value.
    /// `DARKBLOOM_LOCAL_MEMORY_WAIT_SECONDS`: a bound on how long the owner's
    /// local request waits for memory running requests hold (`OwnerMemoryWait`;
    /// none by default); `0` refuses it at once.
    /// `DARKBLOOM_LOCAL_FIRST_TOKEN_WAIT`: the owner's local request on a pair
    /// waits for its first token with no first-token allowance by default;
    /// `0`, `false`, `no` or `off` restores the pair's allowance.
    /// `DARKBLOOM_GLM_SHARED_GRANT_WAIT`: a GLM request that fits GLM alone waits
    /// for its share beside other loaded models by default; `0`, `false`, `no` or
    /// `off` refuses it at once, as 0.10.17 did.
    /// `DARKBLOOM_DECODE_RATE_IDLE_MAX_AGE_SECONDS`: an idle slot stops publishing
    /// a decode rate older than this (1,800 s by default); `0`, `false`, `no` or
    /// `off` publishes the last rate however old, as 0.10.17 did.
    static let installedArmKeys: Set<String> = [
        Qwen4ExpProductionArms.headpackScoreKey, Qwen4ExpProductionArms.pooledOverlayKey,
        Qwen4ExpProductionArms.sb20DecodeKey, Qwen4ExpProductionArms.qsaGQA8DepadKey,
    ]

    private static let listedInferenceKeys = [
        Qwen4DetokBatch.environmentKey,
        "DARKBLOOM_QWEN4_PFMOE",
        Qwen35TemplateFix.forcedThinkingEnvironmentKey,
        HarmonyFinalHeaderFilter.commentaryEnvironmentKey,
        QwenStrayThinkClose.environmentKey,
        // Qwen4's tool declarations from a coordinator-sorted body render in
        // their restored member order; `0` renders them sorted (`ToolOrderRestore`).
        ToolOrderRestore.environmentKey,
        CoordinatorToolNulls.environmentKey,
        // The heartbeat's token budget prices the target auxiliary buffers the
        // engine's admission charges; `0` prices the bridge's own rate
        // (`TruthfulAuxBudget`).
        TruthfulAuxBudget.environmentKey,
        // The same for Inkling 2's drafter state; off unless `1`, `true`,
        // `yes` or `on`.
        TruthfulAuxBudget.inklingEnvironmentKey,
        // A could-never-fit capacity refusal reaches the coordinator as
        // `request_exceeds_node`; `0` keeps `request_exceeds_node_budget`
        // (`ExceedsNodeReason`).
        ExceedsNodeReason.environmentKey,
        // Qwen4-35B-A3B is advertised only where it can load now; `0` lists it
        // as before (`Qwen4TruthfulListing`).
        Qwen4TruthfulListing.environmentKey,
        EngineV2Factory.maxPartialPrefillsKey,
        EngineV2Factory.prefillChunkKey,
        EngineV2Factory.stepTokenBudgetKey,
        EngineV2Factory.qwen4A3BStripeKey,
        EngineV2Factory.qwen38PrefillChunkKey,
        "DARKBLOOM_PREFIX_CACHE_SSD_BATCH_LRU",
        "DARKBLOOM_CBV2_DEADLINE_RETIRED_INFLIGHT",
        "DARKBLOOM_QWEN35_DECODE_INTERLEAVE",
        "DARKBLOOM_PREFIX_CACHE_SSD_CHECKPOINT_MAX_STAGE_MB",
        "DARKBLOOM_PREFIX_CACHE_SSD_MAX_STAGE_MB",
        "DARKBLOOM_NATIVE_CHECKPOINT_DEFAULTS",
        "DARKBLOOM_DOWNLOAD_SEGMENTS",
        "DARKBLOOM_QWEN35_PAGED_BANK",
        "DARKBLOOM_GLM_GPU_LIMIT_KV",
        "DARKBLOOM_PROFILE_MTP_INELIGIBLE",
        "DARKBLOOM_CBV2_CANONICAL_PREFILL",
        "DARKBLOOM_CBV2_CANONICAL_PREFILL_GRID",
        "DARKBLOOM_CBV2_TURN_CONTINUATION",
        "DARKBLOOM_PREFIX_CACHE_SSD_COMPRESSION",
        "DARKBLOOM_PREFIX_CACHE_SSD_UTILITY_RETENTION",
        "DARKBLOOM_CBV2_ELASTIC_WINDOW",
        "DARKBLOOM_GEMMA_TP_ASSISTANT",
        "DARKBLOOM_GEMMA4_REQUEST_PROBE",
        "DARKBLOOM_GEMMA4_PREFILL_LAST_QUERY",
        "DARKBLOOM_CBV2_PAGED_LAST_QUERY",
        "DARKBLOOM_GEMMA4_FUSED_QKV",
        "DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_MAX_ROWS",
        "DARKBLOOM_VISION_FEATURE_CACHE",
        "DARKBLOOM_SSD_FIRST_SIGHT",
        "DARKBLOOM_CBV2_SELECTIVE_KV",
        "DARKBLOOM_MTP_STATEFUL_PREFIX_GUARD",
        PrefillDeadlineMode.environmentKey,
        DeadlineAdmissionFixes.environmentKey,
        DeadlineRefusalProbe.environmentKey,
        // F27 (a): `0` admits a busy Mac's requests unprojected until its
        // first isolated prefill rate (`ContendedPrefillAdmission`).
        ContendedPrefillAdmission.environmentKey,
        // The contended fallback's floor; `0` restores 0.10.24's
        // unfloored contended rate and reads or writes no file (`DeadlineRateFloor`).
        DeadlineRateFloor.environmentKey,
        NativePrefillEvidence.environmentKey,
        // Ordinary engines' sub-calibration (`< 512` token) prefill filter is
        // on by default; its `0` rollback must reach the job too.
        ShortColdPrefillFilter.environmentKey,
        GlobalKVCacheBudget.idleCacheSweepEnvironmentKey,
        EngineV2Factory.segmentRetentionEnvironmentKey,
        EngineV2Factory.segmentHostZerosEnvironmentKey,
        EngineV2VisionPrefill.mediaPrepStreamEnvironmentKey,
        EngineV2VisionPrefill.gemmaMediaPrepStreamEnvironmentKey,
        SystemMemory.availabilityEnvironmentKey,
        "DARKBLOOM_UNIFIED_MEMORY_BUDGET",
        MiMoV26WiredResidency.environmentFlag,
        GLM5NextWiredResidency.environmentFlag,
        Qwen4WiredResidency.environmentKey,
        Qwen4WiredResidency.heartbeatEnvironmentKey,
        PrefixCachePolicy.mimoCompletePrefixEnvironmentFlag,
        SSDPrefixCachePolicy.incrementalCheckpointsFlag,
        SSDPrefixCachePolicy.parallelStageFlag,
        SSDPrefixCachePolicy.fastPlanesFlag,
        SSDPrefixCachePolicy.terminalBeforePublicationFlag,
        FollowUpCheckpointAdmission.environmentKey,
        SSDPrefixCachePolicy.coveredWritesFlag,
        SSDPrefixCachePolicy.writeOrderFlag,
        SSDHeldFilesPolicy.flag,
        SSDHeldFilesPolicy.capFlag,
        SSDHeldFilesPolicy.smallFlag,
        SSDPrefixCachePolicy.ttlModeEnvironmentFlag,
        RequestCachePolicy.localServingEnvironmentKey,
        LocalCacheScope.environmentKey,
        "DARKBLOOM_TTFT_GDN_BLOCKED",
        EngineV2SlotFactory.mimoRectangularVerifyEnvironmentKey,
        GemmaJSONAnswerPolicy.environmentKey,
        MediaJSONAnswers.environmentKey,
        GemmaPromptContract.environmentKey,
        PromptTokenCachePolicy.environmentKey,
        PromptTokenCachePolicy.capacityEnvironmentKey,
        PromptTokenCachePolicy.verifyEnvironmentKey,
        PromptTokenCachePolicy.ttlEnvironmentKey,
        // The re-registration timing's rollback (`UnauthorizedConnectionRecovery`).
        UnauthorizedConnectionRecovery.environmentKey,
        QwenStrictToolGrammar.environmentKey,
        QwenStrictToolGrammar.allToolsEnvironmentKey,
        QwenStrictToolGrammar.nullableChoiceEnvironmentKey,
        QwenStrictToolGrammar.nemotronEnvironmentKey,
        NemotronSuperToolGrammar.environmentKey,
        ChatTemplateLoopRewrites.environmentKey,
        Inkling2PromptContract.laterSystemEnvironmentKey,
        ToolSchemaRefPolicy.environmentKey,
        // SDK-read (`StreamingGemma4ReasoningParser.reopenedThoughtsEnabled`, once per
        // process): reopened Gemma thoughts go to reasoning; `0` keeps 0.10.12's parsing.
        "DARKBLOOM_GEMMA_REOPENED_THOUGHTS",
        WorkFIFOPolicy.coldLoadReleaseEnvironmentKey,
        ModelCalibrationPolicy.shapeWarmupEnvironmentKey,
        // An interrupted first bootstrap retries at the next 0.5 s idle gap;
        // `0` restores the 30 s backoff (`ModelCalibrationPolicy.fastRetry`).
        ModelCalibrationPolicy.fastRetryEnvironmentKey,
        TokenLimitCutPolicy.environmentKey,
        TokenLimitCutPolicy.cutFramesEnvironmentKey,
        StrictToolCallPolicy.environmentKey,
        FailedStreamedCallPolicy.environmentKey,
        LengthFinishWithCallsPolicy.environmentKey,
        LengthFinishWithCallsPolicy.gemmaEnvironmentKey,
        QwenCallEndGuard.environmentKey,
        GLM5NextProtectedModel.rectangularVerifyEnvironmentKey,
        JSONAnswerPolicy.glmEnvironmentKey,
        GLM5NextSchemaMiss.environmentKey,
        EngineV2Factory.glm5NextDecodeStepsKey,
        NemotronSuperLocalPrefill.decodeStepsKey,
        EngineV2Factory.gemma4DecodeStepsKey,
        EngineV2Factory.qwen4DecodeStepsKey,
        LocalTTFTTrace.environmentKey,
        LocalHeadHoldWake.environmentKey,
        LifecycleStateWriteGate.environmentKey,
        NemotronSuperLocalBridgeBuilder.concurrentImagesKey,
        NemotronSuperLocalBridgeBuilder.concurrentVideoKey,
        NemotronSuperLocalBridgeBuilder.firstContentRefusalKey,
        MediaIngest.maxImagesEnvironmentKey,
        MediaIngest.everyRoleEnvironmentKey,
        GLM5NextPromptPolicy.referenceToolHistoryEnvironmentKey,
        ToolStreamPreparation.streamToolCallsEnvironmentKey,
        ToolStreamPreparation.streamForcedToolCallsEnvironmentKey,
        ToolStreamPreparation.streamForcedQwenToolCallsEnvironmentKey,
        ToolStreamPreparation.streamForcedGPTOSSToolCallsEnvironmentKey,
        InklingForcedToolCalls.environmentKey,
        InklingAutoToolGrammar.environmentKey,
        InklingRepeatCallGuard.environmentKey,
        GPTOSSToolCallRecovery.environmentKey,
        ToolStreamPreparation.streamNativeToolCallsEnvironmentKey,
        ToolStreamPreparation.streamGLMToolCallsEnvironmentKey,
        JSONAnswerPolicy.familiesEnvironmentKey,
        QwenJSONSchemaRewrite.environmentKey,
        QwenJSONSchemaRewrite.validateWidenedEnvironmentKey,
        JSONAnswerPolicy.qwenWhitespaceCapEnvironmentKey,
        JSONAnswerPolicy.qwenToolFreeChoicesEnvironmentKey,
        JSONAnswerPolicy.qwenAnswerReserveEnvironmentKey,
        JSONAnswerPolicy.bonsai9BEnvironmentKey,
        JSONAnswerPolicy.qwen4EnvironmentKey,
        LocalNoncomplianceRefusal.environmentKey,
        ReasoningPromptProbe.plainTailContentSeedEnvironmentKey,
        "DARKBLOOM_GEMMA4_NAX_ROW_MAP",
        "DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS",
        "DARKBLOOM_GEMMA4_CB_OPS",
        "DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD",
        "DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED",
        "DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE",
        "DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS",
        "DARKBLOOM_GEMMA4_MTP_DRAFTS_AHEAD",
        "DARKBLOOM_GEMMA4_MTP_WIDE_WINDOWS",
        "DARKBLOOM_GEMMA4_MTP_ROUND_COSTS",
        "DARKBLOOM_GEMMA4_MTP_ROUND_COST_FACTORS",
        "DARKBLOOM_GEMMA4_MTP_EXACT_JSON",
        "DARKBLOOM_GEMMA4_PARALLEL_ARGMAX",
        "DARKBLOOM_GEMMA4_IDLE_WAKE",
        "DARKBLOOM_GEMMA4_IDLE_WAKE_LONG_BACKOFF",
        "DARKBLOOM_GEMMA4_IDLE_WAKE_COALESCE",
        "DARKBLOOM_CBV2_STEP_HOTPATH",
        // Seam-wide certified-token rollback, plus T3-KER's row-mapped NAX
        // group32 opt-in.
        "DARKBLOOM_CERTIFIED_TOKENS",
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD",
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW",
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE",
        "DARKBLOOM_GEMMA4_NAX_GROUP32",
        "DARKBLOOM_GEMMA4_PREFILL_BLOCK_GROUP",
        "DARKBLOOM_GEMMA4_FUSED_EXPERT_REDUCTION",
        "DARKBLOOM_GEMMA4_FUSED_NORMS",
        "DARKBLOOM_GEMMA4_FUSED_ATTENTION_PROLOGUE",
        "DARKBLOOM_GEMMA4_FUSED_ROUTING",
        "DARKBLOOM_EXACT_GEGLU",
        "DARKBLOOM_GEMMA4_FUSED_EXPERT_SUM",
        "DARKBLOOM_GEMMA4_JOINED_READS",
        "DARKBLOOM_GEMMA4_EXPERT_FRONT",
        "DARKBLOOM_GEMMA4_EXPERT_DOWN",
        "DARKBLOOM_GEMMA4_FEWER_LAUNCHES_FROM_ROWS",
        "DARKBLOOM_CBV2_TOPP_DRAW",
        "DARKBLOOM_CBV2_TOPP_VERIFY",
        // SDK-read (`Qwen35InlineMTPAssistant`, at model load): Qwen 3.5-family decode
        // rows that may speculate together (unset = one row, today's path) and the
        // cohort rollbacks.
        "DARKBLOOM_QWEN_MTP_MAX_BATCH",
        "DARKBLOOM_QWEN_MTP_ROW_WIDTHS",
        "DARKBLOOM_QWEN_MTP_COHORT_DRAFTS",
        "DARKBLOOM_QWEN_MTP_VERIFY_SORT_MIN",
        MTPAutomaticVerificationPolicy.gemmaLoneRowEnvironmentKey,
        MTPAutomaticVerificationPolicy.gemmaTwoDraftsEnvironmentKey,
        MTPAutomaticVerificationPolicy.gemmaM5UltraLoneRowEnvironmentKey,
        MTPAutomaticVerificationPolicy.gemmaGroupDraftsEnvironmentKey,
        SDKFeatureDefaults.gemmaJSONDraftsKey,
        MTPAutomaticVerificationPolicy.gemmaMaxDraftPromptTokensEnvironmentKey,
        GemmaLayerSubmission.environmentKey,
        EngineV2KVQuantizationPolicy.gemmaNativeRowsBeforeAssistantEnvironmentKey,
        "DARKBLOOM_QWEN35_DECODE_COMMAND_BUFFERS",
        // SDK-read (`CBv2MTPConfig.envPenaltySpeculation`, once per process): rows
        // with a presence/frequency penalty speculate with exact acceptance;
        // `0`, `false`, `no` or `off` keeps them target-only (0.10.15).
        MTPPenaltyRows.environmentKey,
        // SDK-read (`CBv2MTPConfig.envRepetitionPenaltySpeculation`, once per process):
        // rows with a repetition penalty speculate with exact acceptance on the builds
        // that opt in; `0`, `false`, `no` or `off` keeps them target-only.
        MTPRepetitionPenaltyRows.environmentKey,
        // SDK-read (`CBv2MTPConfig.envStopStringSpeculation`, once per process): rows
        // with `stop` strings speculate on the builds that opt in; `0`, `false`, `no`
        // or `off` keeps them target-only.
        MTPStopStringRows.environmentKey,
        Inkling2MTPProfilePolicy.maxDraftKey,
        Inkling2MTPProfilePolicy.fixedDraftKey,
        Inkling2MTPProfilePolicy.coupledKey,
        Gemma4MTPCoupledPolicy.coupledKey,
        // Qwen 3.6 per-build MTP opt-ins (`SDKFeatureDefaults`, default off).
        SDKFeatureDefaults.qwen36StopStringMTPKey,
        SDKFeatureDefaults.qwen36ConstraintSpansKey,
        SDKFeatureDefaults.qwen36GrammarMTPKey,
        // Qwen 3.6 / Qwen35MoEModel demanded checkpoint opt-ins (`EngineV2Factory`, default off).
        EngineV2Factory.qwen35MoEDemandedShortCheckpointKey,
        EngineV2Factory.qwen35MoEDemandedLatestCheckpointKey,
        // SDK-read (`CBv2MTPConfig.envLogprobSpeculation`, once per process): rows
        // that request logprobs speculate on the builds that opt in; `0`, `false`,
        // `no` or `off` keeps them target-only.
        MTPLogprobRows.environmentKey,
        // SDK-read (`CBv2MTPConfig.envLogitBiasSpeculation`, once per process): rows
        // with a `logit_bias` speculate on the builds that opt in; `0`, `false`,
        // `no` or `off` keeps them target-only.
        MTPLogitBiasRows.environmentKey,
        // SDK-read (`CBv2MTPConfig.envBatchDepth` in `CBv2MTPRoundDriver`): `0`
        // restores the minimum of the rows' own MTP depths for a batch.
        "DARKBLOOM_CBV2_MTP_BATCH_DEPTH",
        // SDK-read (`Inkling2Model.mtpCommandBufferOperations`, once per process):
        // operations per Inkling 2 MTP-round command buffer (400); `0` keeps MLX's
        // defaults, as 0.10.19 did.
        "DARKBLOOM_LOCAL_CATALOG",
        "DARKBLOOM_INKLING_FOLD_SYSTEM",
        "DARKBLOOM_INKLING_THINKING_OFF_SKIPS_THOUGHT",
        "DARKBLOOM_GITHUB_RELEASE_MIRROR",
        "DARKBLOOM_DESKTOP_EXTENDED_ACTIONS",
        "DARKBLOOM_CANCELLED_ROW_ADMISSION_WAIT",
        "DARKBLOOM_MTP_MUSE_GLIMMER_DEPTH",
        "DARKBLOOM_R2_CHUNKS",
        "DARKBLOOM_LM_STUDIO_DISCOVERY",
        "DARKBLOOM_CLUSTER_SESSION_DIGESTS",
        "DARKBLOOM_INKLING2_DECODE_CB_OPS",
        "DARKBLOOM_INKLING2_GATE_FEW",
        "DARKBLOOM_INKLING2_CERTIFIED_VERIFY",
        "DARKBLOOM_INKLING2_CERTIFIED_BAN",
        "DARKBLOOM_INKLING2_CERTIFIED_HEAD",
        "DARKBLOOM_INKLING2_PREP_ANY_LENGTH",
        "DARKBLOOM_INKLING2_MIXDOWN_OUTS",
        "DARKBLOOM_INKLING2_DSPARK_SDPA_DIRECT",
        "DARKBLOOM_INKLING2_ROW_SKIP",
        "DARKBLOOM_INKLING2_SIBLING_VERIFY",
        "DARKBLOOM_INKLING2_POST_VERIFY_OVERLAP",
        "DARKBLOOM_INKLING2_DSPARK_POST_VERIFY_SPEC",
        "DARKBLOOM_CBV2_MTP_CERTIFIED_VERIFY",
        "DARKBLOOM_CBV2_MTP_POST_VERIFY_SPEC",
        "DARKBLOOM_INKLING2_MTP_CB_MB",
        "DARKBLOOM_PREWARM_ALL",
        "DARKBLOOM_PREWARM_PROMPT_ROWS",
        "DARKBLOOM_INKLING2_MTP_CB_OPS",
        "DARKBLOOM_INKLING2_BOUNDED_PREFILL",
        // Inkling2Env.firstRaw gives these operator overrides precedence over
        // bounded prefill. Preserve the strings so launchd sees the same veto.
        "DARKBLOOM_INKLING2_PREFILL_EARLY_STRIDE",
        "DARKBLOOM_INKLING2_PREFILL_EARLY_FIRST",
        "DARKBLOOM_INKLING2_PREFILL_CB_OPS",
        // SDK-read (`CBv2PrefixCheckpointStride.current`, once per process): which
        // prefill chunk boundaries take a prefix checkpoint: `all` (the default),
        // `last` or a whole number n.
        "DARKBLOOM_PREFIX_CHECKPOINT_STRIDE",
        // SDK-read (`LogitsPipelineV2.topKFirstEnabled`, once per process): a
        // sampled row whose top-k is at most 1,024 sorts only its top-k
        // candidates; on by default (`SDKFeatureDefaults`), `0` turns it off.
        "DARKBLOOM_CBV2_TOPK_FIRST",
        // SDK-read (`Qwen4ExpPLEResidency.useMmap(forModelType:)`, at each native
        // Qwen4 load): `1` reads n-gram rows from SSD, `0` keeps them resident,
        // for every Qwen4 model; unset keeps each type's default
        // (`Qwen4NgramResidency`). A value `provider.toml` projected is not forwarded.
        // A release build forwards neither residency key (`providerEnvironment`).
        Qwen4NgramResidency.environmentKey,
        // SDK-read (`Qwen4ExpPLEResidency.resolvedMode(forModelType:)`): `memory`
        // or `ssd` for every Qwen4 model, winning over the switch above.
        Qwen4NgramResidency.residencyEnvironmentKey,
        // SDK-read (`CBv2SchedulerConfig.envFinishingPromptsPassPartialCap`, once
        // per process): a waiting text prompt that finishes in one step is
        // admitted beside a partial prefill; on by default, `0` turns it off.
        "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE",
        // SDK-read (`CBv2SchedulerConfig.envFinishingPromptsClaimUnderFixedGrid`,
        // once per process): under a fixed prefill chunk grid (Qwen4-35B-A3B),
        // a waiting text prompt whose remainder fits one grid cell takes the
        // next step's cell instead of waiting for a long prompt's whole
        // prefill; off unless `1`, `true`, `yes` or `on`.
        "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE_ON_GRID",
        // SDK-read (`CBv2LayerSubmission.configuredStride`, once per process):
        // every CBv2 engine without its own stride submits its decode steps'
        // graphs every N attention layers; unset or `0` is off.
        "DARKBLOOM_CBV2_LAYER_SUBMIT",
        // SDK-read (`CBv2LayerSubmission.configuredIncludesPrefill`, once per
        // process): `1`, `true`, `yes` or `on` also submits steps that carry
        // prompt work early; unset or anything else keeps it to decode.
        "DARKBLOOM_CBV2_LAYER_SUBMIT_PREFILL",
        "DARKBLOOM_CBV2_STRIDED_SEGMENT_WRITE",
        // SDK-read (`Inkling2DSparkDrafter.rowBlocksFromEnvironment`, once per
        // process): `1` runs each row's DSpark block over its own context in a
        // multi-row round; off unless set.
        "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS",
        // SDK-read (`Inkling2DSparkDrafter.boundedRowsFromEnvironment`, once
        // per process): `1` bounds the drafter's queued feature rows and
        // charges its state what it then holds at most; off unless set.
        "DARKBLOOM_INKLING2_DSPARK_BOUNDED_ROWS",
        // SDK-read, once per process: the parts of Inkling 2's small drafter, on by
        // default on every chip (`inklingDrafterSettings`). A `0`
        // turns each off; `DARKBLOOM_FASTER_0113=0` turns all of them off.
        "DARKBLOOM_INKLING2_ADAPTIVE_DEPTH",
        "DARKBLOOM_INKLING2_DSPARK_APPROX_BASE",
        "DARKBLOOM_INKLING2_DSPARK_ATTN_BITS",
        "DARKBLOOM_INKLING2_DSPARK_BASE_BITS",
        "DARKBLOOM_INKLING2_DSPARK_BITS",
        "DARKBLOOM_INKLING2_DSPARK_CTX_Q8",
        "DARKBLOOM_INKLING2_DSPARK_EARLY_CTX",
        "DARKBLOOM_INKLING2_DSPARK_FOLD_BITS",
        "DARKBLOOM_INKLING2_DSPARK_FUSED_KERNELS",
        "DARKBLOOM_INKLING2_DSPARK_LAST_TRIM",
        "DARKBLOOM_INKLING2_DSPARK_SHORTLIST",
        InklingLayerSubmission.environmentKey,
        // SDK-read, once per process: Inkling 2's packed attention weights. The first
        // packs, the second keeps only the tiles, the rest are the codecs that would
        // come on with the first. `DARKBLOOM_INKLING2_LOSSLESS_CODEC=0` turns all off.
        "DARKBLOOM_INKLING2_LOSSLESS_CODEC",
        "DARKBLOOM_INKLING2_PACKED_TILES_ONLY",
        "DARKBLOOM_INKLING2_PREFILL_UNEMBED",
        "DARKBLOOM_INKLING2_EXPERT_WTILE_UP",
        "DARKBLOOM_INKLING2_EXPERT_WTILE_DOWN",
        "DARKBLOOM_INKLING2_DEC_BITREV",
        "DARKBLOOM_INKLING2_MX_PLANE",
        // SDK-read (`EngineLoopV2.nativeSegmentReleaseEnvironmentKey`): idle seconds
        // before an issued GLM pool returns its free segments; `0` is the rollback.
        "DARKBLOOM_NATIVE_SEGMENT_RELEASE",
        NativeReasoningBudget.environmentKey,
        // SDK-read (`GemmaFunctionParser.schemaCoercionEnabled`): quoted Gemma
        // numbers typed by the tool's schema at frame close; `0` keeps strings.
        "DARKBLOOM_GEMMA_SCHEMA_COERCION",
        // SDK-read (`GemmaFunctionParser.compatSchemaReading`), opt-in `1`: the
        // compatibility reader reads unquoted Gemma values by their schema, as
        // the strict parser does: a typed field gets its value (off, the text).
        "DARKBLOOM_GEMMA_COMPAT_SCHEMA_READING",
        // SDK-read (`GemmaFunctionParser.quotedLiterals`), opt-in `1`: a quoted
        // `true` / `false` / `null` becomes its literal only where the declared
        // type (one, or a list without string) includes boolean / null.
        "DARKBLOOM_GEMMA_QUOTED_LITERALS",
        // Opt-in `1` (`GemmaFormatResample`): one same-Mac fresh draw for a
        // Gemma 4 call refused for `format` or `pattern` alone.
        "DARKBLOOM_GEMMA_FORMAT_RESAMPLE",
        // Opt-in `1` (`GemmaChosenToolRetry`): one same-Mac retry of a refused
        // Gemma 4 call, held to the schema of the function it chose.
        "DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY",
        // Opt-in `1` (`GemmaRetryBesideLoopExit`): a Gemma 4 same-Mac retry is
        // admitted beside the loop exit, while that exit has not fired.
        "DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT",
        // Opt-in `1` (`GemmaGrammarText`): Gemma 4 call grammars may write tab,
        // line breaks and `<` in free strings, never a structural marker.
        "DARKBLOOM_GEMMA_GRAMMAR_TEXT",
        // SDK-read (`ToolArgumentOrder.enabledInProcess`, once per process):
        // Qwen XML tool calls keep their arguments in generation order; `0`
        // returns them key-sorted.
        "DARKBLOOM_TOOL_ARGUMENT_ORDER",
        // SDK-read (`ToolParserFixes.enabledInProcess`, once per process):
        // `0` restores the earlier tool-call parser behaviour.
        "DARKBLOOM_TOOL_PARSER_FIXES",
        // SDK-read (`QwenXMLValueClose`, once per process), and by the
        // provider's Qwen call grammar and call end guard when they are built:
        // a Qwen XML value's `</parameter>` closes it only before whitespace and
        // `<parameter=` or `</function>`; `0` closes it at the first one.
        "DARKBLOOM_QWEN_VALUE_CLOSE",
        // A forced call outside the compiled schema subset is served on the
        // families without a schema grammar; `0` refuses it (`ForcedToolWiden`).
        ForcedToolWiden.environmentKey,
        // Every `auto` and forced call frame held to its declaration on the
        // named types (`ToolArgumentGrammar`); unset holds Qwen4-35B-A3B's
        // only, and `0` restores it off there too.
        ToolArgumentGrammar.environmentKey,
        // A held Qwen4-35B-A3B call frame caps each run of whitespace the
        // parser skips at 64 bytes; `1` every family, `0` unbounded runs
        // everywhere (`QwenToolWhitespaceCap`).
        QwenToolWhitespaceCap.environmentKey,
        // A held Qwen4-35B-A3B text value pending its close simulates only the
        // pieces that can be refused there; `1` every family, `0` the full
        // simulation everywhere (same mask, slower; `QwenValueCloseFastMask`).
        QwenValueCloseFastMask.environmentKey,
        // F31's grammar half (a held frame's and the Qwen 3.5 call end guard's
        // value close) for Qwen4-35B-A3B unset; `1` every family, `0` off
        // everywhere (`QwenValueCloseGrammar`).
        QwenValueCloseGrammar.environmentKey,
        // Empty messages, an out-of-range temperature and an invalid
        // json_schema are refused with 400; `0` serves them (`RequestValidation`).
        RequestValidation.environmentKey,
        ProviderUsageHistory.sqliteKey,
        "DARKBLOOM_MODEL_SLOT_REVIEW",
        "DARKBLOOM_PLANNED_RECONNECT",
        QwenOpenCallClosurePolicy.environmentKey,
        Gemma4SystemPartsRender.environmentKey,
        "DARKBLOOM_CLUSTER_OWNER_APPROVAL",
        "DARKBLOOM_REQUEST_RESUME",
        GemmaOrphanCallGuard.environmentKey,
        ToolConstraintSchemaCompiler.PropertyNames.environmentKey,
        // Declined reasoning is withheld on every covered family; `0` keeps
        // it to Flint, GLM-5.3 and Inkling 2 (`ProviderPromptContractPipeline`).
        ProviderPromptContractPipeline.declinedReasoningEnvironmentKey,
        // A Qwen4-35B-A3B logprobs request with no thinking control renders
        // the no-thinking prompt; `0` keeps thinking on by default
        // (`Qwen4LogprobsThinkingDefault`).
        Qwen4LogprobsThinkingDefault.environmentKey,
        // The provider's splitters and filters find, hold and cut markers by
        // scalar; `0` restores every Character search (`ProviderScalarMarkers`).
        ProviderScalarMarkers.environmentKey,
        GenerationLoopGuardPolicy.environmentKey,
        GenerationLoopExitThinkingPolicy.environmentKey,
        GenerationLoopExitThinkingPolicy.finalExitEnvironmentKey,
        EngineV2SamplingDefaults.qwen35NineBPenaltyEnvironmentKey,
        GLM5ToolSuffix.environmentKey,
        Inkling2OutputChannels.undeclaredCallTextEnvironmentKey,
        Inkling2AnswerPrefill.environmentKey,
        Inkling2AnswerPrefill.toolsEnvironmentKey,
        Inkling2AnswerPrefill.forcedCallEnvironmentKey,
        Inkling2AnswerPrefill.declinedReasoningEnvironmentKey,
        InklingThoughtBudget.environmentKey,
        InklingMaxTokensCap.environmentKey,
        InklingToolHeartbeatHold.environmentKey,
        InklingAutoCallCheck.environmentKey,
        // Opt in to checking even after visible output and using captured
        // declarations when the Inkling auto grammar or retry is enabled.
        InklingAutoCallCheck.everyCallKey,
        InklingToolReasoningHold.environmentKey,
        InklingToolReasoningHold.gemmaEnvironmentKey,
        InklingToolReasoningHold.qwen4EnvironmentKey,
        InklingAutoCallRetry.environmentKey,
        GemmaAutoCallRetry.environmentKey,
        GemmaAutoCallCheck.environmentKey,
        GemmaToolArgumentChecks.environmentKey,
        GemmaAutoCallCheck.frameAtLimitKey,
        ToolArgumentNulls.environmentKey,
        ToolConstraintValidation.formatsEnvironmentKey,
        TypelessNullToolSchemas.environmentKey,
        ToolSchemaNormalization.passthroughEnvironmentKey,
        // The broad schema check's verdicts are pass/fail/undecided and only a
        // decisive fail refuses; `0` restores the two-valued verdicts
        // (`ToolConstraintValidation.schemaTriState`, TESTAUDIT D7-S1).
        ToolConstraintValidation.triStateEnvironmentKey,
        // Opt-in (`1`): a non-literal `pattern` is decided by a JavaScript
        // `u`-mode subset; unset decides only literal patterns (`JSPatternRegex`,
        // TESTAUDIT D7-L1).
        JSPatternRegex.environmentKey,
        // A Gemma 4 `auto` call is held to its declarations in the sampler once
        // it opens (`GemmaAutoToolGrammar`); on by default, `0` turns it off.
        GemmaAutoToolGrammar.environmentKey,
        GemmaToolFastPath.environmentKey,
        // Declared integer ranges compile without doubling per digit; an off
        // word restores the previous construction (`ToolIntegerRanges`).
        ToolIntegerRanges.environmentKey,
        // Every tool call is checked against the declaration as received before
        // it leaves (`ToolCallSchemaGuard`); `0` restores calls as generated.
        ToolCallSchemaGuard.environmentKey,
        // The model types whose tool calls read `nullable` as Draft 7 does
        // (`ToolCallSchemaGuard.readsDraft7Nullable`); unset: Gemma 4 and Qwen4.
        ToolCallSchemaGuard.draft7NullableEnvironmentKey,
        // A Gemma 4 prompt that fails to render on a tool's schema says so
        // (`Gemma4UnsupportedToolSchema`); `0` keeps the template failure.
        Gemma4UnsupportedToolSchema.environmentKey,
        // SDK-read (`GemmaHeldStartAtLimit`): a held partial Gemma start tag at
        // the token limit is text, not a cut call; `0` restores the cut call.
        "DARKBLOOM_GEMMA_HELD_START_AT_LIMIT_TEXT",
        // Opt-in (`1`): forced and no-tool call grammars cache their masks and
        // keep chained decode (`ToolConstraintMasks`); off by default.
        ToolConstraintMasks.environmentKey,
        // A forced Gemma call's grammar reads the vocabulary once per state;
        // `0` walks every token by itself (`GemmaForcedCallScan`).
        GemmaForcedCallScan.environmentKey,
        // Flint's JSON strings admit `\uXXXX` exactly as JSONDecoder reads it;
        // `0` admits any four hex digits (`FlintJSONSurrogatePairs`, D7-S2).
        FlintJSONSurrogatePairs.environmentKey,
        // A token's logprob `bytes` are its own vocabulary bytes; `0` restores
        // the decoded text's bytes (`LogprobRawBytes`, TESTAUDIT LP-1).
        LogprobRawBytes.environmentKey,
        // With it on, a SentencePiece `<0xNN>` piece's `bytes` are its byte;
        // `0` keeps the text's bytes for such pieces (Gemma's byte fallback).
        LogprobRawBytes.byteFallbackEnvironmentKey,
        // A non-finite logprob is written as -9999.0; `0` passes it unchanged
        // (`LogprobFiniteClamp`).
        LogprobFiniteClamp.environmentKey,
        // A returned `<think>` thought's tokens leave `logprobs.content`; `0`
        // returns them as before (`ReturnedThoughtLogprobs`).
        ReturnedThoughtLogprobs.environmentKey,
        // A negative integer `seed` is its bit pattern; `0` refuses it with a
        // 400 (`SeedAnyInteger`, TESTAUDIT PM-1).
        SeedAnyInteger.environmentKey,
        // `max_completion_tokens` is the output limit, the smaller with
        // `max_tokens`; `0` restores each path's earlier reading
        // (`MaxCompletionTokens`, TESTAUDIT PM-2).
        MaxCompletionTokens.environmentKey,
        // A prompt that fills one Mac's window reaches the coordinator as a
        // pair's (`capacity` / `request_exceeds_context`); `0` restores
        // `invalid_request` / `client_error` (`ContextRefusalAsPair`, PE-1).
        ContextRefusalAsPair.environmentKey,
        // Media every provider refuses the same way is a 400; `0` restores the
        // retryable refusal (`FinalMediaRefusals`).
        FinalMediaRefusals.environmentKey,
        // Qwen4's reasoning_tokens counts the thought's generated token ids;
        // `0` re-tokenizes the reasoning text (`ReasoningTokensFromIDs`, UD-1).
        ReasoningTokensFromIDs.environmentKey,
        // Nemotron Super's client stops skip its reasoning and tool-call
        // frames; `0` matches them everywhere (`SuperStopScope`).
        SuperStopScope.environmentKey,
        // Diffusion Gemma's client stops skip its thought and tool-call frames
        // (needs the SDK's scoped native block decoder); `0` matches them
        // everywhere (`NativeBlockStopScope`).
        NativeBlockStopScope.environmentKey,
        // SDK-read (`StreamFailureClass`, once per process): a streamed failure
        // reports the collected response's class (`tool_noncompliance` for
        // output that breaks the request's contract); `0` restores
        // `server_error` frames. The local API's framed errors only.
        "DARKBLOOM_STREAM_FAILURE_CLASS",
        // SDK-read (`CollectedLogprobs`, once per process): a collected chat
        // completion keeps the logprob entries its stream would; `0` keeps
        // every captured entry.
        "DARKBLOOM_COLLECTED_LOGPROBS_AS_STREAMED",
        // SDK-read (`ResponsesIncompleteItem`, once per process): a Responses
        // item cut by `length` or `content_filter` ends `incomplete`; `0`
        // keeps it `completed`. The local API only.
        "DARKBLOOM_RESPONSES_INCOMPLETE_ITEM",
        GrammarOnlyToolParsing.environmentKey,
        GPTOSSForcedToolCalls.environmentKey,
        GPTOSSAutoToolGrammar.environmentKey,
        GPTOSSAutoToolGrammar.widenEnvironmentKey,
        GPTOSSJSONAnswers.environmentKey,
        GLM5NextVisionBudget.geometryEnvironmentKey,
        GLM5NextVisionBudget.longVideoFitEnvironmentKey,
        GLM5NextVisionBudget.longVideoSamplingEnvironmentKey,
        MediaIngest.qwenVideoFramesEnvironmentKey,
        MediaIngest.qwenVideoTokensEnvironmentKey,
        MediaIngest.qwen4MoEVideoBudgetEnvironmentKey,
        Qwen4NativeChatEncoding.environmentKey,
        // Gemma 4's native non-Jinja chat encoder is opt-in; unset or off keeps
        // the template route (`Gemma4NativeChatEncoding`).
        PromptContractIdentity.gemma4NativeEncoderEnvironmentKey,
        Gemma4NativeChatEncoding.verifyEnvironmentKey,
        Qwen4SegmentTokenCache.environmentKey,
        Qwen4ImageReservation.environmentKey,
        MediaIngest.qwen4ImageMaxTokensKey,
        "DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS",
        "DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL",
        "DARKBLOOM_CBV2_DECODE_FIXED_COST",
        "DARKBLOOM_CBV2_DECODE_PRIORITY",
        "DARKBLOOM_CBV2_DECODE_ROW_COST",
        "DARKBLOOM_CBV2_MULTI_DECODE_HOLD_CAP",
        "DARKBLOOM_CBV2_PREFILL_DECODE_BUDGET",
        "DARKBLOOM_CBV2_PREFILL_DECODE_MAX_ROWS",
        "DARKBLOOM_CBV2_PREFILL_HOLD_WAITERS",
        "DARKBLOOM_CBV2_PREFILL_TOKEN_COST",
        "DARKBLOOM_QWEN4_ALIGN_THREE_PROMPTS",
        "DARKBLOOM_QWEN4_DECODE_MOE_SB20",
        "DARKBLOOM_QWEN4_GDN_HALF_OUT_JOIN",
        "DARKBLOOM_QWEN4_GDN_HALF_OUT_V2",
        "DARKBLOOM_QWEN4_GDN_PREFILL_FGATES",
        "DARKBLOOM_QWEN4_GDN_PREFILL_SLIDE_V2",
        "DARKBLOOM_QWEN4_HEAD_TILE_ROWS6",
        "DARKBLOOM_QWEN4_JOIN_B3_PREFOLD",
        "DARKBLOOM_QWEN4_LAYER_SUBMIT_BATCH",
        "DARKBLOOM_QWEN4_MOE_COMBINE_VEC8",
        "DARKBLOOM_QWEN4_MTP_B3_EARLY_MOE",
        "DARKBLOOM_QWEN4_MTP_B3_PLANE_HEAD",
        "DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET",
        "DARKBLOOM_QWEN4_MTP_COHORT_SMALL_PLAN_CAP",
        "DARKBLOOM_QWEN4_MTP_DEPTH_POLICY",
        "DARKBLOOM_QWEN4_MTP_PREWARM_ENVELOPE",
        "DARKBLOOM_QWEN4_MULTIROW_MOE_FRONT_BAND",
        "DARKBLOOM_QWEN4_PFMOE_AHEAD",
        "DARKBLOOM_QWEN4_PFMOE_PANELS",
        "DARKBLOOM_QWEN4_PFMOE_REG_FAST_WIDE",
        "DARKBLOOM_QWEN4_PLAIN_LONGCTX_STACK",
        "DARKBLOOM_QWEN4_PLAIN_SINGLE_CB",
        "DARKBLOOM_QWEN4_PREFILL_DENSE_GDN_IN_TILES",
        "DARKBLOOM_QWEN4_PREFILL_DENSE_TALL",
        "DARKBLOOM_QWEN4_PREFILL_DENSE_V2",
        "DARKBLOOM_QWEN4_PREFILL_MAX_DEFERRALS",
        "DARKBLOOM_QWEN4_PREFILL_SLICE_LAYERS",
        "DARKBLOOM_QWEN4_PREFILL_SLICE_PENDING_ROWS",
        "DARKBLOOM_QWEN4_QSA_BLOCK_BITMAP",
        "DARKBLOOM_QWEN4_QSA_FUSED_GATED",
        "DARKBLOOM_QWEN4_QSA_GATE_FUSED",
        "DARKBLOOM_QWEN4_QSA_GQA8_DEPAD",
        "DARKBLOOM_QWEN4_QSA_HEADPACK_SCORE",
        "DARKBLOOM_QWEN4_QSA_PACKED_SCORE",
        "DARKBLOOM_QWEN4_QSA_POOLED_APPEND_EVAL",
        "DARKBLOOM_QWEN4_QSA_POOLED_BANK_KEEP",
        "DARKBLOOM_QWEN4_QSA_POOLED_BANK_TIGHT",
        "DARKBLOOM_QWEN4_QSA_POOLED_INPLACE",
        "DARKBLOOM_QWEN4_QSA_POOLED_OVERLAY",
        "DARKBLOOM_QWEN4_QSA_SELECT_REFRESH",
        "DARKBLOOM_QWEN4_QSA_TOPK_PARTITIONS",
        "DARKBLOOM_QWEN4_QSA_WIDE_BN",
        "DARKBLOOM_QWEN4_QSA_WIDE_GROUPS",
        "DARKBLOOM_QWEN4_SPARSE_BATCH_OPT",
        OwnerMemoryWait.environmentName,
        OwnerMemoryWait.firstTokenWaitEnvironmentName,
        OwnerMemoryWait.sharedGrantWaitEnvironmentName,
        DecodeRateIdleAge.environmentKey,
        // The sub-floor rule's off switch (`EngineV2Bridge.subFloorRefusalKey`).
        EngineV2Bridge.subFloorRefusalKey,
        // Track 2 compact binary chunk framing, wire fast path, networking
        // tuning, wire v2 and hot-swap planner.
        CompactChunkFraming.providerEnvironmentKey,
        ProviderWireFastPath.environmentKey,
        ProviderNetworkingTuning.environmentKey,
        WireV2.providerEnvironmentKey,
        ModelHotSwapSwitch.environmentKey,
        // Co-residency memory manager and memory-mapped weights.
        CoResidencyMemoryPolicy.environmentKey,
        CoResidencyMemoryPolicy.mmapWeightsEnvironmentKey,
        // Idle residency, CBv2 idle wake, finishing-lane and prefill-publish switches.
        IdleResidencyHeartbeat.environmentKey,
        "DARKBLOOM_CBV2_IDLE_WAKE",
        "DARKBLOOM_CBV2_IDLE_WAKE_LONG_BACKOFF",
        "DARKBLOOM_CBV2_IDLE_WAKE_COALESCE",
        "DARKBLOOM_CBV2_WARM_FINISHING_CLAIM",
        "DARKBLOOM_CBV2_FINISHING_LANE_MAX_TOKENS",
        "DARKBLOOM_CBV2_PREFILL_COMPLETION_PUBLISH",
        // Prompt prep, detokenization, telemetry batching & scheduling fairness.
        PromptTokenCarryPolicy.environmentKey,
        IncrementalDetokenizerPolicy.environmentKey,
        ChatTemplateLoopRewrites.unscopedKey,
        ToolConstraintFactory.cacheEnvironmentKey,
        EngineV2Factory.gptossDecodeStepsKey,
        ProviderTelemetryBatch.environmentKey,
        ProviderSchedulingFairness.switchKey,
        ProviderSchedulingFairness.shortPromptTokensKey,
        ProviderSchedulingFairness.longPromptTokensKey,
        ProviderSchedulingFairness.maxLongPrefillsKey,
        ProviderLoop.coalesceTerminalCapacityKey,
        ProviderLoop.coalesceAdmitCapacityKey,
        "DARKBLOOM_GEMMA4_RECT_ATTENTION",
        Gemma4NativeChatEncoding.fastRenderEnvironmentKey,
        // Track 4 + Wave 2 SSD prefix-cache provider switches.
        PrefixCacheAdvertisementCoalescer.environmentFlag,
        EngineV2MediaPrefixCacheKeys.environmentKey,
        SSDPrefixCachePolicy.sharedWriteBudgetFlag,
        SSDPrefixCachePolicy.exactBudgetAdmissionFlag,
        SSDPrefixCachePolicy.readyFullAnchorsFlag,
        SSDPrefixCachePolicy.ssdHitStageFloorFlag,
        SSDPrefixCachePolicy.fastCheckpointCodecFlag,
        SSDPrefixCachePolicy.duplicateIdentityCacheFlag,
        SSDPrefixCachePolicy.pinnedRecoveryScanFlag,
        SSDPrefixCachePolicy.elevatedStageFlag,
        "DARKBLOOM_PAIR_CACHE_ADVERTISEMENT",
        "DARKBLOOM_PREFIX_CHECKPOINT_GENERATED",
        // Track 4 MLX SDK prefix-cache switches read by the linked SDK in this
        // process. Exact values survive into the installed service; the SDK
        // parsers own their affirmative-value semantics.
        "DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS",
        "DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT",
        "DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX",
        "DARKBLOOM_PREFIX_RECURRENT_PROMPT_END",
        // Train-B SDK switches. The SDK owns defaults, including the opt-in
        // allocator governor and its tuning keys.
        "DARKBLOOM_QWEN4_PAGED_SEGMENT_TAIL",
        "DARKBLOOM_CBV2_HYBRID_PREFIX_DEDUP",
        "DARKBLOOM_CBV2_IDLE_ALLOCATOR_CACHE_TRIM",
        "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR",
        "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_CACHE_HIGH_MB",
        "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_COOLDOWN_MS",
        "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_RESOURCE_HIGH_PERCENT",
        "DARKBLOOM_CBV2_PAGED_ALLOCATOR_V2",
        "DARKBLOOM_CBV2_PAGED_SEGMENT_BINDING_CACHE",
        "DARKBLOOM_PREFIX_CACHE_FAST_ROW_ENCODE",
        "DARKBLOOM_GEMMA4_VISION_POS_GATHER",
        "DARKBLOOM_CBV2_CHAIN_PAST_DEFERRED_WAITERS",
        "DARKBLOOM_CBV2_MTP_MIXED_CARRY_ROUNDS",
        // 0.11.0 opt-in SDK switches (default OFF: mlx-swift-lm #628, #629,
        // #635, #652, #653, #666, #670) forwarded at the operator's exact value.
        "DARKBLOOM_QWEN4_QSA_TOPK_COMPACT_DESC",
        "DARKBLOOM_CBV2_MTP_WIDTH_LEARNING",
        "DARKBLOOM_CBV2_MTP_EARLY_DRAFTS",
        "DARKBLOOM_CBV2_HYBRID_RADIX_SYNTHESIS",
        "DARKBLOOM_MULTI_MODEL_SPECULATIVE_DRAFTS",
        "DARKBLOOM_CBV2_PACKED_PREFILL_MIXED_SAMPLE",
        "DARKBLOOM_CBV2_ENGINE_PROFILE",
        "DARKBLOOM_DEEPSEEK_V4_SINK_FLAG_CACHE",
        "DARKBLOOM_GLM5NEXT_DECODE_CB_OPS",
        "DARKBLOOM_GLM5NEXT_MTP_CB_OPS",
        "DARKBLOOM_INKLING2_MTP_MAX_DRAFT",
        "DARKBLOOM_QWEN4_GDN_PREFILL_SLIDE",
        "DARKBLOOM_QWEN4_PREFILL_ROW_OWNED_ROUTE",
        "DARKBLOOM_MIMO_V26_DECODE_CB_OPS",
        "DARKBLOOM_MIMO_V26_MTP_CB_OPS",
        "DARKBLOOM_MUSE_GLIMMER",
        "DARKBLOOM_MTP_MUSE_GLIMMER_ROWS",
        "DARKBLOOM_MUSE_GLIMMER_REFERENCE_TOOL_CALLS",
        "DARKBLOOM_MUSE_GLIMMER_REFERENCE_PROMPT",
        "DARKBLOOM_MUSE_GLIMMER_DECODE_CB_OPS",
        "DARKBLOOM_MUSE_GLIMMER_MTP_CB_OPS",
        // Provider /metrics hardware load, power, thermal and fan gauges.
        HardwareTelemetrySwitch.environmentKey,
        // Provider stream error taxonomy/retry/cancel architecture.
        ProviderStreamErrorArchitecture.environmentKey,
    ] + exactInferenceOverrides + MiMoV26DecodeDefaults.environmentKeys + MiMoV26DecodeDefaults.verifyEnvironmentKeys
        + sweepRules.keys.sorted()

    /// Shipping-profile keys no other rule forwards, each at exactly its
    /// rollback (`SDKFeatureDefaults.shippingSettings`), so an installed
    /// service keeps an operator's rollback. A profile value is never operator
    /// input and never written into a plist, so one that turns a path on does
    /// not persist outside the profile. The profile's Qwen4 kill switches keep
    /// their restore-only rule (`Qwen4KillSwitches.passthrough`).
    static let shippingProfileRules: [String: Rule] = {
        let listed = Set(listedInferenceKeys).union(specialRules.keys)
        var rules: [String: Rule] = [:]
        for setting in SDKFeatureDefaults.shippingSettings.values
        where !listed.contains(setting.key) && Qwen4KillSwitches.byKey[setting.key] == nil {
            rules[setting.key] = .exactValues([setting.rollback])
        }
        return rules
    }()

    /// What `0` stands for where a profile setting's way back is another value,
    /// as `32` for a width: `0` turns every profile setting off that has an
    /// off. One that only pins what the SDK does anyway has none, so its `0` is
    /// left out and the start says so (`ServingProcessEnvironment.ignoredLine`).
    static let zeroStandsFor: [String: String] = shippingProfileRules.keys.reduce(into: [:]) { out, key in
        guard let setting = SDKFeatureDefaults.shippingSettings[key], setting.rollback != "0",
              setting.rollback != setting.value else { return }
        out[key] = setting.rollback
    }

    /// The values of `key` the service takes, for a line its owner reads.
    static func allowedValues(_ key: String) -> String {
        var values = Set(Qwen4KillSwitches.byKey[key]?.restoringValues ?? [])
        if zeroStandsFor[key] != nil { values.insert("0") }
        switch entry(for: key)?.rule {
        case .exactValues(let accepted): values.formUnion(accepted)
        case .boundedInteger(let range): return "\(range.lowerBound) to \(range.upperBound)"
        default: break
        }
        return values.isEmpty ? "see its documentation" : values.sorted().joined(separator: " or ")
    }

    static let providerInferenceKeys = listedInferenceKeys + shippingProfileRules.keys.sorted()

    static let providerServiceKeys = [
        "DARKBLOOM_DRAIN_TIMEOUT_SECONDS",
        "DARKBLOOM_PREFIX_CACHE",
        "DARKBLOOM_PREFIX_CACHE_MEMORY",
        MemoryOnlyPrefixCachePolicy.modeEnvironmentKey,
        MemoryOnlyPrefixCachePolicy.maximumMegabytesEnvironmentKey,
        "DARKBLOOM_PREFIX_CACHE_DISK_GB",
        "DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY",
        "DARKBLOOM_MLX_RESOURCE_DEBUG", "DARKBLOOM_CBV2_PAGED_KV",
        "DARKBLOOM_CBV2_KV_QUANTIZATION",
        "DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION",
        "DARKBLOOM_CBV2_MTP", "DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS",
        "DARKBLOOM_CONSTRAINT_SPANS", "DARKBLOOM_CONSTRAINT_SPAN_BUDGET", "DARKBLOOM_CBV2_MTP_GRAMMAR",
        DeveloperSwitch.kvBackendGuard.environmentKey,
        "DARKBLOOM_MLX_CACHE_LIMIT_GB", "DARKBLOOM_MLX_MEMORY_RESERVE_GB",
        DeveloperSwitch.modelCDN.environmentKey,
        ClusterLocalPairUpdate.environmentKey,
        ClusterMemoryRefusalReplan.environmentKey,
        ClusterJournalAutoRecover.environmentKey,
        ClusterUpdateReplanGuard.environmentKey,
        ServingVolumeCheck.environmentKey,
        // Provider pressure/drain signalling + predictive shedding.
        ProviderPressureSignals.environmentKey,
        ProviderPressureSignals.alternateEnvironmentKey,
        // Provider OOM detection/containment & admission control.
        OOMContainment.environmentKey,
        // The heartbeat says `draining` while containment refuses new work;
        // `0` keeps `serving` or `idle` there.
        OOMContainment.heartbeatEnvironmentKey,
        ProviderAdmissionControlPolicy.environmentKey,
        // Signed digests of each loaded model's tokenizer files, for a
        // coordinator that asks (`ModelArtifactProtocol`); `0` neither offers
        // nor answers them.
        ModelArtifactProtocol.environmentKey,
    ] + providerInferenceKeys

    // MARK: - Provider and watchdog environments

    /// The provider-service environment: a pure function of the installing
    /// environment so foreground and installed-service behavior stay identical.
    /// The entries above are the audit and test contract; this function
    /// implements the same rules directly to keep parent behavior byte-for-byte.
    static func providerEnvironment(
        from environment: [String: String],
        injected: Set<String> = SDKFeatureDefaults.injectedKeys,
        qwen4ResidencyProjected: Bool = Qwen4NgramResidency.projectedHere,
        allowQwen4SSDOffload: Bool = !ServiceLaunchCheck.enforcedInThisBuild
    ) -> [String: String] {
        var out = GemmaOptimizationEnvironment.daemonDrainPassthrough(
            from: environment)
        let exactOverrideSet = Set(exactInferenceOverrides)
        for key in providerServiceKeys
        where !installedArmKeys.contains(key)
            && !SDKFeatureDefaults.isInjected(key, in: environment, injected: injected)
        {
            guard let value = environment[key] else { continue }
            switch sweepRules[key] ?? shippingProfileRules[key] {
            case .exactValues(let values):
                if values.contains(value) { out[key] = value } else if value == "0" { out[key] = zeroStandsFor[key] }
            case .boundedInteger(let range):
                if let number = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)), range.contains(number) {
                    out[key] = String(number)
                }
            default:
                if !value.isEmpty || exactOverrideSet.contains(key) { out[key] = value }
            }
        }
        let heartbeat = CapacityHeartbeatThrottle.environmentKey
        if let ms = CapacityHeartbeatThrottle.overrideMillis(environment[heartbeat]) {
            out[heartbeat] = String(ms)
        }
        let stats = PrefixCachePolicy.statsIntervalEnvironmentFlag
        if let raw = environment[stats], let seconds = Int(raw), (0...86400).contains(seconds) {
            out[stats] = String(seconds)
        }
        // Preserve an explicit width even at or below the plain chunk: the
        // factory disarms that stripe, whereas omission selects the default.
        let stripeKey = EngineV2Factory.qwen4A3BStripeKey
        if let raw = out[stripeKey], !EngineV2Factory.reviewedPrefillStripes.contains(raw) {
            out[stripeKey] = nil
        }
        // A build without Qwen4 SSD offload (release network serving pins memory,
        // `Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing`) never
        // writes an operator's residency into the service plist.
        if !allowQwen4SSDOffload {
            out[Qwen4NgramResidency.residencyEnvironmentKey] = nil
        }
        if !allowQwen4SSDOffload || Qwen4NgramResidency.isInjected(in: environment, projectedHere: qwen4ResidencyProjected) {
            out[Qwen4NgramResidency.environmentKey] = nil
        }
        // The reviewed native Qwen4 kill switches, only at a restoring value:
        // never a diagnostic, an opt-in, a value that turns a path on, or a
        // release default injected by this process or a parent.
        let qwen4Kills = Qwen4KillSwitches.passthrough(from: environment).filter { key, _ in
            !SDKFeatureDefaults.isInjected(key, in: environment, injected: injected)
        }
        out.merge(qwen4Kills) { _, killSwitch in killSwitch }
        // Preserve the restore-only release contract even for keys also known to the SDK.
        let arms = Qwen4ExpProductionArms.forwarding(from: environment).filter { key, _ in
            installedArmKeys.contains(key) && Qwen4KillSwitches.byKey[key] == nil
                && !SDKFeatureDefaults.isInjected(key, in: environment, injected: injected)
        }
        out.merge(arms) { _, arm in arm }
        // Forward this explicit cohort only as a unit, never infer scheduler or cache state.
        let profile = out["DARKBLOOM_QWEN4_KERNEL_PROFILE"]
        let depth = Qwen4ExpProductionArms.cohortDepthKey
        let rows = Qwen4ExpProductionArms.cohortRowsKey
        let mask = "DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK"
        func requested(_ key: String) -> Bool {
            environment[key] == "1" && !SDKFeatureDefaults.isInjected(key, in: environment, injected: injected)
        }
        let layers = "DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS"
        if out["DARKBLOOM_CBV2_FAIR_SHARE_DECODE"] == "1",
           out["DARKBLOOM_CBV2_FAIR_SHARE_TARGET_ROUND_US"] != nil,
           (out["DARKBLOOM_CBV2_FAIR_SHARE_MIN_TOKENS"] ?? "1") == "1",
           (out["DARKBLOOM_CBV2_FAIR_SHARE_DRAFT_DEPTH"] ?? "1") == "1", requested(layers) {
            out[layers] = "1"
        }
        let cachesOff = out["DARKBLOOM_PREFIX_CACHE"] == "0" && out["DARKBLOOM_PREFIX_CACHE_MEMORY"] == "0"
        let longTopKKey = "DARKBLOOM_QWEN4_B3_LONG_TOPK"
        let longTopK = out[longTopKKey].map { $0 != "0" } ?? false
        let reuse = out["DARKBLOOM_QWEN4_B3_GATEUP_REUSE"] == "1"
        let wide = "DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE"
        if (out["DARKBLOOM_QWEN4_QSA_B3_K_FIRST"] == "1" || (cachesOff && longTopK)), requested(wide) {
            out[wide] = "1"
        }
        let sharedGate = "DARKBLOOM_QWEN4_EXACT_SHARED_GATE"
        let dedupFront = "DARKBLOOM_QWEN4_SINGLE_DEDUP_FRONT"
        let w23 = "DARKBLOOM_QWEN4_GDN_W23_VEC"
        let verifyBatch = "DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH"
        let promptRouter = out["DARKBLOOM_QWEN4_ROUTER_PREFILL"] == "1"
            || out["DARKBLOOM_QWEN4_MOE_PREFILL_ROW_ROUTER"] == "1"
        if reuse || promptRouter, cachesOff, requested(sharedGate) { out[sharedGate] = "1" }
        let cohort = cachesOff && out[rows] == "5" && requested(depth)
            && environment["DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET"] == nil
        // Keep explicit matched controls (0) on the same verification recipe as trials (1).
        let narrow = out["DARKBLOOM_QWEN4_B3_SCORE3"] != nil || out["DARKBLOOM_QWEN4_B3_RANK3"] != nil
        let adaptive = out["DARKBLOOM_QWEN4_B3_ADAPTIVE_TOPK"] != nil && out[longTopKKey] == "p4"
            && out["DARKBLOOM_QWEN4_SPARSE_BATCH_OPT"] == "all" && requested(mask)
        let grouped = out["DARKBLOOM_QWEN4_B3_EXPERT_REUSE"] == "1" && out["DARKBLOOM_QWEN4_B3_EXPERT_DOWN"] != nil
            && requested(sharedGate) && requested(dedupFront)
        let gdn3 = out["DARKBLOOM_QWEN4_B3_GDN3"] != nil && requested(w23)
        if cohort, (narrow || adaptive || grouped || gdn3), requested(verifyBatch) {
            if grouped {
                out[sharedGate] = "1"
                out[dedupFront] = "1"
            }
            if gdn3 { out[w23] = "1" }
            out[depth] = "1"
            out[verifyBatch] = "1"
            if requested(mask) { out[mask] = "1" }
        }
        let trio = [
            "DARKBLOOM_QWEN4_MTP_ACCEPT3", "DARKBLOOM_QWEN4_MTP_HEAD6", "DARKBLOOM_QWEN4_MTP_B3_COLD_PREFOLD",
            "DARKBLOOM_QWEN4_MTP_B3_PARALLEL_IDS",
        ].contains { out[$0] == "1" }
        let p3 = ["P3", "P3:blocks", "P3:adaptive", "P3:reuse", "P3:long"].contains(profile ?? "")
        if cohort, (p3 || trio), requested(mask) {
            out[depth] = "1"
            out[mask] = "1"
        }
        if cohort, reuse || longTopK || out["DARKBLOOM_QWEN4_MTP_B3_PROJECT_ONE"] == "1"
            || out["DARKBLOOM_QWEN4_HC_FOLD3_WIDTH"] == "6"
        {
            out[depth] = "1"
            if longTopK, out[wide] == "1", requested(verifyBatch) {
                out[verifyBatch] = "1"
            }
        }
        // Qwen4's network policy switches only tighten (`Qwen4NetworkPolicy`): each is forwarded only at a
        // value its own parser accepts, never a rejected one.
        out.merge(Qwen4NetworkPolicy.passthrough(from: environment)) { _, policy in policy }
        // Explicit empty disables this SDK route; dropping it would restore
        // the unset default. Preserve every supplied value without parsing it.
        let rowMapKey = "DARKBLOOM_GEMMA4_NAX_ROW_MAP"
        if let value = environment[rowMapKey] {
            out[rowMapKey] = value
        }
        // Explicit empty selects the guarded structural path; preserve every
        // supplied value so the installed service matches it.
        let schemaPassthroughKey = ToolSchemaNormalization.passthroughEnvironmentKey
        if let value = environment[schemaPassthroughKey] {
            out[schemaPassthroughKey] = value
        }
        // Persist only the worker opt-in, never native diagnostic/fault flags.
        let workerKey = AppAttestWorkerSelection.qualificationEnvironment
        if environment[workerKey] == "1" {
            out[workerKey] = "1"
        }
        // An explicitly empty/invalid memory policy fails toward free-only in
        // foreground mode too. Persist its canonical value instead of dropping
        // an empty value and silently restoring reclaim credit in the daemon.
        if let value = environment[SystemMemory.availabilityEnvironmentKey] {
            out[SystemMemory.availabilityEnvironmentKey] =
                SystemMemory.AvailabilityPolicy.resolve(value).rawValue
        }
        return out
    }

    static func watchdogEnvironment(from environment: [String: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: watchdogKeys.compactMap { key in
            guard let value = environment[key], !value.isEmpty else { return nil }
            return (key, value)
        })
    }
}
