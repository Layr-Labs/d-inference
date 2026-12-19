# Item 2 — W11C default-OFF CBv2 prefill/decode budget and priority policy

**Reviewed patch:** `patches/w11c/cbv2-prefill-decode-policy.patch` — SHA-256
`b34618155dd0ea015dff35dd93f712b676c1a86b2c338211441306aeb2a4e822` (14 files: 3 new, 11
modified; fresh-tree build-fix revision superseding compile-failed `b3930cdd…`).

**G7 verdict on exact SHA:** PASS static default-OFF (`W11C-BUILD-FIX-REAUDIT-2205Z.md`, SHA-256
`b919030161d4ab5872272e47cf7e813690feb2891694b84e5931d573f9fb3d5b`); screening-only parity audit
PASS 29/29 cells H2 23 + H3 6 (67 rows) on binary `2e235819…`
(`W11C-H2-H3-PARITY-SCREENING-AUDIT-0018Z.md`, SHA-256
`589f2f5c0da8fc2d44b2c5ff3459c5fbed0618af44f8ca737059e3534e594f46`). **NOT clean-MTP, headline,
L0 or default flip.** Post-audit report SHA-256 `170d3aa5872d61c2b39043cd731a8353c545b81ea2db98426df5ed7226a8aeef`.

**PR label:** G7 static PASS; screening/HOLD-affected cells only (explicit
`DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=5` on all arms); clean rerun blocked on G1 fix; no
headline/L0/clean-MTP claim.

## Problem

Three concurrent streams at ≥200–250 tok/s each (≥600–750 agg) at all contexts up to 300K are
not reachable by the parent scheduler policy. With the current ~13 ms decode round, a fixed
prefill grid gives prompt-window rates of 2–38 tok/s and serializes prefill ahead of decode.
The policy provides a deterministic work-budget/priority mechanism and a row ceiling for mixed
steps while leaving token geometry, numerics and draft/width policy unchanged.

## Change and switches (all default OFF)

New keys (forwarded to the launchd provider job; any override drops that Mac's reviewed serving
profile):

- `DARKBLOOM_CBV2_DECODE_PRIORITY` — decode-first reorder + `1+k` decode token reserve before
  prompt cells in mixed plans.
- `DARKBLOOM_CBV2_PREFILL_DECODE_MAX_ROWS` — mixed-step prompt-row ceiling 1..8; solo prefill
  uncapped.
- `DARKBLOOM_CBV2_PREFILL_DECODE_BUDGET` — work-token-bucket budget (units where 1 unit =
  0.0943 ms prefill token; target 9.15 ms = 97 units; decode cost default `41 + 16×verifyRows`
  = 137 units at B=3 width 2; credit accrues only from `max(0, budget − decodeCost)`; replaces
  static hold debt while ON; prompt cells/slices admitted only from credit).
- `DARKBLOOM_CBV2_DECODE_FIXED_COST` (default 41), `DARKBLOOM_CBV2_DECODE_ROW_COST` (default
  16), `DARKBLOOM_CBV2_PREFILL_TOKEN_COST` (default 1).
- Provider forwarding also added for Q14 `DARKBLOOM_QWEN4_PREFILL_SLICE_LAYERS` and
  `DARKBLOOM_QWEN4_PREFILL_SLICE_PENDING_ROWS` (installed-service gap).

Implementation includes pure helper `CBv2PrefillDecodeBudget.swift`, `SchedulerV2` ON-only
decode-first reserve/row ceiling/budget credit/hold replacement/order restore/rollback,
`EngineV2` ON-only logs, `EngineLoopV2` slice-cost wiring, projection refusal in
`FirstTokenDeadlineAdmissionV2` and `EngineV2Factory+Configuration`, provider LaunchAgent
forwarding, two forwarding test suites, docs rows in `qwen4-kill-switches.md` and
`docs/reference/configuration.md`, changelog fragment and `CBv2PrefillDecodePolicyTests.swift`.
OFF path executes no new filter/reorder/reserve/credit/log/env lookup/rollback mutation and
keeps parent fixed-grid behavior exactly (claim guard gated by `prefillDecodeMaxRows == nil ||
admitsPromptRow()`). ON path changes policy only; chunks, token grid, numerics, draft/width
policy unchanged.

## Tests, builds and pinned evidence

- G9 H0 fresh build on combined `9f0a7789` + `b3461815`: BUILD_RC=0 22:29:08Z, elapsed 985.31 s;
  binary SHA-256 `2e235819dc1474d8efbf3a7df99852f31aa426d2d4f8efafb88ed01988abd4f1`
  (186,294,072 B), source closure 46/46, tree `wave7-combined-w11c-fresh`, pins
  `w11c-build-pins.txt`; deploy staged H0/H4/H3/H2b/H2 (parent metallib `4e0909f6…`, profile
  `962ad157…`).
- Targeted tests PASS: MLXL `CBv2PrefillDecodePolicyTests` 12 tests / 2 suites rc=0 23:05:26Z;
  provider `KillSwitchForwardingTests` + `SDKOptInSpeedSwitchesTests` 12 tests / 2 suites rc=0
  23:11:15Z; evidence `wave7-w11c` TESTS-VERIFIED `109fea89…`.
