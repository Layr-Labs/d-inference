### Inkling 2 Mini answers faster on M3 Ultra

- Its attention weights are packed without loss while the model loads, so each step reads less memory. Every packed weight is compared with the original, and the words stay the same. The 972 MB this takes are counted in the model's memory. Other chips and models are unchanged.
- `DARKBLOOM_INKLING2_LOSSLESS_CODEC=0` turns it off, and so does `DARKBLOOM_FASTER_0113=0`. An operator's value also reaches an installed service.
