### Provider model load/unload/hot-swap planner (off by default)

- Add the default-off `DARKBLOOM_MODEL_HOTSWAP_ARCH` opt-in and forward it through `LaunchAgent.inferencePassthroughEnvKeys`. Unset or an off word keeps the parent selection path byte for byte.
- Add a Foundation-only `ModelHotSwapPlanner` for selection retirement, LRU load-admission eviction with feasibility-before-eviction, and same-ID or zero-gap different-ID model swaps, all reusing `ModelLoadAdmission` arithmetic. The gated `applyModelSelection` path refuses over-cap selections before any unload, retires largest-footprint first, and schedules restoration of previously resident models if a retirement fails before publication.
- Add the deterministic offline `ModelHotSwapSimulator` with independent slot/headroom, protected-resident and rollback-restore assertions, planner/simulator unit tests, selection-gate loop tests, architecture and configuration docs.
