### Bonsai 2 9B JSON answers follow the requested format

- A Bonsai 2 9B request with a JSON `response_format` was guided by the prompt
  only, and on OpenRouter about one answer in ten missed its format on
  2026-12-02. These answers are now held to the JSON grammar, as the Bonsai 2
  27B's already are, on a single Mac and when thinking is off (the default).
  While such an answer is decoding, the requests that share its decode step do
  not use speculative decoding.
  `DARKBLOOM_BONSAI9B_JSON_ANSWERS=0` restores prompt-only answers.
