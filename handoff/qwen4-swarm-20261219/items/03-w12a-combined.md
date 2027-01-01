# Item 3 — W12A rebased combined stack (W11C + W9F + W8D)

**Reviewed patch:** `patches/w12a/W12A-combined-W11C-W9F-W8D.patch` — SHA-256
`ba3f790171233a7badd347be8a621030b5f4562570f271e89581eab076f60745` (111,908 B; 20 files = 16
modified + 4 new; exact components: 01 W11C `b3461815…`, 02 W9F `95c64022…`, 03 W8D
`f7665f8f…`; base fresh combined `9f0a7789`).

**G7 verdict on exact SHA:** PASS static with compile gate 22:08Z
(`W12A-REBASED-STATIC-SWEEP-2208Z.md`, SHA-256
`4ff2cefd83b1a70de6ff1c6415e6203c65ab795b84ef9efdd94cd292cd65cd8f`); supersedes `c1637b55` HOLD.
No runtime/G7 cell audit; targeted tests pending as of this write.

**PR label:** G7 static PASS with compile gate; G9 build PASS 23:27:28Z; targeted tests pending;
screening/HOLD-affected cells only; no clean-MTP/headline/L0/default flip.

## Problem

Combines the W11C prefill/decode policy (`b3461815…`), W9F prefill hold-waiter cap and W8D
multirow MoE per-row policy into one rebased patch on the fresh combined `9f0a7789` tree, and
explores whether env-only round-cost cuts can close the 3-concurrent target.

## Change and switches (all default OFF)

- W11C six keys and Q14 slice forwarding as in Item 2 (patch 01 exact `b3461815…`).
- W9F `DARKBLOOM_CBV2_PREFILL_HOLD_WAITERS`: trimmed non-negative decimal 0…64, or
  `on`/`true`/`yes` for 0; unset/off/negative/>64/malformed off; caps decode-only hold burst
  to `min(decodeOnlyStepsOwed, cap)` when a plan assigns prompt work while a schedulable prompt
  row waits after admission. No waiter/layer-sliced/decode-only unchanged; chunk geometry
  unchanged; first-token projection still charges full holds; read once; forwarded at any
  non-empty value.
- W8D `DARKBLOOM_QWEN4_MULTIROW_MOE_PER_ROW`: parser `1/true/yes/on`; default OFF; per-row
  multirow MoE dispatch policy; no metallib change. W8D still needs chip-family guard/docs/
  forwarding and exact parity/L1 proof before ON/promotion.
- All switches default OFF; OFF path unchanged.

## Tests, builds and pinned evidence

- G9 H0 build: BUILD_RC=0 23:27:28Z (845.41 s); binary SHA-256
  `51b6dd0cff4bda5ba0e087547278f15bdb8e25db8811317975cabc153d3fef66` (186,253,608 B); durable
  tree `wave7-combined-w12a`, source closure 51/51; deploy staged H0/H4/H2b/H2/H3
  (`portlive-wave7-w12a-deploy`, binary `51b6dd0c…`, parent metallib `4e0909f6…`, profile
  `962ad157…`); evidence `wave7-w12a` README `fe2d844f…`, pins `66f07246…`; pins
  `tests_status=PENDING_TARGETED_TESTS_NOT_YET_RUN` at report write.
- G7 static: dry/apply rc0, 16/16 Swift parse rc0, cross-file members resolve, tests retained.
- Targeted 8-suite tests queued after G1 sync-gap tests: `CBv2PrefillDecodePolicyTests`,
  `CBv2PrefillHoldWaitersTests`, `CBv2MultiDecodeHoldCapTests`, `Qwen4ExpW8DMultirowMoePerRowTests`,
  `W9FPrefillHoldWaitersForwardingTests`, `KillSwitchForwardingTests`,
  `SDKOptInSpeedSwitchesTests`, `Qwen4KillSwitchDocTests` — runner ready; pending.

## Before / After (label: SCREENING / HOLD-affected only; not clean-MTP/headline/L0)

**11-cell H3 endpoint screening matrix (binary `51b6dd0c`, owner-local deploy copy verified
byte-identical to official staged deploy after cells ran; mtp on, 3-conc code/prose/math; all
15 observed envs have unprefixed `COHORT_MAX_ROWS`/`COHORT_MAX_DEPTH`/`MTP_FULLSEQ_SDPA`/width
keys ABSENT; base W7H E includes `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=5`, `..._MAX_DEPTH=1`):**

