### Provider request latency and cache reporting

- Reuse unchanged tool request bytes, render verified Gemma and GPT-OSS loops on a bounded worker pool, and reuse immutable Gemma constraints within eligible cache scopes. Gemma auto grammar stays opt-in and the reasoning hold stays on.
- Reuse the request-local shared key for replies, reduce cancellation and power-management overhead, and flush first content promptly. Gemma fused decode defaults on for M5 Ultra and Max; early layer submission defaults on for Ultra only. Gemma rectangular verification and A3B layer slicing stay opt-in; Gemma command buffers retain the 100-operation default.
- On M5 Max, request Qwen4 sparse row and selection batching, selector and gather V2, bounded mirror and sparse verify batching by default. Dispatch requires SDK support; set the individual switch to `0` and restart to roll back.
- Keep shared RAM opt-in and preserve isolated memory-only reuse on eligible slots. Track first-content readiness separately by cache tier, refresh local SSD observations every 15 seconds, and allow a 150–2,000 ms capacity-event interval (default 500 ms).
