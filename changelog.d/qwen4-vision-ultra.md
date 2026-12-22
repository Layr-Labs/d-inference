### Qwen4-35B-A3B prepares images faster on an M5 Ultra

- Its vision model now builds its position tables once per image and skips a
  padding step. Six images take about 15% less time there; the results are
  identical.
- `DARKBLOOM_QWEN35_VISION_FAST_PATH=0` and `DARKBLOOM_QWEN3VL_FUSED_SDPA_72=0`
  each restore the earlier path.
