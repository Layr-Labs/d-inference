# Provider switch schema matrix

> Last updated: 2026-12-17

Generated from `ProviderSwitchSchema.entries` (schema `darkbloom_provider_switch_schema_v1`) by
`darkbloom config-schema --format markdown`. Do not edit by hand. Scope is
exactly `Qwen4KillSwitches.all`, `Gemma4KillSwitches.all` and
`BetaFeatures.all`; LaunchAgent passthrough-only switches,
`Gemma4KillSwitches.ignoredServingProfileKeys` and beta environment
alternatives are outside this schema. The schema is read-only and changes
no setting.

## Summary

| Group | Count |
|---|---|
| Total entries | 292 |
| Environment switches | 287 |
| `provider.toml` toggles | 5 |
| Changes capacity | 19 |
| On by default | 180 |
| Off or per-model by default | 111 |
| Automatic | 1 |

| Family | Environment | `provider.toml` |
|---|---|---|
| qwen4 | 215 | 0 |
| gemma4 | 58 | 2 |
| mtp | 0 | 1 |
| provider | 0 | 2 |
| shared | 14 | 0 |

Role legend: `qwen4_kill_switch` is forwarded to an installed service only
at a restoring value (and keeps a reviewed profile when it does not change
capacity); `gemma4_serving_profile` classifies reviewed serving profiles;
`beta_config_toggle` is a `provider.toml` beta feature.

