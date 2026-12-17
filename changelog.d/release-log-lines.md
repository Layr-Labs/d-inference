### Release builds keep request details out of local logs

- A release build writes a fixed line, naming only the logger and call site, in
  place of free-form text in `~/.darkbloom/provider.log` and in MLX's system-log
  lines. Release checks, model discovery, weight hashing, downloads and
  startup loading keep their text.
- `~/.darkbloom/provider.log` is now readable only by its owner. The install
  creates it that way, the service fixes an older file when it next starts, and
  `darkbloom doctor` warns when other users can read it.
- The loop guard's system-log line no longer names the request or its token
  count in a release build.
- `darkbloom status` tells running requests apart by a reference that can't be
  matched to a request ID.
- A cluster pair member hashes its Metal library and resource library again
  just before it launches, not only at preparation.
- The registration reports whether the app bundle passed its signature check
  (`bundle_signature`).
