### Prompts saved on the SSD are back sooner on M5 Ultra

- When a request continues a prompt that is saved on the SSD, unpacking it now
  takes less time on an M5 Ultra. With Qwen4-35B-A3B the first word comes after
  99 instead of 129 ms with 4,096 saved tokens, 137 instead of 196 ms with
  12,288, 309 instead of 471 ms with 45,056 and 872 instead of 1,363 ms with
  155,648, one request at a time. Gemma 4 26B gains with very long prompts: 925
  instead of 1,028 ms with 162,816. Answers and the files are the same.
- `DARKBLOOM_PREFIX_CACHE_SSD_FAST_PLANES=0` turns it off, also in the installed
  service, and so does `DARKBLOOM_FASTER_0113=0`; `1` turns it on for other chips.
