### Long Qwen4 prompts one after another on M5 Ultra

- Turns `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL` on in the M5 Ultra profile for
  Qwen4-35B-A3B, served alone or beside other models. Served alone, requests
  that are already writing get one step of their own per 2,048-token prompt
  chunk; beside other models, one per 4,096 prompt tokens. Served alone, the
  order 0.11.0 used, up to three long prompts side by side, needs both
  `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL=0` and
  `DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS=2`.
