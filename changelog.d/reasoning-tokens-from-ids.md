### Usage

- A Qwen4-35B-A3B response's `completion_tokens_details.reasoning_tokens` is now the number of tokens the model generated inside its thought, counted from their ids. Before, the reasoning text was re-tokenized, which counts short when the model sampled a non-canonical split (for example `\n`,`\n` instead of one `\n\n` token). Other models, Flash-Next included, re-tokenize as before.
- `DARKBLOOM_REASONING_TOKENS_FROM_IDS=0` restores the re-tokenization; the LaunchAgent forwards it.
