### Doctor and status count Mach IPC guard crashes

- `darkbloom doctor` has a new `mach ipc guard crashes` check. It counts the last 7 days' crash reports in which a
  Darkbloom executable (`darkbloom`, `darkbloom-enclave`, the fan helper, the cluster worker or planner) ended with
  `EXC_GUARD`, the kernel's response to a misuse of Mach ports or messages, which Apple's platform restrictions make
  fatal. It names each executable and its count, warns, and says what to do. `darkbloom status` prints the same counts
  when there are any. `darkbloom verify` leaves the check out.
- Only reports named for those executables are opened, and only their header line and the type and codes of the
  exception are read: never threads, registers, memory or the exception message. No count leaves the Mac.
- On an account that can't read `/Library/Logs/DiagnosticReports` (only administrators can), where a provider's crash
  reports are written, `doctor` and `status` say the crashes can't be counted on this account instead of showing none.
- The release now starts the cluster worker from the final signed bytes on every lane.
