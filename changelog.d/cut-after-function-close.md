### Tool calls cut at the token limit

- A call the token limit cut after its `</function>` (or after its JSON call object), before `</tool_call>`, is complete. It is now returned, and the response finishes `tool_calls`, on Qwen 3.5–3.8, Qwen4, Nemotron and the JSON dialect. Before, a call that only the end-of-generation flush completed was left open, and the response finished `length`. A call cut inside its arguments still finishes `length`. `DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS=0` restores the earlier reading.
