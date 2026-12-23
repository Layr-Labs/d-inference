### Room for Gemma beside Qwen4 (opt-in)

Both switches are read for Qwen4-35B-A3B's engine, are off unless set, and
change no answer.

- `DARKBLOOM_QWEN4_PROMPT_ROOM_MS=200`: Qwen4 starts no new prompt piece while
  a Gemma 4 26B prompt on the same Mac waits for its first word, at most 200 ms
  for each Gemma prompt and 400 ms for a Qwen4 prompt in all. Its answers go on.
- `DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY=1`: while Gemma has requests, and half a
  second longer, Qwen4 draws JSON answers after the step instead of under masks
  in it, which leaves Gemma gaps on the GPU.
