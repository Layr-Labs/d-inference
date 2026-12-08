### Local-only catalog models and 48 GiB Apple Silicon support for Muse Glimmer

- Added `metadata.local_only` support across `provider-swift`, the `darkbloom` CLI, and `desktop-app`: local-only catalog entries are downloadable in 1 click, selectable via `darkbloom start --local` / Studio `Local only`, labeled `(local only)` in `darkbloom models catalog`, and marked `network: false` in Desktop snapshots while excluded from Autopilot, network pickers, `switch`, and coordinator advertisement/prefetch.
- Relaxed Muse Glimmer's local hardware gate (`muse_glimmer_v1`) from Apple M5 Ultra >= 96 GiB to any Apple Silicon Mac with >= 48 GiB unified memory (keeping M5 NAX as an automatic runtime speedup when available).
- Added `EigenLabs/Muse-Glimmer-30B-NVFP4` to `MuseGlimmerModelPolicy` so runtime defaults and `MTPMode.auto` recognize it alongside `muse-glimmer-30b` and `nvidia/Muse-Glimmer-30B-NVFP4` (with catalog `spec_dec` DFlash lookup keyed by exact catalog ID when present).
