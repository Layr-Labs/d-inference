# Qwen4-Swarm reviewed progress — 2026-12-19

**Publication package for G7-reviewed Qwen4-Swarm progress. This PR adds documentation and exact
reviewed patch bytes only.** It does not apply any patch to product code, changes no defaults,
touches no production flags or weights, and contains no binaries, weights, secrets, tokens,
discovery files, env receipts or raw evidence logs.

> **Global review label (G7):** G7 review applies to this exact static/screening SHA only; not
> runtime/endpoint-verified, not default-enabled, no headline/L0/clean-MTP claim; pending gates
> listed.

## Target status

Owner hard targets (2026-12-18): M5 Ultra **3 concurrent at all contexts up to 300K, hard minimum
250 tok/s per stream decode (ideally ≥750 agg)**; M5 Max single-stream minimum **250 tok/s** with
the same baseline requirements (production weights/flags/streaming/parity); also zero scenarios
<150 tok/s, taper ≤5% at 300K and flat through ≥50K, realistic code/prose/math, plain and MTP,
endpoint-proven.

**None of the targets is met by the reviewed evidence in this PR.** All runtime evidence is
screening/HOLD-affected only; static-only patches are unbuilt/unrun; no item supports clean-MTP,
headline, L0 or endpoint-qualified claims. See `items/10-supporting-screening-evidence.md` for
the supporting tables and `items/` for per-item status.

## Review authority

G7 (IMP-1995) consolidated PR-readiness review manifest, 2026-12-19T00:22–00:23Z, SHA-256
`80a9cd51f3c924651fddb2cdf4608fc3c69113a3e46c9accb4af5d1b0ae98498`. The exact patch SHAs below
are the only code SHAs approved for PR publication. Any different rebased SHA or code change
after review requires G7 re-audit before publication. The files under `patches/` are
byte-for-byte copies of the reviewed patch artifacts; `patches/SHA256SUMS` verifies all 17.

| # | Item | Exact G7-reviewed patch SHA-256 | G7 verdict on exact SHA | G7 report SHA-256 | Details |
|---|---|---|---|---|---|
| 1 | G1 combined 9f0a7789 sync-gap fix | `39f7cdf54904f761760c72d1043eebd25f45c8ace41ee7cfe1ab2b0f40a4950d` | PASS static + compile-smoke for H0 build queue only | `d9e519677a4b09e396ad72f0ca8cd818b3c4d2dae7885596d88e20da49ec40cc` | `items/01-g1-combined-sync-gap-fix.md` |
| 2 | W11C build-fix scheduler policy | `b34618155dd0ea015dff35dd93f712b676c1a86b2c338211441306aeb2a4e822` | PASS static default-OFF; 29/29 H2/H3 cells HOLD-affected screening-only PASS | `b919030161d4ab5872272e47cf7e813690feb2891694b84e5931d573f9fb3d5b`, `589f2f5c0da8fc2d44b2c5ff3459c5fbed0618af44f8ca737059e3534e594f46` | `items/02-w11c-prefill-decode-policy.md` |
| 3 | W12A rebased combined (W11C+W9F+W8D) | `ba3f790171233a7badd347be8a621030b5f4562570f271e89581eab076f60745` | PASS static with compile gate (targeted tests pending) | `4ff2cefd83b1a70de6ff1c6415e6203c65ab795b84ef9efdd94cd292cd65cd8f` | `items/03-w12a-combined.md` |
| 4 | W12K 01+02 QSA follow-ups (03 held/excluded) | `4ef1bb6fd751e5bd52d70c00363791b8d3df0b371b2e285e9e6890744ed5eb1c` | PASS screening-only / static-equivalence; 03 FAILED/HOLD-DROP | `e763421dfa0be69d2676a99b249076d4b1b2c4932014d7315bc45d75eecea13d`, `e861717aa7b5277c5fdc188327f5c703f3749ce8f5cad87da61df24801a7d8df` | `items/04-w12k-qsa-followups.md` |
| 5 | W13G rev2 P0 prefill branch ports | `4f227b457238df60ff4ee4e49ba2888d1fda5a68bc348c3804423aaabf48bac8` (00-all); `a8f79564…`, `58db6248…`, `67f0aadb…`, `49bc813c…`, `27f89fa6…` (01–05) | PASS rev2 static default-OFF/scope/memory-guard/tests for H0 build queue | `3462fe3a7252e9a0869ccba4a85f9eb851663fa77063388615cc9761fe501ec9` | `items/05-w13g-prefill-levers.md` |
| 6 | GDN-6 / W8C requant (frozen patches) | `5e30cdc42f939a29057def1ea1bcdcd31e8dfcefa1b44180c6b4abe1a1c8c214` (lib), `624b39cc69aecb2d39ea9a1a07ce6a7b31ff6e23b1647ad59bcd5abbb1d8f798` (provider), `c60f4d2aad5a2a83734addf2e4059ca4fe98f93fc6c2f9bcb87a073ae390fcff` (rootdocs) | PASS static-only on frozen SHAs/build receipt; **mechanism hard gate FAIL/NO-GO reported 00:27Z** | `f3b495b314478cc2e8abde1e5d0226af1a31a3c4900cd378f60e97933c469299`, `091385c3b786207d6f7332d2bfdd3a98e7697551ff566d1fdabd3d4317db6f24` | `items/06-gdn6-w8c-requant.md` |
| 7 | P1 merged plain stack + buildfix | `e142cc48992a11744acb8d11887c468f8ef31a6d213ed048fd88de006f2a0989` + `d1ba9992fa736f680685baf6657fa155e1867266a0874bc9bd2dc8aa3ba74975` | PASS static on corrected P1 for H0 compile/build queue only under Lead scalar-fix compile-smoke waiver | `0e11a8e2af26951e0e9ae6d37cd352571052851a2d7ee11e5a1931b4e12c6548` | `items/07-p1-merged-plain-stack.md` |
| 8 | W13F M5 Max g17s fastpath | `4bdedaf2c7185859f40b05f48e1ef1bd376d8db60968bb2446ca5be5fb514b03` | PASS static default-OFF/scope/tests for G9 build queue only | `3d51e7208b807b3b0817809fe139b37c85c75596bac650ef4af5a59df4097f45` | `items/08-w13f-g17s-fastpath.md` |
| 9 | d1a018a canonical default-OFF port | `0b81e1df889d1cbc203b348101cea2c639d35a2b2765bcf136219faff11c71df` | PASS static default-OFF for fresh frozen canonical Wave6 H0 build/test only | `190a5b4f4790f1341c5753074fd45bffb402d124ffd557a087066872ee74e3b6` | `items/09-d1a018a-canonical-port.md` |

