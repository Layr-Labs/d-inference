# Item 7 — P1 merged plain stack + buildfix

**Reviewed patches:**

- `patches/p1/merged-plain-stack.patch` — SHA-256
  `e142cc48992a11744acb8d11887c468f8ef31a6d213ed048fd88de006f2a0989` (166,151 B; 27 files =
  16 modified + 11 added; canonical corrected P1).
- `patches/p1/P1-buildfix-qsa-pad.patch` — SHA-256
  `d1ba9992fa736f680685baf6657fa155e1867266a0874bc9bd2dc8aa3ba74975` (delta; QSA:722 scalar
  `MLXArray(-Float.greatestFiniteMagnitude)` matching base lines 442/592/765).

Original P1 `b977b901…` compile-failed at `Qwen4ExpQSA.swift:722:30` and its PASS was rescinded;
it is not included. Follow-up `e2aade48…` (`P1-followup-m7-docs.patch`) is not in the P1 build
SHA and not published here; apply post-build for M=7/docs closure before ON/promotion.

**G7 verdict on corrected P1 `e142cc48`/`d1ba9992`:** PASS static for H0 compile/build queue only
under Lead scalar-fix compile-smoke waiver (`W12E-P1-MERGED-PLAIN-STACK-AUDIT-2140Z.md`, SHA-256
`0e11a8e2af26951e0e9ae6d37cd352571052851a2d7ee11e5a1931b4e12c6548`). Not built; tests pending;
no runtime/L0/headline.

**PR label:** corrected P1 static-only under compile-smoke waiver; unbuilt; M=7 proof, numeric
L1/bit parity, pooled fence, locked OFF/ON pending.

## Problem

Plain decode (MTP off) at long context falls below the owner <150 floor (300K ~137.6–138.1
tok/s on base combined `9f0a7789` screening) and 4K→300K taper is far above 5%. P1 merges exact
default-OFF plain-speed components (headpack, pooled overlay/in-place, pooled-bank policies,
plain single-CB) rebased on combined `9f0a7789`.

## Change and switches (all default OFF)

Folded components:

- W7F (`41bab5cf…`): plain base / headpack BN32/64 M=1 / pooled overlay / W9C delta / W7F
  diagnostic switches, default OFF.
- W11A (`76e3c16f…`): `DARKBLOOM_QWEN4_PLAIN_SINGLE_CB` default OFF plain width-1 single CB.
- W8E (`fe3a09f0…`): pooled-bank KEEP/TIGHT/APPEND_EVAL + MTP trim keepCapacity, default OFF.
- W11B specs: Candidate A `DARKBLOOM_QWEN4_QSA_HEADPACK_SCORE` extended from M=1 to M=1..8
  (pair loop rows 0..3 / 4..7; zero past M; BN32/SGS4 and BN64/SGS8; same MMA chain, ReLU sum
  order, mask/scale); Candidate B `DARKBLOOM_QWEN4_QSA_POOLED_INPLACE` new Metal kernel
  `qwen4_qsa_pooled_index_append_inplace` (`mutableInputs:["pooled_bank"]`, `depends` fence)
  appending completed pooled blocks in place for incremental decode/verify windows only,
  scope-gated `qwen4_moe*` + M5 via `pooledInPlaceApplies` computed at model init, single-row
  cache guard, load-time bit self-check vs slice-update copy for bf16/fp16 blocks 8..64, stock
  copy fallback; fence stored weakly per cache (`CBv2Qwen4PooledWriteFence`) in
  `CBv2LayerCache.innerState` and `PagedLayerCache.innerState`; Candidate C NAX decode score
  (numeric L1-gated) intentionally not implemented.
- Provider LaunchAgent forwarding for added keys; docs rows; tests (`Qwen4ExpHeadpackScoreTests`,
  `Qwen4ExpPooledOverlayTests`, `Qwen4ExpW11BTaperTests`, `Qwen4PlainSingleCBTests`,
  `Qwen4ExpPooledBankPolicyTests`, `Qwen4PooledBankForwardingTests`,
  `KillSwitchForwardingTests`, `SDKOptInSpeedSwitchesTests`, `Qwen4KillSwitchDocTests`).
- Buildfix is one-line scalar fix for `MLXArray` init at QSA:722.

## Tests, builds and pinned evidence

- Dry-run `--fuzz=0` rc=0 on pristine base `9f0a7789` (27/27 files); `swiftc -frontend -parse`
  rc=0 on all modified/new Swift; SHA256SUMS 9/9; W13C independent verification: patch applies
  cleanly to pristine `9f0a7789` and 27/27 files match W12E tree hashes; standalone Metal harness
  on H0 M3 Ultra **1344 cases, 0 mismatchedCases** (half+bf16, M=1..8 incl M=7, 13 block sizes,
  1–2 mask offsets, stock-wide + padded row-stride 136 fallback); M=7 standalone 608/608 PASS
  after G7 finding; no product build yet (P1 was queued as #4; failed `b977b901` compile;
  corrected `e142cc48`/`d1ba9992` unbuilt as of this write).
- No binary/pins/cells produced for P1. Build gate: H0 SwiftPM build is compile verification;
  stop on failure; then targeted tests and locked OFF/ON cells.

## Before / After (label: baseline SCREENING vs P1 static/projection — NOT MEASURED)

| Aspect | Before | After (corrected P1) | Label |
|---|---|---|---|
| Plain 300K floor (base5 9f0a7789, screening) | code 137.60, prose 137.47, math 138.09 tok/s at 300K; 200K 143.60/143.79/144.28; 131K 147.51/148.86/148.56 — all <150 | W11B projected 150.6–151.9 tok/s at 300K — **projection, not measured** | Baseline screening; projection |
| Plain 4K→300K taper | fails ≤5% on base | expect headpack/overlay/in-place to reduce context-growing round terms; unmeasured | Pending |
| Headpack M=1..8 kernel parity | M=1 only | M=1..8; 608/608 standalone M=7 harness PASS; 1344-case Metal check 0 mismatches | Kernel harness (not endpoint) |
| Product build/tests | b977b901 compile failed | e142cc48/d1ba9992 unbuilt; no binary/pins | Pending |
| Corrected QSA:722 scalar | compile error `[Float]` to Data | scalar `MLXArray(-Float.greatestFiniteMagnitude)` matches base lines 442/592/765 | G7 static PASS under waiver |

Baseline table source: W13C screening H2b/H3/H2 (base `9f0a7789` plainopt base5, strict where
MTP); no clean/headline/L0.

## Known HOLDs and risks

- Unbuilt/unrun: product compile/typecheck/link and Swift tests pending; targeted suites unrun;
  locked OFF/ON parity and numeric L1/bit parity pending; M=7 follow-up `e2aade48…` not in P1
  build SHA (apply for post-build closure); pooled-in-place fence/async/alias/snapshot coverage
  beyond synthetic hook; locked OFF/ON endpoint parity; default OFF; no runtime/L0/headline.
- Pooled in-place requires fence propagation; guard/fallback on growth/guard/mismatch; apply
  follow-up before ON/promotion.

## Rollback

Leave all added switches unset (default OFF); parent plain path executes; revert patch set
restores `9f0a7789` base. No defaults changed; no weight edits; remove buildfix with patch.

## Target status

Not met / unmeasured. Plain 300K base screening 137.6–138.1 <150 floor; P1 projected 150.6–151.9
is a projection only. No headline/L0.
