### Optional Qwen4 detokenizer batching

- On Qwen4-35B-A3B, set `DARKBLOOM_QWEN4_DETOK_BATCH=1` to decode a
  multi-token push as a batch when incremental decoding is explicitly disabled
  and the provider verifies a byte-level vocabulary. Restarts may need one
  extra context decode. Native tracking keeps its original path. Clear both
  detokenizer overrides and restart the provider to restore the defaults.
