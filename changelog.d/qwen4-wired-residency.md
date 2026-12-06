### Qwen4-35B-A3B: opt-in standing wired residency

- `DARKBLOOM_QWEN4_WIRED_RESIDENCY=1` keeps a loaded Qwen4-35B-A3B model's memory resident for the GPU until it unloads, as GLM-5.3-Flash and MiMo already do, bounded so at least max(16 GiB, 10 %) of memory stays unwired. It is off by default while we measure whether it shortens the first token after an idle gap. Token budgets and memory quotes are unchanged. The LaunchAgent forwards it.
- While that residency is held, the engine sends the GPU one tiny piece of work after each second without any (`DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS`, default 1000, `0` off), so the memory stays resident through longer idle periods as well.
