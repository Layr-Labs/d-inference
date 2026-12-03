### Qwen JSON answers no longer fill their budget with blank lines

- A Qwen 3.5, 3.6 or 3.8 answer to a JSON `response_format` request could keep
  writing newlines or spaces when the model reached for something the JSON
  grammar refuses, such as a code fence before or after the value, until it hit
  `max_tokens`. The answer then ended as `length` with no value, or with a value
  cut short, and OpenRouter counted it as a structured-output error. Whitespace
  outside strings now runs at most 64 bytes, as on Gemma 4, and a finished
  object, array or string is followed by the end of the answer only.
  `DARKBLOOM_QWEN_JSON_WHITESPACE_CAP=0` restores unbounded whitespace.
- A Qwen JSON request that declares no tools but names `tool_choice` `auto` or
  `none`, or names `tool_choice` `none` (whose tools are dropped from the
  prompt), is now held to the JSON grammar like a request without a
  `tool_choice`. Before, it was guided by the prompt only.
  `DARKBLOOM_QWEN_JSON_TOOL_FREE_CHOICES=0` keeps such requests prompt-only.
