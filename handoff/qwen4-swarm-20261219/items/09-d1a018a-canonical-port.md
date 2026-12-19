# Item 9 — d1a018a canonical default-OFF port

**Reviewed patch:** `patches/d1a018a/d1a018a-canonical-gated.patch` — SHA-256
`0b81e1df889d1cbc203b348101cea2c639d35a2b2765bcf136219faff11c71df` (60,660 B; 1,121 lines; 7
files +866/−27; incremental on **frozen canonical Wave6** base only).

**G7 verdict on exact SHA:** PASS static default-OFF for fresh frozen canonical Wave6 H0
build/test queue only (`G1-D1A018A-STATIC-AUDIT-2205Z.md`, SHA-256
`190a5b4f4790f1341c5753074fd45bffb402d124ffd557a087066872ee74e3b6`, 22:05Z). Not built; tests
pending; combined/W7D not covered; do not stack on combined. No runtime/L0/headline.

**PR label:** static-only; fresh frozen canonical Wave6 only; decode/MTP scope, no prefill
gain expected; combined `MTP_FULLSEQ_SDPA` ON/cohort HOLD fixed separately by G1 `39f7cdf5`.

## Problem

Upstream MLXFast accepted main `d1a018a113cbda3b00ea24616041af181436d91b` (parent `07e90d23`,
8 files +637/−88) contains decode/MTP/verify/draft improvements not yet in the canonical Wave6
provider (binary `39848abf…`). This patch ports those mechanisms default-OFF onto frozen canonical
Wave6, preserving canonical defaults.

## Change and switches (all default OFF)

- Ports accepted-main mechanisms behind existing/default-OFF gates:
  `DRAFT_MOE_RESCORE_K16`, `DRAFT_LIST_QMV_OPT`, `MTP_FULLSEQ_SDPA`, `QSA_PAIR8_PIPE`;
  PlaneHead pair8 k2 selection inside existing `PLANE_HEAD_PAIR8`; FullSequenceKV fence support.
- Rejects upstream default flips: ExpertFrontLanes `ONE_GROUP_R4` / `SINGLE_DEDUP_FRONT` and
  MTPContextCopy defaults unchanged; canonical `ONE_GROUP_R4` default kept.
- **Scope finding (W13D/W13C audit):** all 8 upstream files are decode/MTP/verify/draft paths;
  **zero prompt-prefill improvements and zero new prefill flags**. No 300K TTFT gain should be
  expected from this port alone; any effect is decode/MTP-draft scope and only with opt-in gates.
- Default OFF; OFF executes parent canonical path; rollback restores base files.

## Tests, builds and pinned evidence

- Static verification: `patch -p1 --dry-run` rc0 on fresh frozen canonical Wave6 copy; apply
  rc0; `swiftc -frontend -parse` 7/7 rc0; patched files byte-match G1 port tree 7/7;
  SOURCE-SHA256SUMS 7/7; patch 60,660 B / 7 files. No SwiftPM compile/test/GPU cells yet.
- G9 fresh tree `g9/d1a018a-full-build` (COW clone frozen Wave6 `wave6-build/d-inference-gated` +
  G1 patched 7 files verified 7/7; frozen base Qwen4ExpMTP `6c6d45c7` untouched) ready; build
  queued after W13G; targeted `Qwen4ExpD1A018APurityTests` + existing MTP suites pending.
- Combined gap ruled separately: W7D/combined lacks canonical second harvest-loop `syncOffset`
  and leaves rollback clear ungated; G7 HOLD combined `MTP_FULLSEQ_SDPA` ON/cohort; fix is G1
  `39f7cdf5` (Item 1). Do not stack this patch atop combined.

## Before / After (label: G7 static + W13D audit; NOT BUILT / NOT RUN)

| Aspect | Before (frozen canonical Wave6 `39848abf…`) | After (`0b81e1df`) | Label |
|---|---|---|---|
| d1a018a decode/MTP mechanisms | Absent | Default-OFF gates: `DRAFT_MOE_RESCORE_K16`, `DRAFT_LIST_QMV_OPT`, `MTP_FULLSEQ_SDPA`, `QSA_PAIR8_PIPE`; PlaneHead pair8 k2; FullSequenceKV fence | G7 static PASS; W13D audit |
| Prefill / 300K TTFT | Baseline W11G 30.850 s @300K (screening reference) | No prompt-prefill code or flags added; no TTFT gain expected | Static audit |
| Default flips | Canonical defaults | Upstream default flips rejected; canonical defaults preserved | Static audit |
| Build/tests | n/a | Unbuilt; tests/GPU parity pending | Pending |
| Combined ON/cohort HOLD | Combined `9f0a7789` missing sync/gated rollback | Separate G1 fix `39f7cdf5`; never stack on combined | G7 HOLD + fix |

## Known HOLDs and risks

- Unbuilt/unrun; targeted tests, GPU parity, G7 runtime/L0 audit pending.
- Fresh frozen canonical Wave6 only; never combined/W7D; do not stack.
- Combined `MTP_FULLSEQ_SDPA=ON`/cohort HOLD; ON-arm test coverage gap; promotion gaps include
  forwarding/docs/changelog/cache identity before enablement; QSA log differs when OFF (combined
  log-only difference noted).
- No prefill/TTFT benefit; decode/MTP-draft scope only.

## Rollback

Leave opt-in gates unset (default OFF): canonical parent path executes; revert patch restores
canonical Wave6 files byte-for-byte. No default flips; no weight edits.

## Target status

Not met / unmeasured. Unbuilt; no prefill/TTFT gain expected from this port; no runtime/L0/
headline.
