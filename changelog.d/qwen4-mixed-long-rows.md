### Qwen4 writes faster on M5 Ultra when a short request answers beside long ones

- Requests over 2,048 tokens keep their joint attention while a shorter one answers beside them. One short request used to send every request of the step through an attention of its own. In our test such steps took 4 to 5% less time, with the same answers. `DARKBLOOM_QWEN4_MIXED_LONG_ROWS=0` turns it off.
