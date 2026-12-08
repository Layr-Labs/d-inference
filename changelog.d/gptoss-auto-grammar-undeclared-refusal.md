### GPT-OSS calls to undeclared functions are refused, not redirected

- With `tool_choice: "auto"`, a GPT-OSS call to a function the request did not declare (for example the model's
  built-in `browser` or `python` tools) is no longer turned into a call to one of the declared functions. The
  tool-call grammar (`DARKBLOOM_HARMONY_AUTO_TOOL_GRAMMAR`, on by default) has done that since 0.10.16.
- The grammar now hands the rest of the answer back to free sampling at the first byte that matches no declared
  name. The call keeps the name the model wrote, and the request fails with `undeclared_name` (HTTP 422). This
  applies to streamed and non-streamed requests, with or without `strict`. Two-Mac pairs already answered this way.
- Calls to declared functions still follow their schemas. `required` and named tool choices are unchanged.
  `DARKBLOOM_HARMONY_AUTO_TOOL_GRAMMAR=off` still removes the whole grammar and returns every call as generated.
- Expect more GPT-OSS `undeclared_name` errors than before: each one was a silently redirected call. The request
  fails as a whole; a streamed response ends with the error after any reasoning it already sent. The change is
  covered by unit and serving tests and was not measured on hardware.
