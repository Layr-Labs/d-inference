### Media the request itself breaks is a client error

- A prompt whose image placeholders do not pair with its images (a placeholder
  token written in the message text, or an image nothing placed) is refused
  with HTTP 400 `invalid_media` before any vision tower work. So is a Qwen
  prompt with a placeholder of a kind the request has no media of, on one Mac
  and on a Qwen pair. The processors' own placeholder checks (Qwen's for
  images and video, Inkling 2's for images) give the same 400.
- On Qwen4, messages or tool calls with media that the native chat encoder
  cannot encode (such as tool-call arguments that are not a JSON object) are a
  400 `invalid_request` instead of a retryable 503.
- On Qwen4, a video the processor cannot use (unreadable track or frame
  metadata, frames the in-order reader did not produce, frame sizes it cannot
  resize or that change within a clip) is a 400 `invalid_media`, as on Qwen 3.5
  and 3.8. It was a retryable 503. A video reader that cannot start reports
  its own error, so a decoder fault on this Mac stays retryable.
- An inline reference movie, whose tracks keep their samples in other files or
  at URLs, is refused with 400 `unsupported_media` when it is decoded.
- Any other media preparation failure on this Mac (the vision tower's budget,
  an MLX allocation, a span disagreement) stays a retryable 503 `capacity`, now
  with error reason `media_preparation_refused` instead of `capacity_busy`: it
  says nothing about the slot's text/KV capacity. A coordinator that does not
  know the reason reads it as `capacity_timeout`.
