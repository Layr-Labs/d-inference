<!--
> Last updated: 2026-12-15

The GitHub release notes of provider v0.10.27 (scripts/provider_release_notes.py publishes this file).
-->

Qwen4-35B-A3B can again draft speculative tokens for concurrent replies on M5 Max and M5 Ultra.
Qwen4-35B-A3B, Gemma 4 and GPT-OSS can reuse more prompts with tools. The provider can also
save more SSD checkpoints as changes to an earlier checkpoint instead of writing a full copy.

## What changed

- **Concurrent Qwen4 replies.** The provider no longer sets a solo-only threshold on M5 Max
  and M5 Ultra. On every chip, Qwen4-35B-A3B can draft with one through four rows decoding
  together. The SDK batches draft preparation and warms kernels at model load by default.
  Flash-Next still drafts on just one row. The threshold does not limit request batching.
- **Tool prompts.** Qwen4-35B-A3B keeps prefix caching when a previous tool call contains a
  JSON `null` argument. For Gemma 4 and GPT-OSS, an unused tool schema no longer disables
  caching when the request selects a different tool or asks for no tools.
- **Qwen4 tokenization.** The segment cache uses digests instead of prompt text as keys.
  It evicts the least recently used entries first. By default, entries expire after 30 minutes of inactivity.
- **SSD checkpoints.** Delta writes now cover Qwen4 text QSA and native historical attention
  layouts. When a parent is missing or expired, saving the same checkpoint again can rebuild it
  as a standalone copy.

## Operator controls

Leave `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS` unset for the reviewed default. A child process
discards the marked `2` injected by a 0.10.26 parent but keeps an explicit operator setting.
The installed service accepts these overrides:

- `2` restores 0.10.26's solo-only drafting on M5 Max and M5 Ultra. `4` stops drafting at
  four rows, as in 0.10.25. `5` explicitly selects the new SDK threshold. Any explicit value,
  including `5`, drops reviewed serving profiles.
- `DARKBLOOM_QWEN4_MULTIROW=0` disables exact multirow execution and limits warm-up to solo
  shapes. `DARKBLOOM_QWEN4_MTP_ROW_WIDTHS=0` uses a common width and skips preparing draft
  windows across rows. Both overrides drop reviewed serving profiles.
- `DARKBLOOM_QWEN4_PREPARE_MTP_KERNELS=0` restores compilation on first use and keeps reviewed
  serving profiles.

`DARKBLOOM_PREFIX_CACHE=0` now disables the Qwen4 segment cache as well. The LaunchAgent
forwards the six new switches below. **All six are off by default.**

- **Qwen 3.6 speculative decoding.** On `qwen3.6-35b-a3b-vl-mtp-mxfp8`,
  `DARKBLOOM_QWEN36_MTP_STOP_STRINGS=1` allows drafting with stop strings.
  `DARKBLOOM_QWEN36_MTP_CONSTRAINT_SPANS=1` allows drafting in free spans of constrained
  replies. With spans enabled, `DARKBLOOM_QWEN36_MTP_GRAMMAR=1` allows grammar-aware drafting.
  Global disables still apply. The model's default presence penalty keeps constrained rows
  on the target model alone.
- **Repeated solo prompts.** On `Qwen35MoEModel` with eligible paged SSD storage,
  `DARKBLOOM_QWEN36_DEMANDED_SHORT_CHECKPOINT=1` saves an interior checkpoint for prompts
  of 1,025–2,047 tokens. `DARKBLOOM_QWEN36_DEMANDED_LATEST_CHECKPOINT=1` saves the latest
  eligible 256-token boundary at least 64 tokens before the prompt ends.
- **Single-Mac completion.** `DARKBLOOM_COALESCE_TERMINAL_CAPACITY=1` skips a duplicate
  capacity refresh before a coordinator stream finishes. A heartbeat can show the previous
  snapshot until cleanup removes the request and refreshes capacity. Cancelled requests and
  multi-Mac runs keep the earlier refresh.
