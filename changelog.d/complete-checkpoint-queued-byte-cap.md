### Complete-checkpoint queued-byte cap

Adds a default-off opt-in cap on queued complete-checkpoint donation bytes:
`DARKBLOOM_PREFIX_CACHE_SSD_COMPLETE_WRITE_QUEUE_MAX_MB=<positive decimal integer MiB, digits only>`.

- The cap covers unsettled complete-checkpoint write jobs, including the one
  being written, on the same basis as the existing 6-job count gate. Each job
  is charged full donor tensor bytes plus stored manifest bytes (not delta
  payload bytes), and the 20 MiB host I/O reservation when present; the charge
  is released once when the job settles and leaves the write queue.
- Overflow refuses the donation through the existing `.refused` path as
  `write_queue_full`: the source is closed, the donor released, the host
  reservation refunded, settlement runs once, and completion returns `[]` (no
  silent drop). The wire donation outcome is unchanged.
- The cap bounds queued donor memory and queue wait only; it does not cancel an
  in-flight write and does not itself make a terminal precede checkpoint
  publication.
- Unset, `0`, negative, signed, leading-zero, malformed or overflowing values
  are off and leave the parent count-only queue byte-identical, with no
  queued-byte accounting or refusal checks. Rollback: unset or set `0`.
  Forwarded at its exact value by the LaunchAgent.
- Complete-store stats report queued write bytes in use/peak and count/byte
  refusal counts; local `/metrics` adds low-cardinality
  `darkbloom_ssd_complete_write_queue_refusals_total{limit="jobs"|"bytes"}`
  only while the cap is configured; the family is omitted while off.
- Docs: `docs/reference/configuration.md`, `docs/reference/ssd-kv-cache.md`,
  `docs/provider/cache-storage.md`, `docs/provider/cli-reference.md`.
