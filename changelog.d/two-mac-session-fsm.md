### Two-Mac session state machine (default off)

Add an opt-in `DARKBLOOM_CLUSTER_SESSION_FSM` explicit lifecycle for two-Mac
sessions: a pure phase/event/effect reducer, a bounded owner-only atomic
per-cluster snapshot, write-ahead launch intent, clock-rebased fail-closed crash
recovery that quarantines an unresolved session, an installed-session adapter
for prepare/start/ready/request/stop/proof events, and LaunchAgent forwarding.
The switch is off by default; the parent source path is unchanged and no
snapshot is read or written when off. A recovered quarantined session requires
operator verification and explicit snapshot removal before a new generation.
