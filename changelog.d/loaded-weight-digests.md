### Every model load verifies the weights it loads

- Each serving load reads the full SHA-256 of the model's weight files before
  and after loading it; a reload no longer reuses an earlier digest because the
  files' names, sizes and modification times are unchanged.
- A model with a registered or catalog digest for its revision must read as
  one of them before any weight loads, and both reads must agree. Otherwise
  the load fails as an ordinary model-load failure (HTTP 503) and the
  newcomer is released.
- Attestation challenge answers report each installed model slot's verified
  digest in both `active_model_hash` and `model_hashes`; unloading a model
  removes it from both. Registration still reports cached models' digests.
- Reloads take two full weight reads. Weights changed in place while the
  provider runs no longer load until their new digest is registered (by a
  restart, a model switch or a revision activation).
