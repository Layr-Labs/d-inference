# Two-Mac session state machine

Last updated: 2026-12-16

`ClusterSessionFsm` is a default-off explicit lifecycle for a two-Mac serving
session. It adds a deterministic transition function, a write-ahead per-cluster
snapshot, fail-closed restart recovery, and a small integration adapter used by
`DistributedInstalledSession`. The switch is `DARKBLOOM_CLUSTER_SESSION_FSM`;
unset or any value other than trimmed case-insensitive `1`, `true`, `yes` or
`on` leaves the parent source path unchanged and performs no snapshot IO. Off is
source-path equivalence plus no snapshot IO, not a binary-identity proof.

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
`released`. Missing proof never returns to idle. A new generation must use a new
epoch; reusing the previous epoch is rejected.

## Deterministic transitions and clock rebasing

The reducer is pure: `ClusterSessionFsm.reduce(state:event:policy:)` returns the
next state, an ordered effect list, and a rejection. Rejected events leave state
and effects unchanged. Timing mirrors the installed session: 120 s grant lease
TTL plus 5 s clock allowance, 90 s disconnect grace for an established session,
30 s bootstrap allowance, and 3 s native cleanup past a lease. Timestamps are
monotonic uptime nanoseconds within one boot.

On load, recovery rebases persisted uptime timestamps to the current boot's
clock: `released` clears old deadlines and resets `lastUpdatedAt` to `now`,
`quarantined` resets `lastUpdatedAt`/`stopStartedAt` to `now` and clears old
deadlines, and `idle` resets to zero. This prevents a reboot (where uptime is
smaller than the saved timestamp) from permanently rejecting later events with
`clockRegression`.

## Snapshot, write-ahead launch and recovery

When enabled, `DistributedInstalledSession` constructs a
`ClusterSessionFsmIntegration` around a `ClusterSessionFsmDriver`. Every accepted
transition is encoded as canonical JSON (schema version 1, 64 KiB bound) and
written atomically under the install's cluster setup directory as
`session-fsm-<cluster-hash>.json` (owner-only `0600` file, temp file + fsync +
rename, symlink refused, read bounded and validated) before its non-persist
effects run. Keying by cluster ID keeps a released or quarantined old cluster
from blocking a new cluster setup; a snapshot loaded under the wrong cluster or
role is rejected as an identity mismatch. A write failure latches the driver: no
later transition or effect is allowed.

The integration submits: `prepare` at `start()`; peer-prepared plus
`startRequested` after the follower link is ready and before owners launch;
per-rank launch intent (`rankLaunched`) before each `endpointFactory` call;
keyed readiness for both ranks; request admission/retirement from the tracked
resident request lease; drain/stop/failure through the adapter (including
`waitForStop()`/`shutdown()` and drain before serving); per-rank cleanup and
release proof when the parent proves them; and stop-wait completion.

The driver emits effects (launch owners, cancel waits, stop accepting, pair
shutdown, native cleanup per rank, close link, abnormal-stop notice, timers),
but the current integration's effect handler is observation-only: the parent
`DistributedInstalledSession` continues to execute the actual lifecycle
effects. The effect list is the tested contract for a later dedicated executor.

Recovery is fail-closed:

- `starting`, `serving`, `draining` or `stopping` recover as `quarantined` with
  unresolved ownership, both ranks fenced as launched, and cleanup effects
  requested for both ranks; a new generation is refused by `start()`.
- `prepared` recovers as `released` (launch intent is always persisted before
  an owner factory is called, so an abandoned preparation launched no owner).
- `idle`, `released` and `quarantined` are retained with clock rebasing.

There is no automatic proof-submission path for a recovered quarantined
session. An operator must verify no owner, worker or epoch remains (for example
after `darkbloom cluster recover`) and remove that cluster's snapshot file
explicitly; provider startup never infers release. For a cluster change, the
old cluster's per-cluster file is simply not read; remove it after the same
verification. This switch does not change routing, inference or cache identity.

## Verification boundary

The reducer, snapshot codec/store, driver, adapter lifecycle paths and clock
rebasing are CPU-only and tested standalone. Full provider SwiftPM integration
tests, a real two-Mac session and hardware qualification are not run in the
CPU-only lane and are required before enabling the switch on a fleet.
