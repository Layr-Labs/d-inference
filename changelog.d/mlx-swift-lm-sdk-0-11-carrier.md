### SDK pin: mlx-swift-lm SDK 0.11.0 with the fork's open fixes

- `libs/mlx-swift-lm` moves from `1f8be197` to `40b21969`
  (Layr-Labs/mlx-swift-lm#685): `main`'s SDK 0.11.0 (Qwen4 speed work,
  scheduling and prefix-cache fixes, checkpoint and Inkling fixes, tool-call
  grammar and schema handling, GPU scratch clearing) with the fork's open
  fixes merged: weight files chosen from a verified snapshot and read through
  its sources, the Inkling 2 DSpark drafter's token-range check, budgeted
  schema pattern tests, a 64-level bound on JSON read from generated text and
  typed errors for media that the request breaks.
- `libs/mlx-swift` moves from `f50c9bc6` to `8dfe1a2b`
  (Layr-Labs/mlx-swift#84), which adds safetensors loads from a source the
  caller chose. `libs/mlx` stays at `38647743`.
- The SDK now throws `VLMError.mediaPlaceholderMismatch` where it threw
  `VLMError.processing` for prompt placeholders that do not pair with the
  media. The provider maps it as before: Qwen's placeholder count check is a
  template placement refusal, and any other mismatch is a retryable
  construction refusal.
