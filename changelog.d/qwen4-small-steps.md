### Qwen4's steps wait less on an M5 Ultra

- Qwen4-35B-A3B sends a lone request's second drafted word ahead, draws a word in fewer launches, scores the drafts of several requests together and copies less while it drafts. The answers are the same. Each part turns off with `0`: `DARKBLOOM_QWEN4_MTP_SECOND_DRAFT_FIRST`, `DARKBLOOM_CBV2_FILTERED_DRAW`, `DARKBLOOM_QWEN4_PACKED_HEAD_GROUPS`, `DARKBLOOM_QWEN4_MTP_DRAFTS_SUBMITTED_ONCE` and `DARKBLOOM_QWEN4_MTP_HISTORY_IN_TURN`.
