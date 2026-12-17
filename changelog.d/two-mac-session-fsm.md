### Two-Mac session state machine (default off)

Add an opt-in `DARKBLOOM_CLUSTER_SESSION_FSM` explicit lifecycle for two-Mac
sessions: a pure phase/event/effect reducer, a bounded owner-only atomic
snapshot, write-ahead persistence, fail-closed crash recovery into quarantine
until both ranks prove cleanup and release, and LaunchAgent forwarding. The
switch is off by default and the parent session path is unchanged when off.
