### Loads read a model's files from disk once

- The read that verifies a model's files before a load now leaves them in
  memory for the load, which used to read them from disk a second time. It does
  so only where the Mac has the memory to spare, and frees it when the load is
  done. The read itself is faster too. Every part of the weights is still
  checked in the memory the model uses.
- `DARKBLOOM_FAST_WEIGHT_READ=0` restores the earlier reads. Installed services
  accept `0` and `1`.
