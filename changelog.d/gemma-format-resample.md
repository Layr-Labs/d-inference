### One same-Mac fresh draw for a Gemma 4 call refused for its format

With `DARKBLOOM_GEMMA_FORMAT_RESAMPLE=1`, a Gemma 4 `auto` tool call that is
refused before any of the response left, for its `format` or `pattern` checks
alone, is served once more on the same Mac as it was sent: the same prompt,
tools and tool choice, and the caller's sampling settings, so the model draws
again. No grammar holds a format, so the grammar retry cannot serve such a
call. The new call is checked again with its thought held; a second refusal
ends the response with that refusal, as before, and is never retried. Nothing
of the refused attempt leaves or is logged, and the caller is billed for the
resample alone. Greedy and seeded requests, which would draw the same call,
skip it, and it starts only within 4 seconds of the first attempt, so the
exchange ends within 9 seconds, and only while its held thought still has 2
seconds before the first-content deadline would release it. Off by default.
