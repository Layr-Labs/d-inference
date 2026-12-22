### Short Qwen4 requests no longer wait behind a long prompt

- On M5 Ultra, a request with a prompt of up to 16,384 tokens is read before the rest of a long Qwen4-35B-A3B prompt if the memory it needs is free. Until now, the check for that memory asked for far more than a request needs, so beside other models only requests of up to about 580 tokens, prompt and answer limit together, went ahead. The long prompt gets its first word later by the time the short ones take to read.
- `DARKBLOOM_CBV2_ARRIVAL_ORDER_LEDGER_ROOM=0` brings the old check back, also in the installed service.
