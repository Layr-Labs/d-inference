### Inkling 2 Mini can end a long run of calls to one tool

- With `DARKBLOOM_INKLING_SAME_TOOL_GROUNDING=1` (off by default), from the 4th Inkling 2 Mini call in a row to one
  tool, the first call none of whose text arguments appears in the conversation (earlier tool results included) ends
  the response; calls whose arguments are only numbers or booleans are never stopped.
- With `DARKBLOOM_INKLING_SAME_TOOL_CAP=1` (off by default), the 11th call in a row to one tool ends the response.
- Either way the response finishes normally with the calls before it (`tool_calls`) and generation stops there, as
  with `DARKBLOOM_INKLING_REPEAT_CALL_GUARD`. The provider logs one fixed notice line per stop with its reason
  (`ungrounded` or `cap`), naming nothing of the call.
