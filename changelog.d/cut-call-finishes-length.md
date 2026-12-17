### A call cut by the token limit finishes `length`

- When the token limit cut a call frame before any of it left (a streamed frame whose name was not yet fixed, a withheld frame, a native frame left unparsed), the frame was dropped or shown as text and the response finished `tool_calls` whenever an earlier call was whole, so a client could not tell a call was lost. Any cut inside an unfinished frame now finishes `length`, and a withheld frame's markup is no longer shown as text. Calls cut after their fragments left stay open with them, as before; `parallel_tool_calls: false` still keeps only the first call.
- `DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS=0` restores the earlier finish and text; the LaunchAgent forwards it.
