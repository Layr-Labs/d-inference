### Images sent as base64 are decoded much faster

- Every model that takes images or video decodes them from the request's bytes
  instead of character by character: 919 KB take 3 ms instead of 47 ms, and each
  image is decoded up to three times per request. The result is the same.
- `DARKBLOOM_FAST_BASE64_MEDIA=0` restores the earlier decoding. Installed
  services accept `0` and `1`.
