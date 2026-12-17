### Sorted tool declarations are logged

- A Qwen4-35B-A3B or Inkling 2 request whose tool declarations render with sorted keys, because the request's own member order was not read (the local batch route, `/v1/responses`, a body the order-preserving parser refuses, or tools sharing a name), now logs an info line (`template-json`). The prompt is unchanged: it was already sorted there, never in a dictionary's order, so the same body always gives the same prompt and prefix-cache key.
