### Catalog download and picker selection honor a model's minimum RAM

- `darkbloom models download` refuses a catalog model whose `min_ram_gb` or required provider capabilities this Mac does not meet, before fetching any bytes, and names the requirement it misses.
- `darkbloom start` and `darkbloom switch` pickers keep an already-downloaded model visible but flag it when the catalog's `min_ram_gb` exceeds this Mac's memory and refuse to select it, so an ineligible Mac cannot load a model the coordinator will not route (for example Qwen4-35B-A3B on an M5 Pro with 64 GB).
