# Item 1 — G1 combined 9f0a7789 sync-gap fix

**Reviewed patch:** `patches/g1-combined-9f0a7789/combined-9f0a7789-sync-gap-fix.patch` — SHA-256
`39f7cdf54904f761760c72d1043eebd25f45c8ace41ee7cfe1ab2b0f40a4950d` (1 file, 2 hunks, +7/−2 in
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4ExpMTP.swift`; base file SHA-256 `920d82b2…` ->
patched `1fea30eb…`; base combined `9f0a7789` fresh tree only).

**G7 verdict on exact SHA:** PASS static + compile-smoke for H0 build queue only (23:49:24Z).
Report `G1-COMBINED-SYNC-GAP-FIX-STATIC-AUDIT-2347Z.md`, SHA-256
`d9e519677a4b09e396ad72f0ca8cd818b3c4d2dae7885596d88e20da49ec40cc`. Handoff `5687ae22…` 12/12 OK;
dry-run/temp apply `--fuzz=0` rc0 byte-match; compile-smoke rc0, log SHA-256 `44611de6…`, 398
sources, 0 errors. Not runtime/endpoint-verified; no headline/L0/clean-MTP claim.

**PR label:** G7 static + compile-smoke only; H0 build now PASS, targeted tests running; no
runtime/clean-cell claim.

## Problem

Combined binary `9f0a7789` contains the W7D version of the `MTP_FULLSEQ_SDPA` cohort/prefold
mechanisms. It lacks the guarded `syncOffset` before the second `prefoldVerifyWindows` harvest
loop (combined base line 4311) and clears `directOffsetNeedsSync = false` unconditionally in the
trim rollback loop (line 4507). G7 ruled the combined `MTP_FULLSEQ_SDPA=ON`/cohort arms HOLD
(correctness/race risk) and the unconditional rollback write violates OFF purity. All combined
cells are HOLD-affected screening-only until this fix is built and verified.

## Change and switches (default OFF)

- Hunk 1: before the second harvest loop in `prefoldVerifyWindows`, add
  `if Qwen4ExpMTPFullSeqSDPA.modeEnabled { Qwen4ExpMTPFullSeqSDPA.syncOffset(layer) }`.
- Hunk 2: gate `(row as? CBv2FullSequenceKV)?.directOffsetNeedsSync = false` under the same
  `modeEnabled` check.
- Uses existing strict parser `DARKBLOOM_QWEN4_MTP_FULLSEQ_SDPA` (unset/0/false/off/no => OFF).
  No new keys or defaults. When OFF neither new operation runs; no allocation, warm-up, precheck
  or logging; rollback restores the base file byte-for-byte (`920d82b2…`). Mirrors canonical G1
  `0b81e1df` lines 4261/4458.

## Tests, builds and pinned evidence

- G9 H0 build PASS **2026-12-19T00:22:43Z** (`G1_COMBINED_SYNC_GAP_BUILD_OK`), elapsed 989.17 s;
  binary SHA-256 `426ea3387d7ddd175d282de0ed4494b8196664d50ffbed0b8532ca4f9ec34643`
  (186,224,712 B); tree `wave7-combined-g1syncgap`; base file `920d82b2…`/patched `1fea30eb…`;
  build log SHA-256 `391a873d182222c27585e0955945d534650fa8eb92e4bc90350c4b1577963b40`; pins
  `g1syncgap-build-pins.txt`; Swift-only patch, so deploy keeps parent metallib `4e0909f6…` and
  profile `962ad157…` (built bundle metallib `52f1033d…` not deployed). Source: G9 pins + W12H
  00:24Z update; build evidence, not runtime evidence.
- G1 targeted tests started 00:22:56Z (10 runs; W7DPurity OFF, MTPPrefold OFF/ON, LightningMTP,
  ContextCopy, CBv2 MTP smoke/parity/accounting, RowBudget, HoldCap). Status at 00:25Z: running,
  not finished. Pending: locked OFF canonical `92c2ec52` parity with provider-env-observed
  ABSENT cohort/FULLSEQ/width keys; ON-arm repeated cohort parity; strict accounting;
  lock/quietness.

## Before / After (label: static/compile-smoke audited; H0 build; runtime pending)

| Aspect | Before (combined `9f0a7789`) | After (`39f7cdf5`) | Label |
|---|---|---|---|
| Second prefold harvest sync (`MTP_FULLSEQ_SDPA` ON/cohort) | No guarded `syncOffset` before harvest | Gated `syncOffset` added | G7 static + compile-smoke PASS |
| Rollback clear `directOffsetNeedsSync` | Cleared unconditionally (leaks under OFF) | Cleared only when `modeEnabled` | G7 static PASS |
| Default-OFF behavior | Parent | No new code runs; base file restored | Static OFF-purity audited |
| H0 build | No fix binary | BUILD_RC=0 00:22:43Z, binary `426ea338…` | Build evidence |
| Runtime parity/clean cells | Combined cells HOLD-affected screening only | No clean cells yet | Pending |

## Known HOLDs and risks

- Not runtime/endpoint-verified; targeted tests not yet complete at this write.
- Clean combined-cell claims remain blocked until locked cohort-OFF parity and ON-arm proof pass;
  do not enable `MTP_FULLSEQ_SDPA` broadly.
- No QSA log change (log-only difference noted by G7, out of scope).

## Rollback

Leave `DARKBLOOM_QWEN4_MTP_FULLSEQ_SDPA` unset (OFF). No new keys/defaults; OFF executes none of
the new code; reverting the patch restores base file SHA-256 `920d82b2…` byte-for-byte.

## Target status

Correctness prerequisite for clean combined cells. No performance target claimed or met; no
headline/L0.
