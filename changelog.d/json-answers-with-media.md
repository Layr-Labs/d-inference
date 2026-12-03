### JSON answers to requests with images or video follow the requested format

- A request with a JSON `response_format` (`json_object` or `json_schema`) that also carries images or video was
  served without the JSON grammar on every model, so its answer could be prose, a fenced block or JSON that breaks
  its schema. It now takes the same grammar as a text request: on Gemma 4 and on the Qwen 3.5 / 3.6 / 3.8 models
  (and the other Qwen-family JSON-answer models), the answer is one JSON value of the requested format, with the
  same end checks. GLM-5.3-Flash keeps its own media handling.
- `DARKBLOOM_JSON_ANSWERS_MEDIA=0` (or `off`, `false`, `no`) serves such answers as before. The launchd job forwards it.
