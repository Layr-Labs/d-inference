### Opt-in native Qwen4-35B-A3B prompt encoder

- `DARKBLOOM_QWEN4_NATIVE_ENCODER=1` renders `qwen4_moe` prompts (text, media and counts) with the SDK's `Qwen4ChatEncoder`, a port of the model's `encoding_qwen4.py`, instead of the compat `chat_template.jinja`: each segment is tokenized on its own, message data never becomes control tokens, and tools and earlier calls keep the request's member order. Off by default; the LaunchAgent forwards it. Token IDs are as exact as the resolved BPE (swift-transformers 1.3.3: 568 of the 672 golden cases; 1.4.0's Tokenizers: all).
