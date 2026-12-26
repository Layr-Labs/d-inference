### Inkling 2 adds up its layers in a safer way on chips before the M5

- One step in each of Inkling 2 Mini's layers relied on an order of memory accesses that Metal's rules do not promise. Every chip but an M5 now takes a way through that step that does not need it. We have not seen a wrong answer from the earlier way.
- On the same chips its small drafter now loads its matrices from the cache itself instead of copying them into the GPU's shared memory first. Its drafts are only suggestions, and the model checks every one.
- `DARKBLOOM_INKLING2_DSPARK_SDPA_DIRECT=0` brings the drafter's earlier way back, and `DARKBLOOM_INKLING2_MIXDOWN_OUTS=0` brings the earlier way back. An operator's value also reaches an installed service.
