### Correct pinned SDK prompt-end prefix-cache note

- The configuration and SSD references now record that the pinned `mlx-swift-lm` `d5799bdc` refuses prompt-end sub-block capture for `chunkGrid` models (`DARKBLOOM_PREFIX_RECURRENT_PROMPT_END`), replacing the stale `6792d23b` caveat. The switch remains default off and its rollback is unset or `0`.
