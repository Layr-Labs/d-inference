### Inkling 2 Mini logs why a tool request is served without its grammar

- When Inkling 2 Mini's `auto` tool grammar (off by default; `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR=1`) serves a request
  unconstrained because of the grammar's own gaps, the provider
  logs one fixed notice line naming the reason: a schema outside the compiled subset, tools that do not frame, an
  unrecognized prompt boundary or vocabulary, or an engine without token constraints. The line names nothing of the
  request. A request's own options (media, `logprobs`, a JSON `response_format`) and the Mac's thought budget decline
  without a line.
- Each such declined request logs one line, so on a busy Mac the lines track the request rate. Notice lines stay on disk,
  so declines can be counted afterwards.
