### Qwen4 batched detokenizer push (opt-in)

- `DARKBLOOM_QWEN4_DETOK_BATCH=1` lets the provider build Qwen4 engines with
  batched multi-token detokenizer pushes, so an MTP round emitted without stop
  strings decodes one segment per push instead of once per token. Default off,
  Qwen4 layer-kind gated, forwarded to the launchd provider job. Host text work
  only; tokens and byte-level BPE text are unchanged. Tests:
  `Qwen4DetokBatchTests` and SDK `CBv2DetokenizerBatchTests`.
