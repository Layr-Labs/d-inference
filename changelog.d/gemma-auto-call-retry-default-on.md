### Gemma 4 tool calls refused by their check are retried by default, on the same Mac

- A Gemma 4 `tool_choice` `auto` call that breaks the tool's declared schema, and is refused before any of the response left, is now served once more by default, on the same Mac, as a `required` call held to the declared schema by Gemma's tool grammar (`DARKBLOOM_GEMMA_AUTO_CALL_RETRY`, measured on an M5 Ultra). The request ends with a valid call instead of a refusal the coordinator must retry elsewhere.
- `DARKBLOOM_GEMMA_AUTO_CALL_RETRY=0` (or `off`, `false`, `no`) turns it off again.
