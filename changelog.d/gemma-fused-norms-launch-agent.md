### Forward the Gemma 4 fused-norm setting to the background provider

The LaunchAgent now preserves an explicit `DARKBLOOM_GEMMA4_FUSED_NORMS` setting so a background worker using a compatible SDK can participate in the same opt-in as a foreground worker. The setting defaults to off.
