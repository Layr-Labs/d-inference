### Inkling 2 Mini ends a response at a repeated identical tool call

- An Inkling 2 Mini call identical to the call just before it in the same response (the same function and the same
  arguments) now ends the response instead of being returned: the response finishes normally with the calls before it
  (`tool_calls`), and generation stops there, so a model that would repeat a call does not run on to its token limit.
  Calls that differ, or that are separated by a different call, are kept. Usage counts every token generated; a tool
  that is random or not idempotent by design loses such a second call. The provider logs one fixed notice line per
  stop, naming nothing of the call.
- This is on by default. `DARKBLOOM_INKLING_REPEAT_CALL_GUARD=0` (or `off`, `false`, `no`) turns it off; the LaunchAgent
  forwards it. Other models are unchanged.