- 29/29 runnable parity screening cells complete (H2 23, H3 6; 67 rows; exact OFF==ON/plain==MTP/
  canonical parity; 26 MTP cells strict `engine_emitted_total`/`strict_certified=true`, 3 plain
  comparator cells `strict_certified=false` legacy expected; P7 restored-prefix 2 cells not run
  — no audited fixture; evidence H2 `34a8e69d6830601738f49c14f6bc6be6155088b37e914e8b0532238182a7f771`
  378/378, H3 `00666c4a74fb280c5cc7bb1ff53a568fc0a01735584227a13a566157719b24f9` 133/133, EVIDENCE
  `01143e6845541aceb53b8e50d545fe22bb2241cbd2adec89b0caab29bf6da96e` 510/510; cells-all CSV
  `a10626e03b0cd934fd5b608a4ab491c57c913d9da898348634ff36b3e3266095`).

## Before / After (label: SCREENING / HOLD-affected only; not clean-MTP/headline/L0)

**Parity screening matrix (binary `2e235819`, combined 9f0a7789 + b3461815):**

| Group | Host | Arm(s) | Cells | Result |
|---|---|---|---:|---|
| P1 baseline OFF | H2 | C1 | 6/6 | B1 MTP code/prose/math 4K 512 + B1 plain code 4K 512; B3 MTP 4K/16K 1024 — exact canonical, strict accounting, fixed+tail_depth only |
| P2 C2 core | H2 | C2 | 4/4 | B1 MTP/plain code 512; B3 MTP 4K/16K 1024 — OFF==ON exact |
| P3 C3 core | H2 | C3 | 4/4 | same 4 cells — OFF==ON exact |
| P4 C4 slice | H3 | C4a, C4b | 4/4 | B1 MTP code 512 + B3 MTP 16K 1024 each — exact |
| P5 delayed arrivals | H2 | C1, C2, C3 | 6/6 | B3 MTP 4K 1024 0.5 s spacing and 16K 1024 1.0 s spacing — exact canonical; derived non-pinned delayed harness disclosed |
| P6 mixed 4K/4K/50K | H2 | C1, C2, C3 | 3/3 | B3 MTP 1024 — exact per-workload canonical; W7A mixed combined baseline pending |
| P8 C4 slice-4 extra | H3 | C4a, C4b | 2/2 | B3 MTP 4K 1024 — exact |
| P7 restored prefix | H3 | C1, C3 | 0/2 | Not run — no audited prefix-cache fixture pin; env `DARKBLOOM_PREFIX_CACHE=0` |

**Screening performance cross-check (binary `51b6dd0c` W12A combined, H3, 3-conc code/prose/math,
mtp on, strict/1536; HOLD-affected):**

| Tag | ctx | round p50 ms | agg tok/s | dec mean / min tok/s | TTFT s | Parity |
|---|---:|---:|---:|---|---:|---|
| OFF | 4K | 13.10 | 306.4 | 127.4 / 117.0 | 0.880 | exact hashes, strict/1536 |
| C2 (`DECODE_PRIORITY=1`, `PREFILL_DECODE_MAX_ROWS=1`, step tokens 6208, partial prefill cap 3) | 4K | 13.04 | 308.3 | 138.9 / 136.1 | 1.225 | same |
| C3 (C2 + budget 97) | 4K | 13.05 | 309.0 | 138.7 / 135.9 | 1.211 | same |
| OFF | 16K | 13.17 | 175.1 | 106.7 / 77.7 | 3.336 | exact hashes, strict/1536 |
| C2 | 16K | 13.08 | 184.2 | 138.7 / 136.4 | 4.590 | same |
| OFF | 50K | 14.22 | 80.5 | 88.1 / 41.3 | 10.19 | exact hashes, strict/1536 |
| OFF | 131K | 9.58/16.74/9.81 | 34.7 | 86.2 / 31.6 | 27.079 | exact hashes, strict/1536 |
| OFF | 300K | 9.94/9.87/10.05 | 15.1 | 87.0 / 26.1 | 65.336 | exact hashes, strict/1536 |

The policy trades higher TTFT for better steady/min-stream decode fairness; round time is
unchanged (~13 ms). Even best screening dec mean 138.9 tok/s is far below 250/stream.

## Known HOLDs and risks

- All 29 cells are HOLD-affected screening only: all envs carry explicit
  `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=5`; other forbidden cohort/width keys absent; no
  cohort-OFF clean cells. G1 sync-gap fix `39f7cdf5` must be built and locked cohort-OFF proof
  completed before any clean cells.
- Runtime `cell_script_sha256` varied across four runner variants (`ed301cb4…`, `fb9fdcc7…`,
  `37b48530…`, `3254acff…`); screening stands, but any clean/promotion rerun must preserve one
  canonical runner SHA and record `cell_script_sha256` on every cell.
- H2 load 3.9–4.8 without quietness preflight (single-run screening only); raw `/metrics` bodies
  not persisted; discovery redacted/omitted; P7 not run; W7A mixed baseline pending; 3 plain
  comparator cells not strict-accounted (expected plain-arm behavior).
- Projection refusal when ON changes admissible behavior for the first-token projection; full
  module typecheck/build was done by G9 targeted tests, not a full SwiftPM release suite;
  `Qwen4KillSwitchDocTests`/docs-impact-check pending G9 W12A suite.

## Rollback

Unset all six `DARKBLOOM_CBV2_*` policy keys and the two Q14 slice keys (default OFF). No new
code path runs under OFF; chunk/token geometry, numerics, draft/width policy unchanged; removing
the patch restores the parent tree. Any `DARKBLOOM_CBV2_*`/`DARKBLOOM_QWEN4_*` override drops the
reviewed serving profile; unsetting restores it.

## Target status

Not met. 3-concurrent ≥250/stream and ≥750 agg remain far away; screening dec mean 138.9 max at
4K/16K, best agg 309–418 (W9F PF3 screening aggregate in other evidence), 300K streams ~26–88
tok/s. No headline/L0; policy alone cannot close the ~1.6x GPU round-cost gap.
