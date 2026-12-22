### Qwen4 on M5 Max always starts with the same kernels

- An M5 Max no longer times Qwen4's kernels against each other while the model
  loads. A built-in table measured over 40 loads decides, as on an M5 Ultra.
  Every kernel still passes its bit check first.
  `DARKBLOOM_QWEN4_KERNEL_CHOICE_TABLE=0` restores the timing.
