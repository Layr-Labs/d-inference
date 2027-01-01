# Item 6 — GDN-6 / W8C requant (frozen patches) — STOPPED at mechanism NO-GO

**Reviewed frozen patches (G7-audited SHAs):**

- `patches/gdn6-w8c/w8c-gdn-requant.patch` — SHA-256
  `5e30cdc42f939a29057def1ea1bcdcd31e8dfcefa1b44180c6b4abe1a1c8c214` (MLX library).
- `patches/gdn6-w8c/w8c-gdn-requant-provider.patch` — SHA-256
  `624b39cc69aecb2d39ea9a1a07ce6a7b31ff6e23b1647ad59bcd5abbb1d8f798` (provider).
- `patches/gdn6-w8c/w8c-gdn-requant-rootdocs.patch` — SHA-256
  `c60f4d2aad5a2a83734addf2e4059ca4fe98f93fc6c2f9bcb87a073ae390fcff` (root docs).

Rebased W7L patch SHAs (`6598b8ac…`/`6480e3a3…`/rootdocs `c60f4d2a…`) are **not** used here
because pin update vs G7 receipt is pending; frozen G7-audited SHAs are authoritative.

**G7 verdict on exact frozen SHAs:** PASS static-only (`W8C-GDN6-STATIC-AUDIT-1942Z.md`,
SHA-256 `f3b495b314478cc2e8abde1e5d0226af1a31a3c4900cd378f60e97933c469299`); G7 build receipt
`W8C-GDN6-G7-BUILD-RECEIPT-2115Z.json` SHA-256
`091385c3b786207d6f7332d2bfdd3a98e7697551ff566d1fdabd3d4317db6f24`. **Latest runtime status
(2026-12-19T00:27Z, W12G report): GDN-6 STOPPED at the mechanism hard gate — FAIL / NO-GO,
reproduced in two independent H4 runs. No Stage-1 2,048 smoke, no full 32,768-token L1 gate, no
L1 PASS.** G7/Lead recording pending. (The 00:22Z PR-readiness manifest preceded the W12G
mechanism report; this file carries the later result.)

**PR label:** static-only frozen SHAs; H0 build + tests PASS; G7b OFF-purity PASS; mechanism
hard gate FAIL/NO-GO; not promotion; no runtime/L1/headline.

## Problem

GDN weights (8-bit affine, group 64) can potentially be requantized to 6-bit (g64) at load,
saving ~23.5% GDN bytes per pass (all-or-nothing 150 modules / 30 GDN layers / 5 projections)
while requiring exact default-OFF rollback and quality/speed gates. W8C/L1 gate plan required
mechanism A/B (parent vs candidate) before expensive weight-transform/L1 work.

## Change and switches (default OFF)

- `DARKBLOOM_QWEN4_TARGET_GDN_WEIGHT_BITS=6` (default OFF) triggers qwen4-gdn-g64-8to6 weight
  requant: first statement guard `guard let bits = gdnBits`; scope `qwen4_moe*` + M5;
  exact-affine g64/group64 reject bias/globalScale/subclass; pending-updates-only swap; second-call
  idempotent; `scope_refused`/`refused` keep parent untouched; 8-bit-only GDN kernels decline
  6/4-bit and fall back to generic affine; never bundle 6/4; LMHEAD4 closed and KV retired.
- Provider LaunchAgent forwarding, cacheSalt `activeTransformID` suffix, forwarding/tests.
- With key unset, zero `[qwen4-weight-requant]` lines; parent path unchanged.

## Tests, builds and pinned evidence

- H0 build PASS 23:47:02Z (918 s; base frozen Wave6 canonical `39848abf…` + W7L Path-D
  `ab53d8ae…`/`0fc60d85…` + W8C frozen patches): binary SHA-256
  `b01af3b93a3b8aa8c4b029dc48dbbc84b39a20bace80be8d5dc734ec1e6c3eb5` (185,972,968 B); built
  metallib `53036e64…` not deployed; deploy uses parent metallib `4e0909f6…`, profile
  `962ad157…`; official staging `portlive-wave7-gdn6-deploy` verified H0/H4/H2b/H2/H3; pins
  `685e3a25…`.
- Targeted tests PASS (rc=0, log `26b9a4ed…`): `KillSwitchForwardingTests` 6/6 (includes GDN
  requant forwarding), `SDKOptInSpeedSwitchesTests` 4/4; 1,363 test files restored, no parking.
