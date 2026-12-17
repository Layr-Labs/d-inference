### Two-Mac layer-stage serving proof harness

- Add the unwired, default-off `DarkbloomClusterStageServingProof` library and `arch05-stage-proof-harness` executable under `libs/darkbloom-cluster`: a 37-check offline proof matrix (31 executed-local/modeled checks and 6 `UNRUN` two-Mac hardware checks), a versioned JSON receipt schema at `libs/darkbloom-cluster/Schema/arch05-stage-serving-proof-receipt.schema.json`, a dependency-free JSON Schema subset validator, and CLI `--validate`/`--require-promotion` gates.
- Add Swift tests covering harness determinism, independent reference-digest recomputation, schema mutation rejection, hardware-lane enforcement, validator invariants and CLI fail-closed behavior; no provider, worker, cluster target or SDK pin imports the new code.
