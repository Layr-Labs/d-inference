# Item 5 — W13G rev2 P0 prefill branch ports

**Reviewed patches (apply order 01→05 on fresh combined `9f0a7789`):**

- `patches/w13g/00-all.patch` — SHA-256
  `4f227b457238df60ff4ee4e49ba2888d1fda5a68bc348c3804423aaabf48bac8` (166,116 B; combined).
- `01-gdn-prefill-kernels.patch` — `a8f79564503292b82386e392c27d8286de4db199bf45ca893be56a433dbf2130`.
- `02-prefill-dense.patch` — `58db6248bf2348cdcfe87338a7f253d2da510a35c6c53d9ffef57577a34e3f3a`
  (depends on 01 SWIZ template).
- `03-qsa-moe-fusions.patch` — `67f0aadbd2aa94909fc15a6024abd388a5e780f212cfaa725d6686770e0263b0`.
- `04-pfmoef-panels.patch` — `49bc813c704106443e7565d1f9dd0c804a7b61ef645109f6b1d16c3997ec2fae`.
- `05-docs-forwarding-tests.patch` — `27f89fa6a960d6993ba5517a66c967e7e69f021e2f57868388cbc8e54c562fb6`.

**G7 verdict on exact rev2 SHAs:** PASS rev2 static default-OFF/scope/memory-guard/tests for H0
fresh-combined build/test queue (`W13G-P0-PREFILL-STATIC-AUDIT-2242Z.md`, SHA-256
`3462fe3a7252e9a0869ccba4a85f9eb851663fa77063388615cc9761fe501ec9`). Supersedes rev1 HOLD
(`099186be…`/`02526bb7…`). Not built/run. Handoff SHA `4be8a9c2…` 12/12 OK. Dry-run/apply:
sequential patch `--fuzz=0` clean on fresh combined, patched tree byte-matches final worktree,
14/14 Swift parse rc0.

**PR label:** G7 static only; not built/run; locked parity/TTFT + numeric L1 + memory guard
pending; no runtime/headline/L0.

## Problem

Owner prefill/TTFT levers live in unmerged upstream branches, not in accepted main. Prompt-side
prefill work (GDN, dense projections, QSA softmax/MoE fusions, PFMoE panels/ahead) accounts for
most 300K TTFT. W13G ports the P0 branch levers onto the fresh combined `9f0a7789` base,
default OFF, with load-time bit checks and fallback.

## Change and switches (all default OFF)

Ten new `DARKBLOOM_QWEN4_*` keys: `GDN_HALF_OUT_V2`, `GDN_HALF_OUT_JOIN`, `GDN_PREFILL_FGATES`,
`GDN_PREFILL_SLIDE_V2`, `PREFILL_DENSE_TALL`, `PREFILL_DENSE_V2`,
`PREFILL_DENSE_GDN_IN_TILES`, `QSA_FUSED_GATED`, `MOE_COMBINE_VEC8`, `PFMOE_PANELS`; prerequisite
`PFMOE_AHEAD` now forwarded. Each parser returns off for unset/empty/0/false/no/unknown; on words
enable a load-time 0-ULP exact check against the parent kernel then cold race; `force`/explicit
value skips only timing. With any switch off, no new precheck, warm-up, race, kernel compile or
allocation runs; parent path unchanged. `preCheckFusedGated` is called only when
`fusedGatedEnabled`. Panels guard requires `PFMOE_AHEAD` opt-in, RegFast enabled, packed prompt
scales off, and `bytes <= ram/5` plus `Memory.activeMemory + bytes + 16 GiB <= min(ram,
Memory.memoryLimit)`. Revision 2 fixes: lazy optional `promptPanels` nil unless panels install;
`preparePanels` guard before clear; call site gated by `panelsEnabled`; `panelProbes` collected
only when panels enabled; OFF preserves original `aheadProbes` branch; patch 01 `useV2=false`
reset gated by `v2Mode != off` and on split precheck failure; `allLayers` map gated by
`v2Mode != off`.

Forwarded via LaunchAgent; docs rows in `qwen4-kill-switches.md` and `configuration.md`; new
`Qwen4PrefillGateParserTests`; updated `KillSwitchForwardingTests`; changelog fragment.

## Tests, builds and pinned evidence

- Static only: no H0 build/pins/cells yet; G9 fresh tree `g9/wave7-combined-w13g-rev2` prepared
  (combined `9f0a7789` + 01..05 clean, byte-match, no `.orig`/`.rej`; new test SHA `00f3e1a8…`);
  runners ready; build queued after W12A tests in queue order.
- G9 tests required: `Qwen4PrefillGateParserTests`; `KillSwitchForwardingTests`; existing
  `Qwen4KernelVariantGuardTests`/`Qwen4KillSwitchDocTests` (wave7-combined already has 337 keys
  missing from its kill-switch doc — pre-existing W7–W12 merge gap, classify separately; new
  11 keys documented).
- Locked GPU OFF/ON parity/TTFT cells, numeric-class L1 ≥32,768 or production proof, cache/
  default-OFF rollback ruling, and bound panels memory measurement on host are pending.

## Before / After (label: G7 static review; NOT BUILT / NOT RUN — no measured Before/After)

| Aspect | Before (combined `9f0a7789`) | After (rev2 default-OFF ports) | Label |
|---|---|---|---|
| P0 prefill branch levers (GDN half-out/join/fgates/slide, dense tall/V2/GDN-in-tiles, QSA fused gated, MoE combine vec8, PFMoE panels/ahead) | Not ported; upstream branches default ON/racy | Ported default OFF; load-time 0-ULP check vs parent; cold race | G7 static PASS (not built) |
| Switches/forwarding | New keys absent; PFMOE_AHEAD not forwarded | 10 `DARKBLOOM_QWEN4_*` keys + PFMOE_AHEAD forwarded; docs + changelog + tests | Static audited |
| Panels memory guard | Absent | `bytes <= ram/5` and active+bytes+16 GiB <= min(ram, limit); requires PFMOE_AHEAD/RegFast/packed scales off | Static audited |
| OFF purity | Parent | No allocation/clear/precheck/warm-up/race/compile when off; lazy `promptPanels` nil | Static audited |
| Runtime TTFT/parity/build | Baseline W11G 30.850 s @300K (screening reference) | No cells; no binary; unbuilt | Pending |

## Known HOLDs and risks

- Unbuilt/unrun; parser and unit tests not executed; panel memory bound not measured on host;
  pre-existing 337-key doc test gap on combined tree must be classified separately; numeric
  class (0-ULP load check + fallback) still requires L1 ≥32,768 or production proof + cache/
  default-OFF rollback ruling; G9 build/tests stop on failure; no runtime/TTFT/L0/headline.
- Panels/AHEAD require memory headroom; guard falls back if limit exceeded; requires opt-in
  PFMOE_AHEAD and disables packed prompt scales path.

## Rollback

Leave all 10 `DARKBLOOM_QWEN4_*` keys unset/off (default OFF): no new code executes; parent
prefill path runs. Reverting patch set restores combined tree byte-for-byte. No default flips;
no weight edits.

## Target status

Not met / unmeasured. No TTFT gain claimed; unbuilt default-OFF candidate awaiting H0 build and
G7/G9 gates.
