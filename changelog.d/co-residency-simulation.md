### Co-residency hardware simulator and canary proof receipts (modeled)

- Add the pure `CoResidencySimulator` (provider-swift `Inference/Memory/`) and its standalone runner `scripts/co-residency-simulator/run.sh`: deterministic modeled trace replay of 96/128/256/512 GiB profiles through the real `CoResidencyMemoryPlanner` and the parent LRU path, with capacity-backed and demand-backed KV backing arms bracketing the unproven physical-page effect of KV grant shrink.
- Add Swift Testing coverage `CoResidencySimulatorTests` (deterministic replay, token integrity, memory-cap/grant-floor invariants, non-vacuous preshrink, anti-thrash ping-pong and preload behavior, canary-template validation) and standalone `selftest`.
- Commit modeled receipts and the **UNRUN** 256 GiB hardware canary receipt template under `docs/reports/data/co-residency-simulation-w2-20/`; no service, flag or production changes, and hardware canary measurements remain UNRUN.
