### Provider preload cancellation and OOM recovery reliability

- A coordinator `load_model` preload cancelled without shutdown now answers `failed` with `preload_cancelled` and untracks itself before the task ends, so a duplicate request starts a fresh preload instead of coalescing onto a finished task; shutdown still drops the terminal status with the connection.
- Heartbeat `backend_capacity.telemetry.memory_pressure_level` probes the kernel memory-pressure level on each capacity refresh even with `pressure_signals` off, so a recovered critical/warning level returns to `normal`.
- A pre-death memory-pressure marker is no longer reported as an OOM when a non-memory fatal crash report for this process was written at or after the marker; the crash is reported as the previous-run crash instead.
