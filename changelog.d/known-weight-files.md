### Check a known big weight file on several cores (off)

- With `DARKBLOOM_KNOWN_WEIGHT_FILES=1` a load checks a weight file this build
  knows by the sum over its 1 MiB parts, on several cores, instead of by one
  checksum over the whole file on one core. Any other file, and one whose parts
  do not fit, is read in full as before. Off by default. The
  one file listed is Inkling 2 Mini's.
