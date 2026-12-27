### Qwen4 writes one image answer faster on an M5 Ultra

- Qwen4-35B-A3B no longer reads weights ahead in the short steps a lone request mostly takes, because that cost more than it saved. In tests with an early build of this release, one image job alone wrote about 1.5% faster, two and three at once as fast as before, with the same answers. `DARKBLOOM_QWEN4_WEIGHT_WARM_FOUR_ONLY=0` turns it off.
