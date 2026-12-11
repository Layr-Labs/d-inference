### An opt-in mask cache and chained decode for forced and no-tool call grammars

`DARKBLOOM_TOOL_CONSTRAINT_MASKS=1` (off by default) lets a Gemma 4 request with
`tool_choice` `required`, a named function, or `none` with tools declared, and a
Qwen4 forced call on its native framing, reuse the sampler's mask for a grammar
state it has already masked instead of rebuilding it from the whole vocabulary
every step. The batch it decodes in also keeps its pipelined (chained) decode.
The tokens each step may take are unchanged. With the switch on, a forced call
may do bounded extra preparation near the end of its token budget: at most one
per state visited, all inside that one request and freed with it. Output is
unchanged. A request whose stop sequences wrap the grammar is served as before
(a known gap). It is a measurement arm.
