### Provider OOM detection and containment redesign (default off)

- New default-off `[provider] oom_containment` switch (beta id `oom-containment`, environment override `DARKBLOOM_PROVIDER_OOM_CONTAINMENT`, forwarded to the LaunchAgent). With it off the parent memory-protection path runs unchanged.
- When on, a sampled two-signal policy (kernel memory pressure plus OS headroom) drives a hysteresis state machine: warning reclaims reclaimable buffers; critical refuses new coordinator admissions with the typed capacity refusal; sustained critical cancels active requests once before jetsam; recovery waits out holds before resuming admissions and clears the marker.
- Launch detection consumes a versioned marker once, keeps memory-kill crash reports authoritative, suppresses marker attribution after a non-memory fatal crash, bounds findings, and maintains a bounded `oom_containment_journal.json` for crash-loop startup admission backoff.
