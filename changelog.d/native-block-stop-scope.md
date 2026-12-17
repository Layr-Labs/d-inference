### Diffusion Gemma's stop strings skip its thought and tool calls

- Diffusion Gemma's client `stop` strings now skip its thought and its tool calls, as every other model's do, so a stop can no longer cut a call it is writing. This needs the SDK's scoped block decoder.
- `DARKBLOOM_NATIVE_BLOCK_STOP_SCOPE=0` restores matching over the whole output; the LaunchAgent forwards it.
