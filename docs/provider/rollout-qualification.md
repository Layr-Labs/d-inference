# Provider update/rollback and LaunchAgent rollout qualification

> Last updated: 2026-12-18

`scripts/rollout-qualification/run.sh` builds two standalone qualification
harnesses from the repository's real Swift sources and runs them in an isolated
`HOME`. It writes JSON receipts with every scenario, check, command and source
file hash. No installed service, real `~/Library/LaunchAgents` plist, provider
process or `/bin/launchctl` invocation is touched.

## What runs

- **LaunchAgent rollout (`LaunchAgentHarness.swift`)** compiles the real
  `ProviderCore/Service/LaunchAgent.swift` and `LaunchctlControl.swift` with the
  real build identity. `LaunchctlControl.$homeDirectoryForTesting` points every
  plist, log and lock path into a temporary directory; `$runnerForTesting`
  replaces launchd with a scripted state machine that records every command.
  Scenarios cover fresh install, reinstall while loaded, restart loaded /
  installed / missing, stop (persistent disable), restart-after-drain
  (`ExitTimeOut` refresh), uninstall, kickstart-if-loaded, bootstrap/bootout/
  kickstart failure wording, plist environment forwarding parity (exact off
  words, empty verbatim row map, canonical memory availability, mixed-prefill
  single-Mac restriction) and plist inspection helpers.
- **Update/rollback (`UpdateRollbackHarness.swift`)** compiles the real
  `UpdateRecoveryStore`, `UpdateInstallLayout`, `UpdateSession`,
  `UpdateRecoveryState`, `UpdateAtomicFilesystem`, `UpdateProcessLock`,
  `SelfUpdater+Rollback` and `SemanticVersion` sources against an explicit
  temporary install root. Scenarios cover commit + promote + operator rollback
  (tree hash byte-for-byte restore, quarantine, generation advance, canonical
  links, 0600 state, relative manifest paths), installing a newer release after
  quarantine, all refusal paths (no predecessor, busy lock, already rolled
  back, tampered install, tampered predecessor, changed since confirmation)
  and journal replay at every install and rollback fault point. The
  `verifyCodeSignatures: false` test seam is used, so synthetic unsigned apps
  exercise layout/journal logic only.

## Run

```sh
bash scripts/rollout-qualification/run.sh [receipt-output-dir]
python3 scripts/rollout-qualification/test_qualification.py
```

`test_qualification.py` runs the harness and validates the combined receipt:
all scenarios pass, isolation paths stay under the temporary work directory,
only expected launchctl verbs appear, source provenance hashes match the
checkout, and the documented swapped-out staging copy after the
`transactionRemoved` fault is the only leftover.

## Limits / UNRUN

- No real launchd service, GUI session, notarization/LaunchServices
  registration, or real `darkbloom` binary is run.
- Code-signature / Team-ID verification is stubbed and skipped by the
  `verifyCodeSignatures: false` seam; production signature enforcement remains
  covered by the package tests and release qualification.
- Faults are injected through `UpdateRecoveryStore.FaultPoint`; no process is
  actually killed mid-write.
- Stub modules provide only symbols referenced by the tested source files;
  selected key symbols carry their real environment-variable names for the
  parity assertions, while the repository's own package forwarding and
  lifecycle tests remain the authority for the complete switch matrix.
