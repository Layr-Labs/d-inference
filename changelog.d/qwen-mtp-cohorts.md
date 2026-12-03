### Qwen 3.5 and 3.6 MTP can draft for several requests at once (opt-in)

- A Mac decoding two or more Qwen 3.5-family requests at once decodes them without speculative drafts. `DARKBLOOM_QWEN_MTP_MAX_BATCH=2` (up to 8) lets that many requests draft and verify together, each keeping its own accepted tokens. Off by default: unset, decoding is unchanged. `DARKBLOOM_QWEN_MTP_ROW_WIDTHS=0`, `DARKBLOOM_QWEN_MTP_COHORT_DRAFTS=0` and `DARKBLOOM_QWEN_MTP_VERIFY_SORT_MIN` adjust it. The launchd job forwards all four.
