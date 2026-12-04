### Tool calls cut at the token limit

- A start tag the token limit left partial (`<tool_`) after complete calls is no longer shown as answer text. It opens no call, so the response finishes `tool_calls` with the complete calls, and the text before the partial tag stays. This completes the documented cut rule: a cut call whose arguments are incomplete finishes `length`; a call cut after its `</function>` is complete and finishes `tool_calls`. `DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS=0` restores the text with the rest of that policy.
