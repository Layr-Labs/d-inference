### Two ways to start with several models sooner (off by default)

- With `DARKBLOOM_STARTUP_EARLY_READ=1`, a start that loads several models reads
  and verifies the next model's files while the model before it checks itself.
  With `DARKBLOOM_STARTUP_MANY_READERS=1` it puts weights in place with 16
  readers instead of 4. Both act only before anybody is served, and every byte
  is still checked where it stays.
