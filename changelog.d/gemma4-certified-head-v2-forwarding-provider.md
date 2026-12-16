### Forward Gemma 4 certified-head v2 sub-switches to the LaunchAgent

- `LaunchAgent.inferencePassthroughEnvKeys` now carries `DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW` and `DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE` at the operator's value: an empty value is dropped, an unset key stays absent, and the provider sets no default. Both default off under the existing `DARKBLOOM_GEMMA4_CERTIFIED_HEAD` gate; with a sub-switch off the corresponding offers fall back to the unchanged full projection. The test/bench-only `DARKBLOOM_GEMMA4_CERTIFIED_HEAD_FORCE_FALLBACK` stays unforwarded.
- `Gemma4KillSwitches` classifies both as default-off `.offWord` switches: off words keep reviewed serving profiles, while on values drop them.
- No provider defaults, geometry, profile data or SDK behavior change.
