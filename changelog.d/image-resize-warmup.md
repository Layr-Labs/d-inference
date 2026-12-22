### The first image after an update is read like every later one

- macOS compiles its image resizing on first use and until then resizes slightly
  differently, so the first answer about an image could differ from the next
  one. Loading a model that takes images now makes macOS do this beforehand.
- `DARKBLOOM_IMAGE_RESIZE_WARMUP=0` turns it off. Installed services accept `0`
  and `1`.
