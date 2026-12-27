### Qwen4's steps wait less when several requests write at the same time, on an M5 Ultra

- When several requests write at the same time, Qwen4-35B-A3B draws a word in fewer launches, scores the drafts of several requests together and copies less while it drafts. The answers are the same. Each part turns off with `0`: `DARKBLOOM_CBV2_FILTERED_DRAW`, `DARKBLOOM_QWEN4_PACKED_HEAD_GROUPS`, `DARKBLOOM_QWEN4_MTP_DRAFTS_SUBMITTED_ONCE` and `DARKBLOOM_QWEN4_MTP_HISTORY_IN_TURN`.
