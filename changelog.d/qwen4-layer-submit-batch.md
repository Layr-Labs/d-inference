### Qwen4 batched layer submission (opt-in)

- `DARKBLOOM_QWEN4_LAYER_SUBMIT_BATCH=1` submits one `asyncEval` per two
  Qwen4 target layers (or an integer 2–8 per group) on exact model types
  `qwen4_moe`/`qwen4_moe_text` and M5-family GPUs only, GPU device, no explicit
  `DARKBLOOM_QWEN4_LAYER_ASYNC_EVERY` cadence and no deferred-host-fill scope.
  It reduces the per-submission host cost of the Qwen4 graph build; evaluation
  order only, the same kernels and tokens. Default off, other model types and
  GPU families unchanged, forwarded to the launchd provider job, and setting it
  drops the reviewed serving profile. Tests: `Qwen4LayerSubmitBatchTests` and SDK
  `Qwen4LayerSubmitBatchPolicyTests`/`Qwen4LayerSubmitBatchPlanTests`.
