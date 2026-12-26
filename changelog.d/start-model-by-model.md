- With `DARKBLOOM_START_MODEL_BY_MODEL=1`, `DARKBLOOM_START_LIST_WITH_READ=1` and
  `DARKBLOOM_START_READ_ONCE=1` (all off by default) a start with several models loads
  the first one as soon as it is checked and checks the others meanwhile. The local API
  opens once all are checked, a few seconds later than before.
