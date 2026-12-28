- With `DARKBLOOM_FAST_TOKENIZER_JSON=1` (off by default) a connected provider reads a
  model's checked `tokenizer.json` with the yyjson library, which it already contains,
  instead of Foundation's reader. A file that isn't ordinary goes to the ordinary reader
  whole. The tokenizer is the same.
