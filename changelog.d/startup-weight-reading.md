### Several models are ready sooner after a start, on M5 Ultra

- A start that loads several models now reads and verifies the next model's
  files while the model before it checks itself, and puts weights in place with
  16 readers instead of 4. The first start of a new version with Gemma 4 26B and
  Qwen4-35B-A3B has answered a request to each after 13.9 instead of 17.1
  seconds, Qwen4 alone after 11.3 instead of 12.3. Both act only before anybody
  is served, and every byte is still checked where it stays.
- `DARKBLOOM_STARTUP_EARLY_READ=0` and `DARKBLOOM_STARTUP_MANY_READERS=0` turn
  them off one by one, `DARKBLOOM_FASTER_0113=0` both. Other chips keep them
  off; `1` turns them on there.
