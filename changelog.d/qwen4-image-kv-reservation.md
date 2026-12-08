### Native Qwen4 images reserve their own KV

- A native Qwen4 media request's KV reservation charges each inline image the visual tokens the loaded processor's resize gives it (plus its two delimiters) instead of a flat 1,024: a Qwen4-35B-A3B image may render up to 16,384 tokens (3000x2000: 5,828). An image whose size can't be read keeps the flat charge; `DARKBLOOM_QWEN4_IMAGE_GEOMETRY_RESERVATION=0` keeps it for every request, and the LaunchAgent forwards it.
