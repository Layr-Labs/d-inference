### Faster Qwen4 steps when a short request answers beside long ones (opt-in)

- `DARKBLOOM_QWEN4_MIXED_LONG_ROWS=1` keeps the joint attention of requests over 2,048 tokens while a shorter one answers beside them. Answers stay the same.
- Off unless set.
