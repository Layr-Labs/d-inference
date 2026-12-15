### Re-enable concurrent Qwen4-35B-A3B speculative decoding on M5 Max and M5 Ultra

- Pin `libs/mlx-swift-lm` to the concurrent Qwen4-35B-A3B MTP fix (`mlx-swift-lm` #596): batched cohort prefold (`prefoldVerifyWindows`), step-0 prefold consumption and prefix-tiered multirow draft logits in `draftRowsStep`, 16-row exact-divisor `Qwen4ExpTileQMV`, load-time MTP/multirow kernel pre-warming (`DARKBLOOM_QWEN4_PREPARE_MTP_KERNELS`), and `moeDefaultCohortMaximumRows = 5` (concurrent MTP through four decode rows).
- Remove `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=2` from `SDKFeatureDefaults.chipScopedOnByDefault` for M5 Max and M5 Ultra while retaining rollback inheritance cleanup for children spawned by 0.10.26 parents.
- Forward `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=2` (0.10.26 solo-only rollback alongside `4` and `5`) and `DARKBLOOM_QWEN4_PREPARE_MTP_KERNELS=0` in `Qwen4KillSwitches` for installed services.
- Forward `DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS=0` in installed services for SDKs that interleave decode with A3B prefill on the 2,048-token grid. The default 4,096-token grid already runs whole chunks.
