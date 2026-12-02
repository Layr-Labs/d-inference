### Gemma 4: a switch for the operations per decode command buffer

- `DARKBLOOM_GEMMA4_CB_OPS` sets how many operations Gemma 4's decode steps and short drafting rounds put in one GPU
  command buffer: a whole number, `0` for MLX's defaults. The default stays 100. Output does not depend on it; only
  speed can change. The SDK reads it once per process, and the launchd job forwards it.
