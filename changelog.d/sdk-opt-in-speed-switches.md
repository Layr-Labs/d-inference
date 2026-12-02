### Speed switches: top-k-first sampling and short prompts beside a long prefill on by default, Inkling 2 row blocks opt-in

- **On by default:** `DARKBLOOM_CBV2_TOPK_FIRST`: a sampled request whose `top_k` is at most 1,024 sorts only its
  `top_k` candidates at each sampled position instead of the whole vocabulary. Tokens are the full sort's, except
  where a token sits exactly on the `top_p` or `min_p` edge or ties the k-th logit. Measured on M5 Ultra: Gemma 4
  sampled decode +1.7 % with identical output, Inkling 2 Mini +1-2 %. `DARKBLOOM_CBV2_TOPK_FIRST=0` turns it off.
- **On by default:** `DARKBLOOM_CBV2_FINISHING_PROMPT_LANE`: a text prompt that finishes in one step is admitted
  while a long prompt is mid-prefill, so a short request's first token no longer waits for every chunk of the long
  prompt. On Gemma 4 (M5 Ultra) a short prompt sent 2 s into a ~35K-token prefill got its first token at 0.80 s
  instead of 4.26 s; the long prompt's came 1.6 % later. Media requests and engines on a fixed prefill chunk grid
  are unchanged. `DARKBLOOM_CBV2_FINISHING_PROMPT_LANE=0` turns it off.
  - Output note: when a short prompt shares a step with a long one, both prefill in one forward, so greedy output
    can differ at near-ties from a run where they prefilled apart (2 of 17 greedy outputs in the benchmark). This
    is the same kind of variation arrival timing already causes; sampled output keeps its distribution.
- `DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS=1`: Inkling 2 Mini's drafting rounds of several requests run each
  request's draft block over its own context instead of padding to the longest. Under exact acceptance, tokens
  are unchanged.
- `DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS` stays off unless set to `1`: its benchmark showed no gain above noise. The
  SDK reads each key once per process, and the launchd job forwards it.
