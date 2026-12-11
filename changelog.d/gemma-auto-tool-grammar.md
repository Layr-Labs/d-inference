### An opt-in sampler grammar for Gemma 4 `auto` tool calls

`DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR=1` (off by default) holds a Gemma 4 `auto`
tool call to its declarations in the sampler once the call opens: it can only
name a declared function and write arguments its schema takes. The thought and
the answer stay free, and with the switch on they still draft. A request whose
tools declare a `format`, a `pattern`, numeric or length bounds, or anything
else outside the compiled subset is served as before. It is a measurement arm;
its decode cost on tool requests is not yet known.
