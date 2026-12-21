<!--
> Last updated: 2026-12-19

The GitHub release notes of provider v0.11.0.
-->

# Provider v0.11.0

`v0.11.0` builds directly on `v0.10.28` (`4510163c`), preserving committed
structured Chat stream completion (`reportFormatMiss` / `onCommittedFormatFailure:`)
and `nullable: true` JSON schema handling while delivering `v10` prompt
normalization, zero-delay idle wake and availability reporting, hardened
prefix-cache and Autopilot v2 swap paths, consolidated provider runtime
improvements, token-ID embedding bounds, and cluster/desktop hardening.

## Highlights

- **Prompt normalization `v10` and client budget-marker stripping (`#3009`):**
  Strips Claude Code's per-request `<total_tokens>… tokens left</total_tokens>`
  markers from system and developer messages across every prompt entry point
  (including GLM-5.3, Nemotron 3.5 Super, media, and cluster paths) before
  response-format, tool-choice, and family normalization, advancing
  `PromptContractIdentity.normalizationVersion` to
  `darkbloom-request-normalization-v10`. Deploy coordinator `v9`+`v10` support
  before rolling out `v0.11.0` so both versions earn prefix-cache credit.
- **Zero-delay idle wake, 0 ms availability reporting, `SSDWriteBudget`, Token-1
  prefix lookup, and Autopilot v2 swap safety (`#3053`):**
  - 1,000 ms idle Metal residency heartbeat enabled by default across resident
    `EngineV2` slots (`DARKBLOOM_IDLE_RESIDENCY_HEARTBEAT=0` disables).
  - 0 ms urgent `busy→idle`, swap-start, and load-transition capacity heartbeat
    edges plus cancellation/retirement ghost-busy fixes and warm-resident
    WorkFIFO fast path.
  - Zero-contention `SSDWriteBudget` with inode-scoped serialization, stat-verified
    in-memory snapshots, and out-of-lock `F_FULLFSYNC` coalescing.
  - Token-1 (`onPrefillCompleted`) `prefix_cache_lookup_v2` publication and
    default-on `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION` for
    unseeded non-native-tracked donors, default `gemma-4-26b-8bit` prefix
    caching, and ZDR `memory_only` isolation defense-in-depth.
  - Autopilot v2 swap safety fixes (`P0-1..P0-4`, `P1-1..P1-3`): clean inventory
    withdrawal, warm-direct admission fences, pre-shutdown snapshot filtering,
    and post-terminal publication retirement gating.
- **Consolidated provider runtime and default-ON rollback-guarded features (`#3056`):**
  Integrates 25 consolidated provider PRs (`#3012`, `#3015`, `#3016`, `#3018`,
  `#3019`, `#3021`, `#3023`, `#3024`, `#3025`, `#3029`, `#3030`, `#3031`,
  `#3033`, `#3035`, `#3037`, `#3038`, `#3039`, `#3041`, `#3042`, `#3046`,
  `#3047`, `#3048`, `#3049`, `#3050`, `#3052`), including hardened OOM detection
  and containment, Wire v2 streaming and compact chunk framing, incremental
  byte-level detokenizer, prompt-token carry, Gemma 4 fast native chat encoder,
  pinned-descriptor SSD recovery scan, fast SSD checkpoint codec, admission
  control, scheduling fairness gate, transactional model hot-swap planner,
  batched operational telemetry, opt-in `/metrics` hardware telemetry,
  `darkbloom config-schema`, `darkbloom switch-matrix`, deterministic release
  archive/notarization audit scripts, and centralized
  `LaunchAgentForwardingRegistry` (647 unique forwarded keys across provider and
  watchdog agents. Fair-share scheduling is available only in the foreground).
- **CBv2 allocator governor** (SDK #660) defaults off: measured 6–8% B4 decode and 10% cold 64K TTFT cost on M5 Ultra; opt in with `DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR=1`.
  Idle cache trimming and provider OOM containment remain enabled by default.
- **Opt-in mapped weights** (`DARKBLOOM_MMAP_WEIGHTS=1`, #3029 and SDK #646):
  default off pending a Gemma 4 correctness fix; first token correct then zeros with mapped weights.
  Leave the switch unset for Gemma 4 26B QAT 4-bit.
- **Load-time and admission token-ID bounds (`#2987`, paired with SDK `#594`):**
  Validates tokenizer, `config.json`, `generation_config.json`, speculative
  assistant, and cluster-pair token IDs and logits width against loaded model
  embedding tables, refusing out-of-range prompt token IDs before prefix-cache
  lookup or execution.
- **Reliability, deadline, cluster, and desktop hardening (`#2841`, `#2870`,
  `#2971`, `#2975`, `#2973`, `#2970`, `#2969`, `#3044`):**
  - Prevents `<512`-token cold prompts on ordinary CBv2 engines from poisoning
    published prefill TPS (`DARKBLOOM_TTFT_SHORT_PREFILL_FILTER`, default on).
  - Bounds synthetic tokenizer input during startup shape warmup (`#2870`),
    resolves waiters on failed model unloads, and deletes unreadable update
    downloads (`#2971`).
  - Hardens two-Mac cluster pairing (protocol v2), link/handshake/memory/stop
    limits, GLM pair media memory reservation, and Desktop renderer/IPC input
    bounds (`#2975`, `#2973`, `#2970`, `#2969`).
  - Adds the isolated-HOME rollout/update qualification harness (`#3044`,
    `scripts/rollout-qualification/run.sh`) updated for `0.11.0`
    `LaunchAgentForwardingRegistry`.

## SDK pin

- `libs/mlx-swift-lm`: `a22984e752153d0139d714440c04fe9fa03b9e58` (`Layr-Labs/mlx-swift-lm#680`, `release/sdk-0.11.0`, descending from `origin/main` `80b18f42` / `v0.10.28` `2e91426e`).

## Operator controls and rollback

Every default-ON feature added in `v0.11.0` has a single-variable `=0` kill
switch forwarded by `LaunchAgentForwardingRegistry` into installed launchd
services. See [configuration reference](../reference/configuration.md),
[provider switch schema](../reference/provider-switch-schema.md), and
[provider release runbook](../operations/provider-release.md) for the complete
list of switches and qualification gates.
