### Qwen4-35B-A3B tool calls and constrained answers draft with MTP

- Qwen4-35B-A3B's held tool-call frames and other grammar-constrained output now draft with MTP: each verified token is sampled under the row's grammar, so the output follows the same grammar as before. Before, a constrained row decoded one token at a time, and a batch holding one decoded without drafts. This applies where constraint spans are on, which the tool-argument grammar turns on for Qwen4-35B-A3B by default. Other models are unchanged.
- `DARKBLOOM_QWEN4_MTP_GRAMMAR=0` restores target-only constrained rows for Qwen4-35B-A3B; `DARKBLOOM_CBV2_MTP_GRAMMAR=0` does too, and its `1` never overrides the Qwen4 switch's `0`. The LaunchAgent forwards the Qwen4 switch at `0`, `false`, `no` or `off`.
