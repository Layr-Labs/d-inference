# Item 8 — W13F M5 Max `applegpu_g17s` fast-path opt-in

**Reviewed patch:** `patches/w13f/IMP-2196-g17s-fastpath.patch` — SHA-256
`4bdedaf2c7185859f40b05f48e1ef1bd376d8db60968bb2446ca5be5fb514b03` (496 lines, 12 files;
repo-root `-p1` patch; base `9f0a7789` axis; applies clean on fresh combined/P1 stacks,
`--fuzz=0`; supersedes `cff0f585…`).

**G7 verdict on exact SHA:** PASS static default-OFF/scope/tests for G9 build queue only
(`W13F-G17S-FASTPATH-REAUDIT-2217Z.md`, SHA-256
`3d51e7208b807b3b0817809fe139b37c85c75596bac650ef4af5a59df4097f45`). Not built; tests/H1 cells
pending; H1 only after owner quiesce/unlock.

**PR label:** static-only for G9 build; M5 Max g17s default-OFF/scope; no runtime/H1/L0/headline.

## Problem

M5 Max single-stream target is ≥250 tok/s with same baseline requirements. Production-path M5
Max currently disables M5 Ultra fast paths (`usesV2` and cache policy require `Apple M5 Ultra`;
batched sparse allowlist is `applegpu_g17d`). W13F adds a narrowly scoped, default-OFF
fast-path switch for M5 Max `applegpu_g17s` only.

## Change and switches (default OFF)

New switch `DARKBLOOM_QWEN4_QSA_G17S_FASTPATH`: default OFF; accepts trimmed case-insensitive
`1`, `true`, `yes`, `on`; other values off. Applies only to `qwen4_moe`/`qwen4_moe_text` on GPU
`Apple M5 Max` with Metal architecture `applegpu_g17s`. When ON (and scoped) opens decode
selector V2 (`DARKBLOOM_QWEN4_QSA_SELECTOR_V2` + decode selector switch), gather V2
(`DARKBLOOM_QWEN4_QSA_GATHER_V2`), and bounded mirror (`DARKBLOOM_QWEN4_MIRROR_BOUNDED`). Index
capacity V2 stays M5 Ultra-only; batched sparse architecture allowlist stays g17d-only (B>1
only). Forwarded by `LaunchAgent.inferencePassthroughEnvKeys` at any non-empty value; not in
`Qwen4KillSwitches.all`, not injected by `SDKFeatureDefaults`; setting it drops the reviewed
serving profile (any `DARKBLOOM_QWEN4_` override does). OFF purity: Ultra/non-M5-Max
short-circuit before helper; no trim/lower/allocation when key unset; no GPU query.

## Tests, builds and pinned evidence

- Static validation only: `xcrun swiftc -frontend -parse` on all 6 touched Swift files 6 PASS;
  `python3 scripts/changelog.py check` 2 valid fragments; `bash scripts/docs-check.sh` on 3 docs
  OK; `libs/mlx-swift-lm/scripts/check-unit-test-files.sh` exit 0; `python3
  scripts/docs-impact-check.py` canonical coverage OK; kill-switch key scan: new key quoted only
  in `Qwen4ExpInexactOptIn.swift`, documented in `qwen4-kill-switches.md`.
- No Swift build/typecheck/test execution; no H1/M5 Max cells by W13F. Planned:
  `Qwen4ExpG17SFastPathTests` (9 Testing unit tests for default-off, on/off words, chip/arch/
  model scoping, existing arm off words, Ultra unchanged, bind leaves index off);
  `Qwen4G17SFastPathForwardingTests` (2 provider tests); existing gates
  `Qwen4PerformanceDefaultsTests`, `Qwen4ExpQSATests`, `Qwen4SelectedBlockGatherTests`,
  `Qwen4ExpDecodeSelectorTests`, `Qwen4KillSwitchDocTests`, `Qwen4KillSwitchesTests` (count 193),
  `Qwen4ExpBatchedSparseQSATests` (g17d-only assertion unchanged).
- G7 plan requires kernel bit-identical proof on M5 Max and production-weight endpoint exact
  parity 4K/50K/131K/300K plain+D3 (or L1 ≥32,768) before any H1 enablement; H1 only after owner
  quiesce/unlock.

## Before / After (label: W12C M5 Max lab screening + W13F static; NOT clean/headline/L0)

| Aspect | Before (production-path M5 Max, W12C screening) | After (W13F default-OFF patch) | Label |
|---|---|---|---|
| M5 Max fast-path scope | Ultra/g17d paths disabled on M5 Max | New `QSA_G17S_FASTPATH` opens selector V2/gather V2/bounded mirror only on `Apple M5 Max` + `applegpu_g17s`, qwen4_moe*; default OFF | G7 static PASS; unbuilt |
| MTP single-stream | 0/19 rows ≥250; max overall 197.44 cold (4K code); hot 4K 79–85; 300K 58–61; 13/19 <150 | Unmeasured (unbuilt) | W12C screening (not G7-audited) |
| Plain single-stream | 20/20 rows <150; cold T1 max 114.07; hot max 62.03 | Unmeasured | W12C screening |
| Taper | code cold MTP 197.44→58.51 (−70.4%); math 183.42→59.92 (−67.3%); hot code −28.3% | Unmeasured | W12C screening |
| Effective bandwidth | MTP 4K max 375.2 GB/s (61.1% of 614.4 GB/s spec); 250 tok/s at that tpr needs 475.3 GB/s (77.3% spec) | Modeled ceiling: 2.918 GB/tok ×250 = 729.5 GB/s needed; 100%-spec ceiling 210.6 tok/s — ceiling/gap statement, not impossibility claim | W12C screening; modeled statement |
| Thermal confound | H1 sustained-load thermal/power throttling (~2x drop; recovers after 2–4 min idle; `pmset` no warning; AC 80%) | Needs cooled reruns per owner/G7 | W12C diagnosis |

W12C: 39/39 rows canonical exact, gate true, valid; 19/19 MTP strict_certified true/diff0/engine
basis; 8/8 T1 parity exact; screening only; G7 audit pending; H1 not touched by further cells.

## Known HOLDs and risks

- Unbuilt/untested: kernel bit-identical proof on M5 Max, endpoint parity 4K/50K/131K/300K
  plain+D3, L1 fallback per G7 plan; H1/M5 Max cells only after owner quiesce/unlock; W12C
  thermal anomaly confound; no runtime/H1/L0/headline.
- Scope must remain exact qwen4_moe/qwen4_moe_text + Apple M5 Max + applegpu_g17s; Ultra/g17d
  unchanged; setting key drops reviewed serving profile.

## Rollback

Leave `DARKBLOOM_QWEN4_QSA_G17S_FASTPATH` unset (default OFF): scope check refuses all other
models/chips/arch, no new path executes; revert patch restores base. No defaults/weights
changed.

## Target status

Not met. M5 Max single-stream ≥250 unmet (W12C screening max 197.44 cold MTP 4K; plain max
114.07 cold; 0/19 MTP ≥250; 13/19 MTP <150; plain 20/20 <150); W13F unbuilt, no H1/L0/headline.
