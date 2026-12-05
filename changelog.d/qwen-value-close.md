### Tool calls

- A Qwen 3.5–3.8, Qwen4 or Nemotron tool call whose string argument contains `</parameter>` (for example a note explaining the tag) is returned whole. Before, under the argument grammar the value was cut at the tag (`use </parameter> to close a parameter` came back as `use `). Without the grammar the call was not recognized at all: the frame was returned as text, and a forced call failed with HTTP 422. A value now ends only at a `</parameter>` followed by whitespace and the next parameter or the end of the function, as the chat template writes it. The argument grammar and the end-of-turn guard read values that way, matching the SDK's parser.
- `DARKBLOOM_QWEN_VALUE_CLOSE=0` restores the old reading; the LaunchAgent forwards it.
