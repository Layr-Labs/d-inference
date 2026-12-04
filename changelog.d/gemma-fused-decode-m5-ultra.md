### Faster Gemma 4 decoding on M5 Ultra Macs

- On by default on M5 Ultra Macs: Gemma 4 26B QAT decodes with the checked M5 decode kernels (`DARKBLOOM_GEMMA4_FUSED_NORMS`) and early layer submission (`DARKBLOOM_GEMMA_LAYER_SUBMIT`). On an M5 Ultra, decoding is about 27% faster with one request and 13% faster with two, with output unchanged. Other chips are unchanged. `DARKBLOOM_GEMMA4_FUSED_NORMS=0` and `DARKBLOOM_GEMMA_LAYER_SUBMIT=0` turn each off.
