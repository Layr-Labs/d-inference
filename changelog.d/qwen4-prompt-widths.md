### Slightly faster Qwen4-35B-A3B prompts on M5 Ultra

- Three combined prompt kernels that served only blocks of about 512 tokens, or none, now serve most blocks of up to 2,048. On an M5 Ultra a lone prompt of 480 to 2,400 tokens reaches its first word about 3% sooner (2 to 8 ms). Prompts under 449 tokens are unchanged, and so are the answers: each kernel returns the same bits as the separate launches it replaces and is compared with them at load.
- On for an M5 Ultra only. `DARKBLOOM_QWEN4_HC_PREFILL_DOWN_WIDE=0`, `DARKBLOOM_QWEN4_SHARED_GATE_UP_WIDE=0` and `DARKBLOOM_QWEN4_GDN_WIDE_GATED_NORM=0` each restore the separate launches of one kernel.
