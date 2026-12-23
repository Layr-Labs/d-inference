### Qwen4 writes faster on an M5 Ultra

- Qwen4-35B-A3B's sparse attention finds its blocks and their values in less work. In our test one, two and three requests at once each wrote 4 to 6% faster, with the same answers. `DARKBLOOM_QWEN4_ATTENTION_PLACES=0`, `DARKBLOOM_QWEN4_CACHE_ATTENTION_ALONE=0` and `DARKBLOOM_QWEN4_SELECT_TILES=0` turn the parts off.
