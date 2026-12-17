# Two-Mac session state machine

Last updated: 2026-12-16

`ClusterSessionFsm` is a default-off explicit lifecycle for a two-Mac serving
session. It complements the installed session runtime with a deterministic
transition function, a write-ahead snapshot, and fail-closed crash recovery.
The switch is `DARKBLOOM_CLUSTER_SESSION_FSM`; unset or any value other than
`1`, `true`, `yes` or `on` leaves the parent session path byte for byte
unchanged and performs no snapshot IO.

## Phases and proofs

```
idle -> prepared -> starting -> serving -> draining -> stopping -> released
                        |          |          |          |
                        +----------+----------+----------+-> quarantined -> released
```

Each rank has a proof record: prepared, launched, ready (with encrypted data
plane and peer verification flags), native cleanup observed, and owner release
acknowledged. A session reaches `serving` only after both ranks launch and both
prove readiness; a keyed session refuses unkeyed readiness and enters
`quarantined`. A rank that was never launched needs no release proof; every
launched rank needs both cleanup and release proof before the session can enter
`released`. Missing proof never returns to idle.

## Deterministic transitions

The reducer is pure: `ClusterSessionFsm.reduce(state:event:policy:)` returns the
next state, an ordered effect list, and a rejection. Rejected events leave state
and effects unchanged (duplicate events, stale generations, wrong role, invalid
phase/rank, clock regression, early lease expiry, lease renewals beyond the TTL
plus clock allowance, and control violations all have explicit rejection cases).
Every accepted transition validates the resulting state against the phase and
proof invariants before it is returned.

Timing mirrors the installed session: 120 s grant lease TTL plus 5 s clock
allowance, 90 s disconnect grace for an established session, 30 s bootstrap
allowance, and 3 s native cleanup past a lease. Timestamps are monotonic uptime
nanoseconds and never move backwards.

Effects cover the runtime contract: persist, launch owners, cancel a start wait,
stop accepting requests, shut down the pair gracefully or immediately, request
native cleanup per rank, close the link, notify an abnormal stop, and arm or
clear lease/bootstrap/disconnect timers.

## Write-ahead snapshot and recovery

When enabled, `DistributedInstalledSession` owns a `ClusterSessionFsmDriver`.
Every accepted transition is encoded as canonical JSON (schema version 1,
64 KiB bound) and written atomically to
`~/.darkbloom/cluster-setup/session-fsm.json` (owner-only `0600` file in a
`0700` directory, temp file + fsync + rename, symlink refused, read bounded and
validated) before its non-persist effects run. A write failure latches the
driver: no later transition or effect is allowed.

On restart the driver validates and loads the snapshot, fences it to the
cluster ID and role, and recovers fail-closed:

- `serving`, `starting`, `draining` or `stopping` recover as `quarantined` with
  unresolved ownership; a new generation is refused until both launched ranks
  prove cleanup and release.
- `prepared` without launched ranks recovers as `released`.
- `idle`, `released` and `quarantined` are retained as written.

The integration records prepare, rank launch, keyed readiness, drain, stop,
failure, release proof and stop-wait completion while the parent runtime keeps
executing the actual shutdown and request path. The switch off path is the
parent code unchanged. To clear a quarantined snapshot after an operator has
verified no owner, worker or epoch remains (for example after
`darkbloom cluster recover`), remove the snapshot file explicitly; provider
startup never infers release. This switch does not change routing, inference or
cache identity.

## Verification boundary

The state machine, snapshot codec/store and driver are CPU-only and tested
standalone. Full provider SwiftPM integration tests, a real two-Mac session, and
hardware qualification are not run in the CPU-only lane and are required before
enabling the switch on a fleet.
