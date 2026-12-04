### Deadline admission can place a finished row of a chained step (opt-in)

- New, off by default: with `DARKBLOOM_CBV2_DEADLINE_RETIRED_INFLIGHT=1`, a request with a first-token deadline that arrives while a chained decode step is in flight is no longer refused as `deadline_unreachable` (`invalid_in_flight_assignment`) just because that step still carries a row its predecessor already finished. The finished row's launched work is charged to the step and owes nothing further. Every other in-flight inconsistency still refuses.
