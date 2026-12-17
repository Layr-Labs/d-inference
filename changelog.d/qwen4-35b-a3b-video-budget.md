### Qwen4-35B-A3B video budget

- `qwen4-35b-a3b` clips take the Qwen 3.5-family video caps (32 frames a clip, 4,096 visual tokens a request) instead of the checkpoint's own sampling (up to 768 frames and 12,288 visual tokens a clip). The SDK's `Qwen4ExpProcessor` reads them; `DARKBLOOM_QWEN_VIDEO_MAX_FRAMES` / `_MAX_TOKENS` tune them and `DARKBLOOM_QWEN4_VIDEO_BUDGET=0` keeps the checkpoint's sampling. The LaunchAgent forwards the new switch.
