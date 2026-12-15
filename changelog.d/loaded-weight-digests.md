### Every model load verifies the weights it loads

- Each serving load reads the model's weight files in full before loading
  them; a reload no longer reuses an earlier digest because the files' names,
  sizes and modification times are unchanged.
- A model with a registered or catalog digest for its revision must read as
  one of them before any weight loads. Otherwise the load fails as an ordinary
  model-load failure (HTTP 503).
- The load then reads only bytes that match that read: every weight read is
  checked against digests of 1 MiB chunks taken in the same pass, and so are
  parts a model loads later, such as a lazily built vision tower or an MTP
  head. A weight file changed after the read fails the load (HTTP 503) instead
  of being loaded. The digests take 32 bytes per MiB of weights. GLM-5.3-Flash,
  Nemotron Super ModelOpt shards and the MiMo audio sidecar bind their reads to
  their own verification passes the same way. The SSD-served Qwen4 per-layer
  embedding table is the exception: its rows are still copied from a mapped
  file on each forward pass without a chunk check.
- Attestation challenge answers report each installed model slot's verified
  digest in both `active_model_hash` and `model_hashes`; unloading a model
  removes it from both. Registration still reports cached models' digests.
- Weights changed in place while the provider runs no longer load until their
  new digest is registered (by a restart, a model switch or a revision
  activation).
- `libs/mlx-swift` moves to `18c80cec` (Layr-Labs/mlx-swift#83, a process-wide
  weight file source for safetensors loads) and `libs/mlx-swift-lm` to
  `ddec42b0` (Layr-Labs/mlx-swift-lm#609, chunk-checked weight reads). Only
  Swift sources change, so `mlx.metallib` is unchanged.
