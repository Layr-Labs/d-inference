### Response chunk padding and a sealed-only prefix cache scope

- The provider registers `response_padding: 1`. When a coordinator's request asks for it, each sealed response chunk is
  padded to a size bucket (a `0x80` byte then zeros, to a multiple of 256 bytes, Padmé's step past 8 KiB), so the
  sealed size no longer follows each token's length. Blind requests, the sealed usage and `inference_complete` are
  not padded, and the number and timing of chunks still show.
- The provider registers `sealed_cache_scope: 1`. A release build now serves a network request without the prefix
  cache when its cache scope arrived only in the clear frame rather than sealed in the request body (or, for a blind
  request, without a cache salt). It counts these in the daemon state counter `promptCacheSkippedUnsealedScope` and logs
  `Prompt cache skipped: the cache scope was not sealed; served cold`. Local and test builds still use the frame's
  scope.
- A coordinator that does not yet send the sealed scope loses prefix-cache hits on these providers until it does.
