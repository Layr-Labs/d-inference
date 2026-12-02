### Gemma 4 checks its tool calls before answering

- A Gemma 4 tool call (`tool_choice` `auto`) whose arguments break the tool's declared schema (a missing required
  argument, an undeclared one, or a value of the wrong type) was returned as a call, and OpenRouter counted it as a
  tool-call error. Such a call is now refused before anything of the response is sent, so Darkbloom retries the
  request on another Mac. To make that possible, Gemma 4's `auto` calls arrive whole when generation ends instead
  of streaming while they are written. Once a response has started, calls are returned as before.
  `DARKBLOOM_GEMMA_AUTO_CALL_CHECK=0` restores the previous behaviour.
