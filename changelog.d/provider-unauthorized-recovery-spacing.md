### Re-registration after a refused connection: the first try sooner, then at most once an hour

- A provider whose connection the coordinator keeps refusing to route (the blocked readiness verdict `status` and `doctor`
  show) first re-registers 11 minutes plus a random 0 to 10 minutes after the refusal began, past the coordinator's own
  1-, 5- and 10-minute verification retries. Later attempts are at least an hour apart, so a Mac whose cause persists
  re-registers at most once per hour.
- A re-registration still cannot fix a cause outside the connection (an old macOS, a locked keychain, a rejected device
  login); attempts still wait until the provider is idle.
- `DARKBLOOM_UNAUTHORIZED_RECOVERY=legacy` (or `0`, `off`, `false`, `no`) restores the 0.10.22 timing: 15 minutes plus a
  random 0 to 15 minutes, then 30 minutes doubling to 4 hours. The LaunchAgent passes the switch through.
