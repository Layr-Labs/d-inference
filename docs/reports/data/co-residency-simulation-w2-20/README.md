# Co-residency simulation receipts (W2-20)

> Last updated: 2026-12-20

`receipts.json` records the original #3040 planner and simulator hashes.
The integrated planner changed its mmap on-word expression. Regenerate to a
fresh output directory before comparing the integrated policy. This fixture
contains the deterministic modeled receipts for
`CoResidencySimulator` (schema version 1, `evidenceKind:
"modeled-trace-simulation-not-hardware"`). Every receipt includes its scenario
inputs, four arms (parent and policy under capacity-backed and demand-backed KV
physical models), gate checks and a content digest. Regenerate with:

```
scripts/co-residency-simulator/run.sh receipts --out docs/reports/data/co-residency-simulation-w2-20
```

`canary-receipt.template.json` is the UNRUN 256 GiB T3-HW hardware canary
template. Fill every required measurement for both off and on arms; leave
`status` at `"UNRUN"` until the lane runs. See
`docs/architecture/hardware-support.md#co-residency-hardware-simulator-and-canary-proof`.