| Tag | ctx | round p50 median ms | agg tok/s | dec mean / min tok/s | TTFT s | strict/emit | Canonical hashes |
|---|---:|---:|---:|---|---:|---|---|
| w12a4k_off | 4K | 13.10 | 306.4 | 127.4 / 117.0 | 0.880 | True/1536 | `5458d8a5f35e/dd0a903e5a5a/d82558fec905` |
| w12a4k_w8d | 4K | 12.93 | 304.9 | 128.0 / 116.8 | 0.879 | True/1536 | same |
| w12a4k_w9f | 4K | 13.02 | 307.8 | 125.9 / 111.4 | 0.850 | True/1536 | same |
| w12a4k_c2 | 4K | 13.04 | 308.3 | 138.9 / 136.1 | 1.225 | True/1536 | same |
| w12a4k_c3 | 4K | 13.05 | 309.0 | 138.7 / 135.9 | 1.211 | True/1536 | same |
| w12a16k_off | 16K | 13.17 | 175.1 | 106.7 / 77.7 | 3.336 | True/1536 | `26ccbe7f744d/332d4afb8cdb/85e3fa48860e` |
| w12a16k_w8d | 16K | 13.04 | 174.2 | 106.4 / 76.5 | 3.355 | True/1536 | same |
| w12a16k_c2 | 16K | 13.08 | 184.2 | 138.7 / 136.4 | 4.590 | True/1536 | same |
| w12a50k_off | 50K | 14.22 | 80.5 | 88.1 / 41.3 | 10.19 | True/1536 | `140582805e47/3a9e29526b9f/877292aca31b` |
| w12a131k_off | 131K | 9.58/16.74/9.81 | 34.7 | 86.2 / 31.6 | 27.079 | True/1536 | `5a69b36d37c0/f8f1479ea327/7c9a2284b007` |
| w12a300k_off | 300K | 9.94/9.87/10.05 | 15.1 | 87.0 / 26.1 | 65.336 | True/1536 | `7e4fbbc6659d/d06d69adfe57/b2751aa7ef7e` |

- Parity: W12A-combined OFF byte-identical to W11C fresh OFF at 4K/16K/50K/131K/300K; W8D, W9F,
  C2, C3 identical to OFF at 4K (W8D/C2 at 16K). W8D 4K 12.93 vs 13.10 ms, 16K 13.04 vs 13.17 ms
  (single-run noise-level screening, needs paired repeats and guard/docs/forwarding before ON).
  W9F neutral. C2/C3 improve steady/min decode at cost of TTFT (+0.35 s 4K, +1.25 s 16K).

**Env-only round-cost screening on combined `9f0a7789` (H2b, 45 arms; B3 4K 512, 3 streams,
strict, exact hashes `5458d8a5f35e`/`dd0a903e5a5a`/`d82558fec905`):**

| Finding | Value | Label |
|---|---:|---|
| Base round p50 (32-arm pass) | 12.24 ms; agg 320.5, dec 133.8, tpr 1.828, acc 0.747 | Screening |
| Neutral arms (22) | 12.22–12.35 ms (`fullseq` 12.31, `router` 12.27, `fold` 12.34, `hc` 12.30, `plane` 12.22, `qsa` 12.28, etc.) | Screening |
| Regressions | `QSA_INDEX_INPLACE=1` 14.87 (+2.63); `MULTIROW_MOE_ROUTER_LAUNCH=1` 12.68 (+0.44); `HC_SPLIT=32` 12.46 (+0.22); `MTP_COHORT_MAX_DEPTH=2` 16.15 (tpr 2.231, acc 0.603); `all` 14.97 | Screening |
| Second 13-arm H2 pass | Load 27–35 noisy; all arms worse/noise (h2base 14.10; best gathermin1 13.85) | Screening |
| Gap decomposition (H2b) | graph_build p50 7.159 ms, final_eval 5.06 ms, total 12.129 ms; per round ≈5.4 GiB in ~12.0 ms => ~450–460 GiB/s effective (~40% of 1.2 TB/s) | Screening |
| Target math | 250 tok/s/stream at tpr 1.83 requires T_round ≤7.32 ms (~740 GiB/s or ~35% fewer bytes) | Modeled/screening |

No env-only arm closes the round gap; W12A found no round-cost lever.

## Known HOLDs and risks

- Targeted tests pending; all cells screening/HOLD-affected until G1 `39f7cdf5` built + clean
  cohort-OFF proof; owner-local deploy copy nuance (hash-identical to official staged deploy,
  staging appeared after cells ran); H3 single lock held whole matrix; H2 load noisy.
- W8D numeric/scope/docs conditions before ON; W9F wrapper; W11C runner variants / no clean
  script preservation; no clean-MTP/headline/L0.
- W12A cell envs carry `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=5` (and depth=1); unprefixed
  forbidden keys absent; clean-env rule clarification pending if qwen4-scoped keys must be absent
  too.

## Rollback

Unset all added keys (`DARKBLOOM_CBV2_*`, `DARKBLOOM_QWEN4_MULTIROW_MOE_PER_ROW`, Q14 slice
keys) => default OFF parent behavior; revert patch restores `9f0a7789` tree. No default flips;
no weight edits.

## Target status

Not met. Best screening agg 309.0 tok/s (4K C3) / dec mean 138.9 tok/s, 300K agg 15.1 /
dec mean 87.0; far below 3×250/stream and ≥750 agg, 300K streams <150. No headline/L0.
