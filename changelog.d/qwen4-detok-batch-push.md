### Qwen4 batched detokenizer push (opt-in)

- `DARKBLOOM_QWEN4_DETOK_BATCH=1` lets the provider build Qwen4-35B-A3B engines
  (`qwen4_moe`, `qwen4_moe_text` only) with batched multi-token detokenizer
  pushes, so an MTP round emitted without stop strings decodes one segment per
  push instead of once per token. Default off; every other model family,
  including Flash-Next (`qwen4_exp`), keeps the per-token loop. Forwarded to the
  launchd provider job; setting it drops the reviewed serving profile. Host text
  work only; tokens and byte-level BPE text are unchanged. Tests:
  `Qwen4DetokBatchTests` and SDK `CBv2DetokenizerBatchTests`.
