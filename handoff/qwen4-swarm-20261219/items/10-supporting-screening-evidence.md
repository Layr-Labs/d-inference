# Item 10 — Supporting screening evidence (no code patch)

All evidence below is **SCREENING / HOLD-affected or lab-only**; none is clean-MTP, headline,
L0 or endpoint-qualified. No binaries, weights, env receipts or raw logs are included. The
supporting artifacts are identified by their report/bundle SHA-256s; they remain lab-local.

## W12D — 40/40 production-posture locked ABBA cells (combined `9f0a7789`, H2b M5 Ultra)

Report/bundle: 20 unique cells × 2 counterbalanced repeats; 40/40 verify PASS, 20/20 repeat
pairs identical content hashes; manifest SHA-256 `13163756…` 1385/1385 OK. **All 40 + 2 pilot
carry `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=5` (BASE29 inherited); no `MTP_FULLSEQ_SDPA`/width
keys; none is cohort-OFF, so all 40 cells are HOLD-affected screening only (`g7_audited=false`,
`headline_eligible=false`).** 36 MTP cells gate/strict `engine_emitted_total` true; 4 plain
cells expected legacy non-strict. Exact oracle hashes. Raw G7 parity audit pending (env-key
sweep done 22:37Z).

| Group | Cells | r1 / r2 decode tok/s | Notes |
|---|---|---|---|
| MTP fixed D3 code | 4K512 / 50K512 / 131K512 / 300K512 | 284.16/285.53 · 261.32/270.73 · 243.03/243.34 · 221.20/227.10 | strict, exact hashes |
| MTP fixed D3 prose | 4K / 300K | 252.48/253.35 · 218.83/222.01 | exact hashes |
| MTP fixed D3 math | 4K / 300K | 268.42/268.06 · 235.26/238.84 | exact hashes |
| MTP fixed D4/D5/D6 code | 4K / 300K | fd4 255.89/282.89 · 218.66/227.11; fd5 271.21/284.59 · 218.14/226.26; fd6 243.45/278.67 · 219.80/220.27 | strict, exact hashes |
| MTP adaptive (optin, screening) | 4K / 300K | 280.73/277.70 · 224.05/224.44 | adaptive fallbacks; not clean-MTP |
| Plain default-off | 4K / 300K | 159.36/158.59 · 119.43/120.12 | gate true, exact hashes; 300K <150; taper −25.1% |
| B3 fixed-D3 conc3 (screening) | 4K512 r1/r2 | r1 100.71/110.53/95.46 (min 95.46, agg 243.06); r2 min 102.09, agg 261.23 | overlap all3 4.04–4.14 s; strict/exact |
| B3 fixed-D3 conc3 (screening) | 16K1024 r1/r2 | r1 114.23/85.82/91.63 (min 85.82, agg 201.09); r2 94.36/102.99/93.94 (min 93.94, agg 206.53) | overlap all3 ~7.1–7.2 s; strict/exact |

Target scorecard (screening): single-stream MTP ≥250 at 4K/50K, but 300K 218–239 (<250), taper
−20 to −23% (>5%); zero single-stream MTP <150 but plain 300K 119–120 <150; 3-concurrent min
85.8–102.1, agg 201–261 — fails ≥200/≥250 per stream and ≥750 agg. Targets unmet.

## W13A — first 3-concurrent 300K cells + locked B3 matrix (combined `9f0a7789`)

Report: 14 cells / 42 rows (H4 primary 6 cells/18 rows; H3 annex 8 cells/24 rows); exact
canonical parity 36/36 oracle rows; `strict_certified=true` harness-level; emitted diff 0;
fallbacks include `cohort_depth_cap`; **all screening/HOLD-affected** (cohort paths enabled:
`DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=5`, `..._MAX_DEPTH=1`; pre-ruling cells). Peak RSS 9.27–9.67
GiB. H4 50K8192 cell excluded from quiet-valid due oMLX 6.7% noise.

| Cell (3-conc code/prose/math) | wall s | agg tok/s | per-stream min/mean/max tok/s | TTFT min/mean/max s | all-3 overlap s | parity | oMLX / quiet |
|---|---:|---:|---|---|---:|---|---|
| H4 4K512 | 5.02 | 306.24 | 116.94 / 127.27 / 142.18 | 0.40 / 0.88 / 1.39 | 3.38 | 3/3 exact | 0.8% ok |
| H4 16K1024 | 12.10 | 242.47 | 96.97 / 115.41 / 130.65 | 1.54 / 3.35 / 5.23 | 6.67 | 3/3 exact | 0.8% ok |
| H4 50K1024 | 22.80 | 127.96 | 64.38 / 96.00 / 147.76 | 4.66 / 10.17 / 15.87 | 4.68 | 3/3 exact | 1.8% ok |
| H4 50K8192 | 74.88 | 263.51 | 108.55 / 126.29 / 139.13 | 4.67 / 10.23 / 15.98 | 24.91 | 3/3 exact | 6.7% FAIL (noise) |
| H4 300K1024 | 108.35 | 28.35 | 27.52 / 81.28 / 187.80 | 30.92 / 66.91 / 102.86 | 0.00 | 3/3 exact | 2.7% ok |
| H4 300K16384 | 242.34 | 149.33 | 51.93 / 86.58 / 121.38 | 30.97 / 68.41 / 107.29 | 25.53 | 3/3 exact | 2.7% ok |
| H3 4K1024 | 8.95 | 343.15 | 124.30 / 131.34 / 136.95 | 0.40 / 0.92 / 1.48 | 7.11 | 3/3 exact | 2.6% ok |
| H3 64K1024 | 28.13 | 108.79 | 54.62 / 90.74 / 145.84 | 6.18 / 13.52 / 21.10 | 3.81 | no oracle hash | 1.2% ok |

