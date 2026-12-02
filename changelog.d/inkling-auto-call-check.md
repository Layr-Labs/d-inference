### Inkling 2 Mini checks automatic tool calls before its response starts

- An Inkling 2 Mini `tool_choice` `auto` call is now checked like a `strict` one until the response starts: a call to a function the request did not declare, or with arguments its declared schema refuses, is refused as model noncompliance (422 `tool_noncompliance`) while nothing has left, so Darkbloom can retry the request on another Mac instead of returning the call. Once the response has started, calls leave as generated, as before. With the withheld-thought delta held until the first call or answer (`DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD`, on by default), a thought does not start the response.
- `DARKBLOOM_INKLING_AUTO_CALL_CHECK=0` (or `false`, `no`, `off`) returns every `auto` call as generated, as in 0.10.19.
