### Image requests start sooner

- Qwen4 now prepares images beside running text instead of waiting for its turn
  behind every step of it, as Qwen 3.5, 3.6 and 3.8 already do.
- Images arrive as base64 text, which every model now decodes much faster.
  Answers stay the same.
- `DARKBLOOM_FAST_IMAGE_PREPARATION=0` restores the earlier steps. Installed
  services accept `0` and `1`.
