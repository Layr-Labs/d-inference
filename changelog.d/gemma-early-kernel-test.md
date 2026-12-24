### Gemma 4 26B's kernel test runs while its weights load

- Before Gemma 4 26B serves on paged memory, a child process tests its GPU
  kernels. That test now starts while the weights load, as Qwen4-35B-A3B's
  already did, so the load no longer waits for all of it at the end. It is the
  same test, a failed one is run again, and its result decides as before.
- `DARKBLOOM_EARLY_ENGINE_PREPARATION=0` runs it at the end again.
