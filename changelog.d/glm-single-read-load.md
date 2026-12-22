### GLM-5.3-Flash loads read each file once

- A GLM-5.3-Flash load now fills the model's buffers in the same read that
  checks each file against its manifest SHA-256, instead of reading the files
  once to verify them and again to load them. Nothing is built until every file
  has matched, and a changed or damaged file still fails the load.
- `DARKBLOOM_GLM_SINGLE_READ_LOAD=0` restores the two reads. `keep-cache` leaves
  the files in the file cache, so a restart can load them from memory. Installed
  services accept `0`, `1` and `keep-cache`.
