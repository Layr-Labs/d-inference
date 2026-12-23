# Item 4 — W12K QSA follow-ups (two-pass top-K + score-hist; patch 03 dropped)

**Reviewed patch:** `patches/w12k/00-w11g-followup-combined.patch` — SHA-256
`4ef1bb6fd751e5bd52d70c00363791b8d3df0b371b2e285e9e6890744ed5eb1c` (byte-exact `cat` of revised
01+02; 01 `4f7415d3b4dbc59122c84c34a629596e38cb6a61fb5ecf73e7ede6d3836d04e7`, 02
`da0f207f50272999876784ccee17fa2befecb9be7dc0d2e50aee966ce042f922`). **Patch 03
`GDN_SPLIT_QUARTERS` `a85f879f…` is FAILED/HOLD-DROP and excluded** (not copied).

**G7 verdict on exact SHA:** PASS screening-only / static-equivalence on `4ef1bb6f`; patch 03
FAILED GPU bit-exactness and held/dropped. Reports:
`W12K-PATCH03-GPU-FAILURE-RULING-2318Z.md` SHA-256
`e763421dfa0be69d2676a99b249076d4b1b2c4932014d7315bc45d75eecea13d`;
`W12K-SCREENING-H4-AUDIT-2345Z.md` SHA-256
`e861717aa7b5277c5fdc188327f5c703f3749ce8f5cad87da61df24801a7d8df`. Not promotion/clean-MTP/
headline/L0.

**PR label:** 01+02 only, screening-only; 03 failed bit-exactness and is excluded; rebuild
without 03 + formal TEST_RC=0 after P1 + M5 NAX + forwarding/docs/cache salt pending.

## Problem

300K TTFT is dominated by prefill QSA work (~7.88 s of 31.9 s at 300K in W11G). W11G follow-ups
are two exact prefill QSA kernels/strategies: a two-pass top-K selector and a score histogram
path. A third proposal (GDN split quarters) failed strict bit-exactness.

## Change and switches (all default OFF)

- 01 `QSA_TOPK_TWO_PASS`: `DARKBLOOM_QWEN4_QSA_TOPK_TWO_PASS=512|1024`; two-pass prefill top-K
  matching parent/wide top-K at GPU unit level; intercepts v2 prefill top-K before wide/parent;
  exact canonical tokens.
- 02 `QSA_SCORE_HIST`: `DARKBLOOM_QWEN4_QSA_SCORE_HIST=1`; score histogram path; non-NAX kernel
  matches parent on ties/overflow; fused NAX kernel not GPU-unit-tested on M3 Ultra (2 tests
  skipped) — M5 Ultra GPU unit run pending.
- 03 `GDN_SPLIT_QUARTERS` (DROPPED): split GDN recurrence in 4×128 quarters changes kernel
  reduction geometry; 1-ulp bf16 non-associativity (output elems differing 0.21–0.54%, max_abs
  3.05e-05; ssm 1/3072 elems 4.77e-07); strict bit-exact gate fails; fail-safe
  `quarterVerified=false` disables quarters/full at load. Not included.

## Tests, builds and pinned evidence

- GPU unit tests on M3 Ultra H0 (W12F hot tree, pruned MLXLMTests, metallib fixed; log SHA-256
  `2301b37e02304626daba100cfa022dfefc357fab61870824840283b0e42bdc7c`, TEST_RC=1 with only GDN
  quarters failures): `Qwen4ExpPrefillTopKTwoPassTests` **2/2 passed**; `Qwen4ExpQSAScoreHistTests`
  **2 passed, 2 skipped, 0 failures**; `Qwen4ExpGDNSplitQuartersTests` flag defaults passed,
  `testQuartersMatchesWholeWindowBits` **FAILED** (3 assertions; `DIFFERENT, off`).
- Screening binary `23d82db2a5a7367275a20b4e30a0bbe128e3c7a30da0ff921651522ab8d8314c`
  (186,310,472 B, 21:57:00Z, 635 s; base combined 9f0a7789 + W12F W9A + 01+02+03[OFF]); **includes
  dropped default-OFF 03 and is not a promotion binary**; metallib `53036e64…`, profile
  `962ad157…`. Needs rebuild without 03 + formal targeted tests to TEST_RC=0 after P1.
