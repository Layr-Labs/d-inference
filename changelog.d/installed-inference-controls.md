### Installed inference controls

- Forward the Gemma 4 certified-head gate and its multi-row and temperature controls to installed services. The benchmark-only forced fallback stays local.
- Installed services accept typed Qwen4 three-row options, guarded cohort and fair-share settings, and independent Qwen4 prefill and Inkling 2 decode rollbacks.
- Installed services accept `DARKBLOOM_QWEN4_MTP_SKIP_PROMPT_REPLAY` at exactly `0` (replay the prompt through the Qwen4 assistant) or `1` (carry-only drafts), so either choice survives restarts whatever the SDK default is.
- Installed services accept `DARKBLOOM_QWEN4_PREFILL_TAIL_ALIGN` at `1` or at the off words `0`, `false`, `no` and `off`, so the rollback of the SDK's aligned prompt tails survives restarts.
- Installed services accept `DARKBLOOM_QWEN4_MTP_COPY_HEAD_WAIT` at exactly `0` or `1`; `1` makes a copy draft wait for its prefolded first draft.
- Installed services accept `DARKBLOOM_QWEN4_MTP_LIST_IDS` at exactly `64` (the earlier cap) or `2048`, and `DARKBLOOM_QWEN4_MTP_RESCORE_K` at exactly `0` (the Qwen4-35B-A3B default) or `8`.
- Installed services accept `MLX_ENABLE_TF32` at exactly `0` or `1`, and a serving start keeps only those two values.
- Local prompts announce their preparation to the engine, so an idle engine starts a concurrent burst in one prefill step instead of starting the first-tokenized request alone. Installed services accept `DARKBLOOM_CBV2_PREP_HOLD_MAX_MS` (`0`…`10000`; `0` turns the hold off).
- Installed services accept `DARKBLOOM_CBV2_PREP_HOLD_DEFER_TO_TAIL_ALIGN` at `1` or at the off words `0`, `false`, `no` and `off`; an off word holds an idle engine's first step whenever peers are being prepared.
