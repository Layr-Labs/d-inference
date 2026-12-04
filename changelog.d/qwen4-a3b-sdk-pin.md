### SDK pin for Qwen4-35B-A3B

- `libs/mlx-swift-lm` moves from `qwen4-a3b/support` to `qwen4-a3b/qual`: the A3B kernels (expert-indexed QMV at 256 experts, hyper-connection projection, GQA 8 sparse attention, prefill tiles), decode fusions, the n-gram table's memory/SSD residency with the GPU gather, the native `Qwen4ChatEncoder`, the reserved-token mask in the `qwen4_moe` heads (`DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK=0` turns it off) and `Qwen4ExpProcessor`'s video caps. Flash-Next keeps its kernels and outputs.
