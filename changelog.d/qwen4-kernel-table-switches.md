### Qwen4 kernel choice and load check rollbacks

- Installed services accept `DARKBLOOM_QWEN4_KERNEL_CHOICE_TABLE` at exactly `0` or
  `1`. `0` times the Qwen4 kernels at each load on an M5 Ultra, as in 0.11.0,
  instead of using the built-in table.
- Installed services accept `DARKBLOOM_QWEN4_CHECK_BATCH` from `1` to `64`. `1` waits
  for the GPU after each load-time probe, as in 0.11.0. Both take effect with an
  `mlx-swift-lm` that reads them.
