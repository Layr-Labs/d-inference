### The next model is read while the one before it finishes loading, on M5 Ultra

- A start that loads several models now reads and verifies the next model's
  files while the model before it checks itself, and puts weights in place with
  16 readers instead of 4. Both act only before anybody is served, and every
  byte is still checked where it stays.
- `DARKBLOOM_STARTUP_EARLY_READ=0` and `DARKBLOOM_STARTUP_MANY_READERS=0` turn
  them off one by one, `DARKBLOOM_FASTER_0113=0` both. Other chips keep them
  off; `1` turns them on there.
