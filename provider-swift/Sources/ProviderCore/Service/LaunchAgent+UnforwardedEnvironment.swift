import Foundation
import ProviderAppAttest

/// The other half of the service's environment allowlist: every `DARKBLOOM_*`
/// key the provider sources read that `passthroughEnvKeys` does not carry,
/// with the reason it stays out of the service plist.
///
/// launchd does not inherit the installing shell, so a key in neither list
/// works in a foreground run and is silently unset in an installed service.
/// `ServiceEnvironmentReachTests` scans the sources and fails on such a key,
/// on a key declared twice and on an entry no other source spells any more.
/// The same plist environment reaches the cluster service job
/// (`ClusterServiceAgent.job`). The watchdog job has its own short list
/// (`WatchdogAgent.passthroughEnvKeys`).
///
/// Whether a key reaches the service and which builds honour it are two
/// questions. A key that only some builds honour, or that a test or a
/// developer uses to move a location, is a `DeveloperSwitch`: that type
/// spells the key and decides the builds, and its entry here names the case.
extension LaunchAgent {
    /// Why a key is not written into the service plist. Each reason is a
    /// claim about where the key is read; an entry is classified by reading
    /// its reader, not its name.
    enum UnforwardedReason: String, CaseIterable, Sendable {
        /// Read only by a command a person runs in a terminal. The service
        /// never runs that code.
        case cliOnly
        /// Compiled or honoured only in a debug build (`#if DEBUG`, a
        /// `debugBuild` gate). A release service cannot read it. Every key
        /// with this reason is a `DeveloperSwitch` no signed build honours.
        case debugOnly
        /// Read only by a benchmark, test harness or qualification
        /// diagnostic, which is a foreground process.
        case harness
        /// Moves a state file, socket or directory so tests and development
        /// stay off the live install. A release build ignores the
        /// `LocationOverride` ones. Every key with this reason is a
        /// `DeveloperSwitch`.
        case pathOverride
        /// The service takes the value from `provider.toml`: the process sets
        /// or replaces the variable itself.
        case configBacked
        /// Written by a `darkbloom` process into the environment of a process
        /// it starts (a worker, a rank, a supervised child). Never the
        /// operator's value to carry.
        case processHandoff
        /// A candidate, tuning, diagnosis or hardware-test control on code the
        /// service also runs, read in every build. It stays out of the service
        /// so an installed provider runs the release's defaults; it applies to
        /// foreground and local runs.
        ///
        /// Not a place for a variable only a developer's build should honour:
        /// every build reads these. Such a variable is `debugOnly`, or a
        /// `pathOverride`, and is gated where it is read.
        case engineeringControl
        /// Retired: recognised only so startup can warn that it does nothing.
        case retired
        /// Open decision. Code or operator documentation presents the key as
        /// an operator's limit, kill switch, rollback or start setting, the
        /// service's own code reads it in a release build, and it does not
        /// reach the service. Forwarding one changes what an installed service
        /// does, so each move to `passthroughEnvKeys` is a maintainer's
        /// decision. Never add to this case: a new key is forwarded or given
        /// one of the reasons above.
        case undecided
    }

    /// Every `DARKBLOOM_*` key that can reach the service plist.
    static let forwardedEnvKeys = Set(LaunchAgentForwardingRegistry.providerServiceEntries.map(\.key))

    /// A key family the sources build from a prefix, declared whole. A key
    /// under a prefix here is not listed in `unforwardedEnvKeyGroups`.
    static let unforwardedEnvKeyPrefixes: [String: UnforwardedReason] = [
        // The rank's wire for its prefix SSD tier: the owner resolves the
        // product's cache settings into these and writes them into the rank's
        // environment (`DistributedInstalledPrefixSSD.environment`,
        // `ClusterPrefixCacheSettings.rankSwitches`). In the owner's own
        // environment they are diagnosis overrides.
        "DARKBLOOM_CLUSTER_PREFIX_SSD_": .processHandoff,
    ]

    /// The keys of `DeveloperSwitch` cases, for the groups below.
    private static func switchKeys(_ switches: DeveloperSwitch...) -> [String] { switches.map(\.environmentKey) }

