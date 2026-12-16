### LaunchAgent forwarding registry

Provider, SDK, cluster and watchdog environment switches now have one catalog,
`LaunchAgentForwardingRegistry`, with their destination and exact value rule:
verbatim non-empty and off-word forwarding, explicit empty preservation for
`DARKBLOOM_GEMMA4_NAX_ROW_MAP`, reviewed values for
`DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE`, exact `1` opt-ins for the worker
qualification and Gemma drain refinement, restore-only Qwen4 kill switches,
parser-accepted Qwen4 network policy switches, canonical memory availability,
Qwen4 n-gram residency (with its separate residency override forwarded
unchanged), and the single-Mac mixed-prefill entry. `LaunchAgent` and
`WatchdogAgent` derive their allowlists and environments from it.

`LaunchAgentForwardingRegistryTests` pins every switch's foreground and
installed-plist parity, every off word and reviewed value, the watchdog mirror,
and that every forwarded switch is named in the configuration reference. No
forwarding behavior changes.
