### Benchmark: a different prompt for each concurrent row

- `darkbloom benchmark --runtime-generation --runtime-concurrency <sizes> --runtime-prompt-list <path>` reads a JSON array of
  1 to 64 prompts and gives row r of every batch entry r (wrapping), exactly as written. Batched measurements can then use
  rows as different as real users' requests instead of one prompt numbered per row.
- It can't be combined with `--runtime-prompt-file`. Without it, rows are "Request i. <prompt>" as before.