Supporting screening evidence (not PR code items): `items/10-supporting-screening-evidence.md`.

## What this PR adds and why one progress PR

- `README.md` — this overview, review authority, target scorecard, exclusions, sanitization and
  validation.
- `items/` — per-item Problem, Change/switches (default OFF), G7 verdict, tests/pinned evidence,
  Before/After tables (labeled screening/static), HOLDs/risks, Rollback and Target status.
- `patches/` — exact G7-reviewed patch files plus `SHA256SUMS`; no patch is applied to product
  code in this PR.

All nine patches were authored against a lab review baseline that is **not** in public `master`
(provider base line `57df1f8f4d` plus SDK `a3a104ade6b94d28216198930f92a4e1823617dc` plus the
Wave6/W7 combined stack `9f0a7789d6c53d00f8ba72c51d3d3feba03eebe1996754121fd40f5c2e884e4c`;
`d1a018a` is against the frozen canonical Wave6 base `39848abf…`; GDN-6 adds W7L Path-D on that
base). Applying them directly to public `master` fails context checks; carrying the unpublished
baseline into a code PR would publish unreviewed code. Because branch/base constraints make
separate applied code PRs unsafe, this single progress PR carries the exact reviewed patch
bytes in clearly separated commits, one item per commit, and leaves every product path
unchanged. This PR is a draft; no merge is requested.

## Base and provenance

- PR branch base: `Layr-Labs/d-inference` `master` at
  `4510163c02a9806f1f0be9bdfcc11c1b6985788a` (public repository; viewer permission ADMIN).
- Review manifest base: see `items/00` overview below and per-item files for each patch's exact
  base tree and file SHA-256 pin (`920d82b2…` -> `1fea30eb…` for G1 hunk file, etc.).
- All review verdicts are static/offline or screening-only. No endpoint/runtime/headline/L0
  qualification exists for any item.

## Do not publish as PASS / excluded failed or superseded SHAs

These were **not** copied into `patches/` and must not be cited as PASS:

