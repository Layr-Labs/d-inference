### Qwen4 MTP small-plan cohort depth cap (opt-in)

- Adds `DARKBLOOM_QWEN4_MTP_COHORT_SMALL_PLAN_CAP` (off by default; an on word
  `1`, `true`, `yes`, `on`, trimmed and case-insensitive). Scoped to exact
  `qwen4_moe` / `qwen4_moe_text` targets on the M5 family (`Apple M5`,
  `Apple M5 Pro`, `Apple M5 Max`, `Apple M5 Ultra`; every other model or chip
  keeps the parent path), it caps 1-row MTP cohort plans at draft depth 2 and
  2-row plans at depth 1 through the shared
  `Qwen4ExpInlineMTPAssistant.cohortMaximumDraftDepth(decodeRows:)` hook (depth
  controller, fixed-depth hold and scheduler speculation ceiling), min'd with
  explicit `DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH` and
  `DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET`. Under the opt-in an explicit valid
  depth cap and row budget are also honoured for rows >= 3, including on M5
  Max; with it off the aligned parent path (`cohortDepthMinimumRows = 3`
  guards and the W16-02 Ultra production pair) runs byte for byte and raw
  `COHORT_MAX_DEPTH` stays ignored outside the production pair.
- Policy only: draft depth changes, the target authors every token at any
  depth, and no kernel, dispatch or cache geometry changes. Unset/off words,
  malformed values, other models and other chips leave 1-2 rows uncapped.
  Enabling this by default requires a fresh review and separate parity and
  timing checks for each chip, including M5 Max. The LaunchAgent forwards any non-empty
  value through `inferencePassthroughEnvKeys` (passthrough-only opt-in, not a
  restoring `Qwen4KillSwitches` entry); setting any `DARKBLOOM_QWEN4_`
  override drops the reviewed serving profile and enters the checkpoint
  numerics fingerprint. Tests: `Qwen4ExpMTPSmallPlanCapTests` (SDK) and
  `W24MTPSmallPlanCapForwardingTests` (provider).
