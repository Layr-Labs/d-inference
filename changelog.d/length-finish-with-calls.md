### An Inkling 2 Mini tool-call response cut at the token limit finishes `length`

- An Inkling 2 Mini request with declared tools and `tool_choice` `auto` whose response the engine ended at the token
  limit after one or more complete tool calls now finishes `length` instead of `tool_calls`: on Chat streams, collected
  Chat and the Responses API (status `incomplete`, reason `max_output_tokens`). A client told `tool_calls` could take a
  list the limit cut short for the model's whole turn. The calls are returned and checked as before.
- This applies whether or not the `auto` tool grammar is on (it is off by default). Every other request keeps 0.10.22's
  finish. `DARKBLOOM_LENGTH_FINISH_WITH_CALLS=1` applies the rule to every request, and `0` to none.
