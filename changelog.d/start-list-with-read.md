- With `DARKBLOOM_START_LIST_WITH_READ=1` and `DARKBLOOM_START_READ_ONCE=1` (both off by default) a
  start that serves Darkbloom prepares its first model's GPU programs while it still
  checks the model files, which shortens the first start after an update.