    /// The declarations, one group a reason. A key appears once.
    static let unforwardedEnvKeyGroups: [(reason: UnforwardedReason, keys: [String])] = [
        (.undecided, [
            // Request media limits, read once per process by the request
            // path (`MediaIngest`). Their sibling
            // `DARKBLOOM_MAX_IMAGES_PER_REQUEST` is forwarded.
            "DARKBLOOM_MAX_IMAGE_MEGAPIXELS",
            "DARKBLOOM_MAX_REQUEST_IMAGE_MEGAPIXELS",
            "DARKBLOOM_MAX_MEDIA_MIB",
            "DARKBLOOM_MAX_VIDEO_SECONDS",
            "DARKBLOOM_MAX_VIDEOS_PER_REQUEST",
            "DARKBLOOM_MAX_REQUEST_VIDEO_FRAME_MEGAPIXELS",
            // Memory safeguards (`UnifiedMemoryCap`), whose semantics are
            // coordinated with platform admission.
            "DARKBLOOM_MEM_CAP_FRACTION",
            "DARKBLOOM_ACTIVATION_RESERVE_GB",
            // The lower-only operator ceiling on vision tower patches
            // (`VisionTowerBudget.operatorPatchCeiling`).
            "DARKBLOOM_VISION_MAX_TOWER_PATCHES",
            // The service's own update loop reads it
            // (`ProviderLoop.startAutoUpdateMonitor`), yet only the watchdog
            // job receives it (`WatchdogAgent.passthroughEnvKeys`).
            "DARKBLOOM_NO_UPDATE_CHECK",
            // "Emergency rollback" to one request-lifetime deadline
            // (`EngineV2Factory.legacyRequestTimeoutEnabled`).
            "DARKBLOOM_CBV2_LEGACY_REQUEST_TIMEOUT",
            // The load-time parity gate's kill switch
            // (`EngineV2VLMTextExtraction.parityCheckFlag`).
            "DARKBLOOM_ENGINE_V2_VLM_PARITY_CHECK",
            // The local API's start setting for Transformers' tool JSON, and
            // the rendering's kill switch (`TemplateJSONOrder`,
            // `HFTemplateFilters.legacyRequested`).
            "DARKBLOOM_TEMPLATE_JSON",
            "DARKBLOOM_TEMPLATE_JSON_LEGACY",
            // The rollback to the original weight-hashing reader and serial
            // order (`WeightHasher`).
            "DARKBLOOM_EXPERIMENT_HASH_WORKERS",
            "DARKBLOOM_EXPERIMENT_HASH_STREAM_FIRST",
            // The SSD tier's lower-only entry lifetime
            // (`SSDPrefixCachePolicy.ttlSeconds`). The tier's disk and daily
            // write limits are forwarded.
            "DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS",
            // A pair's warmup kill switch and its local queue depth
            // (`ProviderLoop.clusterWarmupEnabled`,
            // `DistributedRequestQueue.Limits.fromEnvironment`).
            "DARKBLOOM_CLUSTER_WARMUP",
            "DARKBLOOM_CLUSTER_QUEUE_WAITING",
        ]),
        (.cliOnly, [
            // The terminal's motion (`DarkbloomCommandLook`,
            // `ClusterOnboardingTerminal`).
            "DARKBLOOM_NO_ANIMATION",
            // `darkbloom desktop` attaching a review build to an existing
            // install (`Desktop.Serve.run`). The desktop launchd job runs the
            // same command, but its plist carries no environment
            // (`DesktopService`), so only a terminal run can set it.
            "DARKBLOOM_DESKTOP_ATTACH_ONLY",
            // A leading Mac's commands before its service confirmed that it
            // leads, read from the shell that runs them
            // (`ClusterUnconfirmedLeadership`).
            "DARKBLOOM_CLUSTER_LEADERSHIP_WINDOW_WAIT",
            "DARKBLOOM_CLUSTER_STOP_ALONE_UNCONFIRMED",
        ]),
        (.debugOnly, switchKeys(
            .addonDevIdentity, .debugCacheKeyFile, .debugClusterSoloGraceSeconds, .debugCoordinatorCertSHA256,
            .debugOwnerExecutable, .debugRosterUnpaired, .debugSEKeyFile, .keychainAccessGroup,
            // The sovereign weight-admission bypass (`SovereignWeightAdmissionPolicy`).
            .disableSovereign,
            // Planner overrides a release build refuses to plan under.
            .clusterForceMode, .devBenchChip, .devBenchPlannerCapGiB)),
        (.harness, [
            // Records a load's kernels for `scripts/kernel_list.py`.
            DeveloperSwitch.kernelRecording.environmentKey,
            // `ProviderBenchmark` inputs.
            "DARKBLOOM_ARRIVAL_TOLERANCE_MS",
            "DARKBLOOM_BENCH_LONG_ROW_RECORDS",
            "DARKBLOOM_BENCH_SOLO_REFERENCES",
            "DARKBLOOM_MTP_VERIFICATION_MODE",
            "DARKBLOOM_QWEN_FCFS_EXPECTED_MODEL_HASH",
            "DARKBLOOM_QWEN_FCFS_ITERATIONS",
            "DARKBLOOM_QWEN_FCFS_KV_BACKEND",
            "DARKBLOOM_QWEN_FCFS_LIVE",
            "DARKBLOOM_QWEN_FCFS_MODEL_ID",
            "DARKBLOOM_QWEN_FCFS_MODEL_PATH",
            "DARKBLOOM_QWEN_FCFS_OUTPUT",
            "DARKBLOOM_QWEN_FCFS_SOURCE_SHA",
            // The benchmark session's acceptance rule; serving reads
            // `[backend] mtp_acceptance` (`MTPAcceptancePolicy.benchmarkOverride`).
            "DARKBLOOM_MTP_ACCEPTANCE",
            // The benchmark route probe, and the SDK switches it only records
            // (`DiffusionBenchmarkRouteProbe`).
            "DARKBLOOM_DIFFUSION_DESCRIPTOR_PROBE",
            "DARKBLOOM_DIFFUSION_COMPILED_SAMPLER",
            "DARKBLOOM_DIFFUSION_EXPERT_UNSORT",
            "DARKBLOOM_DIFFUSION_SOFT_EMBEDDING",
            // The restart benchmark's persistent key. The serving path
            // reads it in every build, but only inside a test root
            // (`SSDPrefixCacheFactory.forceEphemeralKey`), which a service
            // never has.
            DeveloperSwitch.prefixCacheTestPersistentKey.environmentKey,
            // Opt-ins of the physical qualification entries, which load no
            // launch agent (`NativeServeQualification`,
            // `AppAttestQualificationCommand`).
            "DARKBLOOM_NATIVE_APPKIT_QUALIFICATION",
            "DARKBLOOM_NATIVE_APP_ATTEST_QUALIFICATION",
            "DARKBLOOM_NATIVE_SERVE_QUALIFICATION",
            "DARKBLOOM_NATIVE_WORKER_SERVE_QUALIFICATION",
            // The paired benchmark harness: its command's opt-in
            // (`BenchmarkHarness`), its certified-head row count, and the SDK's
            // forced certified-head fallback, which a certified-head arm must
            // not set (`CertifiedHeadCounts.accepts`).
            "DARKBLOOM_BENCHMARK_HARNESS",
            "DARKBLOOM_BENCHMARK_CERTIFIED_HEAD_ROWS",
            "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_FORCE_FALLBACK",
            // Diagnostics that write request content
            // (`ServingProcessEnvironment.requestDataKeys`): the SDK's logit
            // and stage dumps and drafted-token log, which a release build
            // compiles out or refuses, and a cluster worker's logits and step
            // evidence, honoured only under `--qualification-switches yes`.
            "DARKBLOOM_QWEN4_DUMP_DIR",
            "DARKBLOOM_QWEN4_DUMP_STAGES",
            "DARKBLOOM_QWEN4_MTP_ROUND_LOG",
            "DARKBLOOM_CLUSTER_BATCH_LOGIT_DIRECTORY",
            "DARKBLOOM_CLUSTER_MIMO_STEP_EVIDENCE",
            // A measurement seam a dev-channel build honours for a local,
            // loopback request (`InklingToolReasoningHold.labLocal`).
            "DARKBLOOM_LAB_REASONING_HOLD_LOCAL",
        ]),
        (.pathOverride, switchKeys(
            // `LocationOverride`: read by a debug build only. The watchdog
            // job does receive the state file and its own state path.
            .authTokenPath, .loadedModelsFile, .localDirectory, .pidFile, .daemonStateFile, .verifiedWeightsFile,
            .watchdogState, .diagnosticReports,
            // The add-on socket and the machine lock beside it: a debug build only.
            .addonSocket,
            // Test locations every build reads.
            .clusterSupervisorState, .desktopDirectory, .prefixCacheTestRoot, .sandboxRoot)),
        (.configBacked, [
            // Projected from `provider.toml` at process start
            // (`GemmaOptimizationEnvironment.apply`).
            "DARKBLOOM_GEMMA4_PREFILL_CHUNK_EVAL",
            // The managed Super slot replaces both from `backend.mtp_mode` and
            // `backend.engine_v2_max_concurrent`
            // (`NemotronSuperServingPolicy.loadPlan`).
            "DARKBLOOM_NEMOTRON_SUPER_MAX_CONCURRENT",
            "DARKBLOOM_NEMOTRON_SUPER_MTP",
        ]),
        (.processHandoff, [
            // The markers a `darkbloom` process leaves for its children
            // (`SDKFeatureDefaults.injectedMarkerKey`,
            // `Qwen4NgramResidency.injectedMarkerKey`).
            "DARKBLOOM_SDK_DEFAULTS_INJECTED",
            "DARKBLOOM_QWEN4_NGRAM_RESIDENCY_INJECTED",
            // Where a supervisor tells its child to write its heartbeat.
            "DARKBLOOM_CLUSTER_MEMBER_HEALTH_FILE",
            // The private socket the CLI writes into the optional APNs relay
            // helper's allowlisted environment (`APNsRelayHelperLauncher.launch`).
            APNsRelayHelperLauncher.socketEnvironmentKey,
            // What an owner writes into a rank's environment
            // (`DistributedInstalledPlan.nativeEnvironment`); in the owner's
            // own environment the cluster switches are diagnosis overrides.
            "DARKBLOOM_BF16_WEIGHTS",
            "DARKBLOOM_BONSAI_F16_CONSTANT_CACHE",
            "DARKBLOOM_BONSAI_PREFILL_CARRY_ASYNC",
            "DARKBLOOM_CLUSTER_BATCH_LANES",
            "DARKBLOOM_CLUSTER_PREFIX_CACHE",
            "DARKBLOOM_CLUSTER_PREFIX_SSD",
            // The identities a calibration launch binds into its ranks'
            // environment (`GLM5NextCalibrationLaunch.requireEnvironment`).
            "DARKBLOOM_GLM_CALIBRATION_APP_SHA256",
            "DARKBLOOM_GLM_CALIBRATION_PEER_SHA256",
        ]),
        (.engineeringControl, [
            // Scheduler and backend tuning and measurement.
            "DARKBLOOM_CBV2_ATTN_QUERY_BLOCK",
            // Replaces a slot's template boundary rule while the canonical grid
            // is on: foreground and local runs only, as upstream defines it.
            "DARKBLOOM_CBV2_CANONICAL_BOUNDARIES",
            "DARKBLOOM_CBV2_MIXED_PREFILL_CAP",
            "DARKBLOOM_CBV2_PAGED_KV_DTYPE",
            "DARKBLOOM_CBV2_SOLO_PREFILL_STRIPE",
            // The opted-in resident checkpoint bank, documented as foreground
            // and local only.
            "DARKBLOOM_CBV2_HYBRID_PREFIX_BYTES",
            "DARKBLOOM_CBV2_HYBRID_PREFIX_CACHE",
            // Candidate and local qualification controls: installed processes
            // keep the source defaults.
            "DARKBLOOM_EXPERIMENTAL_GLM5_NEXT",
            "DARKBLOOM_MIMO_NATIVE_PAGED_TARGET",
            "DARKBLOOM_QWEN4_LISTING_CONTEXT",
            "DARKBLOOM_QWEN4_MODEL_PATH",
            // The Super qualification hook's runtime policy keys, kept when
            // set in the provider process.
            "DARKBLOOM_NEMOTRON_SUPER_KV_BACKEND",
            "DARKBLOOM_NEMOTRON_SUPER_MTP_DEPTH",
            "DARKBLOOM_NEMOTRON_SUPER_MTP_VERIFICATION",
            "DARKBLOOM_NEMOTRON_SUPER_PREFILL_CHUNK",
            "DARKBLOOM_NEMOTRON_SUPER_VIDEO_PRUNING",
            // SSD tier tuning, and the unsigned build's in-memory key.
            DeveloperSwitch.prefixCacheAllowEphemeral.environmentKey,
            "DARKBLOOM_PREFIX_CACHE_SSD_MAX_STAGE_MS",
            "DARKBLOOM_PREFIX_CACHE_SSD_MIN_EFFECTIVE_TOKENS",
            "DARKBLOOM_PREFIX_CACHE_SSD_STRICT_FSYNC",
            "DARKBLOOM_PREFIX_CACHE_SSD_WINDOW_SIDECAR",
            // The local API's error text on stderr. Not gated on a debug
            // build, despite its name.
            DeveloperSwitch.debugLocalErrors.environmentKey,
            // Cluster diagnosis and engineering opt-ins the setup never offers.
            // A production build ignores the SSH harness.
            DeveloperSwitch.clusterDeveloperSSH.environmentKey,
            "DARKBLOOM_CLUSTER_HANDOFF_MODES",
            "DARKBLOOM_CLUSTER_LOAD_DIGESTS",
            "DARKBLOOM_CLUSTER_LOAD_PATH",
            // Opt-in Inkling 2 tool-call candidates, set on the provider process
            // (`InklingAutoToolConstraint`, `InklingSameToolGuard`), and the
            // per-depth warm-up's off switch (`Inkling2DepthWarmup`).
            "DARKBLOOM_INKLING_AUTO_TOOL_BOUNDS",
            "DARKBLOOM_INKLING_AUTO_TOOL_FREE_ARGUMENTS",
            "DARKBLOOM_INKLING_AUTO_TOOL_WIDEN",
            "DARKBLOOM_INKLING_SAME_TOOL_CAP",
            "DARKBLOOM_INKLING_SAME_TOOL_GROUNDING",
            "DARKBLOOM_INKLING2_DEPTH_WARMUP",
            // The local API's testing switch for marked tool schemas
            // (`LocalToolSchemaMetadata`), and the bridge's per-request MTP
            // counts for a drafter measurement (`MTPRequestReceiptRing`),
            // which no response or telemetry carries. Not gated on a debug
            // build, despite its name.
            "DARKBLOOM_LOCAL_ALLOW_TOOL_SCHEMA_METADATA",
            "DARKBLOOM_DEBUG_MTP_RECEIPTS",
            // A Qwen4-35B-A3B cold-grid join candidate the fair-tail trio
            // refuses to run beside (`EngineV2Factory.fairTailTrioAllowed`).
            "DARKBLOOM_QWEN4_COLD_GRID_JOIN",
            // Supervisor timers that hardware tests shorten.
            "DARKBLOOM_CLUSTER_GUARD_DOWN_SECONDS",
            "DARKBLOOM_CLUSTER_GUARD_INTERVAL_SECONDS",
            "DARKBLOOM_CLUSTER_GUARD_START_GRACE_SECONDS",
            "DARKBLOOM_CLUSTER_RESTART_BACKOFF_INITIAL_SECONDS",
            "DARKBLOOM_CLUSTER_RESTART_BACKOFF_MAX_SECONDS",
            "DARKBLOOM_CLUSTER_RESTART_MAX_GUARD_TEARDOWNS",
            "DARKBLOOM_CLUSTER_RESTART_MAX_QUICK_FAILURES",
            "DARKBLOOM_CLUSTER_RESTART_WINDOW_SECONDS",
        ]),
        (.retired, [
            // `EngineV2Config.retiredEnvironmentKeys`.
            "DARKBLOOM_ADAPTIVE_PREFILL_ALLOW_8192",
            "DARKBLOOM_B1_GREEDY_FAST_PATH",
            "DARKBLOOM_COMPILED_DECODE",
            "DARKBLOOM_ENGINE_V2",
            "DARKBLOOM_ENGINE_V2_MODELS",
            "DARKBLOOM_GEMMA_B1_FAST_PATH",
            "DARKBLOOM_KV_CAPTURE_MAX_INFLIGHT",
            "DARKBLOOM_KV_GPTOSS_KERNEL",
            "DARKBLOOM_PREFIX_CACHE_MIN_PERSIST_TOKENS",
        ]),
    ]

    /// Each declared key's reason. A key listed twice keeps its first reason;
    /// the test refuses the duplicate.
    static let unforwardedEnvKeys: [String: UnforwardedReason] = unforwardedEnvKeyGroups.reduce(into: [:]) { out, group in
        for key in group.keys where out[key] == nil { out[key] = group.reason }
    }

    /// The reason `key` does not reach the service, from its own entry or its
    /// family's prefix; nil for a forwarded or undeclared key.
    static func unforwardedReason(for key: String) -> UnforwardedReason? {
        unforwardedEnvKeys[key]
            ?? unforwardedEnvKeyPrefixes.first { key.hasPrefix($0.key) }?.value
    }
}
