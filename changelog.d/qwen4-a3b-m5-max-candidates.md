### Faster Qwen4-35B-A3B on M5 Max

- An M5 Max now applies the M5 Ultra's Qwen4-35B-A3B speed settings that pay on it, whatever else the Mac serves. Whole requests of about 2,400 tokens in and 106 out were 9% faster alone and 6 to 7% faster with two or three at once, and the first word came 7% sooner (against 0.11.0's defaults on one M5 Max, not throttled). Prompts keep their 4,096-token chunks, and answers were the same in every measured case. `DARKBLOOM_QWEN4_M5_MAX_PROFILE=0` turns the settings off, for an installed service too.
