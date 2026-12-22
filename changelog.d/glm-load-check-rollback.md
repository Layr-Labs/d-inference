### GLM-5.3-Flash load check rollback

- Installed services accept `DARKBLOOM_GLM5NEXT_PARALLEL_LOAD_CHECKS` at exactly `0`
  or `1`. `0` checks GLM-5.3-Flash weights in 1 MiB chunks on one core while
  loading, instead of 128 KiB chunks on several; every byte is checked either
  way. It takes effect with an `mlx-swift-lm` that reads it.
