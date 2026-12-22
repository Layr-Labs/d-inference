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
  their own verification passes the same way.
- Each load reads its files only from its own snapshot, by the path the
  verified read measured them under. A symbolic link or a hidden file never
  selects another snapshot's verified bytes, and a file the read skipped is
  refused. Configuration, quantization, generation configuration, tokenizer
  and chat template reads during and after construction use those verified
  bytes too.
- Each load also chooses its weight files from that read: the read's own
  `model.safetensors.index.json`, or its conventionally named shards, never a
  new listing of the directory, and reads each only through its verified
  reader. A snapshot folder (or one above it) replaced after the read, for
  example by a link to other weights, leaves the verified weights in use; a
  verified index or shard that can no longer be read fails the load. The
  SSD-served Qwen4 table is mapped only when its path still names the file
  that read measured; otherwise the load fails before it reports a digest.
- When the catalog keeps a manifest for the model, the read's file names,
  sizes and digests must match it before the load reports its digest. If the
  manifest cannot be fetched or is another revision's, a model with an
  accepted digest is not loaded; one with none loads with no digest.
- Rows of the SSD-served Qwen4 per-layer embedding table are checked on every
  gather against digests of 4 KiB blocks taken in that same read (about 8 MB
  per GB of table). A block that no longer matches stops the provider instead
  of being served.
- Two-Mac cluster members bind their loads the same way, each rank on its own:
  every weight, header and index read is checked against 1 MiB chunk digests
  from the pass that verifies the pair's manifest. The Qwen speculative head
  reads only files measured against the manifest just before it loads, and
  GLM-5.3 tensor-parallel reads after the prepared pass, such as rank 0's
  vision tower, are checked too. A rank's runs of a divided tensor that lie
  less than 1 MiB apart are now read together.
- Attestation challenge answers report each installed model slot's verified
  digest in both `active_model_hash` and `model_hashes`; unloading a model
  removes it from both. Registration still reports cached models' digests.
- Weights changed in place while the provider runs no longer load until their
  new digest is registered (by a restart, a model switch or a revision
  activation).
- `libs/mlx-swift` moves to `41c3b31b` (Layr-Labs/mlx-swift#83, a process-wide
  weight file source for safetensors loads, and loads from a source the caller
  chooses) and `libs/mlx-swift-lm` to `5398c82a` (Layr-Labs/mlx-swift-lm#609,
  chunk-checked weight reads, block-checked Qwen4 table gathers, tokenizer,
  template and metadata reads through the weight file source, and weight file
  choice from the verified snapshot). Only Swift sources change, so
  `mlx.metallib` is unchanged.