Best single stream 187.80, best agg 343.15; 300K per-stream 27–188, agg 28.35; zero ≥250/stream
or ≥750 agg; every cell has a stream <150; taper 4K→300K mean −36 to −39%. Targets unmet.

## W13B — round residual attribution + 3-lever launch/router patch

G7 PASS diagnostic/screening acceptance on cohort-OFF clean-env cells (`W13B-COHORT-OFF-EVIDENCE-
AUDIT-2306Z.md` SHA-256 `0b925d901909e61da1505c4c199660b4f1c11c52efb8f0be682f78f3196434d7`);
21 cells / 33 rows on H2 with zero `COHORT|FULLSEQ_SDPA|WIDTH|ROW_BUDGET|HOLDCAP` observed;
exact `5458d8a5…`; strict/engine accounting. Patch `8a81b183…` static PASS default-OFF; not for
promotion. **All three levers timing-neutral within ±0.52% / load noise** (B1 fixed-D3: base
283.70/283.05, router 285.56, multirow compiled 284.57, prefold fused 274.44 first-use JIT, all3
280.74; B3 E: base 103.66/104.57, router 103.58, multirow 104.64, prefold 104.98, all3 104.66;
all exact parity). Stage attribution: full GDN verify 1.08–1.10 ms/round; router 0.279 ms/round
(20% of MoE); residual fused body 1.09–1.13 ms/round; ~3.0–3.3 ms of ~8.5 ms round unmeasured.
No lever is a gain; default OFF; no L0/headline.

## W13C — taper diagnosis and exact default-OFF fixes beyond K0+HB4

Screening/reference only. H2b MTP K0+HB4 baseline 4K→300K: code 286.88→235.36 tok/s (−18.0%),
prose 256.09→229.03 (−10.6%), math 284.16→246.47 (−13.3%); 50K→300K code −15.4%, prose −13.0%,
math −14.2%. `DARKBLOOM_QWEN4_QSA_WIDE_BN=8` is +2.3–4.1% constant shift (code
+2.36/+1.75/+3.62/+2.97/+2.31% at 4K/50K/131K/200K/300K; prose +2.94/+2.36/+4.06/+3.53/+2.67%;
math +2.42/+2.37/+3.33/+3.17/+2.30%) same exact hashes and tpr/acc; does not reduce taper
fraction. `SKIP_BANK_ROOTS=1` neutral MTP 300K; `WIDE_BN=16` ~+0.3% noise; base5 plain-only
collapses MTP. Plainopt base5 `9f0a7789` fails <150 at 131K–300K: code 147.51/143.60/137.60,
prose 148.86/143.79/137.47, math 148.56/144.28/138.09. Content-vs-context diagnostic: locked
300K vs mixed-prefix same-tail tpr: mixed 2.1471 code/2.1471 prose/2.3611 math vs locked
2.0605/2.0158/2.1795 (+4.2/+6.5/+8.3%) vs 4K 2.2973/2.0902/2.3018 (code −6.5%, prose +2.7%,
math +2.6%). P1 projected 150.6–151.9 is projection only; baseline 137.6–138.1 <150. No
headline/L0.

## W13E — DFlash2 drafter lab evaluation (oMLX 0.8.6rc2 lab, H4 M5 Ultra)

**Lab screening only; external oMLX harness evaluation; not DarkBloom production and not a
Swift port/code item. No DFlash2 code or production use is authorized by this PR.** B1 greedy
hashes identical across arms on all five prompts; B3 greedy hashes diverge across arms and
scheduling (README "exactly the same output" not reproduced).

| B1 prompt | Plain tok/s | MTP fixed3 | MTP fixed1 | DFlash exa8 block4 | DFlash Radix BF16 block4 |
|---|---:|---:|---:|---:|---:|
| code 4K | 172.3 | 209.7 | 213.4 | **256.2** | 249.9 |
| prose 4K | 172.5 | 216.4 | 143.5 | **241.3** | 243.7 |
| math 4K | 172.2 | 166.7 | 193.1 | **196.8** | 189.9 |
| code 50K | 146.3 | 182.0 | 166.6 | 179.8 | **206.8** |
| code 300K | 120.8 | 89.9 | 131.3 | 118.6 | 126.3 |

B3 4K synchronized: DFlash aggregate 276 vs 238 plain, worst-stream 102 vs 83 tok/s; far from
≥200/stream. At 50K B3 all-token wall 23.7 vs 22.8 plain; at 300K wall 92.8 vs 93.6 plain with
worse worst-gap 725 vs 351 ms. Recommendation: not a production pitch as-is; at most a
default-OFF B1-only experiment if B3 parity and 300K taper are solved first. Targets unmet.

