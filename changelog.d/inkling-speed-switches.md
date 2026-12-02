### Inkling 2 Mini: faster drafting rounds, and a prefix-checkpoint stride

- Inkling 2 Mini's speculative (MTP) rounds now commit their GPU command buffers by operation count, as its plain decode steps already did, instead of after almost every layer. Tokens are unaffected. `DARKBLOOM_INKLING2_MTP_CB_OPS` sets the operations per buffer (400 by default); `0` restores MLX's defaults, as in 0.10.19.
- `DARKBLOOM_PREFIX_CHECKPOINT_STRIDE` chooses which prefill chunk boundaries take a prefix checkpoint: `all` (the default, unchanged), `last` (only the deepest one, which a follow-up turn of the same conversation restores) or a whole number n (every n-th boundary as well). Every setting also keeps the boundary at the prefix the coordinator reports other prompts share.
- Both keys are read by the SDK once per process and forwarded to the launchd job.
