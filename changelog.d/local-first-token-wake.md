### Send a local answer's first word as soon as it exists

- A streamed request on this Mac's local API now gets its first token when the
  model produces it. Before, the response waited for a check that ran at growing
  intervals, so the first tokens could arrive up to a quarter of a second late
  and all at once. Answers don't change, a request refused for memory still
  gets its error before the response starts, and requests from the coordinator
  were never held. `DARKBLOOM_LOCAL_HEAD_HOLD_WAKE=0` restores the old timing.
