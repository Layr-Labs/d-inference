### Arrival-order prompts on M5 Ultra

- Turns `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL` on in the M5 Ultra profile for
  Qwen4-35B-A3B, served alone or beside other models, with one decode turn per
  2,048-token prompt chunk. The order 0.11.0 used, up to three long prompts side
  by side, needs both `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL=0` and
  `DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS=2`.
