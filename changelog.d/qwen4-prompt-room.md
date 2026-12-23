### Room for Gemma's prompts beside Qwen4 (opt-in)

- `DARKBLOOM_QWEN4_PROMPT_ROOM_MS=200`: Qwen4-35B-A3B starts no new prompt
  piece while a Gemma 4 26B prompt on the same Mac waits for its first word, at
  most 200 ms for each Gemma prompt and 400 ms for a Qwen4 prompt in all. Its
  answers go on. Off unless set.
