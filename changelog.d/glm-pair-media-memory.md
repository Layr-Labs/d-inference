### GLM pair media memory

- On a GLM-5.3-Flash tensor-parallel pair, the leader now reserves host memory
  for a request's images and video before it decodes any of them, priced from
  each image's header and each video's container as a single Mac prices them
  (or from the processor's ceilings when a part can't be read that way). A
  request this Mac can't hold now is refused before decoding with
  `media_memory_unavailable`, which the coordinator reroutes without a
  capacity strike. The Qwen and GLM pairs share one host ledger in the
  provider process.
- Rank 0 charges each image's decoded source raster, from the stored size the
  leader reads from its header, and decodes an image only when its header
  states that size. A request whose rasters pass its per-request ceiling is
  refused.
- A cancelled or withdrawn GLM media request keeps its memory charge on rank 0
  until its preparation has actually stopped, so a decode still running is
  counted against every request admitted meanwhile.
