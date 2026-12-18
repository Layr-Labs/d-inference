### Generated tool calls and JSON answers nest at most 64 levels

- JSON the model generates is now read only as deep as a request body may
  nest (64 levels). A tool call nested deeper is handled as a call that does
  not parse, for that request alone, on every tool-call format the SDK reads
  (mlx-swift-lm's `GeneratedJSON` and `JSONValue.maximumDecodingDepth`).
- GPT-OSS answer recovery reads no call from a deeper answer, and the JSON
  answer checks (`response_format`) fail a deeper answer as not valid JSON.
- An Inkling 2 call frame whose body holds a NUL byte is refused as invalid
  JSON before it is parsed.
