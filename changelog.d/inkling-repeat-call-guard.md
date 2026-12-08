### Inkling 2 Mini can drop a repeated identical tool call

- With `DARKBLOOM_INKLING_REPEAT_CALL_GUARD=1` (off by default), an Inkling 2 Mini call identical to the call just before it in
  the same response (the same function and the same arguments) is dropped instead of returned, so a client never runs the
  same call twice from one message. Calls that differ, or that are separated by a different call, are kept. Generation and
  usage are unchanged; a tool that is random or not idempotent by design loses such a second call. The provider logs one
  fixed notice line per dropped call, naming nothing of the call.
