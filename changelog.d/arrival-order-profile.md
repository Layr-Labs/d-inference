### Long Qwen4 prompts one after another on M5 Ultra

- Turns `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL` on in the M5 Ultra profile for
  Qwen4-35B-A3B, served alone or beside other models. Served alone, requests
  that are already writing keep the two steps of their own that 0.11.0 gives
  them per 2,048-token prompt chunk; beside other models they get one per 4,096
  prompt tokens. `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL=0` brings back the order
  0.11.0 used, up to three long prompts side by side.
