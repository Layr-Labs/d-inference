### Qwen4-35B-A3B keeps MTP on for requests with stop strings

- Rows with `stop` strings now draft under multi-token prediction on Qwen4-35B-A3B, as they already did on Gemma 4 QAT and Inkling 2. Each committed token is still checked against the stop strings one at a time, and the row ends at the first match, so the output is the same as without MTP.
- `DARKBLOOM_QWEN4_MTP_STOP_STRINGS=0` keeps Qwen4's stop-string rows target-only; the LaunchAgent forwards it. `DARKBLOOM_MTP_STOP_STRING_ROWS=0` still turns it off for every model.
