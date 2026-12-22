### A local-only load checks the weights it loads

- With prefix caches on, `darkbloom start --local` read a model's files in full
  before and after loading them, to refuse a load whose files changed. It now
  reads them once and checks every chunk of the weights against that read in the
  buffer the model uses, as a connected provider already does. Configuration,
  tokenizer and template files, and weights that do not load this way, are still
  read again after the load.
- `DARKBLOOM_LOCAL_VERIFIED_LOAD=0` restores the two full reads. Installed
  services accept `0` and `1`.
