### Kill switches reach the installed service

- The LaunchAgent now forwards three more SDK switches: `DARKBLOOM_STREAM_FAILURE_CLASS`, `DARKBLOOM_COLLECTED_LOGPROBS_AS_STREAMED` and `DARKBLOOM_RESPONSES_INCOMPLETE_ITEM`.
- 23 more native Qwen4 kill switches join `Qwen4KillSwitches`, forwarded only at their restoring value. They include `DARKBLOOM_QWEN4_A3B_PREFILL_TILES` (exactly `1`), `DARKBLOOM_QWEN4_HC_SPLIT` (exactly `16`), `DARKBLOOM_QWEN4_GDN_PREFILL_FOLD` and `DARKBLOOM_QWEN4_QSA_ONE_WARP`. The others are the multirow, MoE, QMV, GDN, QSA, prefill-mirror and MTP switches the SDK added on 2026-12-04.
- A listed kernel switch at its restoring value keeps reviewed serving profiles, as the others do.
