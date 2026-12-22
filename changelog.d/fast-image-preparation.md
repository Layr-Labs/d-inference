### Image requests to Qwen4 start sooner on an M5 Ultra

- Qwen4 now prepares images beside running text instead of waiting for its turn
  behind every step of it, as Qwen 3.5, 3.6 and 3.8 do. Answers are the same.
- It is on by default on an M5 Ultra only.
  `DARKBLOOM_FAST_IMAGE_PREPARATION=1` turns it on for another Mac and `0` turns
  it off. Installed services accept both values.
