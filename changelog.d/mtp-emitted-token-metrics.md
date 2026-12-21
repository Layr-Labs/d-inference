### MTP emitted-token counters

- With `DARKBLOOM_CBV2_MTP_ACCOUNTING`, local `/metrics` adds `mtp_tokens_emitted_total`, every token a slot emitted while its drafter was attached (verify rounds plus prefill first tokens, seed steps and depth-zero decode), and `mtp_tokens_plain_emitted_total`, the plain share. Their totals can be checked exactly against completion tokens. Without the switch, and for cluster pairs, neither family appears, so no partial count is reported as a total.
