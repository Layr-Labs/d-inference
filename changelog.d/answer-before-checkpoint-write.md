### Opt-in early answer: Nemotron Super keeps the old order

- `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION=1` (still off by default) ends a request's response as soon as
  its answer is complete, before its complete checkpoint is written on the SSD. The request's rows, KV reservation and
  service allowance are still held until the write settles.
- Under it, Nemotron Super now keeps the old order too, as seeded requests and engines on the native tracked profile
  (GLM-5.3-Flash, MiMo) do.
- Set it in the shell for `darkbloom start`, which writes it into the provider's launchd job.