| Key | Carrier | Family | Value | Default | Restoring value | Capacity | Role |
|---|---|---|---|---|---|---|---|
| `DARKBLOOM_CBV2_AUX_VM_PAGES` | environment | shared | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_CBV2_LEAF_FIRST` | environment | shared | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_CBV2_MANIFEST_BOUNDS` | environment | shared | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_CBV2_MTP_CHAINED_PROBE` | environment | shared | environment_word | on | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_CBV2_MTP_COLD_REFRESH` | environment | shared | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_CBV2_PAGED_ROWS_SDPA` | environment | shared | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_CBV2_PAGED_SHARED_ROW_TRANSFERS` | environment | shared | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX` | environment | shared | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_CBV2_STEP_HOTPATH` | environment | shared | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_CBV2_TOPP_DRAW` | environment | shared | environment_word | off | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_CBV2_TOPP_VERIFY` | environment | shared | environment_word | off | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_EXACT_GEGLU` | environment | shared | environment_word | on | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_CB_OPS` | environment | gemma4 | environment_word | off | `0`, `100` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_CERTIFIED_HEAD` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS` | environment | gemma4 | environment_word | off | `0`, `2` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_EXPERT_DOWN` | environment | gemma4 | environment_word | off | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_EXPERT_FRONT` | environment | gemma4 | environment_word | off | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_FEWER_LAUNCHES_FROM_ROWS` | environment | gemma4 | environment_word | off | `0`, `1` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_FUSED_ATTENTION_PROLOGUE` | environment | gemma4 | environment_word | on | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_FUSED_EXPERT_REDUCTION` | environment | gemma4 | environment_word | on | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_FUSED_EXPERT_SUM` | environment | gemma4 | environment_word | on | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_FUSED_NORMS` | environment | gemma4 | environment_word | off | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_FUSED_ROUTING` | environment | gemma4 | environment_word | on | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_IDLE_WAKE` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_IDLE_WAKE_COALESCE` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_IDLE_WAKE_LONG_BACKOFF` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_JOINED_READS` | environment | gemma4 | environment_word | off | `0` (exact) | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_MTP_COUPLED` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_MTP_DRAFTS_AHEAD` | environment | gemma4 | environment_word | off | `0`, `1` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_MTP_EXACT_JSON` | environment | gemma4 | environment_word | off | `0`, `1` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_MTP_ROUND_COSTS` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_MTP_ROUND_COST_FACTORS` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_MTP_WIDE_WINDOWS` | environment | gemma4 | environment_word | off | `0`, `1` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_NATIVE_ENCODER` | environment | gemma4 | environment_word | off | `off`, `shadow`, `""` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_NAX_GROUP32` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_NAX_ROW_MAP` | environment | gemma4 | environment_word | on | `0`, `""` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_PARALLEL_ARGMAX` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA4_PREFILL_BLOCK_GROUP` | environment | gemma4 | environment_word | on | `0`, `1` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_AUTO_CALL_CHECK` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_AUTO_CALL_RETRY` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_COMPAT_SCHEMA_READING` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_FORMAT_RESAMPLE` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_GRAMMAR_TEXT` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_JSON_ANSWERS` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_LAYER_SUBMIT` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_MTP_GROUP_DRAFTS` | environment | gemma4 | environment_word | off | `0`, `1` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_MTP_JSON_DRAFTS` | environment | gemma4 | environment_word | off | `0`, `1`, `2` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_MTP_LONE_ROW` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_MTP_M5_ULTRA_LONE_ROW` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_MTP_MAX_PROMPT_TOKENS` | environment | gemma4 | environment_word | off | `0`, `16384` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_MTP_TWO_DRAFTS` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_NATIVE_ROWS_BEFORE_ASSISTANT` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | yes | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_PROMPT_CONTRACT_V2` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_QUOTED_LITERALS` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_REOPENED_THOUGHTS` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT` | environment | gemma4 | environment_word | off | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_SCHEMA_COERCION` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_GEMMA_TOOL_REASONING_HOLD` | environment | gemma4 | environment_word | on | `0` / `false` / `no` / `off` | no | gemma4_serving_profile |
| `DARKBLOOM_QWEN4_A3B_PREFILL_TILES` | environment | qwen4 | environment_word | off_or_per_model | `1` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_AFFINE_INJECT_PAD` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_AFFINE_QMM` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_AFFINE_QMV` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_ASYNC_INDEXER_RELEASE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_AUTO_CALL_CHECK` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_AUTO_CALL_RETRY` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_BATCHED_QSA` | environment | qwen4 | environment_word | off_or_per_model | `0` (exact) | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_BF16_HIDDEN` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_CHECKPOINT_DUAL_TIER` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_CHECKPOINT_GRID` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_COMPANY_INVARIANT_PREFILL` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_COMPILED_GDN` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_COMPILED_MOE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_CPU_PRERAMP` | environment | qwen4 | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_DECODE_CB_OPS` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_DENSE_DECODE_READ` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_DENSE_ROWS_READ` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_EXACT_HEAD` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_EXACT_SHARED_GATE` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_FUSED_ROUTER` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_FUSE_ELEMENTWISE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GATHER_CAPACITY` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GATHER_QMM` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_BLOCKED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_FUSED_CONV` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_FUSED_GATES` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_FUSED_NORM` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_FUSED_QK` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_FUSED_STEP` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_FUSED_VERIFY` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_PACKED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_PIPELINED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_PREFILL_FOLD` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_PREFILL_MODULE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_PREFILL_PREWORK` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_ROW_BATCH` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_ROW_STATES` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_STACKED_VERIFY` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_STATES_IN_PLACE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_VEC_STATE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GDN_WIDE_GATED_NORM` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_GREEDY_PICK` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_ACT_ONCE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_COMPILE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_FOLD` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_FUSED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_FUSE_RESIDUAL` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_HYBRID` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_PREFILL` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_PREFILL_DOWN_WIDE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_PREFILL_NAX` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_RPT8` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_SPLIT` | environment | qwen4 | environment_word | off_or_per_model | `16` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_TOKEN_GROUPED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_TWO_LAUNCH` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HC_WIDE_SPLIT` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HEAD_MULTIROW` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_HEAD_TILE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_IDLE_WAKE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_IDLE_WAKE_COALESCE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_IDLE_WAKE_LONG_BACKOFF` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_INDEX_CAPACITY_V2` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_INDEX_QUERY_KERNEL` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_INDEX_ROW_BATCH` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_LAST_LAYER_HISTORY_TAIL` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_LAYER_ASYNC` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MIRROR_BOUNDED` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MIXED_DENSE_ROWS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS` | environment | qwen4 | environment_word | off_or_per_model | `0`, `2` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_DECODE_FOLDS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_FOLD_COMBINE` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_FOLD_FRONT` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_FOLD_ROUTED` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_FOLD_ROUTER` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_FOLD_TAIL` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_FRONT_EARLY_RANKS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_FRONT_SPLIT` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_NAX_DOWN` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_NAX_GATEUP` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_NAX_ROWMAP` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_NAX_SWIGLU` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_PREFILL` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_TAIL_LANE_COMBINE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_TAIL_PARALLEL` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MOE_WINDOW_ROWS_ADJACENT` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_BACKLOG_MIRROR_COUPLED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_BACKLOG_TIGHT` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_CB_OPS` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_CHAINED_BASELINE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_COHORTS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_COHORT_DRAFTS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH` | environment | qwen4 | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS` | environment | qwen4 | environment_word | off_or_per_model | `4`, `5`, `2` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_CONTEXT_COPY` | environment | qwen4 | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_COPY_ROUNDS_AS_SAMPLES` | environment | qwen4 | environment_word | off_or_per_model | `1` / `true` / `yes` / `on` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_COST_REFRESH` | environment | qwen4 | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_D3_BUMP` | environment | qwen4 | environment_word | off_or_per_model | `1` / `true` / `yes` / `on` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_DECLARE_NATIVE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_ALL` | environment | qwen4 | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_CAP` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_EARLY_DRAFTS` | environment | qwen4 | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_GRAMMAR` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_GRAMMAR_ALONE` | environment | qwen4 | environment_word | off_or_per_model | `1`, `0`, `false`, `no`, `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_GRAMMAR_PAIR` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_HISTORY_COMPACT` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_IMAGE_ALONE` | environment | qwen4 | environment_word | off_or_per_model | `1` / `true` / `yes` / `on` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_IMAGE_REQUESTS` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_ORDINARY_HISTORY` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_PREFOLD` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_PRIME_TOKENS` | environment | qwen4 | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_RESTORE_HOST` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_ROW_WIDTHS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_SHORT_PRIME` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_STATE_SPECS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_STEP_COMPACT` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_STEP_HISTORY_STORAGE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_STOP_STRINGS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_TAIL_V2` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MTP_TRIM_BACKLOG` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_BANK` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_DENSE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_GDN_STEP` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_LAYER_ASYNC` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_MOE_FOLDS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_MOE_ROUTER_LAUNCH` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_MOE_ROWS_ADJACENT` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_POSITIONS` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_QMV_GROUPED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_QMV_MULTI_TOKEN` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_QMV_SPLIT_WINDOW` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_QSA_FOLDS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_MULTIROW_ROUTER_GEMV` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_NATIVE_QSA` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB` | environment | qwen4 | environment_word | off_or_per_model | `64` (exact) | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PAGED_SELECTED_GATHER_BOUND` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PLE_DEFERRED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PLE_GATHER` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PLE_GPU_GATHER` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PLE_ID_KERNEL` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PLE_MADVISE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREFILL_GATHER_SCRATCH` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREFILL_GATHER_VIEWS` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREFILL_LAYER_SUBMIT` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR` | environment | qwen4 | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR_CHARGED` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR_GROW` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR_KEEP` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR_NEEDS_ADMISSION` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR_RELEASE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREFILL_STATE_TIE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_PREPARE_MTP_KERNELS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QMV_INTERLEAVE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QMV_KSPLIT` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QMV_MULTI_GROUPED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QMV_NARROW_TILE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QMV_SPLIT_WINDOW` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QMV_TILE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QMV_TOKEN_GROUPED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QMV_TOKEN_MINOR` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_COMPACT_VERIFY` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_DECLARE_NATIVE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_DECLARE_TIGHT` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_DECODE_CORE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_DECODE_QK` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_DECODE_SELECTOR` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_FUSED_GATHER` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_GATHER_V2` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_INDEXER` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_INDEXER_NAX` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_INDEXER_STAGED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_INDEX_CAPACITY` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_KEY_MAJOR` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_NAX` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_ONE_WARP` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_PAGED_SELECTED` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_PARALLEL_FULL_KV` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_PARALLEL_SCORES` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL_PREFILL` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_PREFILL_STRIDED_KV` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_PROJECTION_FOLD` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_QK_KERNEL` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_SCORE_BALANCE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_SCORE_TILE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_SELECTOR_V2` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_STEEL` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_TILE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_TOPK` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_TOPK_COMPACT` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_QSA_VERIFY_GATHER` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB` | environment | qwen4 | environment_word | off_or_per_model | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_RMSNORM_KERNEL` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_RMSNORM_SG` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_ROUTER_GEMV` | environment | qwen4 | environment_word | on | `0` (exact) | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_ROUTER_WIDE` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_ROW_OWNED_ROUTER` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_SAMPLER_FUSED` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_SHARED_GATE_UP_WIDE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_SHARED_SWIGLU` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_SMALL_LIMIT_THINKING_OFF` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_SPARSE_ROWS_BATCH` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_SPARSE_ROWS_SELECT_BATCH` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_STREAM_TOOL_CALLS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_TOOL_ARGUMENT_CHECKS` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_TOPK_FIRST_DRAW` | environment | qwen4 | environment_word | off_or_per_model | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_VERIFY_CAUSAL_SDPA` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_WEIGHTED_UNSORT` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `DARKBLOOM_QWEN4_WIDE_PREFILL` | environment | qwen4 | environment_word | on | `0` / `false` / `no` / `off` | yes | qwen4_kill_switch |
| `DARKBLOOM_QWEN_GDN_FROZEN_TREE_WALK` | environment | shared | environment_word | off_or_per_model | `1` / `true` / `yes` / `on` | no | qwen4_kill_switch |
| `DARKBLOOM_RESPONSES_TEXT_FORMAT` | environment | shared | environment_word | on | `0` / `false` / `no` / `off` | no | qwen4_kill_switch |
| `backend.mtp_mode` | provider_config | mtp | automatic_tri_state | auto | `off` | no | beta_config_toggle |
| `gemma_optimizations.prefill_layer18` | provider_config | gemma4 | boolean | on | `false` | no | beta_config_toggle |
| `gemma_optimizations.weighted_r1` | provider_config | gemma4 | boolean | on | `false` | no | beta_config_toggle |
| `provider.oom_containment` | provider_config | provider | boolean | on | `false` | no | beta_config_toggle |
| `provider.pressure_signals` | provider_config | provider | boolean | off | `false` | no | beta_config_toggle |
