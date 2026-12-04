### Task port guard, inert until Apple's entitlement

- A new root helper, `darkbloom-task-port-guard`, answers macOS Endpoint Security's authorization events for a task control port and a task read port. It denies another process either port of the provider or its cluster worker, identified by Darkbloom's team ID and signing identifier, and allows everything else at once. It keeps counts of denials only.
- The guard sends the provider a heartbeat over a root-owned local socket, and each side checks the other's code signature from the connection. Once a guard signed with Apple's Endpoint Security entitlement is installed, a release provider connects to the coordinator only while that heartbeat is fresh. If the heartbeat stops while serving, the provider stops taking new requests, finishes the ones it has and reconnects once the heartbeat returns.
- `darkbloom doctor` adds a `task port guard` check.
- Nothing changes on providers yet: Apple has not granted the entitlement, and releases do not ship or install the guard.
