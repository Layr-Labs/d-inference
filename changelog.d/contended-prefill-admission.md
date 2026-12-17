### Deadline admission

- Right after a model loads, before its calibration has measured an isolated prefill rate, a request that arrives while the Mac is busy is now priced at the prefill rate measured under that load. If it cannot make its first-content deadline, it is refused at once as `deadline_unreachable` and the coordinator routes it elsewhere. Before, it was admitted without a projection and queued for as long as its deadline allowed.
- This covers a model loaded by a request, and a burst that starts at load. An idle Mac still admits the request and measures the isolated rate from it.
- `DARKBLOOM_CONTENDED_PREFILL_ADMISSION=0` restores the earlier admission; the LaunchAgent forwards it.
