### A Gemma tool call no longer stalls the Mac's other Gemma requests

- Working out which tokens a Gemma 4 tool call may use next now takes one pass
  over the vocabulary, for forced and automatic calls. In a forced call, the first
  `<` in a text could take 30 seconds or longer in one step, during which every
  other Gemma request on that Mac waited, and some could be ended. It now takes about half a
  second. The allowed tokens are unchanged. Set
  `DARKBLOOM_GEMMA_FORCED_CALL_SCAN` to `0` for the previous calculation.
