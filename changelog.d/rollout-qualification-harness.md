### Rollout qualification harness for provider update/rollback and LaunchAgent

Add `scripts/rollout-qualification/run.sh` plus standalone LaunchAgent and
update/rollback harnesses and a contract test. The harness compiles the real
`LaunchAgent`, `LaunchctlControl` and update recovery/rollback sources against
temporary install roots and a scripted launchctl runner, runs 16 LaunchAgent
rollout scenarios and 18 update/rollback journal scenarios in an isolated
`HOME`, and emits JSON receipts with source file hashes. No installed service
or real launchd job is touched. Documented in
`docs/provider/rollout-qualification.md`.