- G7b OFF-purity PASS: 16 cells (parent `39848abf` vs built key-unset; 4 canonical cells × plain
  default-OFF + fixed-D3 MTP), 8/8 exact canonical hash pairs (code4K `5458d8a5…`, code50K
  `14058280…`, prose4K `dd0a903e…`, math4K `d82558fe…`), env/bin/metallib checks pass, zero
  requant lines; receipt SHA-256 `d1aa52e401fab4e8420faadff64aeff3972a4dbb6ad0190b13a162b5fb9c8a5f`.
- Mechanism hard gate (H4, same built binary, parent `base_fd3` vs candidate `+GDN=6`; 4 rows /
  8 cells per run; load applied in both runs and both candidate mode logs) — **FAIL / NO-GO**;
  no weight-transform descriptor/repeat, no Stage-1, no full L1 (stopped).
  Applied line: `feature_ran=150 modules=150 layers=30; per-pass bytes 1073725440 -> 821084160
  (-252641280 B, 23.53%); originals retained=150; transform=qwen4-gdn-g64-8to6
  effective_weight_pack_sha256=7f4e7da240712d5403dd61c3c5e5fa58fff4aeb4d1c91e58616841ee3156cc61`.
  Receipts: R1 `07dd87bf7939624b36a5970b4d638214d8ccbbd36b0a506cc0104170dc10a301` (passed=false),
  R2 `8e59225e5a7d79dcb15a94bf75260adc98b16ee3ace08933709a6480fc8b3d7f` (passed=false).

## Before / After (label: mechanism hard gate — NO-GO; not L1/headline)

| Run | Mode / workload | Parent tok/s | Candidate +GDN=6 tok/s | Ratio | Verdict |
|---|---|---:|---:|---:|---|
| R1 00:21Z | MTP code 4K 256 | 259.55 | 234.80 | 0.905 | FAIL (<0.98) |
| R1 | MTP prose 4K 256 | 232.62 | 225.69 | 0.970 | FAIL (<0.98) |
| R1 | plain code | 149.57 | 151.38 | 1.012 | OK |
| R1 | plain prose | 149.34 | 151.39 | 1.014 | OK |
| R2 00:25Z | MTP code 4K 256 | 262.18 | 233.89 | 0.892 | FAIL (<0.98) |
| R2 | MTP prose 4K 256 | 236.14 | 225.09 | 0.953 | FAIL (<0.98) |
| R2 | plain code | 149.61 | 150.27 | 1.004 | OK |
| R2 | plain prose | 149.32 | 150.18 | 1.006 | OK |

| Mechanism metric | Parent | Candidate | Delta |
|---|---:|---:|---:|
| GDN per-pass bytes | 1,073,725,440 | 821,084,160 | −252,641,280 (−23.53%) |
| MTP code acceptance / tpr | 0.6763 / 2.217 (115 rounds) | 0.6286 / 2.082 (122 rounds) | lower |
| MTP prose p50 inter-token | 9.106–9.157 ms | 9.641–9.665 ms | slower |
| TTFT (plain & MTP) | 0.397–0.402 s | 0.624–0.628 s | +0.22 s both runs |
| Peak RSS | 9.22–9.49 GiB | 9.76 plain / 9.95–9.96 MTP | +0.466 to +0.738 GiB |

Why: the 23.53% GDN byte cut is outweighed by lost 8-bit-specialized verify/prefill kernels on
the generic 6-bit path: MTP loses ~10% code, ~3–4.7% prose; plain gains only ~0.4–1.4%.

## Known HOLDs and risks

- GDN-6 is stopped: mechanism hard gate FAIL/NO-GO; no Stage-1/full L1; reopen requires kernel
  work on the 6-bit MTP/verify/prefill path and a new brief/approval (GDN-4 not authorized).
- Rebased `6598b8ac` pin update pending vs G7 receipt `5e30cdc4`; cite frozen SHAs only.
- Never bundle 6/4; LMHEAD4 closed; KV retired; G7/Lead recording pending.

## Rollback

Leave `DARKBLOOM_QWEN4_TARGET_GDN_WEIGHT_BITS` unset (default OFF): no requant lines, parent
39848abf path unchanged, no weight edits/transform. Reverting the frozen patches restores parent
tree; delete any local transform outputs (none created under stopped gate).

## Target status

No target met. Mechanism NO-GO; plain 4K ~149–151 tok/s remains <150 in some cells and target
≥250/stream is unmet; no L1/headline/L0.
