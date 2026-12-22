### The first Qwen4 load after an update compiles its kernels in parallel

- On an M5 Ultra, a Qwen4-35B-A3B load now compiles its GPU kernels on several
  cores while the model's files are read. Before, each kernel compiled when the
  load first used it, one after another, which took most of the first load
  after an update. The kernels and the checks they pass are the same.
- `DARKBLOOM_KERNEL_WARMUP=0` compiles them one by one again. Installed services
  accept `0` and `1`.