## W12C — M5 Max (H1) production-path screening

39/39 rows canonical exact, gate true, valid; 19/19 MTP `strict_certified=true`, diff 0, engine
basis; 8/8 T1 cold parity exact; screening/lab only, G7 audit pending. T1 cold: fd3 MTP code 4K
192.17, prose 107.87, math 100.67; plain opt-in code 111.37; default-OFF plain code 114.07. Hot
steady plain code 4K 57.08 / 50K 42.66 / 131K 49.67 / 300K 47.00; plain max overall 114.07 cold;
20/20 plain rows <150. MTP fixed-D3: max overall 197.44 cold (code 4K), 0/19 ≥250, 13/19 <150;
hot 4K 79–85, 300K 58–61; taper failures code cold 197.44→58.51 (−70.4%), math 183.42→59.92
(−67.3%), hot repeats −23 to −28%. Effective BW MTP 4K max 375.2 GB/s (61.1% of 614.4 GB/s
spec); 250 tok/s at tpr 2.287 needs 475.3 GB/s (77.3% spec). Thermal/power throttling anomaly
on H1: speeds recover after 2–4 min idle; `pmset -g therm` no warning; AC attached 80% not
charging; kernel-choice autotune differed but not cause. Architecture gates remain (M5 Max
`Apple M5 Max`/`applegpu_g17s`, Ultra-only cache/gather/index; batched sparse g17d). Targets
unmet; owner/G7 ruling pending.

## G2 and W9F — combined endpoint/scheduler screening

- **G2 combined `9f0a7789` H4:** 8/8 cells + 20/20 rows complete; exact canonical 92c2ec52
  content parity; strict `emitted_total` accounting diff 0; **all 8 screening only / HOLD-affected**
  (all 8 envs `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=5`; W7D draft cell pre-ruling carries
  `MTP_FULLSEQ_SDPA=1` + 5 overlay flags; W7H rowbudget8 adds `MTP_COHORT_ROW_BUDGET=8`; W7C E
  base/holdcap16 add `MTP_COHORT_MAX_DEPTH=1`; holdcap16 adds `CBV2_MULTI_DECODE_HOLD_CAP=16`).
  G7 22:25Z PASS on pre-correction snapshot (`G2-COMBINED-9F0A7789-H4-AUDIT-2224Z.md` SHA-256
  `13ae6ece…`); label/integrity corrections re-audit requested; screening only.

| Cell | max/conc/ctx | agg emitted | per-row decode tok/s | overlap min | Label |
|---|---|---:|---|---:|---|
| g2_comb_b3_adapt_4k_512 | 512/3/4096 | 1536 | 109.91/118.88/101.08 | 101.08 | screening/HOLD-affected |
| g2_comb_b3_adapt_mixed50k_2048 | 2048/3/50000 | 6144 | 94.41/93.61/132.72 | 93.61 | screening/HOLD-affected |
| g2_comb_b3_w7h_B_base_4k_1024 | 1024/3/4096 | 3072 | 109.24/116.44/125.85 | 109.24 | screening/HOLD-affected |
| g2_comb_b3_w7h_rowbudget8_4k_1024 | 1024/3/4096 | 3072 | 125.62/129.52/142.23 | 125.62 | screening/HOLD-affected; +16.3% agg vs B base single run, still <150 floor/250 target |
| g2_comb_b3_w7c_E_base_mixed50k_2048 | 2048/3/50000 | 6144 | 100.11/98.91/144.02 | 98.91 | screening/HOLD-affected |
| g2_comb_b3_w7c_holdcap16_mixed50k_2048 | 2048/3/50000 | 6144 | 100.02/98.83/143.93 | 98.83 | screening/HOLD-affected |
| g2_comb_b1_w7d_fd3_base_code_50k_512 | 512/1/50000 | 512 | 254.41 | n/a | screening/HOLD-affected |
| g2_comb_b1_w7d_draft_code_50k_512 | 512/1/50000 | 512 | 253.87 | n/a | screening/HOLD-affected; gate-ON 6 flags vs base |

- **W9F scheduler-only screening (combined `9f0a7789`/W9F binary, H4, raw timeline, 28 rows;
  screening only):** PF3 (`DARKBLOOM_CBV2_STEP_TOKENS=6208` + `DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS=3`)
  best overlap arm: 4K 1024 per-stream 138.8/139.4/143.2, agg **418.1**, TTFT all 1.21 s; 16K
  per-stream 138.6/139.9/148.2, agg **419.8**, TTFT all 4.61 s; ctrl 4K agg 397.7, 16K agg 356.3;
  all3 simultaneous min 132.9–136.0; every stream <150/<200; e2e agg ~418–420 due round ~13 ms;
  mixed50K ctrl/D1/PF2/PF3 agg 343.2/344.4/346.4/349.3. Written W9F report absent at 19:10Z;
  targeted tests deferred; **screening only / HOLD-affected; no headline/L0**.
