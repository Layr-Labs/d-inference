### Gemma 4 gives the same request the same text on M5 Ultra

- Where Gemma drafts ahead no longer depends on the clock when a request writes alone: the same request gets the same text, whatever ran before it. Requests that write together are unchanged. `DARKBLOOM_GEMMA4_MTP_ROUND_COSTS=0` turns it off. So does `DARKBLOOM_FASTER_0113=0`: the text of a request that writes alone can then differ from run to run again, as in 0.11.2.
