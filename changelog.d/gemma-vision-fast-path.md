### Gemma 4 prepares an image faster on an M5 Ultra

- Its vision model computes its position tables once per image instead of twice
  in every block. An image takes about 18% less time there; the results are
  identical.
- `DARKBLOOM_GEMMA_VISION_FAST_PATH=0` restores the earlier path. Installed
  services accept `0` and `1`.
