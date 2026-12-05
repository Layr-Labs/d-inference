### Nemotron Super's stop strings skip its reasoning and tool calls

- A client `stop` string no longer ends a Nemotron Super request inside its reasoning, or inside a tool call it is writing. Before, a stop inside the call cut it, and the request failed as a malformed tool call. Super now matches stops as every other model does: in the answer only, never in the reasoning or in a tool-call frame.
- `DARKBLOOM_SUPER_STOP_SCOPE=0` restores matching over the whole output; the LaunchAgent forwards it.
