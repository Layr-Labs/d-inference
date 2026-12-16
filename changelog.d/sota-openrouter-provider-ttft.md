### Provider request latency and cache reporting

- Reuse unchanged tool request bytes, render verified Gemma and GPT-OSS loops on a bounded worker pool, and reuse immutable Gemma constraints within eligible cache scopes. Gemma auto grammar stays opt-in and the reasoning hold stays on.
- Reuse the request-local shared key for replies, reduce cancellation and power-management overhead, and flush first content promptly. Gemma fused decode and early layer submission default on for M5 Ultra only; Max and Pro require opt-in. Gemma rectangular verification and A3B layer slicing stay opt-in; Gemma command buffers retain the 100-operation default.
- Keep shared RAM opt-in and preserve isolated memory-only reuse on eligible slots. Track first-content readiness separately by cache tier, refresh local SSD observations every 15 seconds, and allow a 150–2,000 ms capacity-event interval (default 500 ms).