- W12K patch 03 `GDN_SPLIT_QUARTERS` `a85f879f22e3f8edeb54ac143891fb4b9b2a55fd41c2928e7cab40dbab37e4a4`
  — GPU bit-exact test failed (1-ulp bf16 geometry non-associativity); HOLD-DROP, excluded.
- P1 original `b977b901…` — compile-failed; PASS rescinded.
- W11C original `b3930cdd…` — compile-failed; superseded by `b3461815…`.
- W12A original `c1637b55…` — HOLD; superseded by `ba3f7901…`.
- W13G rev1 `099186be…`/`02526bb7…` — HOLD; superseded by rev2 SHAs.
- W13F `cff0f585…` — superseded by `4bdedaf2…`.
- W8C `bf3447b0…`/`1a5d21b8…` — superseded by frozen `5e30cdc4…`/`624b39cc…`/`c60f4d2a…`.
- P1 follow-up `e2aade48…` — not in the P1 build SHA; not published here.

## Sanitization

- No secrets, tokens, API keys, local bearer discovery files, env receipts, private weights,
  build binaries, raw logs, external IPs or internal hostnames are included or referenced.
- Only code diffs (patch files), docs and sanitized summary tables are present. Lab lanes are
  identified only by neutral labels (H0–H4); machine usernames, paths and hostnames are omitted.
- Patch files were scanned for secret/path patterns; only benign Swift log interpolation strings
  (`token=\(...)`) appear. Local operators should verify `patches/SHA256SUMS` before use.

## Validation performed for this PR

- `shasum -a 256 -c patches/SHA256SUMS` — 17/17 OK (all patch bytes match G7 manifest).
- G7 manifest file SHA-256 verified as `80a9cd51f3c924651fddb2cdf4608fc3c69113a3e46c9accb4af5d1b0ae98498`.
- `make docs-check`, `make docs-impact-check BASE=origin/master`, `make changelog-check` — see
  PR checks/notes; docs/handoff-only changes, no source path changes.
- No Swift builds, tests, GPU cells or runtime claims are made by W14A: the patches are not
  applied here; build/test evidence is cited from the pinned G9/W12G/W13 reports above.
- Refactor pass: not applicable to code behavior (no product source changed; exact reviewed
  patch bytes preserved; docs-only addition). Every commit is signed.

## Known HOLDs and next gates (summary)

- All runtime evidence is screening/HOLD-affected; combined `9f0a7789` cells carry cohort env
  `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=5` (and variants); clean reruns require G1 `39f7cdf5`
  built + locked cohort-OFF provider-env-observed proof.
- G1: tests running; locked parity/accounting/quietness pending.
- W11C: tests pass; clean combined fix + canonical runner SHA preservation pending.
- W12A: 8-suite targeted tests pending; no clean cells.
- W12K: rebuild without 03 + formal TEST_RC=0 after P1; M5 NAX ScoreHist unit test; production
  parity + numeric L1 + forwarding/docs/cache identity pending.
- W13G: unbuilt; H0 build/tests, locked GPU parity/TTFT, numeric L1 ≥32,768 or production proof,
  cache/default-OFF rollback ruling, panels memory guard pending.
- GDN-6: **STOPPED at mechanism hard gate FAIL/NO-GO** (reported 00:27Z, two H4 runs); no
  Stage-1/full L1; G7/Lead recording pending; reopen only with new kernel work/brief.
- P1: unbuilt; tests/compile gate, M=7 follow-up, numeric L1/bit parity, pooled fence, locked
  OFF/ON pending.
- W13F: unbuilt; kernel bit-identical proof + endpoint parity + L1 fallback; H1 only after
  owner quiesce/unlock.
- d1a018a: unbuilt; fresh frozen canonical Wave6 only; never stacked on combined; combined
  `MTP_FULLSEQ_SDPA` ON/cohort HOLD fixed separately by G1 `39f7cdf5`.

## Engagement with G7/G9/W12H/Herdy

- G7 provided the consolidated PR-readiness manifest and exact labels; this package uses it as
  the label authority.
- G9/W12H supplied build pins and test status (G1 sync-gap build PASS 00:22:43Z, tests running;
  W12A tests queued; W13G/d1a018a/W13F/P1 pending).
- W12H confirmed sanitized inventory and no secrets/weights in the bundle; W12H/Herdy did not
  open PRs, push or merge. All work local-device-only, $0.
