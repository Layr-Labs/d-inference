### Gemma 4 tool requests hold their thought until the call is checked

A Gemma 4 `auto` request that declares tools now holds its thought until the
first byte past it by default, on the coordinator path, so a call that follows
the thought is checked before anything leaves. A call that breaks its schema is
served once more on the same Mac, held to its schema by Gemma's tool grammar,
or tried on another Mac. Before, the thought started the response and a call
after it left unchecked, where OpenRouter counted a schema miss against the
endpoint. The cost: the response's first byte moves to the end of the thought,
at most 5 seconds after the stream starts and never later than 4 seconds before
the request's first-content deadline. `DARKBLOOM_GEMMA_TOOL_REASONING_HOLD=0`
turns it off; the LaunchAgent forwards it.
