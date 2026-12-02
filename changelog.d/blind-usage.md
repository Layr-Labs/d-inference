### Signed usage for blind requests

- A served blind request's `inference_complete` carries `blind_usage`: its
  usage statement, signed by the Mac's Secure Enclave key over the signed
  terms, the usage, how it finished, and digests of the frames and the sealed
  usage it sent.
- A usage that cannot be signed ends the request with `encryption_failure`.
- Billing requires one native row with measured prompt and completion counts that
  agree with the stream, and matching cache counts (using resident-anchor-resolved
  counts on memory-tier hits). Requests targeting a reasoning-capable model, slot,
  or active reasoning parser are refused up front with signed `content_unsupported`.
  A mid-stream cancel without measurable native counts ends with health-neutral
  `cancelled` (499, `terminal_cause: cancelled`), and any non-cancel unmeasurable
  completion ends with a nonbillable `inference_error` (502), including after
  partial output.
