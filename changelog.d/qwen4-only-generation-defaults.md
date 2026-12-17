### Other models sample exactly as before

- Three tool-call changes that can alter which tokens are sampled now apply only to Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) by default:
  - the grammar's reading of where a text argument ends (`DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR`), also in the Qwen 3.5 end-of-turn guard for forced calls;
  - the cap on skipped whitespace (`DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP`);
  - the faster pending-close mask (`DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK`).
- Held tool calls on Qwen 3.5–3.8 and Nemotron, and forced Qwen 3.5 calls, sample as they did before these changes.
- Each switch takes `1` to apply it to every model, and `0`, `off`, `false`, `no`, `none` or `disabled` to turn it off everywhere. The LaunchAgent forwards all three.