- H4 locked screening cells: quarantine/clean env (base arm no QSA keys; quarters key absent all
  arms; no COHORT keys); lock `W12K-cell-H4` acquired/released + post-release FREE proof
  `lock-status-postrelease.txt`; deploy pins verified; oMLX untouched; 32 max-32 cells + 6
  canonical-512 cells; all arms exact canonical parity at every ctx.

## Before / After (label: SCREENING only; not clean-MTP/headline/L0)

**Protocol A — plain, code, max_tokens=32, mirror, n=2/arm/ctx, fresh provider per cell:**
median latency and delta vs base (positive delta = slower):

| ctx | Base median | WIDE Δ | two-pass Δ | score-hist Δ | Parity (all 4 arms) |
|---|---:|---:|---:|---:|---|
| 4096 | 0.6285 s | −38.1 ms* | +1.1 ms | −6.1 ms | `f1c744dc5fa4de3f33322b4b0ee85d2ed6cdef6ae0f1ebbd44bff6d263b3b33d` |
| 50000 | 5.0018 s | +34.0 ms | −27.5 ms (−0.55%) | +2.7 ms | `1d4c41e6c9fe649d668c86755b5ea65defe7693c71b451c9530093d69cbbf492` |
| 131072 | 13.0745 s | +93.4 ms† | −58.7 ms (−0.45%) | −40.2 ms | `dc6489535adbedfbd5cd22c86d4a2e926dbafa8cd749e5b1c7d9d38de2085179` |
| 300000 | 31.9481 s | −727.1 ms (−2.28%) | −723.9 ms (−2.27%) | −728.1 ms (−2.28%) | `bc01715c24232b72f1c9801accc3db8d959470f6f9f726b0e1e9e556c19c4cfe` |

\*4K noise ±35 ms; †wide r1 13.309 vs r2 13.027 outlier.

**Protocol B — canonical 512 parity, ctx 300000, max_tokens=512, warmup=32, mirror, n=2/arm:**

| Arm | Runs (s) | Median | Δ vs base | Canonical content SHA-256 |
|---|---|---:|---:|---|
| base | 30.834 / 30.787 | 30.8109 s | 0 | `7e4fbbc6659d6df92463597995700d63e54fad1a79f3933b411931f5dd7ec810` |
| twopass | 30.320 / 30.384 | 30.3520 s | −458.9 ms (−1.49%) | same `7e4fbbc6…7ec810` |
| hist | 30.275 / 30.260 | 30.2674 s | −543.5 ms (−1.76%) | same `7e4fbbc6…7ec810` |

Two-pass matches WIDE comparator and saves ~0.72 s at 300K max-32 / ~0.46 s canonical-512;
score-hist adds no significant gain (spread ~85 ms within run noise) and its fused NAX kernel is
not GPU-unit-tested on M5; prefer two-pass alone. Both default OFF. Parent
`[qwen4-gdn-split-rows]` load check already auto-disables on H4 independent of W12K.

## Known HOLDs and risks

- 03 excluded; screening binary `23d82db2` includes default-OFF 03 and is not promotion.
- Rebuild without 03 + formal TEST_RC=0 after P1; G7 audit of revised 01+02 series, tests, cell
  bundle; M5 Ultra GPU unit run for NAX-only ScoreHist fused tests.
- Promotion gates open: production-weight endpoint parity plain+MTP 4K/50K/131K/300K + G7
  numeric-class Section-1 L1 or bit proof; provider kill-switch registry/LaunchAgent forwarding
  for `QSA_TOPK_TWO_PASS`/`QSA_SCORE_HIST` (W12B `db6da1cf` forwarding patch covers WIDE/
  TWO_PASS/SCORE_HIST; verify and include docs/changelog); cache/checkpoint identity salt.
- H4 single-lane screening; no H2b/H3; parent split-rows auto-disabled on H4 (baseline includes
  whole-window GDN path).

## Rollback

Leave `DARKBLOOM_QWEN4_QSA_TOPK_TWO_PASS` and `DARKBLOOM_QWEN4_QSA_SCORE_HIST` unset (OFF);
parent prefill path executes; revert patch restores tree. 03 never included; no default flip.
No binary/weight changes.

## Target status

Not met. 300K TTFT remains ~30–32 s; two-pass saves ~0.46–0.72 s (~1.5–2.3%) screening only.
No headline/L0; M5 NAX unverified.
