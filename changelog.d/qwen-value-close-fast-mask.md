### Held Qwen4-35B-A3B tool calls: text arguments no longer add ~160 ms each

- When the grammar held a Qwen4-35B-A3B tool call, each text argument added about 160 ms. Right after the argument's `</parameter>`, the grammar checked every vocabulary entry to decide which could come next, about four times per text argument with the real tokenizer.
- Now it checks only the entries that could be refused there: those containing `=`, `>` or another watched marker's last byte. It admits the rest as before. The set of allowed tokens is the same, so outputs don't change.
- This applies to Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) by default. Other Qwen families and Nemotron keep the full check unless `DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK=1`.
- `DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK=0` restores the full check for Qwen4 too. The LaunchAgent forwards it.
