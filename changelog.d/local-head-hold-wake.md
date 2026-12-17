### Local API: opt-in first-token release of a held response head, and a TTFT trace

- `DARKBLOOM_LOCAL_HEAD_HOLD_WAKE=1` sends a streamed local request's response head as soon as its first token exists. Without it, the head waits for the next of a set of checks that double in spacing, so the first token could reach the client tens of milliseconds late, bunched with the next few. Off by default. Requests routed by the coordinator are unaffected either way.
- `DARKBLOOM_TTFT_TRACE=1` logs one diagnostic line per streamed local chat completion with where its time to first token went. Off by default.
- The LaunchAgent forwards both.
