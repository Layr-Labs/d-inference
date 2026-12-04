### Inkling 2 Mini drafts each request over its own context

- On by default on M5 Ultra Macs: when several Inkling 2 Mini requests draft in the same step, each request's draft block now runs over its own context instead of every context padded to the longest one. On an M5 Ultra, four requests with 32K-token prompts each decode about 16% faster; a lone request and short prompts are unchanged. Every draft is still verified by the full model, as before. `DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS=0` restores the padded block.
