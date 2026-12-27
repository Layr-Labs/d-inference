### Prompts saved on the SSD are back sooner on M5 Ultra

- When a request continues a prompt that is saved on the SSD, unpacking it now
  takes less time on an M5 Ultra. In tests with an early build of this release,
  on one Mac with an M5 Ultra that served only its owner, one request at a time,
  Qwen4-35B-A3B's first word came after 99 instead of 129 ms with 4,096 saved
  tokens, 137 instead of 196 ms with 12,288, 309 instead of 471 ms with 45,056
  and 872 instead of 1,363 ms with 155,648.
- It gains less where part of the prompt is new, and with Gemma 4 26B. With 8,192
  of 11,926 tokens saved, Qwen4's first word came about 11% sooner (394 instead of
  441 ms). Gemma gained nothing up to 4,096 saved tokens, at most about 4% up to
  45,056 and about 10% with 162,816 (925 instead of 1,028 ms). Answers and the
  files are the same.
- `DARKBLOOM_PREFIX_CACHE_SSD_FAST_PLANES=0` turns it off, also in the installed
  service, and so does `DARKBLOOM_FASTER_0113=0`; `1` turns it on for other chips.
