### Two-Mac layer-stage serving prototype

- Add the unwired, default-off `DarkbloomClusterStageServing` library and `arch05-stage-lab` receipt under `libs/darkbloom-cluster` for Qwen4-35B-A3B and Gemma 4 26B layer-stage geometry, segmented activation/state handoff, placement/crossover prediction, stage-aware scheduling, solo fallback and a CPU exactness reference model.
- Document the offline baseline, modeled evidence, rollback boundaries and two-Mac proof/.28 canary plan in `docs/architecture/two-mac-layer-stage-serving.md`; no provider, worker, SDK pin or existing cluster path changes.
