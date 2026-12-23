### Qwen4 checks its drafts in one call between 1,024 and 2,048 tokens on M5 Ultra

- A request in that range used to attend one drafted token at a time. The answers stay the same. `DARKBLOOM_QWEN4_DENSE_WINDOW_1K=0` turns it off.
