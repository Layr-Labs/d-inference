# Release A Provider Version

> Last updated: 2026-12-22

Build, sign, notarize and publish an explicitly authorized provider artifact.
The pipeline registers its exact official identity through the external platform
API; no backend build or deployment runs here. Source ownership changes do not
authorize releases, infrastructure or hosting changes.

## When To Use

Use `.github/workflows/release-swift.yml` for a production version tag, a
staging publication, or a signed validation bundle. Build, SDK qualification,
signing, R2 staging and publication are separate jobs. Staging/publication
failures retry the retained artifact rather than rebuilding or re-signing it.

A push to `master` that changes the provider or its release tooling publishes a
staging release when the `STAGING_ENABLED` repository variable is `true`
(DBLM-771: staging tracks main). While that variable is unset, a master push
publishes nothing. A `vX.Y.Z` tag publishes production. No path of this workflow
publishes a dev release. DevNet runs the d-inference `dev` branch from end to
end: its dev releases come from `.github/workflows/release-dev-branch.yml`.

`.github/workflows/release-swift.yml` is the thin caller that routes each trigger
to at most one environment lane. The reusable `.github/workflows/release-qualify.yml`
runs the SDK qualification with no secrets first; then the reusable
`.github/workflows/release-provider.yml` runs the resolve, build, signing, R2
staging and publication chain for one environment. To find the newest dev release, read
`https://api.dev.darkbloom.dev/v1/releases/latest`.

For `0.11.3` over `v0.11.2`, review the [release notes](../releases/provider-v0.11.3.md)
and the [changelog](../../CHANGELOG.md). Before publishing, update a test Mac from the
signed `v0.11.2` to the exact signed artifact and back with `darkbloom update --rollback`,
and serve Qwen4-35B-A3B and Gemma 4 from the same home folder on each version.

For `0.11.2` over `v0.11.1`, review the [release notes](../releases/provider-v0.11.2.md)
and the [changelog](../../CHANGELOG.md). Before publishing, update a test Mac from the
signed `v0.11.1` to the exact signed artifact and back with `darkbloom update --rollback`,
and serve Qwen4-35B-A3B and Gemma 4 from the same home folder on each version.

For `0.11.1` over `v0.11.0`, review the [release notes](../releases/provider-v0.11.1.md).
It is one tokenizer fix with the SDK and MLX of `v0.11.0`. Before publishing, serve
the exact signed artifact through its network path, not only through the local API,
and confirm that Gemma 4 writes `#` in plain text, in a tool call and in a JSON
answer. Signed `v0.11.0` must fail the same check.

For `0.11.0` over `v0.10.28`, review the [changelog](../../CHANGELOG.md) and
[provider v0.11.0 release notes](../releases/provider-v0.11.0.md). Before tagging
`v0.11.0`:

- Deploy coordinator `v9`+`v10` prompt normalization support before promoting
  `v0.11.0` providers so `darkbloom-request-normalization-v10` and existing `v9`
  providers earn prefix-cache credit across the rollout window.
- Confirm the pinned `libs/mlx-swift-lm` SDK commit
  `4d63a7363848fe379e39a39be368c4934a1bcd97` ([Layr-Labs/mlx-swift-lm#690](https://github.com/Layr-Labs/mlx-swift-lm/pull/690),
  preserving `2e91426e` `#678` committed structured-stream
  handling and `nullable: true` JSON schema support alongside `#594` token-ID
  bounds, `#623` embedded Metal sources, and qualified SDK optimizations) is
  reachable upstream and keep that exact pin.
- Leave the CBv2 allocator governor unset for default-path qualification:
  measured 6–8% B4 decode and 10% cold 64K TTFT cost on M5 Ultra; opt in with `DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR=1`.
- Complete the full `0.11.0` verification gates (`DevNet` `v9`/`v10` 3-cell
  matrix, Studio `G`, `G-MAIN`, `S`, `P`, `G12`, `Watchdog`, and signed
  `validation_only=true` build on the merged `master` commit).
- Land the dedicated dual-certificate signing-pin commit (appending the
  replacement Developer ID Application 40-hex SHA-1 alongside
  `95b67556e04653f56ba5411d20d33dd263ef6e2a` and bumping
  `FanIPC.helperVersion` to `"4"`) before signing the production release; keep
  signing `v0.11.0` with the current certificate and never revoke it.

For `0.10.28` over `v0.10.27`, review the [structured Chat release notes](../releases/provider-v0.10.28.md).
Before tagging, verify that SDK `2e91426ed71a802ff7dd13d636df59b861c16201` is available upstream
and that the signed provider build finishes a committed structured stream while rejecting the
same invalid answer on a non-streaming request.

`ProviderCore.version` was prepared as `0.10.27` over `v0.10.26`. Review the
[changelog](../../CHANGELOG.md) and [release notes](../releases/provider-v0.10.27.md).
Confirm the pinned SDK commit `ad33bde1328542b0f7804a5120a219c18676c9cb` is reachable
from upstream `main`, keep that exact pin, and verify the tested provider merge tree
and signed validation build on `master` before tagging. See the publication approvals below.

`ProviderCore.version` was prepared as `0.10.26` over `v0.10.25`. Review the
[`v0.10.26` changelog entry](../../CHANGELOG.md) and
[provider release notes](../releases/provider-v0.10.26.md) for Gemma 4 tool-call checks and
Qwen4-35B-A3B prompt scheduling, the M5 Max and M5 Ultra Qwen4 concurrent decode policy
(`DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=2` when unset, measured on A3B and also affecting
Flash-Next; SDK defaults `4` for A3B `qwen4_moe` and `5` for Flash-Next and other Qwen4
targets; service rollback `=4` for A3B and `=5` for Flash-Next) and opt-in Inkling
validation. The candidate SDK pin includes fixed-grid finishing claims in first-token forecasts.
Confirm the reviewed SDK revision is available from the upstream release history before tagging.

Before tagging `v0.10.26`:

- Require full CI on the final preparation head, including provider and cluster tests, Release Integrity,
  documentation checks and SDK 27 qualification. Record the run links in the preparation PR.
- After merge, verify the release commit on `master`, the version, the complete prepared tree and
  the production build default. Run signed validation on that commit. Stop if validation fails or
  `master` moves. Only the validated commit may be tagged.
- Verify the actual build checkout, including each nested library at its immediate parent's pinned
  revision. Require clean inputs throughout. Compare the signed, notarized artifact's checksum with
  the published bytes. A failed publication resumes from the retained artifact.

### Previous preparation: v0.10.25

`ProviderCore.version` is prepared as `0.10.25` over `v0.10.24` (`5cd98b408e938839c2c2b4677d3985f3070ff6c3`), with the
changes listed in the [`v0.10.25` changelog entry](../../CHANGELOG.md) and its release notes
([`docs/releases/provider-v0.10.25.md`](../releases/provider-v0.10.25.md)): the serial-number fallback reads the
language-independent JSON key, the Autopilot start prompt says Autopilot downloads models, a Qwen4-35B-A3B request that
asks for logprobs without a thinking control uses the no-thinking prompt, a busy Mac's contended prefill rate has a
floor before a model has an isolated rate of its own (`DARKBLOOM_TTFT_RATE_FLOOR`), and each deadline decision names the
rule that priced its prefill rate. A model the operator downloads while the provider runs joins Autopilot without a
restart (`join_operator_downloads`).

Before tagging `v0.10.25`:

- The release branch is `v0.10.24`'s release commit, `master`'s head, plus one signed commit per change and the
  Prepare; it merges into `master` as one squash commit, and `master` takes no other change until the tag.
- The release tooling signs a validation build and a release only from `master`
  (`scripts/provider_release_resume/api.py`): the pull request merges first, the signed validation build
  (`validation_only`) runs on that `master` commit, and the tag goes on the same commit. The publication's one `prod`
  approval waits until that validation build has passed on the tagged commit.
- Full CI green on the pull request's final head, with the `run-ci` and `run-release-ci` labels (the provider tests and
  the SDK 27 release and qualification jobs); no run is waived.
- Coordinator order: the coordinator's logprobs floor is deployed before Qwen4-35B-A3B's catalog row lists logprobs, and
  the coordinator change that stores `prefill_rate_source` (with `floor`, `contended_size` and `fleet_floor`) is
  deployed before anything relies on that key.
- The contended-rate floor goes through an owner-run canary, judged by our formal check, before any publish; the
  publish default and the shipped per-chip table are the owner's decision.
- The tagged commit is on `master` and verified, holds `ProviderCore.version` `0.10.25`, keeps the plain-build
  default `prod`, holds the GitHub release notes
  ([`docs/releases/provider-v0.10.25.md`](../releases/provider-v0.10.25.md)), and its `changelog.d/` holds only
  `README.md`.
- Rollback: no rollback release is staged in advance; the updater refuses a release older than itself, so a rollback
  goes forward by version. `darkbloom update --rollback` puts back `0.10.24` on a Mac that updated from it.

The `v0.10.24` preparation, kept as its record: `ProviderCore.version` was prepared as `0.10.24` over `v0.10.23`
(`6525eb9c89e4c58d5dfbd0c192e3bfb9deb82cab`), a hotfix with the changes listed in the
[`v0.10.24` changelog entry](../../CHANGELOG.md) and its release notes
([`docs/releases/provider-v0.10.24.md`](../releases/provider-v0.10.24.md)): a release build reads the Secure Boot
setting in every language macOS reports it in, a provider held for boot security looks for a newer release while it
holds, and the attestation challenge's security reads each get at most 5 seconds. `v0.10.24` was
[published on 2026-12-09](https://github.com/Layr-Labs/d-inference/releases/tag/v0.10.24) from
`5cd98b408e938839c2c2b4677d3985f3070ff6c3`.

The `v0.10.23` preparation, kept as its record: `ProviderCore.version` was prepared as `0.10.23` over `v0.10.22`, with the changes reviewed for this release and listed in
the [`v0.10.23` changelog entry](../../CHANGELOG.md): Qwen 3.5 9B reads a null-only tool parameter as null by default, a
provider re-registers sooner after a refused connection, then once an hour, an opt-in tool schema passthrough, and the
provider-hardening set and Qwen4 35B A3B support merged to `dev`: platform restrictions on every shipped executable, release-build serving checks
(macOS 26.4 or later with System Integrity Protection on, readable boot settings, the service-lookup check, the app
bundle signature, the coordinator certificate pin in process), identity and cache keys in a key-epoch keychain group,
cache keys kept in memory, the cluster worker's launch constraint and start checks, and release-lane read-backs.
On top of those come Inkling 2 Mini's tool-call guards (a repeated identical call ends the response, on by default; the `auto`
tool grammar off by default), GPT-OSS calls to undeclared functions refused instead of redirected, a `length` finish
for an Inkling 2 Mini tool-call response the token limit cut, Gemma 4's retry of a refused `auto` call (on by default),
and padded sealed response chunks with a sealed-only prefix-cache scope.

Before tagging `v0.10.23`:

- Required order: the coordinator goes first. The coordinator change for this release pins the provider contracts
  snapshot to this release's pushed head and sets `LatestProviderVersion` to `0.10.23` (the production image takes its
  provider version from that snapshot); it merges at that head with CI green, and the production coordinator deploys
  before the tag, its rollback state recorded first. The tag waits until the production coordinator reports provider
  version `0.10.23` and its build commit. If the release head moves after the snapshot commit, a new snapshot commit
  goes on top before the coordinator change merges. The production coordinator (api.darkbloom.dev) also keeps reading
  sealed terminal fields, as for `v0.10.22`; never roll a coordinator back below either. A `0.10.23` provider behind a
  coordinator that does not send sealed cache scopes serves network requests without prefix-cache hits.
- Full CI green on the release PR's final head (every required job, the full provider suite of the release
  preparation run, SDK 27 qualification, Release Integrity, Docs Lint with its contribution-rules check); no run is
  waived. The release branch is `master` (`v0.10.22`) plus the three changes' commits, their fragments and the merges
  that join them (as reviewed, to `e0a100f610d6b1fd5bbf0a2392494d70cee2e3c2`), TWO signed commits `d4b53e91ddd1db199ca03a5b03de6f25b8ee12f2` and
  `a71289aecc4ded752742799252e42e03a32babdb` that pick, in `dev` merge order, the hardening set's integration merge `82f141b5e4c2e08c3cc7b0df2e183b8ed6074272` and the Qwen4 provider
  merge `0ad276ec1157897db84ca0dd6561e95fff5381ad` (`cherry-pick -x -m 1` each), the first Prepare, a docs-only commit
  (`078b094a04922bb9809c7a002d1eaf72d0902658`), then, signed, ten commits from the reviewed Inkling 2 Mini and GPT-OSS
  tool-call patches, one commit each for `dev` pull requests #2901 and #2919 (re-anchored on those), and this Prepare
  update. No other `dev` change is picked.
- Defaults that change: Qwen 3.5 9B's `DARKBLOOM_TOOL_ARGUMENT_NULLS` is on, as for Qwen 3.6 35B and Qwen 3.5 35B
  (`=0` turns it off for every model); re-registration after a refused connection waits 11 minutes plus a random 0 to
  10 minutes, then at least an hour between attempts (`DARKBLOOM_UNAUTHORIZED_RECOVERY=legacy` restores the `v0.10.22`
  timing; the LaunchAgent passes it through). `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH` is off by default. Inkling 2 Mini's
  repeated-call guard (`DARKBLOOM_INKLING_REPEAT_CALL_GUARD`) and Gemma 4's `auto` call retry
  (`DARKBLOOM_GEMMA_AUTO_CALL_RETRY`) are on (`=0` turns each off); an Inkling 2 Mini `auto` tool-call response the token
  limit cut finishes `length` (`DARKBLOOM_LENGTH_FINISH_WITH_CALLS`); Inkling 2 Mini's `auto` tool grammar stays off; a
  GPT-OSS call to an undeclared function fails with `undeclared_name` (HTTP 422).
