### Two-Mac cluster link, stop and update hold their limits

- A two-Mac pair's link channel shuts a replaced session down both ways within
  a second of the newer one taking over, instead of reading it until the other
  Mac says goodbye, and keeps at most four replaced sessions winding down per
  edge: a newer session past that is refused and the live one kept.
- The link listener's pending-handshake limit now counts handshake threads: a
  handshake evicted for a newer connection keeps its slot until its thread has
  ended, and the newer connection is admitted then.
- A device profile from the other Mac whose memory figures would overflow when
  summed is refused as contradicting itself, and the sums a plan reads from a
  valid one can no longer overflow.
- `darkbloom cluster stop --service`, `cluster leave`, `cluster pair --forget`,
  `uninstall` and the start that moves a cluster service to its login agent no
  longer go on as if this Mac's cluster service had stopped when it holds its
  lock but no pid file names its process (a service started outside launchd):
  the stop fails and says so, and leaving or uninstalling unpairs nothing.
- The pair's coordinated update checks this Mac's part again just before it
  installs: a part that started or restarted during the drain, or finished
  starting and no longer holds the drain, defers the update to the next slot
  instead of restarting under it. A drain the pair releases before the part
  begins it no longer closes the part's admission, and a drained part that
  takes requests again on its own says so to its supervisor.
