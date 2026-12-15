### GPU kernels clear threadgroup scratch before they exit

- The MLX Metal kernels that the provider and the cluster helpers run now zero
  each threadgroup array before the threadgroup exits: quantized and
  floating-point quantized matmuls, steel GEMM, steel and vector attention,
  normalization, softmax, reductions, scans, sorts, FFT, convolutions and the
  gated delta update. The paged attention kernels do the same for their staged
  queries, merge records and quantized KV rows, through a shared helper. The
  NAX kernels that M5-class GPUs run are unchanged, and so are the
  model-specific mlx-swift-lm kernels outside paged attention.
- Kernels that let some threads return early now guard the work instead, so
  every thread reaches the clear. Outputs are bit-identical to the previous
  build on fixed inputs.
