### Gemma 4 coupled MTP drafting (off by default)

- `DARKBLOOM_GEMMA4_MTP_COUPLED=1` turns on coupled drafting for Gemma 4, as `DARKBLOOM_INKLING_MTP_COUPLED`
  does for Inkling 2 Mini. A request that samples (temperature above 0) proposes its drafts with the same random
  draw the model's own check uses, so more drafts can be kept. Output is the same with it on or off; only speed can
  change. Greedy requests, requests under a grammar and typical acceptance are unaffected. It is off unless set.
