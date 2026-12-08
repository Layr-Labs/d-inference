### Native Qwen4 kill switches of the SDK's current page

- 89 more native Qwen4 kill switches join `Qwen4KillSwitches`, so an installed service can roll each back by environment. They are the behaviour switches on the SDK's kill-switch page (integration `2ea7c1f7`) the list lacked, forwarded only at their restoring value.
  - Among them: `DARKBLOOM_QWEN4_SAMPLER_FUSED`, `DARKBLOOM_QWEN4_TOPK_FIRST_DRAW`, `DARKBLOOM_QWEN4_GDN_VEC_STATE`, `DARKBLOOM_QWEN4_GATHER_CAPACITY`, `DARKBLOOM_QWEN4_ASYNC_INDEXER_RELEASE`, `DARKBLOOM_QWEN4_DENSE_ROWS_READ`, `DARKBLOOM_QWEN4_PREFILL_LAYER_SUBMIT` and the idle wake (`DARKBLOOM_QWEN4_IDLE_WAKE`, `_LONG_BACKOFF`, `_COALESCE`).
  - Also the Flash-Next stack's earlier kernel switches, which run the A3B path too.
  - `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS` (exactly `5`, the earlier cohort cap) and the admission-pricing switches change capacity, so they drop reviewed serving profiles.
  - Four opt-ins (`DARKBLOOM_QWEN4_HC_RPT8`, `DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE`, `DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH`, `DARKBLOOM_QWEN4_CPU_PRERAMP`) are forwarded at their off value only.
- Diagnostics, profilers, lab arms and tuning numbers are still never forwarded.
