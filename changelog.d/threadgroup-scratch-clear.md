### GPU kernels clear threadgroup scratch before they exit

- The MLX Metal kernels that the provider and the cluster helpers run now zero
  each threadgroup array before the threadgroup exits: quantized and
  floating-point quantized matmuls, steel GEMM, steel and vector attention,
  normalization, softmax, reductions, scans, sorts, FFT, convolutions and the
  gated delta update.
- The mlx-swift-lm custom kernels zero theirs after the last use, through
  shared helpers: paged attention, the continuous-batching sampling kernels,
  MoE routing, fused norms, and the model kernels for Gemma 4, Qwen 3.5,
  Qwen4Exp, GLM-5.3, Nemotron Super, ModelOpt, MiMo, DeepseekV4, Inkling 2,
  DiffusionGemma, TurboQuant and ParoQuant, their NAX variants included.
- Unchanged: MLX's NAX kernels, which only M5-class GPUs run, and the
  mlx-swift-lm kernels whose threadgroup arrays hold only weights or seeded
  calibration rows.
- Kernels that let some threads return early now guard the work instead, so
  every thread reaches the clear. Outputs are unchanged on fixed inputs.
