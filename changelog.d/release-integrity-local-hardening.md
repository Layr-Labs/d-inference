### Release builds tighten what stays on the Mac and what they will run

- The Metal library snapshot is created in a private folder (0700) under the
  per-user temporary directory, not the folder `TMPDIR` names, and its hash is
  taken from the bytes Metal loads. Debug builds keep using `TMPDIR`.
- A release build no longer serves when the app bundle fails its signature
  check, or when `codesign` cannot run to check it; `darkbloom doctor` and
  `status` name it, with a reinstall fix.
- Free-form log text reaches the system log only as a fixed line naming its
  category and call site.
- The updater refuses to stage or install a release older than the running
  version, or one whose version can't be compared. `darkbloom update
  --rollback` and the watchdog's rollback are unchanged.
- `~/.darkbloom/usage-history.json` stores a keyed digest of each request ID
  instead of the ID; older records are converted on the next write.
- Network serving needs the kernel to report the process's original parent,
  so it requires macOS 15.4 or later.
