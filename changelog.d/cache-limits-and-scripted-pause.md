### Document the default cache write cap and scripted pause

- `docs/provider/cache-storage.md` states the 4,000 GB/day default inference-cache write limit, that it does not cover Darkbloom Sandbox writes, and when to choose a lower allowance.
- `docs/provider/cli-reference.md` notes that `darkbloom addon hold` and `release` can be scripted as a pause/resume that keeps the provider connected, with a lease of 30–600 seconds and models reloaded on demand after release.
