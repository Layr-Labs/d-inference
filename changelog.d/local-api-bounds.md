### Local API: one cache scope for every model, bounded pass-on and continuation bytes

- Every local API request without a cache scope of its own now reuses prefixes (KV, SSD checkpoints and prompt tokens)
  only within its local application's scope, one per start of the local API, for every model; before, only DiffusionGemma
  used it and other models' requests shared the unscoped cache. A restart starts the local API's caches cold. On a
  two-Mac pair, the local API's requests carry that scope to both ranks as their partition, as coordinator requests
  carry theirs.
- The local router copies a request body for passing on only once its size fits 64 MiB shared by every pass-on in
  flight, given back when each upstream request ends. A request past it is not sent: HTTP `503`, code
  `local_router_busy`, `Retry-After: 1`.
- A pass-on cancelled before its upstream request started now ends at once instead of waiting.
- A Responses request with `previous_response_id` whose stored history and body together exceed the 32 MiB local
  upload limit is refused with HTTP `413`, code `continuation_too_large`, before the history is parsed.
- Closing a child process's stderr pipe now waits for a read callback that is already running.
