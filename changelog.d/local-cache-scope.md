### Local API: saved prompt prefixes are reused after a restart

- The local API's prefix-cache scope is derived from this Mac's own local API key instead of being random for each
  start, so an "Only me" provider finds the prefixes it saved before a restart, within their 30-minute lifetime. Since
  0.11.0 every start began cold. The scope stays apart from every coordinator request's, and a new key starts cold.
- Saved prefixes of attention-only models now record the program, the Metal library and the macOS version that computed
  them, as every other model's do, so an update starts them cold.
- With `--no-auth`, a key this app did not make, or a diffusion model, the scope is still random for each start.
- `DARKBLOOM_LOCAL_CACHE_SCOPE=start` restores a random scope for each start.
- A provider that serves the Darkbloom network still keeps its cache key in memory only, so it starts cold after a
  restart.
