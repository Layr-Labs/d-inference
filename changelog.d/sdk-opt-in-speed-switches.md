### Opt-in speed switches: top-k-first sampling, short prompts beside a long prefill, Inkling 2 row blocks

- `DARKBLOOM_CBV2_TOPK_FIRST=1`: a sampled request whose `top_k` is at most 1,024 sorts only its `top_k`
  candidates at each sampled position instead of the whole vocabulary. Tokens are the full sort's, except where
  a token sits exactly on the `top_p` or `min_p` edge or ties the k-th logit.
- `DARKBLOOM_CBV2_FINISHING_PROMPT_LANE=1`: a text prompt that finishes in one step is admitted while a long
  prompt is mid-prefill, so a short request's first token no longer waits for every chunk of the long prompt.
  Media requests and engines on a fixed prefill chunk grid are unchanged.
- `DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS=1`: Inkling 2 Mini's drafting rounds of several requests run each
  request's draft block over its own context instead of padding to the longest. Under exact acceptance, tokens
  are unchanged.
- Each is off unless set until a benchmark measures it on; the SDK reads each once per process, and the
  launchd job forwards it.