- Release-build serving checks, no switch: a release build serves the network only on macOS 26.4 or later with System
  Integrity Protection on (Apple's platform restrictions applied by the kernel), only when it can read Secure Boot and the
  authenticated-root setting (else it stops until `darkbloom restart`), only with the service-lookup check on, and only
  when its app bundle's signature verifies. Macs that fail a check stop serving after the update.
- Coordinator certificate pin: release builds check the coordinator's certificate chain against the pinned authorities
  in process. Before tagging, confirm the pins cover the production and staging coordinators' chains and the backup
  issuer; a wrong pin stops every provider.
- Key epoch 2: the first start creates a new Secure Enclave key and new cache and link keys in the epoch's keychain
  group and deletes the old ones unread. Each Mac registers a new key once (the same machine where its App Attest key
  continues), its SSD cache starts empty once, and pairs pair again. The provisioning profile must grant the team's
  keychain groups; the release and signing-validation lanes check it.
- Toolchain: `mise.toml` `swift = "6.4.2"`, `release-provider.yml` sets `DARKBLOOM_PROVIDER_TOOLCHAIN: release` and
  asserts `build_sdk_version == '27.2'`; the release build runs `scripts/check-provider-weak-imports.py`. The release
  workflows change in this release (the read-back of every executable and the launch-constraint checks).
- Pins: `libs/mlx` `72dffa2dbbdce95601fd84f5e8b6d7b4ec97a11b`, `libs/mlx-swift` `b1c94d29c5ddff16838fdc25b83fbe8fde48b3e8`
  unchanged from `v0.10.22`, and `libs/mlx-swift-lm` `0abe55cab0bcc5227510dc30e73a344fd617296e`, the fork's `main` at its merge of the Qwen4 integration
  (check `git rev-parse v0.10.23:libs/mlx-swift-lm`). Compare the packaged Metal library and
  application inventory with the manifests for this exact build.
- Cluster runtime facts: run the release's facts step read-only on the exact tag
  tree; compare the model, grant and qualification counts with the verified facts for this tree.
- Catalog room: read the cluster approval counts before publication. A release is left out past 64 approvals, 64
  pair grants, 256 parity qualifications or 90 days, and pairs still on a release that is left out stop serving
  through Darkbloom until they update.
- The release is signed by a listed certificate (`DarkbloomSigningIdentity.certificateSHA1s`;
  the workflow fails closed otherwise). The listed certificate can't sign after 2027-02-01: a
  release listing its replacement is due by mid-January 2027 ("Signing Certificates" below).
- Publication gate: before the tag, the `prod` environment must require the approval of one of its two required reviewers; the tag's run then
  builds, signs, notarizes and stages, and waits before its publish job.
- Before the tag also: a smoke test of the signed candidate on a test Mac and the signing run with the real
  provisioning profile, each recorded.
- Rollback: no rollback release is staged in advance. If `v0.10.23` must be rolled back, a `v0.10.24` that carries
  `v0.10.22`'s code is built from the revert runbook and published only on the approval of one of the `prod` environment's required reviewers. The updater of
  `v0.10.23` refuses any release older than itself, so a rollback goes forward by version (`v0.10.24`); `darkbloom update
  --rollback` is exempt. A rollback to `v0.10.22`'s code (key epoch 1) gives each Mac new keys and an empty cache once
  more, and pairs pair again.
- The tagged commit is on `master` and verified, holds `ProviderCore.version`
  `0.10.23`, keeps the plain-build default `prod`, holds the GitHub release
  notes ([`docs/releases/provider-v0.10.23.md`](../releases/provider-v0.10.23.md)),
  and its `changelog.d/` holds only `README.md`.

After publish: `dev` takes this release's changes from the `v0.10.23` commit in a sync
pull request. Set the GitHub release body
from those notes only if the release run did not.

`v0.10.23` was [published on 2026-12-08](https://github.com/Layr-Labs/d-inference/releases/tag/v0.10.23)
from `6525eb9c89e4c58d5dfbd0c192e3bfb9deb82cab` (notes:
[`docs/releases/provider-v0.10.23.md`](../releases/provider-v0.10.23.md)),
`v0.10.22` was [published on 2026-12-05](https://github.com/Layr-Labs/d-inference/releases/tag/v0.10.22)
from `848b9ee2234560e707449b558c4fbc09a078aabd` (notes:
[`docs/releases/provider-v0.10.22.md`](../releases/provider-v0.10.22.md)),
`v0.10.21` was [published on 2026-12-04](https://github.com/Layr-Labs/d-inference/releases/tag/v0.10.21)
from `ef7902215ab4e6701944266eb972104f8d238b2e` (notes:
[`docs/releases/provider-v0.10.21.md`](../releases/provider-v0.10.21.md)),
`v0.10.20` was [published on 2026-12-03](https://github.com/Layr-Labs/d-inference/releases/tag/v0.10.20)
from `2ac8691a3e37b02c78ab7c8ced1567f4a32df9fb` (notes:
[`docs/releases/provider-v0.10.20.md`](../releases/provider-v0.10.20.md)),
`v0.10.19` was [published on 2026-11-25](https://github.com/Layr-Labs/d-inference/releases/tag/v0.10.19)
from `ebda1f79838cd170da45f89ed0caea901124908f` (notes:
[`docs/releases/provider-v0.10.19.md`](../releases/provider-v0.10.19.md)),
`v0.10.18` was [published on 2026-11-25](https://github.com/Layr-Labs/d-inference/releases/tag/v0.10.18)
from `0174ccf83e26fb0d62245ec3bb17afb8b86474f1` (notes:
[`docs/releases/provider-v0.10.18.md`](../releases/provider-v0.10.18.md)),
`v0.10.17` was [published on 2026-11-21](https://github.com/Layr-Labs/d-inference/releases/tag/v0.10.17)
from `568ed5b75cd557c0cf2e2bba0aa5028b23246a0c` (notes:
[`docs/releases/provider-v0.10.17.md`](../releases/provider-v0.10.17.md)),
`v0.10.16` was [published on 2026-11-19](https://github.com/Layr-Labs/d-inference/releases/tag/v0.10.16)
from `e13592e9034479d0f62802e0e917a5a41c73e077` (notes:
[`docs/releases/provider-v0.10.16.md`](../releases/provider-v0.10.16.md)),
`v0.10.15` was [published on 2026-11-18](https://github.com/Layr-Labs/d-inference/releases/tag/v0.10.15)
from `a19fe108158259a7077ca20bbfa62400028a2952` (notes:
[`docs/releases/provider-v0.10.15.md`](../releases/provider-v0.10.15.md)). Publication does not
establish that every optional feature or environment has been activated.

## Prerequisites

- Explicit human authorization to release reviewed source. Production requires
  a verified signed annotated version tag in reviewed `master` ancestry; dev,
  manual and unsigned-build recovery runs use trusted `master`.
- Green release-integrity, provider, SDK, public-fixture and documentation gates.
  Private platform compatibility qualification remains separately owned; fixed
  public vectors do not execute the private implementation.
- Platform-owner confirmation that the updated `POST /v1/releases` persistence
  semantics are deployed before publication. All serving/rollback coordinators
  must preserve durable official identity and revocation. Do not perform the
  backend deployment here; use the platform's current source/runbooks.
- The signing, notarization, R2 and scoped release credentials of the lane's
  [GitHub environment](#github-environments). Do not change the shared signing
  or publication settings or provision new keys as part of this procedure
  without separate approval.
- The lane's release OIDC audience: the repository variable
  `<LANE>_RELEASE_OIDC_AUDIENCE`, equal to the lane coordinator's
  `EIGENINFERENCE_RELEASE_OIDC_AUDIENCE` ([release OIDC token](#release-oidc-token)).
  The coordinator qualifies the build only with the token that
  `publish-release` mints with it.

Resolution executes trusted `master` policy and pins downstream checkouts to the
verified SHA. Production publication rechecks the signed tag, target and current
`master` ancestry immediately before registration; a withdrawn tag cannot
publish after that check. An environment approval does not replace human release
authorization.

CI establishes official artifact identity, not proof that runtime Apple APIs work.
Per-release physical hardware smoke and manual admin build approval are not
publication prerequisites. Runtime Apple proof, receipt verification, official
CodeDirectory/runtime hashes, current security evidence and permanent revocation
remain enforced.

### GitHub environments

The three jobs of `.github/workflows/release-provider.yml` that read a secret
(`build-and-release`, `stage-release`, `publish-release`) name a GitHub
environment of the lane: signing and staging name
`needs.resolve-env.outputs.build_environment`, publication
`needs.resolve-env.outputs.deployment`. They differ only for a publishing
production release: it signs, notarizes and stages in `prod-build`, which
admits `master` and `v*` tags, as `prod` does, and has no reviewers, so the tag
runs them by itself, and it publishes in `prod`, whose one approval releases it
to every provider. GitHub applies the named environment's deployment branch and
tag policy and its required reviewers before the job starts, and the job reads
the environment's secrets. A job that names an environment with required
reviewers waits for its own approval. No other job of the lane names an
environment or reads a secret.

| Environment | Lanes | Refs the lane runs on | Secrets it holds |
|---|---|---|---|
| `prod-build` | Signing and staging of a production release and of its recovery (`build-and-release`, `stage-release`); no required reviewers | `refs/heads/master`, tags `v*` | None yet: the jobs read the repository-level secrets, as `prod`'s do today. Its own copies, when they move: the five Apple secrets, `PROD_R2_*` and `PROD_COORDINATOR_URL` (or the unprefixed ones), never `PROD_RELEASE_KEY` or `RELEASE_KEY`, which only publication in `prod` uses |
| `prod` | Publication of a production release and recovery; the signed validation build (`validation_only`); `provider-signing-validation.yml` (job `signing`); the desktop release (jobs `sign`, `sign-dmg`, `publish`) | `refs/heads/master`, tags `v*`, tags `desktop-v*` | The five Apple secrets; `PROD_*` or the unprefixed publication secrets |
| `staging` | Staging release | `refs/heads/master` | The five Apple secrets; `STAGING_*` |
| `dev` | Dev-branch release; the signing of a pen-test release (`environment=pentest`) | `refs/heads/dev` | The five Apple secrets; `DEV_*` |

The five Apple secrets are `APPLE_CERTIFICATE_P12`,
`APPLE_CERTIFICATE_PASSWORD`, `PROVISIONING_PROFILE_BASE64`, `APPLE_ID` and
`APPLE_APP_PASSWORD`. Every lane signs with the same Developer ID, so each
environment that signs holds its own copy. A dev lane that does not publish is
the validation build, which runs on `master` and therefore uses `prod`; any
lane either expression does not recognize uses `prod` too.
`scripts/test-provider-release-pipeline.py`
(`test_every_job_that_reads_a_secret_names_the_lanes_environment`) pins both
expressions (`prod-build` only for a publishing production lane) and that
exactly the three secret-reading jobs name an environment.

YAML checks in a workflow do not restrict a workflow file on another ref; the
environments' deployment policies and the repository's branch and tag rules do.

Approvals and timing:

- `prod` lists at least two people as required reviewers; any one of them
  approves a job, and nobody approves a run they started themselves
  (`prevent_self_review`). Each job that names the environment waits for its
  own approval, so a production release asks once, for publication, and the
  signed validation build once, for its signing.
- The products handed from one job to the next (the unsigned provider, the
  desktop app's unsigned, signed and packaged copies, the validation build's
  input) are kept for 7 days. A job approved later than that can't download
  them; start a new run instead.
- Publication joins the group `provider-publication-<environment>` without
  cancelling a running publication, but GitHub keeps only one pending job per
  group: a newer run waiting for approval replaces an older one that is still
  waiting.

| Secret | Purpose |
|---|---|
| `DEV_R2_ACCESS_KEY_ID` / `PROD_R2_ACCESS_KEY_ID`, `DEV_R2_SECRET_ACCESS_KEY` / `PROD_R2_SECRET_ACCESS_KEY`, `DEV_R2_ENDPOINT` / `PROD_R2_ENDPOINT`, `DEV_R2_BUCKET` / `PROD_R2_BUCKET` | Upload the immutable bundle and latest aliases |
| `DEV_R2_PUBLIC_URL` / `PROD_R2_PUBLIC_URL` | CDN origin; must match the platform's `EIGENINFERENCE_R2_CDN_URL` |
| `DEV_COORDINATOR_URL` / `PROD_COORDINATOR_URL` | Registration target |
| `DEV_RELEASE_KEY` / `PROD_RELEASE_KEY` | Scoped `POST /v1/releases` credential matching `EIGENINFERENCE_RELEASE_KEY` |
| Unprefixed `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_ENDPOINT`, `R2_PUBLIC_URL`, `COORDINATOR_URL`, `RELEASE_KEY`; variable `R2_BUCKET` | Legacy fallback only when the prefixed value is empty |
| `APPLE_CERTIFICATE_P12`, `APPLE_CERTIFICATE_PASSWORD` | Developer ID Application certificate, Eigen Labs, Inc. (`SLDQ2GJ6TL`), imported into a [temporary keychain](#signing-key-lifetime). It must be a listed [signing certificate](#signing-certificates) |
| `PROVISIONING_PROFILE_BASE64` | Embedded profile, including `aps-environment=production` |
| `APPLE_ID`, `APPLE_APP_PASSWORD` | Apple notarization |

The [pinned platform configuration reference](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/server_config.go)
documents the release key/CDN contract; a missing CDN configuration returns
`503 not_configured`. Pinned platform references below preserve historical
contracts and are not evidence that a live deployment implements the latest
automatic-registration semantics.

## Archive Extraction Permissions

Installer and self-update archive extraction use a child-local `umask 022` so
ordinary release modes, including the fan helper's required `0755`, survive a
provider started with `umask 077`. The caller's private-state mask is unchanged.
Hash, signature, runtime-capability and atomic replacement checks still run;
extraction does not enable tar's full-permissions or unsafe-path options.
Coordinate the platform-served installer snapshot separately before publication.
The installer's `configure_device_verification` downloads no profile; a
refreshed platform snapshot carries that wording.
The served installer still names `darkbloom enroll`, so that hidden command keeps
running (`provider-swift/Sources/darkbloom/EnrollCommand.swift`).

The release sets these modes before signing. `scripts/provider-signing-validation.py`
`stage` (`copy_executable`) gives the CLI, the enclave and fan helpers and both
cluster helpers mode `0755`, whatever mode the build left: a build under
`umask 077` leaves its products `0700`. `unpack` (`check_executable_modes`)
refuses an unsigned app in which any of them, or any other Mach-O file in the
app, is not a regular file with mode `0755` exactly. The signing job copies the
unpacked app with `cp -pR`, so its own umask cannot change a mode, and runs
`provider-signing-validation.py executable-modes` on the copy before the
unsigned smoke and signing.

## Steps

### 1. Check Source And Artifact Version

Update `ProviderCore.version` in
`provider-swift/Sources/ProviderCore/ProviderCore.swift` only for an authorized
release. The tag, source version and built binary must agree. Coordinate any
platform version/installer snapshot separately; no local backend constant or
installer-embedding check is a provider release input.

```bash
./scripts/check-release-version.sh
```

The script accepts an optional expected tag/version and reported binary string;
both must match the source. Retained-build recovery reads the original provider
source against its signed tag, not a backend display fallback. A missing latest
release row or stale platform snapshot is not fixed by silently bumping the CLI.

### 2. Compile Selected Changelog Fragments

Run `make changelog-check`, then preview selected fragments:

```bash
python3 scripts/changelog.py render --version X.Y.Z --date YYYY-MM-DD NAME.md ...
```

Names are basenames under `changelog.d/`; omitting them selects all pending
notes. Review tag-bound source inclusion, insert the rendered section above the
previous release in `CHANGELOG.md`, and remove only those fragments in the
release-preparation commit. Rendering itself neither edits history nor consumes
notes. Ordinary PRs never regenerate the root history; see
[contribution guidance](../../CONTRIBUTING.md#changelog-entries-with-less-merge-contention).
The pipeline takes its registered `changelog` from the annotated tag message,
not `CHANGELOG.md`; derive that message from the reviewed release entry. Keep
it to a short summary: the release API refuses registration bodies above
64 KiB, and that refusal comes only after signing and notarization.
`release_changelog` in `scripts/provider-release-publication.py` removes only
Git's identified signature suffix and trims outer whitespace. Internal line
breaks and paragraph spacing remain unchanged. The GitHub release page, unlike
the registered `changelog`, shows the whole `CHANGELOG.md` section of the tag
and every pull request of the release
([GitHub release notes](#github-release-notes)).

### 3. Merge And Verify Release Preparation

Open the authorized release PR and require the retained component gates.

**Full CI on the release head.** Before the release PR is approved and before
tagging, run the complete CI (every provider and cluster lane, SDK 27
qualification and Release Integrity) on the release PR's final head, and on
`dev` at the commit the candidate was cut from. Every required job must pass.
A failing job is fixed or re-run until it passes; a release isn't tagged on a
red run, including one whose failure looks unrelated to the release. Record
the run links in the release PR.
Before tagging, either let the daily **SDK 27 release preparation** schedule
(`47 6 * * *` UTC, gated on `provider-swift/**` and `libs/**` changes since the
last green run) finish on `master`, or manually dispatch
`.github/workflows/provider-release-cache.yml` on `master`. It runs optimized
compilation and SDK qualification on separate `blacksmith-12vcpu-macos-27`
runners with no signing/publication secrets. A pull request runs it only when
the one-shot `run-release-ci` label is added. PR caches remain PR-scoped and do
not seed `master`. Only pull-request runs can use Darkbloom Sandboxes, under
[CI runner routing](../developer/build.md#ci-runner-routing); `master` and
dispatched runs always use these Blacksmith runners. A pull-request run on a
Darkbloom Sandbox that the plane gave no Darkbloom cache skips every cache step
of `.github/actions/provider-release-build`, so it builds cold
([CI caching](../developer/build.md#ci-caching)). The release workflows skip
every cache step and always build cold: a routed job of the branch can write
any cache key that a release would restore
([release qualification on Darkbloom](../developer/build.md#release-qualification-on-darkbloom)).
So the warmed caches speed up pull-request and CI builds only.

The qualification lane prepares the bounded MiMo HTTP image fixtures before
the full provider suite, including on cache hits. Keep that preparation as a
separate step so its environment reaches the tests. See the
[fixture recipe](../developer/test.md#mimo-regression-fixtures) for local runs.

In release preparation, inspect each **SDK 27 build cache** summary and actual restore key. Compatible
prefix hits are useful even when the exact-hit output is false. Compiler, SDK,
dependency, checkout-path, environment or recipe changes require new compatible
products. The Metal compiler must execute successfully; a downloaded but
unregistered component is insufficient. See the
[local cache/toolchain contract](../developer/build.md#sdk-27-release-builds-and-caches)
and [SDK tests](../developer/test.md#sdk-27-release-qualification).

Caches can be saved after successful compilation even when later tests fail;
that does not authorize publication. GitHub caches are immutable and
[branch/tag scoped](https://docs.github.com/en/actions/using-workflows/caching-dependencies-to-speed-up-workflows#restrictions-for-accessing-a-cache).
Measure restore/save and full-job times; quotas can serialize the two lanes.

### 4. Tag And Push Production Source

Only after authorization, tag the reviewed merged source with its matching version:

```bash
git switch master
git pull --ff-only
git tag -s vX.Y.Z -m "vX.Y.Z - <one-line theme>

<reviewed release notes>"
git push origin vX.Y.Z
```

Substitute the actual version; `vX.Y.Z` is not a literal tag to publish. The
workflow accepts `v*.*.*` but rejects `-dev.` tags and retired `-swift` aliases.
`scripts/resolve-provider-release.sh` checks exact provider version parity before
job outputs, and trusted-source verification precedes secret-bearing jobs.
Never move an existing release tag to repair a failed run.

**Approvals.** The run that the tag starts builds, qualifies, signs,
notarizes and stages by itself (`build-and-release` and `stage-release` run in
`prod-build`), then stops once, before `publish-release`, for an approval in
the `prod` environment: open the run in Actions and use **Review
deployments**. One of `prod`'s required reviewers approves it, and it
must be someone other than the person who pushed the tag or started the run
(`prevent_self_review`); there is no administrator override. Line up a second
person before tagging. Approve publication within 7 days of the build, the
lifetime of the artifacts handed between the jobs; after that, start a new run.
A newer run waiting for the same environment's publication replaces an older
one that is still waiting. The signed validation build and
`provider-signing-validation.yml` wait once, for their signing job. See
[GitHub environments](#github-environments).

### 5. Select Staging Or Validation Mode When Needed

A push to `master` starts a staging release when the `STAGING_ENABLED`
repository variable is `'true'` and the push changes a path in the caller's
`on.push.paths` list: `provider-swift/**`, `libs/**`, the release caller, the
reusable workflow, the build action, or a script that the release runs. The
trigger, not an input, selects the lane: the caller's `staging` job calls
`release-provider.yml` (the job is skipped while `STAGING_ENABLED` is unset). A
plain matrix cannot carry each lane's artifact id and digest across the
dependent jobs, which is why each lane is a separate call of the reusable
workflow. Path filters do not apply to tags, so tags publish production as
before. One staging release runs at a time (the caller's `release-staging`
group); a running release always completes, and when more merges arrive only
the newest waiting run continues.

A master push does not publish a dev release, and the dispatch has no `dev`
environment choice. The caller's `dev` job runs only for a dispatched signed
validation build (below), and `scripts/resolve-provider-release.sh` refuses a
dev publication from master and a master push routed to dev. DevNet gets its
provider releases from the d-inference `dev` branch through
`.github/workflows/release-dev-branch.yml`.

The source gate on `master` admits a push to `dev` for the `dev` environment
only. `verify_workflow_source` (`scripts/provider_release_resume/api.py`)
requires a GitHub-verified commit on `dev` ancestry and refuses `staging`, `prod`
and a missing environment. `resolve-env` runs this gate from `master`, and then
runs `scripts/resolve-provider-release.sh` from the pushed commit. The resolver
stamps `X.Y.Z-dev.branch.N` (`N` is the run number). It refuses a dev push routed
to another environment and a push from any other branch. A dev build signs with
the same Developer ID as staging and prod.

Before upload, `build-and-release` checks the final archived app against the
designated requirement of the provider self-updater
(`DarkbloomCodeSignature.designatedRequirement`): Apple anchor, identifier
`io.darkbloom.provider`, team `SLDQ2GJ6TL` and a listed
[signing certificate](#signing-certificates). A build signed by any other
certificate fails this check and is not uploaded. A dev build meets the same
requirement as a production build, so only the production registration and the
production release key keep a dev build out of production. The installer
(`scripts/install.sh`, `DARKBLOOM_DESIGNATED_REQUIREMENT`) holds every version,
dev and staging included, to the same requirement.

It also starts every executable in the final archived app as a launchd job
(`launchctl submit`) with `--report-startup-hardening`
(`scripts/check-platform-restrictions.sh --signed`). The executables are not a
fixed list: they are every file `bundle-entitlements` holds to the executable
rules (today `darkbloom`, `darkbloom-enclave`, the fan helper, the cluster
worker and planner), enumerated the same way
(`scripts/provider-signing-validation.py bundle-executables`), so one added
later is read back too. `bundle-entitlements --record` writes the executables it
checked; before starting any of them, the read-back fails when the final app
has none or does not hold exactly those (none added, none gone).
The cluster worker, whose parent launch constraint lets only the provider
start it (`provider-signing-validation.py launch-constrained`), is the one
exception. The script first runs an ad hoc control carrying the same
constraint. Where the kernel refuses the control, the worker must be refused
the same way (exit 137, no output) and is not read back; where the control
runs (launch constraints are not enforced there), the worker is read back like
the others. The script prints which it did.
It then fails unless each one's
record says `"platform_restrictions":true`: the kernel runs it under Apple's
platform restrictions (Mach IPC policy level V1 or later, not relaxed), not only
its signature asking for them. Each record must also show the release serving
gate's facts: `"inherited_exposing_task":0,"inherited_exposing_thread":0`
(present; absent means the handlers were not read) and
`"process_integrity_problems":[]`: started as the provider's service is, the
signed bytes have no exposing inherited handler, a valid hardened-runtime
signature without `get-task-allow`, a slid image, and are neither traced,
translated nor modified by another process. The job is removed as soon as its
first line is written. The record also carries the raw `ipc_policy`,
`ipc_policy_version` and `ipc_policy_relaxed`; the shipped entitlements give
level V2 (`ipc_policy` 0x303) on macOS 26.4 and later. The manual signing
validation and the local native qualification
(`scripts/nativequalification/stage-signed-app.sh`) run the same check after
signing, each against its own `bundle-entitlements` record. Without `--signed`
(a local unsigned build, with no static check) the script runs each executable
directly and checks the platform restrictions only; the record is optional
there. The check runs
on the release runner (macOS 27): it proves the bytes, not every provider Mac. A Mac before macOS 26.4 does not read these entitlements,
and the task-port exception rule is enforced only while SIP is on. On each Mac,
a release build therefore serves the network only when its own process reads as
hardened (`ServingHardening`: platform restrictions applied, no launcher
exception handler other than an identity-protected one, not traced or
translated, a hardened-runtime signature without get-task-allow, never debugged,
slid, and no external modification in `TASK_EXTMOD_INFO`), together with the
SIP and boot-security holds; it reports `ipc_policy`, `platform_restrictions`,
`process_integrity` and `developer_mode` in the registration's
`privacy_capabilities`. Coordinator admission on `process_integrity` is a
separate, coordinator-side switch.

`version_override`, if supplied, must equal the source. Production without a
source-matching tag is refused, except the validated retained-build recovery
path below. A dev lane reads the shared Apple signing secrets and only the
`DEV_*` publication secrets: the `PROD_*` and legacy secret values are empty in
every job unless the resolved environment is `prod`. Dev creates no GitHub
Release and no tag. Dev uploads go only to the `DEV_R2_BUCKET` bucket and the
`DEV_R2_PUBLIC_URL` origin.

The optimized job sets `DARKBLOOM_RELEASE_ENVIRONMENT`. For `dev`,
`provider-swift/Package.swift` compiles `ProviderBuildEnvironment` with
`DARKBLOOM_ENV_DEV`; defaults are `wss://api.dev.darkbloom.dev/ws/provider` and
`https://models.darkbloom.ai`
(`provider-swift/Sources/ProviderBuildEnvironment/BuildEnvironment.swift`).
`qualify-sdk-shard` (`release-qualify.yml`) sets `DARKBLOOM_RELEASE_ENVIRONMENT: prod`, so its tests see
production defaults on every branch: on `dev`, an unset value compiles the dev
identity (`provider-swift/Package.swift`). Config and CLI flags still override
defaults; `DARKBLOOM_R2_CDN_URL` does only in a debug build. Dev/prod products have different
cache keys, and packaged smoke must report the selected build environment.

Every run except a dev push builds master's source. Before the build, job
`resolve-env` runs `scripts/provider-build-default.py --branch master`. The run
stops if the plain-build default in `provider-swift/Package.swift` is not `prod`.

A dev release from a dev push has the version `X.Y.Z-dev.branch.N`, and a
master validation build has `X.Y.Z-dev.N`. `X.Y.Z` is the source
`ProviderCore.version` and `N` is the workflow run number. The release lane
writes this version into `ProviderCore.version` before it compiles, so
`darkbloom --version`, the app `Info.plist`, the registration and the R2 path all
show the dev marker. SemVer puts `X.Y.Z-dev.branch.N` below `X.Y.Z` and orders
dev-branch builds by `N`. The dev coordinator ranks releases with
`ReleaseVersionGreater`, not SemVer, until [darkbloom-platform#551](https://github.com/Layr-Labs/darkbloom-platform/pull/551) is
deployed (see the Dev-Branch Lane section). Production versions never have a
suffix. A dev `EIGENINFERENCE_MIN_PROVIDER_VERSION` must
use the dev form, for example `0.9.20-dev.0`, because `0.9.20` excludes every
`0.9.20-dev.N` build.

Install a dev provider only with `https://api.dev.darkbloom.dev/install.sh`. A
dev build uses the dev coordinator by default, and this installer binds
`[coordinator] url` in `provider.toml` (`scripts/install.sh`,
`bind_provider_coordinator`), so the provider and its updates use only the dev
coordinator. The
[pinned dev operations reference](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/operations/dev-environment.md)
is historical; verify current endpoints with the platform owner.

#### Dev Build Identity

A dev build installs and runs beside a production provider on the same Mac.
The two installs do not share a path, a port, a launchd label or a keychain
item, and each command prints its own name in its help text. That includes the
two-Mac cluster: each install keeps its own pairing, cluster setup, service
lock and observability files in its own folders (`ClusterUserPaths`), its
cluster service's login job carries `clusterServiceLabelPrefix`, its per-user
cluster locks are named after `cliName`, and the ports its pair uses on the
cable add `clusterPortOffset` (`ClusterCablePorts`). Shared on purpose: the
models, the cable port setup, the sweep of cluster processes whose parent is
gone, and the range a pair's local API port falls back to when a Mac's own
`[local] port` can't be read (8000 to 8020). The
table is a generated copy of
`provider-swift/identity/provider-identity.json`, the only declaration of these
values:

<!-- BEGIN provider identity: generated from provider-swift/identity/provider-identity.json by scripts/generate-provider-identity.py; do not edit -->

| Field | Production | Dev | Staging | Pen-test |
|---|---|---|---|---|
| `coordinatorHTTPURL` | `https://api.darkbloom.dev` | `https://api.dev.darkbloom.dev` | `https://api.staging.darkbloom.dev` | `https://api.pentest.darkbloom.dev` |
| `coordinatorWebSocketURL` | `wss://api.darkbloom.dev/ws/provider` | `wss://api.dev.darkbloom.dev/ws/provider` | `wss://api.staging.darkbloom.dev/ws/provider` | `wss://api.pentest.darkbloom.dev/ws/provider` |
| `modelCDNURL` | `https://models.darkbloom.ai` | `https://models.darkbloom.ai` | `https://models.darkbloom.ai` | `https://cdn.pentest.darkbloom.dev` |
| `cliName` | `darkbloom` | `darkbloom-dev` | `darkbloom-staging` | `darkbloom-pentest` |
| `enclaveName` | `darkbloom-enclave` | `darkbloom-enclave-dev` | `darkbloom-enclave-staging` | `darkbloom-enclave-pentest` |
| `appBundleName` | `Darkbloom.app` | `Darkbloom Dev.app` | `Darkbloom Staging.app` | `Darkbloom Pentest.app` |
| `appDisplayName` | `Darkbloom` | `Darkbloom Dev` | `Darkbloom Staging` | `Darkbloom Pentest` |
| `installDirectoryName` | `.darkbloom` | `.darkbloom-dev` | `.darkbloom-staging` | `.darkbloom-pentest` |
| `configDirectoryName` | `.config/darkbloom` | `.config/darkbloom-dev` | `.config/darkbloom-staging` | `.config/darkbloom-pentest` |
| `legacyConfigDirectoryNames` | `.config/eigeninference` | none | none | none |
| `launchAgentLabel` | `io.darkbloom.provider` | `io.darkbloom.provider.dev` | `io.darkbloom.provider.staging` | `io.darkbloom.provider.pentest` |
| `watchdogAgentLabel` | `io.darkbloom.watchdog` | `io.darkbloom.watchdog.dev` | `io.darkbloom.watchdog.staging` | `io.darkbloom.watchdog.pentest` |
| `clusterServiceLabelPrefix` | `io.darkbloom.cluster-service.` | `io.darkbloom.cluster-service.dev.` | `io.darkbloom.cluster-service.staging.` | `io.darkbloom.cluster-service.pentest.` |
| `logSubsystem` | `com.darkbloom.provider` | `com.darkbloom.provider.dev` | `com.darkbloom.provider.staging` | `com.darkbloom.provider.pentest` |
| `serviceLogSubsystem` | `dev.darkbloom.provider` | `dev.darkbloom.provider.dev` | `dev.darkbloom.provider.staging` | `dev.darkbloom.provider.pentest` |
| `defaultLocalPort` | `8000` | `8001` | `8002` | `8003` |
| `clusterPortOffset` | `0` | `10` | `20` | `30` |
| `keychainServicePrefix` | `io.darkbloom` | `io.darkbloom.dev` | `io.darkbloom.staging` | `io.darkbloom.pentest` |
| `encryptedCacheNamespace` | `darkbloom` | `darkbloom-dev` | `darkbloom-staging` | `darkbloom-pentest` |
| `modelRevisionRef` | `main` | `darkbloom-dev` | `darkbloom-staging` | `darkbloom-pentest` |
| `releaseVersionMarker` | versions without it | `-dev.` | `-staging.` | `-pentest.` |

<!-- END provider identity -->

`scripts/generate-provider-identity.py` generates
`provider-swift/Sources/ProviderBuildEnvironment/Identity.generated.swift` (the
`BuildEnvironment` properties) and this table from the JSON.
`scripts/test-provider-identity.py` fails when a generated file, the Python
release tooling or the installer differs from the JSON. The release lane reads
the packaged names from the JSON through `scripts/provider_release_identity.py`.
It renames the SwiftPM products (`swiftProducts` in the JSON) when it packages a
dev app. The installer
selects the same names from the version that `/v1/releases/latest` returns
(`scripts/install.sh`, `select_provider_identity`). The installer must work as
`curl | bash`, so it keeps its own copy of the names; the test compares that copy
with the JSON. Every command it prints uses the selected `cliName`, through its
last line, `Next: ~/.<cliName>/bin/<cliName> --opencode`
(`scripts/test-install-identity.py` checks it for both identities). The lines
before it say what that command does from 0.10.12 on (it serves Darkbloom and a
local API, Darkbloom never paused, asking nothing about it) and that
`<cliName> local` serves only you; the platform
serves its own snapshot of the script, so a change to these lines reaches
`curl | bash` only once that snapshot is updated.

Right after selecting the identity, the installer refuses a **new** install on
macOS 26 or earlier (`require_supported_macos`) before downloading the bundle, so a
release never reaches a Mac that can't become a new provider. An existing install
of the same identity can still be updated or repaired.

These values are the same for both builds:

- The bundle identifier and code-signing identifier `io.darkbloom.provider`,
  and the shared keychain access group `SLDQ2GJ6TL.io.darkbloom.provider`. The
  keys are in the [key epoch](#key-epoch)'s group for the environment, so a
  dev build never shares production's keys. The
  Developer ID signature, the provisioning profile, notarization and App Attest
  check them. A different dev value does not match the signed bundle.
- The old Darkbloom enrollment profile check. Each install counts as its own only a
  profile whose server is its build environment's coordinator host or another
  `*.darkbloom.dev` / `*.darkbloom.ai` host; a configured coordinator URL never
  adds a host (`parseMDMEnrollmentStatus` in
  `provider-swift/Sources/ProviderCore/Security/MDMEnrollment.swift`). It names
  the other install's profile and does not claim it; no install removes a profile.
- The fan helper `io.darkbloom.fan-helper`, one system service for the Mac. It
  keeps one lease for each provider session and returns the fans to Auto only
  when no lease is live. `fan disable` and `fan uninstall` affect both installs
  and say so before they act. The shipped helper is version 3
  (`FanIPC.helperVersion`): it accepts a provider only when a listed
  [signing certificate](#signing-certificates) signed it. Version 2 introduced
  the per-session leases.
  A version 1 helper keeps one lease for the Mac, so the last provider to renew
  owns it. `fan status` and `doctor` report an older helper with the command
  that updates it, and `fan enable` does not replace a newer running helper
  with an older one. A provider built before this change does not have that
  check.
- The flat verifier copies `bin/darkbloom` and `bin/darkbloom-enclave` and the
  bundle file `darkbloom-bundle-macos-arm64.tar.gz`. The coordinator's release
  registration requires these names. Dev uploads go to the dev bucket under the
  `-dev.branch.N` version.

These surfaces are shared, and an operator must know about them:

- Downloaded model weights (the Hugging Face hub cache) are shared on purpose.
  Each install selects its active revision with its own ref (`modelRevisionRef`):
  production uses `refs/main`, and a dev install without its own ref uses
  production's selection. `models remove` deletes the shared weights, so the
  other install loses them too. The encrypted KV cache is not shared
  (`encryptedCacheNamespace`).
- `DARKBLOOM_*` shell overrides. `start` copies the allowlisted variables
  (`LaunchAgent.passthroughEnvKeys`) from the shell that runs it into that
  install's LaunchAgent. Both installs read the same shell exports, so an export
  that is meant for one install also reaches the other the next time it is
  started from that shell.
- APNs (known limitation, pending a test with two installs on one Mac). Both
  installs have the bundle identifier `io.darkbloom.provider`, so they register
  the same push topic and receive the same device token
  (`provider-swift/Sources/darkbloom/ProviderAppKitHost.swift`,
  `provider-swift/Sources/ProviderCore/Apns/APNsBridge.swift`). apsd delivers each push to
  one process. A production code-identity challenge can therefore reach the dev
  process on the legacy path without App Attest. A separate dev bundle
  identifier and provisioning profile are necessary to remove this limitation.
  See [Legacy APNs registration](../architecture/security/encryption.md#legacy-apns-registration).
- Unified memory. `doctor` warns when the other install's provider process is
  running, from that install's daemon state file. Model-fit estimates do not
  include the other install's models, so two serving providers can cause jetsam.

An install of an earlier dev build in `~/.darkbloom` does not move to the new
names. Its updater expects `Darkbloom.app`, so it cannot install a
`Darkbloom Dev.app` release. Install the dev provider again with the dev
`install.sh`.

#### Staging Build Identity

`staging` is a third build environment, listed in the identity table above
beside production and dev. It is the staging analog of dev: the same source,
its own install identity (`darkbloom-staging`, port `8002`, keychain prefix
`io.darkbloom.staging`, cache namespace `darkbloom-staging`), and its own
coordinator `wss://api.staging.darkbloom.dev/ws/provider`. It reads the shared
production model CDN like dev. A `X.Y.Z-staging.N` version selects the staging
identity (`scripts/install.sh`, `select_provider_identity`;
`scripts/provider_release_identity.py`). For `staging`,
`provider-swift/Package.swift` compiles `ProviderBuildEnvironment` with
`DARKBLOOM_ENV_STAGING`.

Staging **tracks main**, gated by the `STAGING_ENABLED` repository variable:
when it is `'true'`, a master push publishes a staging release (DBLM-771),
signed with the same Developer ID as dev and prod —
staging is a normal Developer-ID dev-family release, as is the dev-branch build
of `release-dev-branch.yml`. A `X.Y.Z-staging.N` version carries the workflow run
number, like a dev build's `X.Y.Z-dev.branch.N`. Publish a staging build by hand with
the same version form (the flag gates the manual lane too):

```bash
gh workflow run release-swift.yml --ref master -f environment=staging
```

A staging run uses only `STAGING_*` secrets (`STAGING_R2_*`,
`STAGING_COORDINATOR_URL`, `STAGING_RELEASE_KEY`). These secrets and the staging
coordinator infra do not exist yet (a separate `darkbloom-devnet-infra` effort,
DBLM-771 infra PR 18). Until they do, leave `STAGING_ENABLED` unset (the default):
the caller's `staging` job is skipped, so a master push builds and publishes
nothing and never burns a macOS build + notarization that would hard-fail at
staging publication for want of credentials. Turn staging publishing on by
setting the `STAGING_ENABLED` repository variable to `true` once that infra PR is
applied and the `STAGING_*` secrets exist. A push never selects prod:
`scripts/resolve-provider-release.sh` refuses prod on any non-tag trigger, so the
production signing identity stays tag-gated.

For a signed, notarized validation bundle without registration/publication:

```bash
gh workflow run release-swift.yml --ref master -f validation_only=true
gh run download <run-id> --name darkbloom-signed-validation-<commit>-<attempt> --dir <new-directory>
```

The dispatch runs the caller's `dev` lane instead of the chosen environment, and
the `staging` and `prod` lanes do not run. Trusted-source/version checks and
Apple credentials still apply. This mode skips
publication-secret resolution, R2 upload, registration and GitHub Release
creation. Its signing job runs in the `prod`
[GitHub environment](#github-environments), because it runs on `master`. The artifact contains the
final tarball and `darkbloom-validation-identity.json`: source/submodule pins,
archive/executable/metallib hashes, full SHA-256 CodeDirectory digest and SDK.
The older-OS job downloads those exact bytes on `blacksmith-12vcpu-macos-26`,
asserts the host is below macOS 27, verifies hashes/notarization and requires
the environment line plus all four runtime-smoke markers. Retention is 14 days.
Verify artifact identity before isolated model/restart tests; build success does
not establish persistence, real Apple functionality or fleet readiness.

#### Pen-Test Build Identity

`pentest` is a fourth build environment, listed in the identity table above.
It exists for the pen-test environment of darkbloom-platform (its pen-test
environment runbook) and for the
vendor's Macs that join it during the test window (David, 2026-12-12). It
has:

- its own install identity: `darkbloom-pentest`, `Darkbloom Pentest.app`,
  `~/.darkbloom-pentest`, launchd labels `io.darkbloom.provider.pentest` and
  `io.darkbloom.watchdog.pentest`, port `8003`, cluster port offset `30`,
  keychain prefix `io.darkbloom.pentest` and key group
  `SLDQ2GJ6TL.io.darkbloom.provider.pentest.keys.e2`;
- its own coordinator `wss://api.pentest.darkbloom.dev/ws/provider`, which the
  coordinator TLS pin enforces: the build refuses `api.darkbloom.dev` and every
  other host (`host_not_pinned`);
- its own model CDN `https://cdn.pentest.darkbloom.dev`. It reads no production
  CDN;
- no request-signing key (`CoordinatorRequestSigningKeys`,
  `BlindRequestRegistration`): request signing is off at the pen-test, as on
  production, and out of scope for this test (David, 2026-12-12). So the
  build also serves no blind requests, as production does not;
- production's serving rules (`BuildEnvironment.keepsProductionServingRules`):
  it serves only over TLS and opens no SSH route to the other Mac of a pair,
  as a production build does.

The bundle identifier, the App ID `SLDQ2GJ6TL.io.darkbloom.provider`, the
Developer ID and the App Attest environment (`production`) are the same as for
every other environment.

A `X.Y.Z-pentest.N` version selects this identity
(`scripts/provider_release_identity.py`, `scripts/install.sh`). Only a dispatch
on `dev` makes one. It follows the path of a dev release: it builds the current
`dev` commit and signs in the `dev` GitHub environment, with no approval:

```bash
gh workflow run release-swift.yml --ref dev -f environment=pentest
```

master's source gate (`scripts/provider_release_resume/api.py`) admits
`pentest` only on a dispatch at the current `dev` commit.
`scripts/resolve-provider-release.sh` refuses `pentest` on any other trigger,
`master` included, with `version_override` or with `validation_only`. The
version is `ProviderCore.version` plus `-pentest.<run number>`. The lane:

1. Qualifies the source with SDK 27 (`release-qualify.yml`), as every lane does.
2. Builds, signs, notarizes and staples the app in the `dev` GitHub
   environment, as a dev release does. No environment holds a new copy of the
   Apple secrets.
3. Uploads the exact signed bundle and its registration body to the pen-test's
   Cloud Storage bucket `darkbloom-pentest-cdn` (job `stage-pentest`):
   `releases/v<version>/artifacts/<bundle SHA-256>/darkbloom-bundle-macos-arm64.tar.gz`
   and `releases/v<version>/registration.json`. The job holds no secret. It
   gets a short-lived GitHub OIDC token, which the pen-test's identity
   provider `github-d-inference-pentest` exchanges for a federated token. The
   bucket grants that federated identity itself (direct Workload Identity
   Federation): no service account is impersonated, so no service account's
   IAM changes. The identity may only create objects under `releases/` in
   that bucket. Because GitHub Actions checks reusable-workflow permissions
   statically at startup, every caller of `release-provider.yml`
   (`release-swift.yml` and `release-dev-branch.yml`) grants `id-token: write`,
   while every other job inside `release-provider.yml` but `publish-release`
   (the [release OIDC token](#release-oidc-token)) narrows its job
   permissions without `id-token`. The Terraform root `pentest` of
   darkbloom-platform makes the bucket, the provider and the grant.

The lane makes no tag, no GitHub release and no R2 object, and it registers
nothing (`stage-release` and `publish-release` do not run;
`scripts/provider-release-publication.py` refuses R2, registration and GitHub
for `pentest`). The pen-test's register Job registers the release with the
pen-test's own release key, which stays in the pen-test's Secret Manager. It
holds no [release OIDC token](#release-oidc-token), so an administrator of the
pen-test coordinator approves the build before the Job runs. No
production key signs or registers a pen-test build, so production's catalog
never holds it.

The pen-test's bucket is private: only the pen-test group and the pen-test
coordinator can read it. A member of the group copies the bundle with
`gcloud storage cp` and installs it from that file with
`DARKBLOOM_BUNDLE_FILE` ([installation](../provider/installation.md)). The
file gets the same hash and signature checks as a download. The pen-test
runbook in darkbloom-platform has the commands.

After the test window, revoke the build at the pen-test coordinator (the
pen-test runbook in darkbloom-platform has the step).

#### Dev-Branch Lane (Dev Only)

Dev builds dev, and master builds master. `.github/workflows/release-dev-branch.yml`
coalesces dev-branch releases on a 6-hour schedule (`23 */6 * * *` UTC) and
also supports manual `workflow_dispatch` on `refs/heads/dev`. A master push and
a release tag run `release-swift.yml`. Because GitHub triggers schedules only
from the default branch (`master`), the scheduled `gate` job runs on free
`ubuntu-24.04` (without secrets or `contents: write`), checks whether `dev`
HEAD moved past the last successful run with release-relevant changes, and
dispatches `release-dev-branch.yml` on `refs/heads/dev`.

Its jobs `qualify` and `dev` check `github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/dev'`.
Job `qualify` calls `release-qualify.yml` with read-only permissions and no
secrets. After it passes, job `dev` calls the reusable `release-provider.yml`
with `environment: dev` and `secrets: inherit`. Together they run the same chain
as every release lane: the SDK qualification, the source gate, the build,
Developer ID signing (`timeout-minutes: 90`), notarization and stapling, R2
staging and registration on the dev coordinator. All macOS release jobs stay on
Blacksmith, except the SDK qualification shards, which can run on a Darkbloom
Sandbox. The Linux orchestration jobs (`resolve-env`, `stage-release`,
`publish-release`, and `qualify-sdk` in `release-qualify.yml`) run on free
`ubuntu-24.04`. A dev-branch build therefore has
the same signature as a master build and passes the same checks: the fan-helper
requirement of `scripts/install.sh` and the self-updater's
`DarkbloomCodeSignature` production requirement. The scheduled `gate` checks
the same path set as the `release-swift.yml` master push, with
`release-dev-branch.yml` in place of `release-swift.yml`.

| Item | Dev-branch lane |
|---|---|
| Version | `X.Y.Z-dev.branch.<run>`, stamped by `scripts/resolve-provider-release.sh` and accepted by `scripts/check-release-version.sh` |
| Source gate | Job `resolve-env` runs master's copy of `scripts/provider-release-resume.py verify-source`, which accepts a verified `refs/heads/dev` push or current-head `workflow_dispatch` for environment `dev` only. |
| Signing and notarization secrets | `APPLE_CERTIFICATE_P12`, `APPLE_CERTIFICATE_PASSWORD`, `PROVISIONING_PROFILE_BASE64`, `APPLE_ID`, `APPLE_APP_PASSWORD`, read only in job `build-and-release` |
| Publication secrets | `DEV_R2_*`, `DEV_COORDINATOR_URL`, `DEV_RELEASE_KEY` |
| GitHub environment | `dev`, for jobs `build-and-release`, `stage-release` and `publish-release` ([GitHub environments](#github-environments)) |
| Serialization | Workflow groups `release-dev-branch-schedule` / `release-dev-branch-dev` (`cancel-in-progress: true`); publication group `provider-publication-dev` (`cancel-in-progress: false`) |

`secrets: inherit` passes the caller's secrets to the reusable workflow, and a
job that names an environment reads that environment's secrets. For
environment `dev` the reusable workflow reads only the secrets in the table; it
reads a `PROD_*`, `STAGING_*` or unprefixed publication secret only behind an
`environment == 'prod'` or `environment == 'staging'` guard.
`scripts/test-release-dev-branch.py` pins this.

To retry, follow [Retry Staging Or Publication](#retry-staging-or-publication):
re-run failed jobs only after the signing job passed, or dispatch
`release-dev-branch.yml` on `dev` to rebuild. Separate concurrency groups keep
6-hour schedule ticks from cancelling an active dev release while allowing a
newer manual dispatch to supersede a stale one.

Because a dev push gets the Developer ID signature, pull requests into `dev`
need one approving review and land as merge commits (ruleset "Dev pull
requests"). `dev` also requires signed commits, and the "Darkbloom PR access
control" ruleset lets only the accounts on its bypass list create or update a
ref.

The dev coordinator can still hold `X.Y.Z-dev.<run>` releases from the master
dev lane; `0.10.4-dev.224` is the latest dev release on 2026-10-28.
`/v1/releases/latest` returns the active release that `ReleaseVersionGreater`
ranks highest. That comparison is not SemVer: it reads each dot-separated part of
the version as an integer, so a non-numeric part such as `branch` counts as 0. It
uses `created_at` only to break a tie on the same version
([`ReleaseVersionGreater` at `fb6aaa9e`](https://github.com/Layr-Labs/darkbloom-platform/blob/fb6aaa9e58c8795987dd832ecb5b98925c9ffbae/coordinator/internal/store/shared/release_version.go);
[`GetLatestRelease` at `fb6aaa9e`](https://github.com/Layr-Labs/darkbloom-platform/blob/fb6aaa9e58c8795987dd832ecb5b98925c9ffbae/coordinator/store/postgres/releases.go)).
Until the coordinator ranks releases by SemVer:

- At a lower base version than an existing `-dev.<run>` release, that release
  stays latest. The dev-branch build is registered, but the publication does not
  advance the latest aliases.
- At an equal base version, `X.Y.Z-dev.<run>` ranks above
  `X.Y.Z-dev.branch.<run>`, so the existing release stays latest. The
  publication script then waits for a latest version that does not come, and the
  `publish-release` job fails after it registers the release.
- At a higher base version, the newest dev-branch build is latest.

When the coordinator ranks by SemVer 2.0, an alphanumeric identifier ranks above
a numeric one in the same position. Then `X.Y.Z-dev.branch.<run>` ranks above
`X.Y.Z-dev.<run>`, and the newest dev-branch build at the highest base version is
latest.

An existing install's self-updater may not downgrade to a lower version, while a
fresh install takes the latest. It compares the registered `version`, and stages
a bundle only when that `version` equals the `CFBundleShortVersionString` its
signature seals (`SelfUpdater`, `provider-swift/Sources/ProviderCore/Update/SelfUpdater.swift`),
so the registered version must be exactly the version the app was signed as.

### 6. Sign, Stage And Register Exact Bytes

SDK qualification runs first, in `release-qualify.yml`, called by each
caller's job `qualify` with no secrets. Its gate, `qualify-sdk`, passes only
when all five `qualify-sdk-shard` jobs pass and together executed the full
provider suite. Each shard runs three of the 15 CI provider selections at the
same time, records its executed counts, and shard 1 those of Prompt Parity,
from Swift Testing's xUnit report and SwiftPM's stdout alone, never from the
merged console
([provider shard audit](../developer/test.md#provider-and-sdk)). The shards can run on a Darkbloom Sandbox (lane
`release-qualify`, not in tag runs). The release call starts only after the
gate passed, or on a resume. After `build-provider` succeeds,
`build-and-release` consumes the source-bound unsigned artifact on
`blacksmith-12vcpu-macos-27`, in the lane's
[GitHub environment](#github-environments). It downloads exactly
`build-provider`'s upload by artifact ID and checks the zip's SHA-256 against
its digest, never by name
([release qualification on Darkbloom](../developer/build.md#release-qualification-on-darkbloom)).
Release SDK selection is SDK 27.2 / Apple Swift 6.4.2 (Xcode 27.2), with `SDKROOT` covering
compilation and linking; the final recorded SDK must match. Before the
handoff, the release lane runs `scripts/check-provider-weak-imports.py` on every
built binary. It refuses a binary that imports Foundation's back-deployed
`Date.>=` or `Date.<=`, which pre-release macOS 27.2 builds lack
([build guide](../developer/build.md#sdk-27-release-builds-and-caches)). The
checksum-pinned GitHub CLI is installed by
`scripts/install-macos-github-cli.sh` before downloads. Missing `gh` in an old
run is a tooling failure, not a model or notarization failure.

| Order | Operation |
|---|---|
| 1 | Verify source version and selected SDK; download the unsigned artifact by its artifact id and digest and check its inventory/source/version |
| 2 | Validate the embedded profile, stage the app with its SwiftPM resources and run the runtime smoke on the unsigned app |
| 3 | Import the Developer ID certificate, sign the canonical app with hardened runtime, then delete the keychain ([signing key lifetime](#signing-key-lifetime)) |
| 4 | Check the signed entitlements and the evaluator command; `scripts/provider-signing-validation.py bundle-entitlements` checks every file in the app that could run (any Mach-O file by its header, any file with an execute bit, and every file in `Contents/MacOS` and `Contents/Helpers`; the only exceptions are `mlx.metallib` in both, which must be present and carry the Metal library header, and `Helpers/pagedattention.metal`, which must be UTF-8 text with no NUL byte; none of the three may be executable or carry a Mach-O header). It refuses any symbolic link in `Contents/MacOS` or `Contents/Helpers`, and any elsewhere that resolves outside the app. It refuses one (the CLI, the enclave and fan helpers, the cluster worker and plan, or any other) that is not signed by the Developer ID (ad hoc or only linker-signed included), that is signed without the hardened runtime, that is not a thin arm64 Mach-O file (only thin arm64 executables ship, and a signature check reads one slice of a universal file), or that carries `get-task-allow` or any hardened-runtime exception entitlement (`com.apple.security.cs.*`, such as `allow-jit`, `allow-unsigned-executable-memory`, `allow-dyld-environment-variables` or `disable-library-validation`), whatever its value, or that does not carry exactly the qualified opt-in to Apple's platform restrictions (`com.apple.security.hardened-process` true, `com.apple.security.hardened-process.enhanced-security-version-string` "2", `com.apple.security.hardened-process.platform-restrictions-string` "2", Apple's only documented level, and `com.apple.security.hardened-process.no-guard-objects` true; the form Xcode writes for macOS 26.4 and later; the kernel refuses to launch an executable whose version or level string is not a number, or whose level is outside 2 to 7, and level "3" is a different, unqualified kernel level; the deprecated integer `platform-restrictions` key alone is refused; the fan helper's only entitlements are these, from `provider-swift/entitlements-fan-helper.plist`). `scripts/provider-signing-validation.py coordinator-pin` then refuses a signed CLI that lacks any pinned coordinator certificate authority key or digest in `CoordinatorPinnedAuthorities.swift`, a source digest that is not the SHA-256 of its key, or a pin set without both a current and a backup authority ([encryption → Coordinator connection](../architecture/security/encryption.md#coordinator-connection)); with `--record` it writes the executables it checked, which step 5's runtime read-back must find exactly in the final archived app; copy `darkbloom`, `darkbloom-enclave` and `mlx.metallib` into regular files under `bin/`; these verification copies support current and older updaters, not flat installation |
| 5 | Notarize; then staple, rebuild/extract the final archive, run packaged smoke and the runtime read-back (`scripts/check-platform-restrictions.sh --signed`) of exactly the executables step 4 recorded, and compute final binary/archive/metallib and full CodeDirectory SHA-256 hashes |
| 6 | Compute the [cluster runtime facts](#cluster-runtime-facts) from the final archive, show them in the job summary and retain them as a run artifact |
| 7 | Run `scripts/provider-release-publication.py prepare` to retain exact registration payload, original annotated-tag notes without the signature suffix, and source/run provenance |
| 8 | Retain `provider-publication-<SOURCE_SHA>-<SIGNING_ATTEMPT>` for 30 days |

All hashes describe final signed bytes. `scripts/install.sh` and self-update
verify the `bin/` files before installing the app; the external artifact verifier
also reads the regular-file executable. Keep this layout intact.

#### Signing key lifetime

The signing key exists in job `build-and-release` for two steps:
`Import Developer ID certificate` and `Sign bundle`. The step
`Remove the signing keychain` follows them directly.

| Rule | Where |
|---|---|
| The keychain password is random, generated inside the import script and used nowhere else | `scripts/import-signing-certificate.sh` (`keychain_password`) |
| The private key is imported non-extractable (`security import -x`); only `/usr/bin/codesign` is trusted to use it without a prompt, and the import refuses a certificate without the expected identity | `scripts/import-signing-certificate.sh` |
| The decoded certificate exists only under `RUNNER_TEMP` and is removed when the script exits, also on failure | `scripts/import-signing-certificate.sh` (`certificate`) |
| The keychain is deleted after the last signature, and the step fails while the keychain file exists or `security find-identity -p codesigning` lists `$DEVELOPER_ID` | `scripts/remove-signing-keychain.sh` |
| No step between the import and the removal runs a file the release built: the unsigned runtime smoke runs before the import, and the evaluator check, the final runtime smoke, the version check and the cluster runtime facts run after the removal. The runner doesn't kill processes between steps, so the smoke must not leave one running | `.github/workflows/release-provider.yml` (job `build-and-release`) |
| `APPLE_ID` and `APPLE_APP_PASSWORD` are in the environment of step `Notarize bundle` only, which runs `notarytool`; stapling and the final checks are the next step | `.github/workflows/release-provider.yml` (job `build-and-release`) |
| A run that fails between the import and the removal deletes the keychain in its last step (`Cleanup keychain`, `if: always()`) | `.github/workflows/release-provider.yml` (job `build-and-release`) |

`.github/workflows/provider-signing-validation.yml` imports and removes its
keychain with the same two scripts. `scripts/test-signing-keychain.py` runs both
scripts against a recording stand-in for `security`.

The workflow token is read-only (at most `contents: read` and `actions: read`)
in every job except `publish-release`, which has `contents: write` to create the
GitHub release and `id-token: write` to mint the
[release OIDC token](#release-oidc-token) of the registration, and
`stage-pentest`, which has `id-token: write` for the pen-test bucket.

The Linux `stage-release` job downloads the exact artifact named by signing,
verifies identity/digest and uploads only the immutable bundle-digest R2 path.
It and `publish-release` install the AWS CLI from
`scripts/provider-release-publication-requirements.txt` with
`pip install --require-hashes --only-binary :all:`, before any storage or release
credential is in the job's environment. The file pins the AWS CLI and each of
its dependencies to one version and to the SHA-256 of its wheels; update every
pin and hash together.
Both it and `publish-release` download the zip with up to 2 attempts of 20
minutes each (`scripts/provider_release_artifact.py`; hosted runners have fetched
it at about 1 MB/s, about 7 minutes; a stalled attempt starts over and the
transport digest still decides), so each job has 60 minutes (the publish job's
readiness check can add up to about 18 minutes). If a job still fails
on the download, rerun the failed jobs (or resume a tag run with `resume_run_id`):
nothing is staged or registered before the download passes.
It neither signs nor registers, changes aliases or publishes GitHub releases.
Signing has no R2 upload credentials. `publish-release` requires successful
staging and performs these operations in order:

| Order | Operation |
|---|---|
| 1 | Download/verify the retained signed artifact with its original producing run/attempt |
| 2 | Recheck signed tag, source/run/version/origin and bundle digest, mint the [release OIDC token](#release-oidc-token), then submit the retained `POST /v1/releases` payload with it |
| 3 | Wait boundedly for `/v1/releases/latest` to report that committed official build or a newer release, not an older cached response |
| 4 | Only if still latest, update both `releases/latest/darkbloom-bundle-macos-arm64.tar.gz` and the legacy `eigeninference-bundle` alias |
| 5 | For prod/tag, create or resume a GitHub draft with the [release notes](#github-release-notes), upload a missing asset, verify downloaded bytes and publish |

The payload contains `version`, `platform=macos-arm64`, `backend=mlx-swift`,
`binary_hash`, `bundle_hash`, `metallib_hash`, `code_directory_hash`,
`source_commit`, `ci_run_id`, `require_app_attest_qualification=true`, `url`
and `changelog`. It also contains `cluster_runtime` only when that environment's
`*_CLUSTER_RUNTIME_ENABLED` variable is `true`
([cluster runtime facts](#cluster-runtime-facts)). The URL is the configured CDN followed by
`releases/v<VERSION>/artifacts/<BUNDLE_SHA256>/darkbloom-bundle-macos-arm64.tar.gz`.
Use the retained payload, never hand-reconstruct hashes. The
[release handler, pinned at the platform `dev` merge that accepts `cluster_runtime`](https://github.com/Layr-Labs/darkbloom-platform/blob/df61dd6f93714b4458d0eef3125c377087c08b52/coordinator/api/releases/release_handlers.go)
validates the artifact, records the build identity and reads the block strictly
(`registry.ParseReleaseClusterRuntime`); a coordinator without that change
refuses the field (`DisallowUnknownFields`).

The updated platform verifies the staged archive and records complete native
identity in its durable `AppAttestBuildQualification` registry before publication
through the revocation row-lock fence. Partial identity fails closed; conflicting
identity or permanent revocation returns 409, and unavailable policy returns 503.
Existing identity/audit records are preserved. No independent hardware report
or admin approval is needed for this normal path. The coordinator trusts source/run
provenance from the authenticated pipeline rather than independently verifying
GitHub. Official registration does not itself authorize a provider to serve.
Runtime Apple verification and matching official hashes remain required.

After commit, the platform refreshes binary/runtime policy and release caches.
Active releases retain their hashes during adoption; deactivation removes them
from the catalog. See the [runtime manifest](../architecture/security/attestation.md#runtime-manifest).

#### Release OIDC token

The coordinator qualifies a build (records it as an official build approved by
`release-ci`) only when the registration carries a GitHub Actions OIDC token of
this workflow for that exact release, in the `X-GitHub-OIDC-Token` header. The
release key alone publishes only a build that an administrator approved
first. `publish-release` mints the token just before the registration
(`scripts/provider-release-publication.py`, `release_oidc_token`):

| Step | Rule |
|---|---|
| Audience | `<lane audience>:<release binding>`. The lane audience is the repository variable of the lane, passed as `RELEASE_OIDC_AUDIENCE` to the registration step only |
| Release binding | Lowercase hex SHA-256 over `darkbloom-release-oidc-v1`, `version`, `platform`, `backend`, `binary_hash`, `bundle_hash`, `metallib_hash`, `code_directory_hash`, `source_commit`, `ci_run_id` and `url` of the payload, in this order, each as a 4-byte big-endian length followed by its UTF-8 bytes; an absent field is empty (`release_binding`) |
| Request | `ACTIONS_ID_TOKEN_REQUEST_URL` with `&audience=` and the URL-encoded audience, authorized by `ACTIONS_ID_TOKEN_REQUEST_TOKEN`; HTTPS only, no redirect, 10 seconds, one retry after a transient failure, a reply of at most 32 KiB holding a three-part token of at most 16 KiB |
| Log | The script prints `::add-mask::` for the token before anything else can, and never prints the token or the request token |
| Header | Only `POST /v1/releases` sends it; the readiness reads do not |

The coordinator checks the token's signature against GitHub's keys, its
issuer, repository, workflow ref and the run's own ref, event and age, that
its audience is exactly the one above, and that its `sha` and `run_id` are the
payload's `source_commit` and `ci_run_id`. It can also require the token's
`environment` claim, the GitHub environment of `publish-release` (`prod`,
`staging` or `dev`), which GitHub sets only after that environment's branch and
tag policy and reviewers admitted the job. A token for one release qualifies no
other build, version or lane.

The fixed vector of both sides: `version=1.2.3`, `platform=macos-arm64`,
`backend=mlx-swift`, `binary_hash` 64 × `1`, `bundle_hash` 64 × `2`,
`metallib_hash` 64 × `3`, `code_directory_hash` 64 × `4`, `source_commit`
40 × `5`, `ci_run_id=1234567890`,
`url=https://cdn.example/releases/v1.2.3/darkbloom-bundle-macos-arm64.tar.gz`
give `5b6bef55a415876037ad68f502973d9c2dadfebc132f89f27547e3678fe62254`
(`scripts/test-provider-release-publication.py`, `ReleaseOIDCTests`).

| Repository variable | Lane |
|---|---|
| `DEV_RELEASE_OIDC_AUDIENCE` | dev branch (`release-dev-branch.yml`, dispatched on `dev`) |
| `STAGING_RELEASE_OIDC_AUDIENCE` | staging (`release-swift.yml`, `master` push or dispatch) |
| `PROD_RELEASE_OIDC_AUDIENCE` | prod (`release-swift.yml`, tag `v<VERSION>`) |

Each value must equal the `EIGENINFERENCE_RELEASE_OIDC_AUDIENCE` of the lane's
coordinator, and the coordinator must allow the lane's ref (the tag of the
release for prod, `refs/heads/dev` for the dev branch, `refs/heads/master` for
staging) and, when it checks one, the lane's GitHub environment. These are
variables, not secrets. The registration carries no token,
with a notice or warning in the job log, when the lane's variable is unset, or
when the run did not build the release it registers (its commit or run is not
the payload's `source_commit` or `ci_run_id`, as in a
[resumed signing](#resume-signing-from-a-retained-unsigned-build)); the
coordinator then publishes the release only after an administrator approved
its build. A set variable in a job that cannot request a token fails before
the registration.

| Answer | Meaning |
|---|---|
| 403 `release_oidc_rejected` | The token fails a check: compare the lane's variable and ref with the coordinator's settings |
| 409 `app_attest_qualification_required` | No token and no approval of this build, an incomplete, conflicting or revoked build identity, or a CodeDirectory hash that differs |
| 503 `qualification_unavailable` | GitHub's keys are unavailable to the coordinator: rerun the failed publication job |

### GitHub Release Notes

Only a prod (tag) publication creates a GitHub release; dev, DevNet dev-branch
and staging publications register with their coordinator and create none.
`publish_github_release` creates the draft with the body that
`scripts/provider_release_notes.py` writes, not with GitHub's generated notes,
which list only the pull requests merged into `master` between two tags. A
squash promotion of `dev` into `master` (0.10.7's #1754) appears there as one
pull request, and the `dev` pull requests it carried are missing.

The body has four parts:

1. The header that `prepare` retained: source, runs, hashes and install.
2. **What's new in vX.Y.Z**: the version's `CHANGELOG.md` section at the tag,
   with upgrade and rollout notes and every entry. The `— candidate
   (unpublished)` heading and its "Prepared on" line are left out.
3. **Pull requests in this release**: one line per pull request, with its title,
   author and link, in merge order. They come in two groups: the pull requests
   merged into `dev` that reached `master` with a promotion, then the ones merged
   directly into `master`. Commits without a pull request are listed after them.
   Release pull requests are named once on their own line, not listed: the
   promotions, the release preparation and merges of `master` into `dev`.
4. The compare link from the previous release tag.

**Curated notes.** A release whose tag holds `docs/releases/provider-v<version>.md`
publishes that file instead of parts 2 and 3: the curated notes first (plain
user language: an intro, highlights by area, upgrade notes and known issues, the
operators' switches), then the header and the compare link. Nothing generates
the file: add it, reviewed, in the release preparation commit. `CHANGELOG.md`
stays the technical record. An empty file counts as none. Curated notes longer
than GitHub's 125,000 characters fail the generation, and the release is
published with the header only and a warning, as for any generation failure.

The script reads the release's contents from Git, not from a date window:

- **The carried `dev` commit.** For a release tag, this is the newest commit of
  `dev`'s first-parent chain that the release contains. The tag contains it
  after a merge-commit promotion. After a squash promotion, the promotion's head
  contains it: GitHub keeps `refs/pull/<N>/head` after the merge, and the script
  fetches it read-only. A release with no promotion of its own, such as a
  hotfix, carries what the release before it carried. The script looks back
  four releases for it. After more than four releases in a row without a
  promotion, it uses what the tag itself contains, and the next release can
  list again pull requests that an earlier release listed.
- **Promotions are found by their history, not their titles.** A pull request
  on `master`'s first-parent chain is a promotion when its head (the merge
  commit's second parent, or the squash's `refs/pull/<N>/head`) holds a `dev`
  first-parent commit that `master` did not have. If GitHub no longer had a
  squash promotion's head, the notes would list it as a pull request merged
  directly into `master` and leave out its `dev` pull requests, with no
  warning. A preparation whose head holds `dev` commits is named as the
  preparation, and the `dev` pull requests are listed as reaching `master`
  with it.
- **The `dev` pull requests** are the first-parent commits of `dev` after the
  commit that the previous release carried, up to the one this release carries.
  They are `Merge pull request #N` merges and squashed `(#N)` subjects. A `dev`
  pull request merged after the promoted snapshot was cut waits for the next
  release, even if it merged before the tag.
- **The preparation** is the commit that adds the version's `CHANGELOG.md`
  heading. **A sync** is a merge into `dev` that brings `master`'s first-parent
  commits and no commits of its own. A sync with its own fixes is listed as a
  `dev` pull request.
- **Titles and authors** come first from GitHub's GraphQL API, in one query per
  100 pull requests. A `(#N)` that GitHub names an issue is listed as a commit
  without a pull request. Titles and commit subjects show as typed: HTML, links
  and emphasis in them are escaped, and a code span stays code.
- **Without GitHub's API, titles come from git.** The `publish-release` token
  has only `contents: write` and `actions: read`, so GitHub can refuse the
  lookup ("Resource not accessible by integration"); any GraphQL error other
  than an unknown number also counts. Every pull request is then still listed:
  - **Titles.** GitHub writes a merge commit as `Merge pull request #N from
    <branch>`, a blank line, then the title, so the first line of its body is
    the title. A squash commit's subject is the title and ` (#N)`. Both are the
    title when the pull request merged: a title edited later, or a commit
    message edited at the merge, shows as git has it.
  - **Authors are commit authors**, and are shown only where a GitHub noreply
    address (`[<ID>+]<login>@users.noreply.github.com`) names the login. The
    address is the author's of the pull request's oldest own commit, or for a
    squash, the squash commit's. Other addresses name no GitHub account, so the
    line has no author. The newest commit of a branch is not used: it is often
    someone else's merge of `dev`.
  - **The warning.** The job logs a warning that the titles came from git, with
    GitHub's error. `--git-titles` produces the same body on request.
  - **Measured on v0.10.7.** Git lists the same 48 pull requests. 47 titles equal
    GitHub's; #1691's squash subject keeps a parenthetical that its title later
    lost. 34 authors are shown, all equal to GitHub's, and 14 are left out. The
    newest branch commit would have named the wrong author for 18 of the 45
    `dev` pull requests.

GitHub refuses a body over 125,000 characters. When the body is longer, it
keeps the upgrade and rollout notes and links the entries in `CHANGELOG.md` at
the tag. The pull request list is always kept. By then the registration and the
latest aliases are published. A generation failure therefore does not stop the
GitHub release: the job logs a warning with git's or GitHub's error, and the
body says that the generated part is missing.

To check the notes for a published release, or to preview them before the tag,
run the script read-only. It prints what it excluded and why on standard error:

```bash
python3 scripts/provider_release_notes.py --tag vX.Y.Z --output notes.md
# Before the promotion merges: a local squash of the snapshot onto master stands in for the tag.
python3 scripts/provider_release_notes.py --tag vX.Y.Z --target <local squash commit> \
  --previous <previous tag> --pull-head <promotion PR>=<snapshot head> --output notes.md
```

Publishing corrected notes for an existing release (`gh release edit vX.Y.Z
--notes-file notes.md`) is a production change; it needs the release owner's
approval.

### Fixed Main-Thread Stack

Every shipped executable (`darkbloom`, `darkbloom-enclave`,
`darkbloom-fan-helper`, `darkbloom-cluster-worker`, `darkbloom-cluster-plan`)
links a fixed 8 MiB main-thread stack: the release lane's product builds
(`.github/actions/provider-release-build/action.yml`), the signing validation
workflow and `libs/darkbloom-cluster-worker/build-native-worker.sh` pass
`-Xlinker -stack_size -Xlinker 0x800000`, and `scripts/check-fixed-stack.sh`
refuses a product whose `LC_MAIN` stack size differs. It is a link option of
those product builds rather than a `Package.swift` setting because a test
bundle that links an executable target's code cannot carry it. A local build of
a product meant to be signed passes the same flag; `scripts/check-fixed-stack.sh`
checks it.

### Cluster Helpers

The release ships the two-Mac cluster's helpers inside the app:
`Darkbloom.app/Contents/Helpers/darkbloom-cluster-worker` (the rank a cluster
member launches) and `darkbloom-cluster-plan` (the placement tool), with the
`mlx.metallib` library and a copy of `pagedattention.metal` for release checks.
The SDK uses embedded paged-attention and Qwen4 sources at runtime. Staging
separately requires the paged source and all three `Qwen4Metal` preambles as
nonempty regular files in the app's MLXLMCommon resource bundle. On the
release lane `.github/actions/provider-release-build/action.yml` builds them
with `scripts/build-cluster-helpers.sh` against the same source-matched Metal
library as the provider and checks the copy is byte-identical;
`scripts/provider-signing-validation.py stage --cluster-helpers` copies them
into the unsigned app and refuses an artifact without them. Signing runs
`scripts/sign-cluster-helpers.sh` before the app itself is signed: Developer ID,
hardened runtime, timestamp, their own identifiers and the network-only
entitlements of `provider-swift/entitlements-cluster-worker.plist`. The worker
also gets a parent launch constraint (`codesign --launch-constraint-parent`,
written by `provider-signing-validation.py parent-constraint-plist`): its
parent must be signed by team `SLDQ2GJ6TL` as `io.darkbloom.provider` with a
Developer ID signature (validation category 6). AMFI evaluates it when the
kernel executes the worker, against the process that started it, so the
worker runs only under a Darkbloom provider and inherits that process's
bootstrap port and exception handlers ([provider trust](../architecture/security/provider-trust.md#cluster-workers-start-only-under-the-provider)).
The planner, which an SSH session runs, and every other executable carry no
constraint. After notarization, `provider-signing-validation.py cluster-helpers
--app` and `sign-cluster-helpers.sh --verify` check the final archived bytes;
`--verify` decodes every executable's launch constraints
(`provider-signing-validation.py launch-constraints`) and starts the final
worker from its shell. It first starts an ad hoc control carrying the same
parent constraint. Where the kernel refuses the control (exit 137), it must
refuse the worker the same way before the worker prints anything, and that
observed refusal is the release step's check of the final worker on that
runner. A virtual machine with System Integrity Protection disabled does not
enforce launch constraints, so it runs the control. On such a runner, the
worker's startup record must report `"launch_constraints":["parent"]` from the
kernel's copy of its signature, the step warns that the refusal itself was not
observed there, and the worker from those bytes must also start and print its
clock (`--uptime-nanoseconds`): its load, start-up hardening and runtime start
run under its final signature and entitlements, where a Mach IPC guard crash
(`EXC_GUARD`) would stop it. The step prints which of the two checks it ran.
Outside that step a release-signed worker is never run by hand or by a
qualification script; those use unsigned builds. The app's
`Info.plist` carries `NSLocalNetworkUsageDescription`, so macOS asks for Local
Network once for the signed identity and keeps the approval across updates and
reboots ([always on](../provider/cluster-always-on.md)). The
[signing validation](#signing-validation) workflow builds, stages, signs and verifies the helpers
the same way. An owner signing a local build runs the same script with the
Developer ID identity, then signs and notarizes the app as the workflow does.

### Cluster Runtime Facts

Each signed release can carry the cluster runtime facts of its final app as
`cluster_runtime` in its `POST /v1/releases` payload. A coordinator that
accepts the block derives from it that build's cluster approvals, their
pair-serving grants (without one no pair of GLM-5.3-Flash or Qwen3.8-27B forms:
[why](../architecture/inference.md#cluster-runtime-facts-of-an-installed-app)),
and the parity qualifications (public traffic) of the models the build declares
public (`ClusterPublicModels`: GLM-5.3-Flash, Qwen3.8-27B, MiMo-V2.6-Flash and
Gemma 4 26B QAT's lattice revision in pipeline and tensor parallel, MiMo-V2.6-Flash
also in its speculative pipeline, the owner's decisions of 2026-10-31, 2026-11-03
and 2026-11-15, [evidence](../reports/2026-10-31-public-cluster-models.md),
[Gemma's](../reports/2026-11-15-gemma-c-public-pair.md)). No operator posts
approvals, grants or public qualifications per build. A coordinator applies the
qualifications to each declared family on any Apple silicon pair: the declared
placement names the evidence, not a limit, and GLM-5.3-Flash's schedule 2
entries are inert because its runtime serves only the serial schedule
([details](../reference/configuration.md#cluster-runtime-facts)). The block
format and its rules are in the same reference.

Every lane (dev branch, staging, prod) runs the step
`Compute cluster runtime facts from the final signed app` of job
`build-and-release`:

1. It runs after notarization, stapling and the final-archive checks, and before
   `prepare`.
2. It reads no secret. It removes the two secret-derived values in the job's
   `GITHUB_ENV` (`r2_public_url`, `coordinator_url`) and fails unless the
   signing keychain file is gone. The step `Remove the signing keychain`
   deleted it, and proved that `security find-identity -p codesigning` no
   longer lists `$DEVELOPER_ID`, before the signed provider first ran
   ([signing key lifetime](#signing-key-lifetime)).
3. It checks the archive against `BUNDLE_HASH` and extracts it into a new
   folder. Steps 4 to 6 are `scripts/provider-cluster-runtime-facts.sh`; the
   app's own CLI runs with an empty environment (`env -i`), so the public
   declaration and the qualification records are those of the build being
   released.
4. The final CLI prints the build's model list:
   `<cli> cluster runtime-facts --list-release-models`. It holds every model
   with a cluster stage adapter and a passing pair qualification record in the
   build (`ClusterRuntimeApprovalFacts.releaseModels`).
5. `scripts/provider-cluster-runtime-models.py --environment <env>` reads the
   public catalog and model CDN of the lane's environment, the ones its app
   reads (`provider-swift/identity/provider-identity.json`). For each listed
   artifact it fetches the `manifest.json` encodings the provider reads (CDN,
   then coordinator) and `config.json` from the CDN, never weights, and saves
   the catalog entry's `id` and `input_modalities` beside them
   (`catalog.json`). A listed model that catalog does not have is left out and
   named in the job summary. Any other fetch or integrity failure fails the
   step.
6. The final CLI computes the facts:
   `<cli> cluster runtime-facts --app <app> --release-candidates <folder>`. The
   app's own worker describes each candidate (`--describe-runtime`); every
   catalog model ID of a listed artifact that it describes as the listed model
   gets one entry, with its pair-serving grant. A declared model gets one
   parity qualification per declared family and schedule; a tensor-parallel
   envelope admits the media its catalog entry lists, a pipeline's text only. A
   declared pipeline whose `config.json` has no layer count is left out and
   named on standard error, in the job log. One artifact can be two registered
   models that only the manifest tells apart (production lists `gemma-4-26b`
   and `gemma-4-26b-8bit` for one artifact): a catalog model ID whose
   candidates the worker describes only as another registered model is that
   model's, so it is left out and named on standard error too. The step fails
   when the worker describes no candidate of a catalog model ID of a listed
   artifact at all, when no model is left, or when an ID a coordinator would
   derive exceeds 128 bytes.

The steps `Show the cluster runtime facts` and `Retain the cluster runtime facts`
then write the block (or the failure) to the job summary and upload
`cluster-runtime-<environment>-<SOURCE_SHA>-<ATTEMPT>` (30 days), in every lane
and whether or not the block is sent.

Whether the payload carries the block is decided by one repository variable per
environment. The job reads it as `CLUSTER_RUNTIME_SEND`, which is `true` only
when the run registers a release and the variable is set to `true` (GitHub
compares the strings case-insensitively, so `True` counts too):

| Variable | Lane | Unset or not `true` | `true` |
|---|---|---|---|
| `DEV_CLUSTER_RUNTIME_ENABLED` | dev branch (`release-dev-branch.yml`) | The payload is byte for byte the same as without this feature; a failure of the facts step only warns (`continue-on-error`) and the release continues | `prepare --cluster-runtime <file>` adds the block; a failure of the facts step fails the release before staging and registration |
| `STAGING_CLUSTER_RUNTIME_ENABLED` | staging (`release-swift.yml`, master push) | as above | as above |
| `PROD_CLUSTER_RUNTIME_ENABLED` | prod (`release-swift.yml`, tag) | as above | as above |
| `PENTEST_CLUSTER_RUNTIME_ENABLED` | pen-test (`release-swift.yml`, dispatch on `dev` with `environment=pentest`) | as above | as above |

Staging publication is refused today ("Unknown publication environment": no
staging coordinator yet), so `STAGING_CLUSTER_RUNTIME_ENABLED` takes effect once
staging publishes.

Keep `PENTEST_CLUSTER_RUNTIME_ENABLED` unset. A pen-test release does not
follow `PROD_CLUSTER_RUNTIME_ENABLED`. The facts step reads the `config.json`
of each candidate model from the model CDN of the environment, with no
credentials. The pen-test CDN (`https://cdn.pentest.darkbloom.dev`) is a
private bucket that only the pen-test group and the pen-test coordinator can
read, so the step cannot compute the facts there. With the variable unset, a
pen-test release registers without `cluster_runtime`, and a failure of the facts
step only gives a warning. The pen-test does not need pair serving.

`validate` (in `prepare`, `stage` and `publish`) accepts a valid block in any
environment and refuses an invalid one, and one whose derived IDs
(`release/<version>/<model>/s<1|2>`, `<approval ID>/grant` for a model with a
grant, and `<approval ID>/q<n>` for each parity qualification) exceed 128
bytes. It also refuses a payload whose registration body (the bytes
`POST /v1/releases` sends, block included) exceeds the coordinator's 64 KiB
limit (`MaxReleaseRegisterBodyBytes`), so an oversized body stops before
staging. `prepare` also refuses a block file that is not canonical, and
registration sends the block in that canonical form (a body without the block
is sent exactly as before).

With the variable set to `true`, a failure of the facts step stops the release
before `prepare`, so nothing is staged or registered. Fix the cause (for
example a catalog or CDN outage) and re-run the failed job, or first set the
variable to anything but `true` to release without the block; for a tag, sign
again with
[Resume Signing From A Retained Unsigned Build](#resume-signing-from-a-retained-unsigned-build).

Turn a variable on only after the coordinator of that environment accepts the
block (darkbloom-platform#643); a coordinator that does not accept it yet must
never receive it. It derives approvals from the block only with
`EIGENINFERENCE_CLUSTER_PAIR_APPROVALS_FROM_RELEASES=true`. Public cluster
routing also needs `EIGENINFERENCE_CLUSTER_PUBLIC_ROUTING=true` on that
coordinator, and a coordinator behind a TLS-terminating proxy attaches members
only through `EIGENINFERENCE_CLUSTER_PAIR_TRUSTED_TLS_PROXIES`.

Before a release with the block registers, make sure the coordinator's catalog
has room. It holds at most 64 approvals (the operator's per-build and per-model
approvals included), 64 pair-serving grants and 256 parity qualifications. A
release adds 2 approvals per model of its block (and up to 2 grants and 8
qualifications per model). Releases are taken newest first, each whole: a
release that would pass a bound is left out, so older releases' entries drop
first, and the operator's entries are never displaced
([`NativeRuntimeCatalogWithReleases`](https://github.com/Layr-Labs/darkbloom-platform/blob/df61dd6f93714b4458d0eef3125c377087c08b52/coordinator/registry/cluster_release_approvals.go)).
When the catalog is short, prune the hand-posted per-build approvals of retired
builds. After the first registration, check the coordinator log: the warning
`release cluster approvals omitted` names a release left out and why, and
`cluster pair catalog replaced` reports `approvals` and `omitted_releases`;
`GET /v1/cluster/approvals` lists the derived `release/<version>/<model>/s<1|2>`
approvals. On DevNet on 2026-10-31 the coordinator served 26 approvals (25
per-model and 1 per-build) and the catalog listed 4 models, so each dev-branch
release adds 8 approvals: the 4 newest releases fit (58 of 64) and a fifth is
left out. Check the production catalog the same way before
`PROD_CLUSTER_RUNTIME_ENABLED` is set.

Rollout order:

1. The platform change merges to the platform's `dev`, and DevNet deploys it.
2. A person makes room in DevNet's catalog, if needed, and sets
   `DEV_CLUSTER_RUNTIME_ENABLED=true`.
3. This change merges to `dev`. The next dev-branch release registers with the
   block; check the coordinator log for an omitted release. A pair registers by
   itself after it updates.
4. Production follows in this order, without waiting for a DevNet proof; each
   step is a separate approval:
   1. The production coordinator deploys with darkbloom-platform#643 and
      migration 58, and with `EIGENINFERENCE_CLUSTER_PAIR_APPROVALS_FROM_RELEASES=true`,
      `EIGENINFERENCE_CLUSTER_PAIR_TRUSTED_TLS_PROXIES=127.0.0.1,::1` and
      `EIGENINFERENCE_CLUSTER_PUBLIC_ROUTING=true` in its settings.
      `EIGENINFERENCE_CLUSTER_PAIRS` stays unset, so approvals derived from
      releases are the only source. Its `/health` `build_commit` must be that
      revision.
   2. A person checks the production catalog's room and sets
      `PROD_CLUSTER_RUNTIME_ENABLED=true`.
   3. The release tag follows.
   4. After the registration, `GET /v1/cluster/approvals` lists the release's
      derived approvals, `release/0.10.6/<model>/s<1|2>` for 0.10.6, and the
      coordinator log has no `release cluster approvals omitted` for it. The
      pair-serving grants (`<approval ID>/grant`) and parity qualifications
      (`<approval ID>/q<n>`) derived beside them are not on that list: a pair
      that forms under a derived approval shows its qualification as
      `qualification_id` in its owner's
      [`GET /v1/me/cluster-pairs`](https://github.com/Layr-Labs/darkbloom-platform/blob/master/docs/reference/api-contracts.md#owner-cluster-views).

   Keep the order. A coordinator without #643 refuses a registration that
   carries the block, so the release fails after signing. A version whose
   first registration carries no block never gains one: a re-registration must
   repeat the stored block, and the coordinator answers any other with 409
   `cluster_runtime_conflict`. So if 0.10.6 registers while
   `PROD_CLUSTER_RUNTIME_ENABLED` is not `true`, it derives no approvals at
   all, and only a later version can carry the block.

To compute the facts of an installed or downloaded app by hand, give the models
explicitly. Run that app's own CLI, so the public declaration and the records
are that build's. A model given by hand has no catalog entry, so a declared
model's request envelope then admits text only:

```bash
"/Applications/Darkbloom.app/Contents/MacOS/darkbloom" cluster runtime-facts \
  --app /Applications/Darkbloom.app --model Qwen3.5-9B=/path/to/Qwen3.5-9B-folder
```

## Signed Provider Build List

`scripts/provider-release-build-list.py` keeps a signed list of the qualified
production provider builds, `provider-builds.jws`, on the GitHub release
`provider-builds`:
`https://github.com/Layr-Labs/d-inference/releases/download/provider-builds/provider-builds.jws`.
A verifier pins the provider-release public key and accepts a provider build
only when the list names its CodeDirectory hash. Until a signing key is
configured, every run is a dry run: it signs only with the
[RFC 8032](https://www.rfc-editor.org/rfc/rfc8032#section-7.1) TEST 1 key,
which no verifier accepts, and uploads nothing.

The document, `provider-builds.json`, is exactly these fields in this order,
with no whitespace:

```json
{"v":1,"typ":"darkbloom-provider-builds","app_id":"SLDQ2GJ6TL.io.darkbloom.provider","environment":"production","seq":7,"issued_at":1700000000,"expires_at":1700691200,"min_version":"0.10.20","builds":[{"version":"0.10.20","code_directory_hash":"<64 hex>","binary_sha256":"<64 hex>","source_commit":"<40 hex>","revoked":false}]}
```

The list is a compact JWS whose payload is those bytes and whose protected
header is exactly
`{"alg":"Ed25519","kid":"<RFC 7638 thumbprint>","typ":"darkbloom-provider-builds+jws"}`.
`scripts/provider-release-build-list-keys.json` pins at most two public keys,
the current one and the next; it is empty until a key is configured. A verifier
accepts a list only when:

- the header is exactly that header with a pinned key ID, and the Ed25519
  signature verifies;
- the document is in that canonical form, with this type, app ID and
  environment;
- it has not expired (`expires_at` is 8 days after `issued_at`);
- `seq` is not below the highest sequence number it has accepted.

A build matches when the list names its full CodeDirectory hash, or a 20-byte
prefix that no other entry shares, and it is not revoked and not below
`min_version`. Fetch the list over HTTPS from `github.com`, following at most
one redirect, to `release-assets.githubusercontent.com` only, without an
`Authorization` header. The list records published builds; it does not attest
how a build was produced.

Four changes make the next list, each with `seq` + 1 and new dates:

| Change | What it may change |
|---|---|
| `release` | Adds exactly this release's build, from the release run's publication artifact, checked against its digests. A version or CodeDirectory hash any earlier list named is never added again |
| `republish` | Nothing but `seq`, `issued_at` and `expires_at`: every build and `min_version` stay byte for byte |
| `revoke` | Flips the named versions from `revoked: false` to `true`; a revocation is never undone |
| `floor` | Raises `min_version` and drops only the builds below it; the floor never falls |

Every list change has three steps:

1. `prepare` computes the next list from the newest published list and writes
   the unsigned document, its SHA-256 and the exact change to the job summary
   and a run artifact. It holds no secret. The release run's job
   `provider-build-list` prepares the `release` change after a production
   publication. `.github/workflows/provider-release-build-list.yml` prepares the
   others on a dispatch.
2. `sign` reads the newest published list again, which must still be the one
   the document was prepared from, derives the change from its own inputs and
   checks it, the dates and the exact SHA-256 before it signs. For a release it
   recomputes the added build's CodeDirectory and binary hashes from the
   published release bundle (`--bundle`), after `codesign --verify -R` accepts
   the app against the team's Developer ID requirement. Sign from a separate
   device, or at least a separate non-administrator macOS user with FileVault,
   that runs no automation. Use the tool from a verified checkout (a pinned
   commit whose signature you check), the shortest cloud session and no cached
   credentials, and end the session after signing. The signer is a Cloud KMS
   Ed25519 key version ([signing with Cloud KMS](#signing-with-cloud-kms)).
3. `publish` accepts only a list that a pinned key verifies, never the test key.
   Its document must have the prepared SHA-256 and follow the newest published
   list. It uploads `provider-builds-<seq>.jws` without replacing an existing
   asset, so each sequence number is published once, then replaces
   `provider-builds.jws` and reads it back. The release run and the workflow
   share the concurrency group `provider-build-list-publication`.

The workflow's daily check (`check`) reads the published list. Once the list is
4 days old, it prepares the next re-publication and posts a notice that a
re-sign is due. With 2 days or less left, it fails and opens one issue. A
release resets the clock. Pure Ed25519 signs the whole signing input, so the
tool refuses a list over the signer's input limit and warns at half of it;
raising `min_version` keeps the list under it.

Dry run, until a signing key is configured:

- the release run's `provider-build-list` job runs after publication, with
  read-only permissions, no environment and no secret, and cannot fail the
  release (`continue-on-error`);
- the workflow's scheduled check waits for the repository variable
  `PROVIDER_BUILD_LIST_PUBLISHING`; a dispatched change starts from
  `scripts/provider-release-build-list-dry-run.json`, signed with the test key;
- `sign --dry-run --signer test` (or `--signer kms`, off CI) and
  `publish --dry-run` check everything, show the publication plan and upload
  nothing. The workflow's `prepare` and `publish` jobs refuse a ref other than
  the default branch.

### Signing with Cloud KMS

`sign --signer kms --kms-key-version <name>` signs with a Cloud KMS key version
whose algorithm is `EC_SIGN_ED25519`, through `gcloud` (`GCLOUD`, else `gcloud`
on PATH) and the account signed in to it, which needs the
`cloudkms.cryptoKeyVersions` permissions `get`, `viewPublicKey` and `useToSign`
on that key. `<name>` is the full name,
`projects/<project>/locations/<location>/keyRings/<ring>/cryptoKeys/<key>/cryptoKeyVersions/<n>`.
The tool refuses a key version that is not enabled or not Ed25519. It sends the
whole signing input as data (`gcloud kms asymmetric-sign` without
`--digest-algorithm`; pure Ed25519 hashes it inside), and verifies every
signature with OpenSSL against the key version's public key before it uses it.
The summary it prints names the key ID, the key version and its protection
level, and says when the key is not pinned.

`key --kms-key-version <name>` prints the key version's entry for
`scripts/provider-release-build-list-keys.json`. Until that entry is pinned,
`publish` refuses every list the key signs. A dry run checks one against the
key named by hand, and uploads nothing:

```bash
python3 scripts/provider-release-build-list.py key --kms-key-version "$KEY_VERSION" > kms-key.json
python3 scripts/provider-release-build-list.py sign republish --prepared prepared \
  --document-sha256 "$DOCUMENT_SHA256" --dry-run --signer kms --kms-key-version "$KEY_VERSION" --output signed
python3 scripts/provider-release-build-list.py publish republish --prepared prepared \
  --document-sha256 "$DOCUMENT_SHA256" --dry-run --keys kms-key.json --list-dir signed
```

The workflows still sign with the test key only and hold no cloud credential.

Check a list by hand (OpenSSL 3 is required; set `OPENSSL` on macOS, whose
`/usr/bin/openssl` is LibreSSL):

```bash
OPENSSL=/opt/homebrew/opt/openssl@3/bin/openssl \
  python3 scripts/provider-release-build-list.py verify --list provider-builds.jws
```

## Key epoch

The provider keeps its Secure Enclave identity key, SSD cache key and two-Mac
link keys in the keychain group of its key epoch,
`SLDQ2GJ6TL.io.darkbloom.provider.keys.e<epoch>` (DevNet and staging add
`.dev` or `.staging` after `provider`). The epoch is
`KeychainAccessGroup.keyEpoch` in
`provider-swift/Sources/ProviderBuildEnvironment/KeychainAccessGroup.swift`;
`scripts/prepare-app-attest-entitlements.py` reads it there and signs the CLI
with `keychain-access-groups` ordered as the current epoch's group, the shared group and,
from epoch 3 on, the previous epoch's group, only so that its keys can be
deleted. The provisioning profile grants `SLDQ2GJ6TL.*`, so a new group needs
no Apple change; the release lanes refuse a profile without that grant.

securityd hands a key only to a process whose signed entitlements name its
group, and a build's signature never changes, so no build of an earlier epoch
can open a later epoch's keys (threat T-073). Epoch 1 was the shared group,
which every Darkbloom-signed build holds. The App Attest shadow record and
local router account key also write exclusively to the current epoch's group.
On a miss they can migrate an older shared-group or login-keychain item and
remove the older copy after a successful write.

**Raise the epoch** (one line, and the tests that pin it) in the release that
closes a way for the provider's operator to run code in, or read the keychain or
memory of, a Darkbloom-signed provider. In the same rollout, raise the
coordinator's minimum provider version to that release and revoke the affected
builds in the [signed provider build list](#signed-provider-build-list). Do not
raise it otherwise: each raise costs every Mac its keys once.

What a raise does on each Mac at the first start of the new release:

- It creates a new Secure Enclave key, SSD cache key and (after pairing) link
  keys in the new group. Keys are never moved: one that an earlier build could
  open, or copy, would stay usable by it.
- It deletes the earlier epoch's items for its environment (the Secure Enclave
  keys, both SSD cache key generations, the install's link keys) at every
  start, without reading them.
- The SSD cache starts empty; records under the earlier key are replaced as
  they are written again.
- The coordinator sees a new self-signed Secure Enclave key, as for a new
  install. A Mac that presents the same App Attest key on the same account
  keeps its machine history; one without App Attest starts as a new machine.
- A two-Mac pair must [pair again](../provider/two-mac-cluster.md#pairing-again):
  the roster names the keys the Macs paired with.

Going back to a release of an earlier epoch finds none of its keys and creates
new ones, as a new install does; going forward again deletes them. An earlier
epoch's group that a release no longer names keeps whatever was left there,
usable only by builds of that epoch.

## Signing Certificates

Darkbloom code is accepted only when a listed Developer ID Application
certificate signed it. Team `SLDQ2GJ6TL` alone does not identify Darkbloom:
every Developer ID certificate that Eigen Labs issues, for any product, carries
that team.

| | |
|---|---|
| List | `DarkbloomSigningIdentity.certificateSHA1s` in `provider-swift/Sources/DarkbloomSigningIdentity/DarkbloomSigningIdentity.swift`: the SHA-1 of each certificate's DER encoding |
| Listed | `95b67556e04653f56ba5411d20d33dd263ef6e2a`, serial `08B5180DB23D4C0B`. Its issuer, the first Developer ID Certification Authority, expires on 2027-02-01, and Apple [stops it signing](https://developer.apple.com/help/account/certificates/replace-developer-id-certificates) on that date |
| Checks | The installer (`scripts/install.sh`), the self-updater and its rollback (`DarkbloomCodeSignature` in `provider-swift/Sources/ProviderCore/Update/DarkbloomCodeSignature.swift`), `fan enable` and both directions of the fan helper connection (`FanCodeRequirements` in `provider-swift/Sources/DarkbloomFanService/FanPeerAuthentication.swift`), the desktop app before it runs the CLI (`desktop-app/src/main/backend.ts`), and the final-app checks of `.github/workflows/release-provider.yml` |
| Copies outside Swift | `scripts/install.sh`, `desktop-app/src/main/backend.ts`, `SIGNING_CERTIFICATE_REQUIREMENT` in `.github/workflows/release-provider.yml` and `.github/workflows/provider-signing-validation.yml`, and the check commands in [installation](../provider/installation.md) and [agent setup](../provider/agent-setup.md). `scripts/test-signing-certificate-pins.py` fails when one differs from the list |
| Not covered | The Sandbox add-on is another product with its own certificate; the provider accepts it by identifier, team and Developer ID (`AddonPeerPolicy` in `provider-swift/Sources/ProviderCore/Addon/AddonPeerPolicy.swift`). A desktop preview build, a compile-time option that no release sets, checks its bundled API against the preview signer's team (`PreviewRuntime` in `desktop-app/src/main/previewRuntime.ts`). The platform serves its own snapshot of `scripts/install.sh`, so `curl \| bash` requires the list only once that snapshot is updated |

Installed code cannot learn a new certificate. A provider checks an update
against the list it was compiled with, an installed fan helper checks its
provider the same way, and an installed desktop app checks the CLI it runs.
Replace a certificate in this order:

1. Create the replacement Developer ID Application certificate in the Apple
   Developer account and read its SHA-1:
   `openssl x509 -inform DER -in certificate.cer -noout -fingerprint -sha1`.
   The list takes it as 40 lowercase hexadecimal digits, without the colons.
2. Add the SHA-1 to `certificateSHA1s` and to every copy.
   `python3 scripts/test-signing-certificate-pins.py` names a copy that was
   missed. Raise `FanIPC.helperVersion`, so that `fan status` and `doctor`
   tell operators to run `sudo darkbloom fan enable`: a helper that does not
   list the new certificate refuses a provider signed by it, and the fans then
   stay on Auto.
3. Regenerate the provisioning profile to include both certificates. The
   profile's `DeveloperCertificates` are the
   [certificates allowed](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)
   to use the App Attest, keychain group and APNs entitlements.
4. Release that version, signed by the current certificate, and a
   [desktop app](desktop-release.md) built with the same list.
5. Wait until the fleet runs that version or a later one. A provider that
   never took it refuses every build the new certificate signs; `install.sh`
   reinstalls it. A desktop app that never took its update refuses a CLI the
   new certificate signed.
6. Replace `APPLE_CERTIFICATE_P12`, `APPLE_CERTIFICATE_PASSWORD` and
   `PROVISIONING_PROFILE_BASE64`, then release. `build-and-release` fails
   before upload when the signing certificate is not listed.
7. Keep the retired certificate listed while a build it signed can still be
   installed, a fan helper it signed is in use, or a provider holds one as
   rollback material. Do not revoke it: Apple
   [stops a revoked certificate's apps from launching](https://developer.apple.com/support/developer-id/),
   while an expired certificate's timestamped signatures stay valid.

## Coordinator Certificate Pin

A release refuses every coordinator connection whose certificate does not chain
to a key in `CoordinatorPinnedAuthorities.swift`
([encryption → Coordinator connection](../architecture/security/encryption.md#coordinator-connection)).
A mis-pinned release stops every provider that installs it from serving. Before
tagging, read each coordinator's chain (read-only, in an empty directory) and
confirm an issuing certificate's key digest is in the pinned list (on
2026-12-03 each chain carried Root YE, `sCkq5UWX…`, and ISRG Root X2,
`diGVwiVY…`):

```bash
for host in api.darkbloom.dev api.dev.darkbloom.dev api.staging.darkbloom.dev; do
  echo | openssl s_client -connect "$host:443" -servername "$host" -showcerts 2>/dev/null \
    | awk -v p="$host" '/BEGIN CERT/{n++} /BEGIN CERT/,/END CERT/{print > (p "-" n ".pem")}'
  for pem in "$host"-*.pem; do
    openssl x509 -in "$pem" -noout -subject
    openssl x509 -in "$pem" -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64
  done
done
```

When a chain carries no pinned key itself (a short chain ending at an
intermediate), its top certificate's issuer must be a pinned root. Do not move
the coordinators to an issuer whose root is not pinned until the fleet runs a
release that pins it; the rotation plan is in the encryption document.

## Darkbloom Sandbox Add-on Release Keys

`darkbloom sandbox setup` installs only add-on releases whose manifest verifies
under a key in `SandboxReleaseKeys`
(`provider-swift/Sources/darkbloom/Sandbox/SandboxReleaseKeys.swift`). A
release whose `production` list pins no admitted key refuses every
setup, and the test `SandboxReleaseKeysTests` ("production's add-on release
keys are pinned") fails. The list is in the add-on's own format, a JSON object
of key ID to the 64-hex Ed25519 public key, with 1 to 16 entries. Production
key IDs are `prod-addon-release-<n>` and `prod-k8s-addon-release-<n>`; dev and
staging builds also read `development` (`dev-addon-release-<n>`,
`dev-k8s-addon-release-<n>`, `dev-vm-addon-release-<n>`).

1. Take the list from a production add-on release, never from a test or
   fixture: unpack the release's `DarkbloomSandbox.zip` in an empty directory,
   accept the app with `codesign --verify --deep --strict` against the team's
   Developer ID requirement, then copy
   `DarkbloomSandbox.app/Contents/Resources/release-keys.json` as it is. Keep
   only production key IDs; compare each key with the add-on release key's
   public key in Cloud KMS.
2. Replace `{}` in `production` with that list. A key that any test or fixture
   uses, or a published test vector (`SandboxReleaseKeys.publishedTestKeys`),
   makes setup refuse and the test fail.
3. Pin a new key in a CLI release before the first add-on release signed with
   it is offered. Keep a key listed while a release it signed can still be
   offered.
4. Before the first release with a filled list, run
   `SandboxAppSignature.check` once against a real production add-on release
   and compare its hash with `codesign -dvvv`'s `CandidateCDHashFull sha256`.
   Confirm that production's `/v1/addon/install` names release 1.3.8 or later.
5. Fill `development` the same way from a development add-on release when dev
   and staging builds must install from a development sandbox service with
   `--server`. With `{}` they install production's releases only.

## Recovery

### Resume Signing From A Retained Unsigned Build

Use this only when build and SDK qualification passed but signing failed from
workflow tooling or runner setup. Keep the tag on its original candidate, merge
the tooling correction into trusted `master`, then dispatch with the exact source
run and successful build attempt:

```bash
gh workflow run release-swift.yml --ref master \
  -f environment=prod -f resume_run_id=<source-run-id> -f resume_run_attempt=<build-attempt>
```

`scripts/provider-release-resume.py` validates repository, workflow, push/tag
origin, current signed tag, source signature/version/ancestry, both successful
jobs and one unexpired immutable unsigned artifact. It refuses a run that already
retained a signed publication artifact. Resolver and downloader both check
identity; download verifies the GitHub ZIP digest before archive/inventory/source/
version/entitlement checks.

Recovery skips compilation and SDK qualification, not signing, notarization,
packaged smoke, R2 staging or official registration. The recovery run's commit
is not the release's source commit, so its registration carries no
[release OIDC token](#release-oidc-token): an administrator approves the exact
build at the coordinator before the publication job runs. `release-provenance.json`
distinguishes original build source/run from current signing workflow source/run.
The unsigned artifact expires after three days. Missing/expired bytes or changed
candidate source require a new build and reviewed tag. This path does not move
tags or infer that a rerun picks up new source.

### Retry Staging Or Publication

After a signed artifact is retained, rerun only failed downstream jobs from that
signing run. Preserve original bytes and producing attempt even if the workflow
attempt increments. Never rerun successful signing to retry publication: a new
signature changes identity. GitHub retry can repair an incomplete `starter`
placeholder but never overwrites completed mismatched assets or incomplete
already-published releases. Investigate those states and identity/revocation
conflicts rather than bypassing them with admin approval. Implementation:
`scripts/provider_release_github.py` (`publish_github_release`), with GitHub's
[release-asset API](https://docs.github.com/en/rest/releases/assets).

## Signing Validation

`.github/workflows/provider-signing-validation.yml` is a separate manual workflow
for a full `source_sha` on `master` and an existing version. It has no environment
selector, registration, R2 upload, release, tag or deployment step; its token is
limited to `contents: read` and `actions: read`. Its build job reads no secret;
its signing job runs in the `prod` [GitHub environment](#github-environments).
Before the candidate is checked
out, `scripts/provider-release-resume.py verify-validation-source` requires a
dispatch on `master` and a `source_sha` that GitHub verifies and that is on
`master`'s ancestry (`verify_validation_source`,
`scripts/provider_release_resume/api.py`); a commit that is only on another
branch is refused. The build selects Xcode 27.2 and installs its Metal toolchain
(`scripts/prepare-metal-toolchain.py`, as the release build does) before it
compiles the Metal kernels. It checks the version, and a separate runner downloads
the unsigned artifact by its artifact id and digest and verifies it before
signing (`scripts/provider-signing-validation.py`).

Both build workflows run `scripts/provider-signing-validation.py binary-policy`
on the built products (`--cli` for the CLI, `--binary` for every other
executable), then on the staged unsigned app before archiving it, and again
after unpacking before credentials are loaded. The command requires the
executable named in `Info.plist`, a provider CLI name, and the cluster worker.
It uses `otool -L` to check the direct framework dependencies of the thin
arm64 executables and refuses AppKit, HIToolbox, Carbon, GPUToolsCapture and
MetalTools. The main CLI (`Contents/MacOS/darkbloom`, or the environment's
CLI name) is the one exception, for AppKit only. This release registers APNs
in process (0.10.28 parity), and the AppKit split is deferred to 0.11.1; see
[Legacy APNs registration](../architecture/security/encryption.md#legacy-apns-registration).
The CLI still may not link the other four frameworks directly. The enclave,
fan helper, cluster worker and cluster planner may not link AppKit. A
`darkbloom-apns-relay` helper has no exemption and is not staged. Shipping it
requires its own provisioning, enforcement of the serving parent's signing
identity, and physical registration qualification.

For an isolated Enhanced Security measurement, pass `--strict-guard-objects`,
`--checked-allocations-soft-mode`, or both to
`scripts/prepare-app-attest-entitlements.py`. Use the same flags for
`--verify` and the signing validator's `cli-entitlements` or
`bundle-entitlements` check. Bundle validation applies the requested settings
to every executable it checks. The production configuration retains
`com.apple.security.hardened-process.no-guard-objects` and leaves
`com.apple.security.hardened-process.checked-allocations.soft-mode` absent.
Changing either setting in release signing requires physical measurement.

Unpacking caps compressed and declared total member bytes at 2 GiB, individual
members at 512 MiB and count at 16,384. Unsafe links/paths, duplicate normalized
paths including case aliases, mismatched bundle/executable/version identity and
incorrect entitlements are refused. The release app contains boolean
`MetalCaptureEnabled=false` in `Contents/Info.plist`. Staging, unpack and
bundle-entitlement validation check the setting. Profile validation checks team, the `SLDQ2GJ6TL.*`
keychain group grant, production APNs, expiry and any declared application identifiers; either identifier
key, when present, must cover the provider. Conflicting/malformed declarations fail.

The signer uses the existing Apple secrets, checks the signed CLI's keychain groups
(the current [key epoch](#key-epoch)'s group first, then the shared group),
APNs and disabled debug-task entitlement, checks that every executable in the app
is signed by the Developer ID with the hardened runtime, that entitlement off and
no hardened-runtime exception entitlement
(`scripts/provider-signing-validation.py bundle-entitlements`, as in the release
lane), removes its keychain after the last
signature and before notarization ([signing key lifetime](#signing-key-lifetime)),
notarizes/staples and emits post-sign hashes. Only explicit artifacts and non-secret diagnostics
are retained for three days. The workflow never runs the candidate CLI, helper,
model or server. Runtime smoke, installation and model correctness are separate
checks; this is not the release workflow's `validation_only` mode.

## Verification

After authorized publication, inspect the selected environment read-only:

```bash
COORD=https://api.darkbloom.dev
curl -fsS "$COORD/v1/releases/latest?platform=macos-arm64" | jq .
curl -fsS "$COORD/api/version" | jq .
curl -fsS "$COORD/v1/admin/releases" -H "Authorization: Bearer $ADMIN_KEY" | jq '.releases[] | {version, active, created_at}'
```

`/v1/releases/latest` selects the highest active semver for the platform, not the
last inserted row. No release row means 404; the display fallback on `/api/version`
does not repair installer/update discovery. Verify URL and all hashes, not version
alone. For separately authorized clean-Mac installation, verify installer hashes
and `darkbloom --version`; preserve existing provider workloads.

Auto-update checks the same latest endpoint after an initial five minutes and
every thirty minutes unless disabled by `auto_update=false` or
`DARKBLOOM_NO_UPDATE_CHECK`
(`provider-swift/Sources/ProviderCore/ProviderLoop+AutoUpdate.swift`). Monitor
platform release-policy acceptance and version adoption separately. Optional
signed-artifact tests should exercise restart/write-budget persistence, encrypted
inference, lifecycle/worker resumption and relevant model/media behavior without
claiming that CI/notarization proved those physical outcomes.

## Rollback

Rollback needs its own explicit authorization. A registered version is hash-pinned;
do not replace its bytes or re-register it with a different artifact.

1. Deactivate the bad release through the external admin API. In-use protection
   can return `409 release_in_use`; force removal can leave connected providers
   unroutable until downgrade, so it needs an explicit operator decision.
2. Verify that `/v1/releases/latest` selects the intended remaining active version
   and that its URL/hashes and current qualification remain valid. Runtime policy
   must retain needed older official builds during adoption.
3. Repoint both R2 convenience aliases to that exact verified version's immutable
   bundle-digest object. Do not assume a hardcoded previous version or use the
   older version-only object layout. Installers use the API's versioned URL;
   the aliases still serve legacy clients.
4. Adjust the GitHub release's public status and record the actual outcome.
   Fix forward with a new reviewed patch version, never overwritten signed bytes.

Deactivation stops new installs only: a Mac already on the bad release stays on
it, because the updater never installs an older version. A provider who needs
the previous release on a Mac now runs `darkbloom update --rollback` there
([roll back](../provider/installation.md#roll-back-to-the-previous-release)). It
restores the release the updater kept when it installed the bad one and
quarantines the bad one on that Mac, contacts no coordinator, and leaves
automatic updates on, so the fixed patch version installs normally.

Permanent binary revocation is distinct from release deactivation. An authorized
platform administrator can use `POST /v1/admin/app-attest/builds/revoke`; registration
retries cannot undo its tombstone. Recover with another reviewed signed build,
not a deleted revocation row or relaxed runtime gate. The old admin build-approval
API remains a compatibility/recovery tool, not a normal release step.

## Deterministic Build And Signing Audit

Run the read-only release pipeline audit before changing packaging, signing
validation or notarization steps:

```bash
python3 scripts/provider-release-determinism-audit.py
python3 scripts/provider-release-determinism-audit.py --strict --format json --receipt audit.json
python3 scripts/test-provider-release-determinism-audit.py
```

The audit hashes the 39 pipeline sources into a canonical receipt
(`receipt_sha256`, no timestamps or absolute paths) and checks cold release
lanes, pinned Actions, toolchain pins, source and submodule binding, artifact
identity, unsigned manifests, keychain isolation, secret scoping, certificate
pin requirements, signed-bundle verification, Accepted and stapled
notarization, and receipt binding. `--strict` fails on advisory findings; the
2026-12-16 baseline reports P2 findings for provider distribution tar archives
missing `COPYFILE_DISABLE=1`, missing desktop certificate leaf pin verification,
and missing notary submission binding in published provenance, plus P3 findings
for release tar creation using raw tar metadata, desktop notary result
retention, notary credentials on the command line and published submodule pins. The audit
and archive helper are opt-in scripts: no release job invokes them, and they do
not change signing keys, keychains, certificates or existing pipeline
behaviour.

`scripts/provider-release-canonical-archive.py` writes deterministic tar.gz
archives for a staged tree: sorted members, fixed 1980-01-01 UTC mtime, empty
owner metadata, normalized 0755/0644/0777 modes, no AppleDouble or metadata
entries, safe internal symbolic links including chained links, PAX headers only
for long paths or symlink targets, and gzip mtime 0 with no embedded file name. Verify and digest archives, and test the helper, with:

```bash
python3 scripts/provider-release-canonical-archive.py verify --archive bundle.tar.gz
python3 scripts/provider-release-canonical-archive.py digest --archive bundle.tar.gz
python3 scripts/test-provider-release-canonical-archive.py
```

## Related

- [Local builds and native resources](../developer/build.md)
- [Provider and SDK tests](../developer/test.md)
- [Pinned platform deployment reference](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/operations/coordinator-deploy.md)
- [Pinned release-policy reference](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/operations/release-policy-rollout.md)
- [Pinned release API reference](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/api-contracts.md)

The cluster service LaunchAgent must include `AssociatedBundleIdentifiers`
for the installed app. Verify the normal `darkbloom cluster` flow after both
setup terminals exit, including leases and an outbound follower connection on
each Mac. A foreground CLI check does not qualify background Local Network
access. Keep the signing identity consistent across builds and retain final
post-signing executable hashes.

## Qualification products

The SDK 27 qualification build uploads one test archive. Five shards consume the artifact by ID and verify its digest before running the suite. Keep qualification separate from the credentialed release call. The offline qualification helper checks candidate identity; its output alone does not authorize signing, publication or resume.
