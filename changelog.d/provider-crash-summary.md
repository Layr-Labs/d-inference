### Provider crashes that are not memory kills leave a redacted summary

- A provider that died on a Swift fatal error (for example an MLX error with no
  scoped handler, which ends the process with EXC_BREAKPOINT / SIGTRAP) or a bad
  access left no provider-side record: client telemetry is off and the launch
  scan looked for memory kills only. On the next start the provider now logs a
  fixed public line, `The previous provider run crashed; darkbloom report
  includes its crash summary.`
- `darkbloom report` appends one `darkbloom.crash_summary` line per such crash
  report from the last 7 days: exception type and signal, the provider's own
  queue label and code frames, and the MLX error tag. Never the crash message,
  paths, registers or other threads. Nothing is uploaded unless the operator
  runs the report; `--dry-run` prints the lines first.
