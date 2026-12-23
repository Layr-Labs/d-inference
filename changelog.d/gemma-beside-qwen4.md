### Gemma 4 writes faster on M5 Ultra, also beside Qwen4

- Gemma 4's decode layers run in fewer launches: 3% faster with one answer at a time, 8% with two or three. Answers stay the same. `DARKBLOOM_GEMMA4_JOINED_READS=0`, `DARKBLOOM_GEMMA4_EXPERT_FRONT=0` and `DARKBLOOM_GEMMA4_EXPERT_DOWN=0` turn the parts off.
- A Gemma 4 request that writes alone and drafts has its drafted words checked in one launch, about 15% faster in our test, with the same text. `DARKBLOOM_GEMMA4_MTP_COLUMNS_AS_ROWS=0` turns it off.
- While Gemma 4 has requests on the same Mac, Qwen4 leaves it room: JSON answers are checked after the step instead of inside it (`DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY=0` turns this off), and a Qwen4 prompt starts no new piece while a Gemma prompt waits for its first word, for at most 0.4 seconds (`DARKBLOOM_QWEN4_PROMPT_ROOM_MS=0`). Beside two image jobs Gemma then finished about 5% sooner than on 0.11.2.
