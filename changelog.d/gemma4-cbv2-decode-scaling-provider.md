### Forward T3-CB's default-off Gemma 4 CBv2 concurrent-decode switches to the LaunchAgent

- `LaunchAgent.inferencePassthroughEnvKeys` now carries `DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE`, `DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS`, `DARKBLOOM_GEMMA4_PARALLEL_ARGMAX`, `DARKBLOOM_GEMMA4_IDLE_WAKE` (`_LONG_BACKOFF`, `_COALESCE`) and `DARKBLOOM_CBV2_STEP_HOTPATH` at the operator's value; the provider sets no default, so unset keeps the parent SDK path.
- `ServingPerformanceProfiles.runtimeOverridesAreAbsent` now treats any `DARKBLOOM_GEMMA4_*` or `DARKBLOOM_GEMMA_*` override as runtime tuning that disqualifies a reviewed serving profile, matching the existing `DARKBLOOM_CBV2_*` / `DARKBLOOM_QWEN4_*` prefixes.
- No provider default, geometry or model profile changes; no sizing or serving-profile data moves.
