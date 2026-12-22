### Image requests start sooner on an M5 Ultra

- Qwen4 now prepares images beside running text instead of waiting for its turn
  behind every step of it, as Qwen 3.5, 3.6 and 3.8 already do.
- Images arrive as base64 text, which every model now decodes much faster.
  Answers stay the same.
- Both are on by default on an M5 Ultra only. `DARKBLOOM_FAST_IMAGE_PREPARATION=1`
  turns them on for another Mac and `0` turns them off. Installed services accept
  both values.
