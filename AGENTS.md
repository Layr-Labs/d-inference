# Darkbloom Provider And Native Runtime

Swift provider (`provider-swift/`), MLX/native runtime (`libs/`), public fixtures, provider
release tooling and the landing site. `make help` lists the build, test and lint targets; docs
start at `docs/README.md`.

- Never commit, push, release or open a pull request without authorization. Production changes
  (releases, model publication, credentials, infrastructure, traffic) need specific human approval.
- Tests never use production services, real accounts or credentials.
- Preserve other contributors' changes in a dirty worktree.
