### The first tool call with an open number range starts at once

- With Qwen4, the first request on a Mac whose tools declare a whole number with
  only a `minimum` or only a `maximum` (an `offset` from 0, for example) waited 6
  to 14 seconds before the model began, and other requests with tools waited with
  it. The rule for that number is now built in a few milliseconds and admits the
  same numbers. Set `DARKBLOOM_TOOL_INTEGER_RANGES` to `0` for the previous
  construction.
