### Provider stream error taxonomy, retry and cancel architecture (default off)

- Added `DARKBLOOM_STREAM_ERROR_ARCH_V2` (default off; `1`/`true`/`yes`/`on` enables) and forwarded it through the LaunchAgent.
- Added a taxonomy for stream failures (closed failure kind, category, stage, retry scope, failover and provider-fault flags) and a switch-gated sanitizer that keeps the parent coordinator wire fields unchanged.
- Added a pure lifecycle state machine and lock-guarded coordinator for exactly-once terminal decisions, pre-output retry budgets with deterministic equal-jitter backoff and deadline bounds, and first-writer cancellation precedence with output-claim protection.
- Added CPU-only fault-injection tests covering switch parsing, wire parity, retry/cancel precedence, seeded interleavings and concurrent races.
