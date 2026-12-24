### Gemma 4: the same drafts for the same request (opt-in)

`DARKBLOOM_GEMMA4_MTP_ROUND_COSTS=1.60,1.83` (unset by default) replaces the measured cost of
a draft round by constants for a request that decodes alone. Where Gemma drafts then
no longer depends on the clock, so the same request gets the same text. Requests that
decode together are unchanged.
