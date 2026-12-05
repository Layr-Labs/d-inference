### Held Qwen tool calls: text arguments no longer add ~160 ms each

- When the grammar holds a Qwen tool call, each text argument added about 160 ms on Qwen4-35B-A3B. Right after an argument's `</parameter>`, the grammar checked every vocabulary entry to decide which could come next.
- Now it checks only the entries that could be refused there: those containing `=`, `>` or another watched marker's last byte. It admits the rest as before. The set of allowed tokens is the same, so outputs don't change.
- `DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK=0` restores the full check. The LaunchAgent forwards it.
