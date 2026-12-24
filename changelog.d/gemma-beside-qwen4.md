### Qwen4 leaves Gemma 4 room on the same Mac

- While Gemma 4 has requests on the same Mac, Qwen4 leaves it room: JSON answers are checked after the step instead of inside it (`DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY=0` turns this off), and a Qwen4 prompt starts no new piece while a Gemma prompt waits for its first word, for at most 0.4 seconds (`DARKBLOOM_QWEN4_PROMPT_ROOM_MS=0`).
