### Qwen JSON answers keep room for the answer after thinking

- A Qwen 3.5, 3.6 or 3.8 request with a JSON `response_format` and thinking on
  could spend all of `max_tokens` thinking and end as `length` with no JSON at
  all. Such a thought now ends once only half the output, 64 to 256 tokens, is
  left, and the model writes its JSON answer in that room, as GPT-OSS already
  does. Requests with thinking off are unchanged.
  `DARKBLOOM_QWEN_JSON_ANSWER_RESERVE=0` lets the thought use the whole budget
  again.
