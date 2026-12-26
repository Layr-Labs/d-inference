- With `DARKBLOOM_START_READ_ONCE=1` (off by default) a start that serves Darkbloom reads a model
  you chose in full once instead of twice before it is ready. Every part of the
  weights is still checked before it is used.
