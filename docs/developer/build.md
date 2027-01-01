# Build The Provider And Landing

> Last updated: 2026-12-28

Build the provider, its source-matched native resources, and the independent
landing site from this repository. Backend, sidecar, console and admin builds
belong to the sibling platform repository.


Build the optional APNs relay with
`swift build --package-path provider-swift --product darkbloom-apns-relay`.
It builds separately from the serving CLI and depends on the macOS SDK. No
release stages it: the CLI registers for APNs in process.
For built and staged products, run `scripts/provider-signing-validation.py binary-policy`
with `--app`, `--cli` for the built CLI (the one executable that may link AppKit),
or repeatable `--binary` arguments. See
[release validation](../operations/provider-release.md#signing-validation) for its scope.


For the Bonsai 9B request-generation regression, build the control-only
`darkbloom-cluster-pair-check` product in `libs/darkbloom-cluster-worker` and run
[the tokenizer metadata check](test.md) with the exact model metadata directory.
This executable links the prompt tokenizer and qualification driver, without
loading the native model runtime or requiring a Metal library.

The model-free local HTTP parity suite uses the normal ProviderCore test build:
`swift test --package-path provider-swift --filter ClusterAPIParityTests`.
It binds only loopback listeners and scripted engines, without model downloads
or GPU execution. See [test coverage and limits](test.md).

## Prerequisites

Use sibling `Darkbloom/d-inference` and `Darkbloom/darkbloom-platform` checkouts.
Verify your remote and branch first; do not upload backend code here.
Install the versions in `mise.toml` and initialize recursive submodules:

```bash
mise install
git submodule update --init --recursive
```

Native provider builds require Apple Silicon and the Xcode/Metal toolchain
selected by `scripts/prepare-provider-release-toolchain.sh`. Do not substitute
an arbitrary prebuilt metallib or infer GPU qualification from compilation.
Keep separate worktrees/output directories for independent native builds;
never share an active Swift scratch path or another suite's GPU reservation.

After changing provider authorization summaries, rebuild the provider test
product before running the [authorization guidance tests](test.md#provider-authorization-guidance).
They exercise shared production decisions without invoking status/doctor's
host probes or native Apple operations; signed-release qualification remains
separate.

## Sovereign security checks

`provider-swift/Sources/CSovereignHardware/` builds with ProviderCore. On
Apple ARM64 it probes `FEAT_DIT` before using the DIT register. The timing
guard, weight vault, GPU scrubber and TOPLOC implementation compile without
MLX imports. Run the focused suites from the root with the provider's normal
test prerequisites in place.

```bash
swift test --package-path provider-swift --filter 'DataIndependentTimingAndSiliconFloorTests|SovereignWeightVaultTests|SovereignGPUKVScrubberTests|TOPLOCCommitmentTests'
swift test --package-path provider-swift -c release --filter 'SovereignWeightVaultTests.testAdmissionAndBuildSpecificOperatorBypass'
```

The release run exercises rejection of the operator bypass. Live DIT and Metal
tests require access to the host feature sysctls and a Metal device. The Metal
suites use small synthetic buffers and the signing suite uses a test key.

The standalone process-hardening package builds and tests independently of
MLX. Run the [startup hardening tests](test.md#startup-hardening) on macOS.

## Cluster metadata check builds

The worker capability and worker startup-argument checks link the actual
`DarkbloomClusterRuntime` through `libs/darkbloom-cluster/Tests/Support/native-metadata.sh`.
GLM catalog metadata uses MLXLLM types, so these checks need the pinned native
dependencies and Xcode toolchain even though they execute only metadata and
argument admission. They do not construct a model, initialize a GPU group or
prove native inference.

Their default build directory is a canonical temporary directory outside the
checkout. To reuse this build between the two serial checks, set
`DARKBLOOM_CLUSTER_METADATA_BUILD_ROOT` to a dedicated scratch directory outside
file-sync folders. Never reuse an active provider or worker build directory.
See [Two-Mac Cluster Checks](test.md#two-mac-cluster-checks) for execution scope.

## Build

The Bonsai 9B cluster tests link the same pinned Runtime and MLX libraries as
the worker. Use an isolated scratch directory and source-matched MLX resources
even for CPU lazy-shell tests; compilation is not pair qualification. The
focused suites and their scope are listed in [the test guide](test.md#prerequisites).

```bash
make provider-build
make landing-install landing-build
```

`make provider-build` builds Swift products and stages the metallib through
`scripts/fetch-metallib.sh`. The kernel source is nested under
`libs/mlx-swift/Source/Cmlx/mlx`, matching the Cmlx target. Top-level `libs/mlx`
is a separate dependency pin. Native resources must match the compiled host
library; a warm cache cannot waive that requirement.

`provider-swift/Package.swift` pins SwiftNIO at exactly 2.100.0 for the local
server's transport and the embedded-channel tests; swift-nio-extras and
swift-nio-http2 follow it in `Package.resolved`. The kernel lists in
`provider-swift/Sources/CKernelLists` (Qwen4, Gemma 4 and Inkling 2) are embedded
in the executable by `#embed`, so the target excludes each `.jsonl.xz` file as a
resource. Name a new list there too.

MLX's configure fetches Apple's metal-cpp headers from developer.apple.com,
and CMake's FetchContent does not try again when the download fails. On a
Darkbloom macOS sandbox runner, the image carries that archive at
`/usr/local/libexec/darkbloom/share/metal-cpp/metal-cpp_26.zip`. When the
nested MLX core names that archive and its SHA-256 is the one the script pins,
`scripts/fetch-metallib.sh` unzips it into the build directory and passes
`-DFETCHCONTENT_SOURCE_DIR_METAL_CPP`. The build then makes no download from
developer.apple.com; MLX's other dependencies still come from GitHub. In any
other case, FetchContent downloads the archive as before.
`MLX_METAL_CPP_ARCHIVE` names another local copy of that archive, under any
file name, which must have the same SHA-256. The headers are the same bytes either way, so the metallib and its
cache key do not change.

The pinned core orders fast Metal fence waits after earlier kernels in the
current concurrent pass as well as prior passes. Rebuild the Cmlx host object
when changing this pin. This fence change has no shader or C-header delta;
continue checking resource identity against the actual nested core.

The SDK has independent test products under `libs/mlx-swift-lm`; rebuild and
stage their resources as well as the provider test product when validating a
native runtime change. The SDK's `MiMoOpenRouter` media fixtures are test-only
resources, not provider product resources. MiMo provider fixture preparation
uses bounded synthetic weights; the genuine audio codec is a separately
hash-verified input. See [provider and SDK tests](test.md#provider-and-sdk).

Building the GLM5Next target, media, MTP and loader candidates does not
register the architecture with the model factories or provider. Follow the
[prerequisite test procedure](test.md#glm5next-prerequisite-tests); do not use a
successful SDK build as proof of the [complete integration](../design/glm53-flash-native.md).

The GLM official template uses numeric attribute access such as
`content.0.type`, which the pinned Swift-Jinja 2.3.6 does not parse. Builds use
the ordinary locked Swift-Jinja pin with no SwiftPM edit mode or dependency
patch. Our `EigenLabs/GLM-5.3-Flash-MLX-NVFP4-mtp` artifact instead ships a
separately identified template that writes those accesses as `[0]` subscripts.
Its derivation and equivalence evidence are in
`fixtures/prompt-contract/glm53-flash/`. Do not modify ignored build checkouts or
rewrite another artifact's template to hide the parser limitation.

The SSD test working-volume selector is runtime-only fixture configuration;
it does not change the provider cache or Swift/native build inputs. Rebuild
provider test products after fixture-source changes before using `--skip-build`,
then apply the optional directory override at execution time as documented in
[SSD test working volume](test.md#ssd-test-working-volume).

MiMo tool-schema regression checks require a rebuilt provider test product after
source changes. Reuse only an inactive, owned scratch directory with the selected
public gitlinks and locked package graph; record the resulting test executable
identity before any `--skip-build` selection. The [focused fixture recipe](mimo-prompt-fixtures.md#tool-schema-ingress-regressions)
uses metadata and scripted generation, not a substitute native runtime or a
binary copied from a different dependency composition.

Native checkpoint and live-attention precision changes require the matching
provider and SDK pins. Build both test products before the
[checkpoint-storage gates](test.md#native-inference-checkpoint-storage-qualification);
a new CLI alone does not update an old test binary or qualify a checkpoint format.

`landing/` has its own npm lockfile, configuration and API routes. It needs a
Next.js server runtime, not static file hosting. Follow its [README](../../landing/README.md)
for local development; keep production credentials out of builds and tests.

### Cluster Packages

`provider-swift/Package.swift` depends on the local package `libs/darkbloom-cluster`
(protocol, process, security, remote and placement products linked into
`ProviderCore`) and on `libs/darkbloom-process-hardening`, whose
`LaunchConstraints` reader `ProviderCore` uses to check the worker it launches.
It declares the test-only `cluster-member-fixture-child`
executable target. The cluster worker is its own package,
`libs/darkbloom-cluster-worker`, built natively for macOS 26.2 with the real
JACCL backend by `libs/darkbloom-cluster-worker/build-native-worker.sh`, or for
a release by `scripts/build-cluster-helpers.sh`
([cluster helpers](../operations/provider-release.md#cluster-helpers)). Build
the worker with the same source-matched metallib as the provider.

The Qwen3.5/3.6 MoE tensor-parallel path uses these same native targets and pinned
SDK; it introduces no alternate build flags. Run its
[focused metadata and tensor checks](test.md#focused-qwen35-moe-tensor-parallel-checks)
before installing a worker for paired hardware qualification.

### Vendored TOMLKit

`provider-swift/Package.swift` builds TOMLKit, which reads and writes
`provider.toml`, from the local package `libs/TOMLKit`, not from the release. It
is TOMLKit 0.6.0 (with toml++ v3.4.0) changed only to free what it allocates:
0.6.0, the latest release, never freed the tree a parse builds or the buffers its
reads return, so every parse of `provider.toml` stayed in memory. Each
`TOMLTable`, `TOMLArray` and `TOMLValue` holds the `TOMLNodeOwner` of its node's
tree, which deletes the tree once the last of them is gone
(`libs/TOMLKit/Sources/TOMLKit/TOMLNodeOwner.swift`). The public API, parsing and
formatting are unchanged. `libs/TOMLKit/README.md` records the upstream revision,
every changed file and both MIT licenses. To take a newer release, copy it, reapply
the change and run `TOMLParseMemoryTests`
(`provider-swift/Tests/ProviderCoreTests/Config/TOMLParseMemoryTests.swift`).

## Electron Desktop App

`make desktop-install`, `make desktop-build`, and `make desktop-package` build
and package the app without publishing. The frontend uses the Swift CLI's local
API. See [desktop development](desktop-app.md) for the isolated preview,
component boundary, and signed release qualification.

For a Developer ID signed desktop DMG with a bundled review API, follow the
[signed local preview procedure](desktop-app.md#signed-local-preview).
`desktop-app/scripts/package-preview.mjs` keeps this build separate from the
regular release app and verifies the bundled API's signing team, and that
electron-builder left it without entitlements. The desktop release refuses any
provider executable in the app (`scripts/desktop_app_code.py`).

`make desktop-api-test` exercises the real Swift control API against isolated
local fixtures (`scripts/test-desktop-api.py`). The fixture never starts a
serving provider or changes its credentials.

## SDK 27 Release Builds And Caches

Release compilation uses `blacksmith-12vcpu-macos-27`. SDK qualification runs
first, on five other Macs: a Darkbloom Sandbox for each shard when the plane
grants lane `release-qualify`, else `blacksmith-12vcpu-macos-27`
([Release qualification on Darkbloom](#release-qualification-on-darkbloom)).
Each qualification shard runs three of the 15 CI provider selections at the
same time on its 12x32 lane, one fifth of the suite per shard.
Both use the `release` toolchain. Signed validation's older-OS smoke uses
`blacksmith-12vcpu-macos-26`: it runs the signed app and compiles nothing.
`scripts/prepare-provider-release-toolchain.sh` selects the toolchain after
checkout. It tries the image's Xcode first, then each installed
`/Applications/Xcode*.app`, newest first. It takes the first Xcode with SDK
27.2, else the first with another accepted SDK. An explicit `DEVELOPER_DIR` is
the only candidate. When it selects another Xcode than the image's, it exports
`DEVELOPER_DIR`, so Metal, `xcodebuild` and signing use the same Xcode.
`DARKBLOOM_PROVIDER_TOOLCHAIN` sets what it accepts:

| Mode | Used by | SDK | Apple Swift |
|---|---|---|---|
| `release` | `release-provider.yml`, `provider-signing-validation.yml`, master and dispatched SDK 27 release preparation | 27.2 (Xcode 27.2) | 6.4.2 |
| `qualification` (default) | Provider CI (`provider-tests.yml`, called by `ci-dev.yml` and `ci-master.yml`), pull-request SDK 27 release preparation, the Darkbloom Sandbox macOS CI base check | 27.2, or 27.0 (Xcode 27.1) | 6.4 or 6.4.x |

SDK 27.0 stays accepted in `qualification` only while the Darkbloom Sandbox
production macOS CI base is on Xcode 27.1. Remove it when that base is on
Xcode 27.2. Darkbloom Sandbox's `images/macos/pins.env` mirrors the
`qualification` values.

SDK 27.2 declares Foundation's `Date.>=` and `Date.<=` as back-deployed before
macOS 27.2. Swift 6.4.2 compiles each `Date >= Date` and `Date <= Date` into a
call through a weak import, behind an OS version check. Pre-release macOS 27.2
builds (for example 26B5091g) pass that check but do not export the symbols, so
the call jumps to address 0. Do not compare Dates with `>=` or `<=`. Write
`a.timeIntervalSince(b) >= 0` for `a >= b` and `a.timeIntervalSince(b) <= 0`
for `a <= b`; `<`, `>` and `==` are safe. Two checks keep the pattern out:

| Check | Where it runs | What it reads |
|---|---|---|
| `scripts/check-date-comparisons.py` | The `ci-plan-checks` job (Check the CI plans) of `provider-tests.yml`, which the `Provider Tests` gate requires (every CI run, dev included), and Release Integrity (`ci-master.yml`) | Shipped Swift source. It finds Dates by syntax, by the declaration in scope and by declared names. It refuses `>=` or `<=` passed as a function. It has no types, so it can miss a comparison |
| `scripts/check-provider-weak-imports.py` | The release lane of `.github/actions/provider-release-build`, after the products and cluster helpers are built | The built binaries (`nm -m`). It fails on any import of the two symbols and names the calling functions (`otool -tV`) |

The `scripts/provider-release-swift.sh` wrapper keeps native SwiftPM
compilation and linking on the selected SDK. Ordinary development retains the
package's Swift 6.3 minimum; release evidence must use the selected release
toolchain.

Pinned Python 3.12.10 and checksum-verified CMake 3.31.12 provide missing build
tools. `scripts/install-release-cmake.sh` uses the CMake 3.31.12 that Darkbloom macOS
images unpack from the same checksum-verified archive into
`$RUNNER_TOOL_CACHE/cmake/3.31.12/universal`, when its `universal.complete`
marker exists and the binary reports that exact version; elsewhere it
downloads and verifies the 80 MB archive. `scripts/prepare-metal-toolchain.py` requires a working compiler probe,
not merely a completed component download. It clears stale discovery state,
waits boundedly for registration, and uses Apple's component export/import
fallback. The specific transient asset-catalog download error gets at most
three attempts within the setup deadline; other failures remain fatal. It
never silently switches to an older Xcode.

Both release lanes call `.github/actions/provider-release-build/action.yml`.
Only optimized compilation transfers an unsigned app, its inventory, SwiftPM
resource bundles and matching metallib to signing. Qualification runs the
provider tests and isolated native gates. In a release, both lanes compile
cold: `release-provider.yml` and `release-qualify.yml` set
`CI_ACTIONS_CACHE: 'off'`, which skips every cache step of the action
([Release qualification on Darkbloom](#release-qualification-on-darkbloom)).
Only SDK 27 release preparation (`provider-release-cache.yml`) and CI use its
caches.
Signing verifies the source, version, SDK, inventory and entitlements before
importing its certificate. See [release qualification](test.md#sdk-27-release-qualification).

## The `dev` branch

On the `dev` branch a plain `swift build` is a DevNet build:
`DARKBLOOM_RELEASE_ENVIRONMENT` defaults to `dev`, so the provider talks to
`https://api.dev.darkbloom.dev` and nothing else. On master the default is
`prod`. Set `DARKBLOOM_RELEASE_ENVIRONMENT=prod` to build a production binary
from the `dev` branch.

CI enforces the master default. CI (master)'s Release Integrity job runs
`scripts/provider-build-default.py`: a pull request into master, or a push to
master, fails unless the default is `prod`. Every release of master runs the
same check and stops before the build if the default is not `prod`. CI (dev)
has no Release Integrity, so no CI job checks `dev`'s default.

Use the `dev` branch to run a provider from source against the DevNet
coordinator. A push to `dev` that changes the provider publishes the DevNet
release through `.github/workflows/release-dev-branch.yml`
(see `docs/operations/provider-release.md`).

Rules for the branch:

- Changes reach `dev` through pull requests into `dev`, which land as merge
  commits, and through merges of master into `dev`.
- `dev`'s changes reach master through pull requests into master.
  [#1688](https://github.com/Layr-Labs/d-inference/pull/1688) merged a snapshot
  branch of `dev` with a merge commit, for which an admin briefly allowed merge
  commits on the squash-only master ruleset; 0.10.6's cluster changes reached
  master as a squash-merged pull request of `dev` with master merged in.
- Master keeps one commit of its own, `e9babca4`, which sets plain builds back
  to `prod`. A merge of master into `dev` reverts that commit on its sync
  branch, so `dev` keeps its DevNet default.
- Never tag a commit on `dev`. Tags publish production, from master.

`scripts/provider-release-cache.py` separates optimized and qualification Swift
caches by compiler/SDK, architecture, absolute checkout/toolchain paths,
dependency pins and build recipe. `DARKBLOOM_RELEASE_ENVIRONMENT` also separates
dev and prod products. A source commit identifies an immutable generation;
compatible restore prefixes never cross these boundaries. The Metal cache
includes nested MLX source, compiler binary SHA and CMake recipe identity.
The optimized cache also holds the scratch directory of the native cluster
worker build (`libs/darkbloom-cluster-worker/build-native-worker.sh`), so
unchanged MLX and cluster objects are not compiled again. Its Metal library is deleted on
restore, and the worker's JACCL and macOS 26.2 checks run on every build.

The cache's `snapshot-mtimes` and `restore-mtimes` commands restore timestamps
only for tracked files whose contents are unchanged. They do not restore source
contents or touch untracked files, links, Git metadata or paths outside the
checkout. Changed/new files rebuild. Runtime resources are restaged and verified
after restoration; archive caching is not permission to reuse stale resources.

`.github/workflows/provider-release-cache.yml` warms both lanes on relevant
`master` changes and on pull requests labeled `run-release-ci`. PR caches do
not seed `master`; tags can restore default-branch caches but not another tag's
cache. Successful compilation can save objects even if later qualification
fails, while publication remains blocked. Runner quotas can serialize the two
jobs; measure transfer, build and whole-job time rather than promising a fixed
release duration.

`scripts/stage-swiftpm-resource-bundles.sh` copies the selected product's
SwiftPM bundles into `Contents/Resources`. It requires nonempty regular files
for `pagedattention.metal` and the three Qwen4 preambles in the MLXLMCommon
bundle. The SDK compiles the kernels from strings embedded in the binary;
see [resource and release tooling checks](test.md#focused-tooling-checks).

The script also copies the license texts of the open-source code in the app from
`provider-swift/ThirdPartyNotices` to `Contents/Resources/ThirdPartyNotices`,
without the `kept` folder, and fails when they are missing.
`scripts/third-party-notices.py collect` writes them from the SwiftPM checkouts
and `libs/`: run it when a dependency is added or updated. Its `check` needs no
network and fails when a package, a vendored component or a source file with
someone else's notice is not covered.

## CI Workflows

Two workflows run CI. Both run the same plan, `.github/workflows/provider-plan.yml`,
then the same tests, `.github/workflows/provider-tests.yml` (the build jobs,
the provider shards, the cluster jobs, the CI plan checks and the `Provider Tests` gate). Pull
requests and pushes run the same jobs; only pushes save caches.

The plan has three jobs, one after another. The first, `Resolve the commit to
test`, resolves a dispatch's `ref` (it does nothing on other events). The
second, `Plan the components to test`, runs the component classifier
(`scripts/ci-component-paths.py`), then the tree lookup
(`scripts/ci-tested-tree.py`, only when the classifier succeeded), then
chooses the components the test jobs run: the classifier's, or none when the
tree was tested. A failed or skipped lookup leaves the components to test. A
failed classifier, or a refused dispatch `ref`, makes the `Provider Tests`
gate fail. The third job, `route`, sends the run's one route request. No macOS
job starts before the route job ends.

CI tests each change once (`scripts/ci-tested-tree.py`). The gate of a passing
run that tested something uploads an empty artifact named
`ci-tested-<tree>-<base>-<head>-p<0|1>c<0|1>m<0|1>`: the tree it tested, the
event's base and head commits (`push` and the pushed commit for a push), and
the components that ran (provider, cluster, MiMo audio). Before testing, a run
looks for a record of its own change that covers every component it selected:

- a pull request: its own tree, base and head;
- a push of commit S: S's tree with S's two parents as base and head (the pull
  request that S merges, tested against S's first parent), or an earlier run of
  the same push.

The record counts only when the run that uploaded it completed successfully,
ran the same workflow file of this repository (not a fork) for the matching
event, and tested the record's head commit. Then the run starts no test job
and the gate passes, citing that run. A pull request is tested on its test
merge commit, so the push of its merge commit, when the base branch did not
move meanwhile, has the same tree and is not tested again. A squash or rebase
merge has one parent and is tested again. Any doubt (no record, a failed or
foreign run, an API error) runs the tests. Such a push runs only the build jobs
of the components it changed, without an upload, so the branch caches stay
fresh.

Pull requests and pushes into `dev` select the components their diff touches.
Pushes to `master` and pull requests into `master` select every component, so a
`master` record always covers the whole suite.

The job `ci-plan-checks` (Check the CI plans) checks the CI plans on every
run, skipped or not, beside the test jobs: the cluster plan's audit
(`scripts/cluster-test-plan.py audit`) and the self-tests of the shard plans,
the component classifier, the tested-change lookup, the route and the workflow
pins. It also runs the offline self-tests of the prompt fixture downloaders
(`scripts/test-prepare-prompt-fixtures.py`,
`scripts/test-prepare-mimo-prompt-fixtures.py`,
`scripts/test-prepare-mimo-image-http-fixtures.py`) and of the MiMo audio codec
download (`scripts/test-prepare-mimo-audio-fixtures.py`), the GPT-OSS checkpoint and
replay tools' CPU tests (`scripts/test_gptoss_checkpoint.py`,
`scripts/test_gptoss_replay.py`; Python 3.11+) and the Date comparison checks.
It needs no Mac and no test result, so it runs from the start of the run, and
the gate fails unless it succeeded. `dev` has no Release Integrity, so these
run there too. It reads its own lane, `ci-plan-checks`, which the plan asks
for on every run that runs the test jobs: a Darkbloom Linux sandbox (4x16)
when the plane grants one, otherwise GitHub-hosted `ubuntu-24.04`, where it ran
before it was routed. The test jobs usually outlast it by minutes, so the
sandbox's start mainly delays a run that tests no component (9 of 101 runs
from 09:00 to 23:00 UTC on 2026-11-20). In that window the test jobs of every
completed run outlasted it by at least 66 s, while a Darkbloom Linux job
waited 21 s for its runner at the median, 53 s at the 90th percentile and 84 s
at most.

| Workflow | Runs for | Jobs |
|---|---|---|
| `ci-dev.yml` (CI (dev)) | pull requests into any branch but `master` when opted in via one-shot `run-ci` or `run-gpu-ci` label (`gh pr edit <PR> --add-label run-ci`), pushes to `dev` (coalesced with `cancel-in-progress`), manual `workflow_dispatch`, the daily dispatch from `ci-dev-nightly.yml` | provider and cluster tests only |
| `ci-master.yml` (CI (master)) | pull requests into `master` on a label or at ready-for-review, never on a push (`Release Integrity` and `Docs Lint` run on every label event; macOS test suites are opt-in via one-shot `run-ci` or `run-gpu-ci` label and use path filtering), pushes to `master`, manual `workflow_dispatch` with an optional `ref` | `Release Integrity`, `Docs Lint`, and (when opted in, pushed or dispatched) provider and cluster tests |

### Opt-in PR CI, GPU Shards, And Manual Full Runs

Pull requests into `dev`, stacked branches, and `master` do not start the macOS
provider and cluster test suites automatically on every push or draft edit. Add
the one-shot `run-ci` label (`gh pr edit <PR> --add-label run-ci`) to run the
blocking macOS suites once (a GitHub-hosted `ubuntu-24.04` `unlabel` job
removes the label immediately when the run starts, and unrelated label events
use an isolated concurrency group so they never cancel an active run). PR CI
runs on the `run-ci` label or at ready-for-review: no workflow runs on a push to
a pull request's branch. On `master` pull requests, `Release Integrity` and
`Docs Lint` run on every label event and at ready-for-review (so a label never
leaves a skipped, passing `Release Integrity` behind), while
`scripts/ci-component-paths.py` path-filters the macOS test suites instead of
forcing a full run on docs-only PRs. `desktop.yml`, `landing.yml` and
`nightly-linear-package.yml` run on pull requests that change their paths, on
`run-ci` or at ready-for-review; `docs-impact.yml` on `run-ci`, on adding or
removing `docs-not-needed`, or at ready-for-review.

### Run CI On One Commit

```bash
gh workflow run ci-dev.yml --ref dev -f ref=<sha>
gh workflow run ci-master.yml --ref master -f ref=<sha>
gh workflow run ci-dev.yml --ref dev -f pr=<n> [-f ref=<its head>]
```

With `pr`, the run tests that pull request's test merge commit
(`refs/pull/<n>/merge`, its head merged with its base), as a pull request run
does, for a head in this repository; `ref`, if given, must be the head, since
GitHub keeps a merge commit of the head only. The tested-tree record then names
the pull request's base and head.

`ref` is a SHA (short or full) or a branch, and the commit must be on a branch
of this repository; a commit that no branch holds, such as a fork's, is
refused and nothing runs. `--ref` picks the workflow file that runs. The plan's
`commit` job (`provider-plan.yml`) resolves `ref` once to a full SHA; every
checkout of the tested tree, the tested-tree record and the run name
(`CI (dev) at <ref>`; pass a short SHA to see one) use it. A dispatch selects
every component and never skips a tested tree. Its check runs belong to the
head of `--ref`, not to the tested commit, so when the two differ Release
Integrity reports as `Release Integrity (dispatch)` and never satisfies
`master`'s ruleset. The route job sends no OIDC token (this repository is
public), on a dispatch as on any event.

The non-blocking `Cluster GPU Tests (shard 1..3)` jobs run only when `cluster`
is selected and the trigger is a `master` push, a manual `workflow_dispatch`, or
a pull request labeled `run-gpu-ci` (`gh pr edit <PR> --add-label run-gpu-ci`);
normal PR runs and `dev` pushes skip them. `.github/workflows/ci-dev-nightly.yml`
dispatches `ci-dev.yml` on `dev` every day at 07:31 UTC, so the GPU shards run
on `dev` once a day without a label. GitHub runs schedules only from the default
branch, so this dispatch starts once the file is on `master`.

`SDK 27 release` and `SDK 27 qualification`
(`.github/workflows/provider-release-cache.yml`) take 20 to 40 minutes each.
On a pull request they run only when the one-shot `run-release-ci` label is
added (`gh pr edit <PR> --add-label run-release-ci`). The workflow's `unlabel`
job removes the label when the run starts, and other labels never cancel an
active run. Add the label to a pull request that changes the release build
(`release-swift.yml`, `.github/actions/provider-release-build`, the release
toolchain or cache scripts). No ruleset requires these jobs. The daily `master`
warm (06:47 UTC) and manual dispatches run as before, and the release flow
reads only those `master` runs.

All AWS Bedrock workflows
(`.github/workflows/threat-model-review.yml` and
`.github/workflows/bedrock-smoke.yml`) are currently paused:
`pull_request_target` has been removed from `threat-model-review.yml`, and every
job in both workflows is gated on `vars.BEDROCK_SCAN_ENABLED == 'true'` (which
remains `false` while paused so neither Bedrock nor its OpenRouter fallback can
run).

A manual `workflow_dispatch` of `ci-dev.yml` selects every component (including
Cluster GPU shards and the MiMo audio gate) and never skips a tested tree;
dispatched runs share concurrency group `ci-dev-dispatch` without cancelling an
in-progress dispatch. On `dev` and `master` pushes, `scripts/ci-tested-tree.py`
deduplicates both two-parent merge commits and single-parent squash merges by
matching the tested git tree hash, skipping both test and build jobs when a
successful run of the same workflow already covered the exact tree.

`.github/workflows/darkbloom-route.yml` makes at most 2 attempts by default:
after a transient plane error (a transport error, 408, 429 or 5xx) it waits
1 second (up to 15 seconds when a 429 names a longer numeric `Retry-After`),
asks once more, and then falls back. A caller can set
`max-attempts` up to 9 for bounded exponential backoff; no caller does.
`.github/workflows/darkbloom-watchdog.yml` rescues only runs where zero
Darkbloom jobs of the attempt have started or succeeded so partially completed
Darkbloom runs are never cancelled onto paid fallback runners.

With two provider shards, a full run took about 13 minutes and 110 macOS
job-minutes: about 31 for the build jobs, Cluster Release Build Checks and
Cluster GPU Tests, and about 79 for the 9 blocking test shards. Since
2026-11-20 the provider suite runs in four shards, so a full run has 11
blocking test shards. In ten runs of that day, provider shard 2 ended 6.5 to 11
minutes after the provider build, the other shards mostly 4.5 to 7.5 minutes
after it: the shard weights predated the 4-vCPU lanes, on which one suite ran
seven times longer ([provider shards](test.md#provider-and-sdk)). Refreshed,
they planned every shard at about 232 s of tests and fixed work. On Darkbloom
the last shard still ended about 100 s after the others: after its Swift
tests it ran the gates that run once, and everything after its Swift tests
took 238 s on 4 vCPUs (run 44771184962) against 107 s on a 12-vCPU Blacksmith
runner (run 44843788822). Those gates now run in Provider Gates, a job of
their own that starts beside the build as the shards do, so a full run has 12
blocking test jobs, and the planner plans every shard at about 196 s. Since
2026-11-21 the provider suite runs in five shards and the cluster runtime
tests in seven, so a full run has 15 blocking test jobs. On four provider
shards each planned 177 s; on five the shard that holds
`BootSecurityServeLoopTests` (170 s, a suite the planner never splits) plans
170 s and the others 139 s, so a sixth shard would plan the same longest
shard. Cluster Runtime Tests shards 2 and 3, the last jobs of two of the
three rounds measured (runs 44909381968 and 44914459288), ran 439 to 571 s;
their GPU and batch-session work now runs on four shards. Provider Gates
fetches the MiMo audio codec while the build runs. In the next two rounds
(runs 44924815069 and 44927907327) the cluster jobs ended last: Cluster
Release Build Checks (its release build, then the worker's request lifecycle
tests, 132 to 164 s, one after the other) and Cluster Runtime Tests shards 1,
4 and 5 (267 to 395 s against 169 to 243 s for the others). The lifecycle
tests now run on runtime shard 6 while it waits for the cluster build, and
four selections of shards 1, 4 and 5 run on shards 2, 6 and 7, so every
runtime shard plans under about 300 s. Every
macOS job is routed, and falls back to Blacksmith when the plane grants no Mac.

### Build Once

Each lane builds its debug test products once, on a large runner, and its
test jobs run them with `swift test --skip-build`. No test job compiles the
provider or the cluster packages; runtime shard 6 also builds and runs the
worker package's request lifecycle tests, which need no products, while it
waits for them. Every job below reads its runner from the
route ([CI Runner Routing](#ci-runner-routing)). Every job asks for its own
size ([Job sizes](#job-sizes)).

| Job | Runner | Waits for | Does |
|---|---|---|---|
| `build-cluster` (Build cluster test products) | routed | - | Builds the cluster lane (`.github/actions/provider-ci-build`), uploads `cluster-test-products` |
| `build-provider` (Build provider test products) | routed | - | Builds the provider lane, uploads `provider-test-products` |
| `cluster-release-checks` (Cluster Release Build Checks) | routed | - | Compiles the release build of the worker capability and prefill schedule checks, and runs them |
| `test-provider`, shards 1 to 5 | routed | `build-provider` (in the job) | The provider selections, Prompt Parity (shard 1), the isolated processes (the last shard), the audit and coverage |
| `test-provider-gates` (Provider Gates) | routed | `build-provider` (in the job) | The checks that run once beside the suite: the relocated-resource, MDM-reader and installer checks, the Gemma conformance switches, the desktop control API and the native MiMo gates (the audio gate when its inputs changed), and its own coverage |
| `test-cluster`, shards 1 to 7 | routed | `build-cluster` (in the job) | The blocking cluster selections; shard 6 first starts the worker package's request lifecycle tests (a debug build of their own) and waits for them before its selections |
| `test-cluster-gpu`, shards 1 to 3 | routed, a lane per shard | `build-cluster` (in the job) | The non-blocking cluster GPU selections |
| `test-cluster-focused`, shards 1 and 2 | routed | - | The focused runner scripts and the pairing, diagnostics and placement flow runners (shard 1); the stage metadata, provisioning, onboarding and console runners (shard 2) |

No job of the table `needs` another. The test jobs start beside their build
job, so each one's runner, checkout and toolchain are ready when the products
are, instead of only then being queued. Their products step waits for the
build job (`scripts/ci-test-products.py wait`): it reads the run's latest
execution of each job (`GET .../actions/runs/{run}/jobs?filter=latest`, every
15 s, one request of the repository's token budget each, with the job's
`actions: read`), downloads once the build job succeeded, and fails at once,
with the build job's conclusion, when it did not. A re-run of failed test jobs
reads the products of the earlier attempt's build; a re-run of all jobs waits
for its own build. A token that cannot read the jobs fails at once; any other
failed request is retried until 50 minutes, a rate-limited one after the wait
GitHub asks for. A failed build therefore fails its test jobs, and with them
the `Provider Tests` gate.

Before, each test job needed its build job, so GitHub queued it only once the
build was done, and on a Darkbloom Sandbox it then waited for a Mac of its own:
from the end of the provider build to the start of its last shard, 1.4 minutes
at the median and 14.4 minutes at the 90th percentile (54 pull request runs of
2026-11-12 to 2026-11-20 whose provider shards ran on Darkbloom). That wait now
overlaps the build, and a lane's reservation is used in the run's first wave.
A waiting job holds its Mac during the build: up to the build's duration per
test job, about 3 minutes on a reused build.

The provider build job builds the matched `mlx.metallib` beside its Swift
build. The library needs only the MLX sources and the toolchain, and the Swift
build spends much of its time on SwiftPM's fetches and its last links, with
vCPUs to spare. "Start the matched Metal library build" runs
`scripts/fetch-metallib.sh` in the background (`scripts/ci-background-step.py`)
right before the Swift build. "Validate and stage matched Metal" waits for it,
prints its output, fails when it failed or had not ended after 30 minutes, and
then stages the library from the Metal cache directory as before. Before, the
library built after the Swift build: 67 to 78 s on the critical path of every
cold run (runs 44832255099, 44876712879). The provider lane runs on 12x32. Its
peak was 19.0 GiB used with the two builds in sequence (run 44876712879) and
19.5 GiB, without swap, with them overlapped (run 44883046441). The cluster
lane (8x16, 13.6 GiB cold peak, 6.5 GiB of it the Metal link) still builds the
library after its Swift build.

The cluster lane builds in a job of its own, so the cluster tests can start as
soon as its products are up, whatever the provider build takes. The
capability and prefill checks have their own job for the same reason, and so
that their failure fails no test job.

SwiftPM's products hold absolute paths: `#filePath` in the test sources,
the resource bundle paths, and the local package paths in
`workspace-state.json`. Blacksmith and Darkbloom check out to different paths,
so the jobs that build or run the products work at one fixed path,
`/private/tmp/dinf`. Their first step replaces the job's workspace with a link
to it; every later step starts in the workspace, and the system resolves the
link, so SwiftPM, the compiler and the tests see only `/private/tmp/dinf`. The
Swift build cache keys bind that path (`scripts/provider-ci-cache.py` keys the
resolved checkout).

`scripts/ci-test-products.py`, through `.github/actions/provider-ci-products`,
packs the lane's `.build` with tar and zstd. It leaves out what no test step
reads:

- The compile intermediates: each target's `<Target>.build` directory,
  `ModuleCache`, `index` and `Modules`.
- The host tools, which SwiftPM builds with a `-tool` suffix (the
  `MLXHuggingFaceMacros-tool` macro), and their modules in `Modules-tool`.
  Only the compiler runs them.
- Every `.dSYM` bundle, including the test bundle's own. The coverage report
  reads the coverage maps in the binaries, not DWARF. Without the dSYMs, a
  stalled-test sample (`scripts/run-provider-test-watchdog.py`) names each
  frame's function and offset, but not its file and line. Because neither the
  object files nor the dSYMs reach a test job, the provider lane builds its
  test products with `-debug-info-format none`: the compiler emits no DWARF
  and the linker runs no `dsymutil`, and the test jobs see the same symbols.
- `repositories`, SwiftPM's bare clones. SwiftPM reads them only to check out
  a dependency whose checkout is missing or at another revision.

The archive keeps the test bundles, the executables, the resource bundles,
the staged matched `mlx.metallib` and its copies in the test bundle, the build
database, and the checkouts and `workspace-state.json`, so SwiftPM loads the
package graph without a fetch. zstd packs it at level 9 with a 2 GiB
long-distance window (`--long=31`), which stores content repeated far apart,
such as the metallib copies, once; unpacking needs the same window and about
2 GiB of memory. On the products of run 42318853015 this takes the provider
archive from 1,065 to 265 MiB (4,519 to 2,176 MiB of files). The archive is
uploaded without more compression and kept for one day. A test job selects
the SDK 27 toolchain, downloads the archive and unpacks it. It refuses
products of another commit or of another Swift, Xcode or SDK version, and it
never unpacks over a build. When only the builds of those versions differ (the
Blacksmith and Darkbloom images can carry different builds of one Xcode
version), it warns and runs the products. Both sides print the archive
size and the upload or download time.

Every macOS job runs `scripts/ci-resource-sampler.py` in the background from
its checkout on. Every 5 s it records:

- Memory by class, from `vm_stat`: app (anonymous less purgeable pages; Metal
  buffers count here), wired, file cache (reclaimable), compressed, and used =
  app + wired + compressed. Also swap in use and the memory pressure level.
- Busy vCPUs, from the host's CPU ticks.
- The physical footprint of each process of the runner user, from
  `proc_pid_rusage`. This is the counter that `footprint` and Activity Monitor
  show, and it includes IOAccelerator (Metal) memory. The sampler keeps the
  sum and the three largest processes by lifetime peak.

The provider and cluster test runners mark the start and end of each test
selection (`ci-resource-sampler.py mark`), so the report names the selection
of each large process and the selections that ran at the peak. When the
largest footprint first reaches 2 GiB, and again when it is 2 GiB above the
last capture, `/usr/bin/footprint` (if present) writes that process's breakdown
by category beside the samples, at most twice a job.

The job's last steps print the peaks, the three largest processes, the busy
vCPUs and the sampled time scaled to 4 and 8 vCPUs to the log and the step
summary. They upload the samples and `summary.json` as
`resource-samples-<job>-<index>`. The sampler is report-only: its steps never
fail a job.

Release Integrity and Docs Lint are CI (master)'s own jobs, so their checks keep
their plain names (`master`'s ruleset requires `Release Integrity`). The test
jobs' checks carry the caller's job name: `Tests / Provider Tests`. The
contribution gates in `docs-impact.yml` (Commit Signatures, Docs Impact) run
only for pull requests into `master`.

Release Integrity's checks (53 test scripts and source checks, none of which
reads another's output) run in one step, `Run the release integrity checks`,
through `scripts/run-concurrent-checks.py`: at most one per CPU of the runner
(4 on its 4x16 lane) at a time, in the listed order, longest first. Each
check gets its own `TMPDIR`; the test servers bind ephemeral loopback ports.
The step prints each check's output whole, in the listed order, with its exit
status and duration, then a summary line with the run's wall time and the sum
of the checks' durations. It fails, with an annotation naming each failed
check, once every check has run; it retries nothing and adds no time limit.
Run the same list locally by piping the step's lines to the script, or a file
of commands with `python3 scripts/run-concurrent-checks.py --jobs N FILE`.
Run one after another, the checks took 165 s in run 44675837013, 112 s of it
in two suites (`.github/scripts/test-threat-budget.py`, 72 s, and
`scripts/test-darkbloom-route.py`, 40 s), so the step cannot end before the
longest one.

## CI Runner Routing

`.github/workflows/darkbloom-route.yml` chooses where routed read-only CI jobs
run: a Darkbloom Sandbox when its plane grants one, otherwise the job's
Blacksmith fallback. It runs on GitHub-hosted `ubuntu-24.04` with no token permissions or
checkout. Each routed job runs on `fromJSON(needs.route.outputs.routes)['<lane>']`,
where the lane is the job's name; each provider shard reads its own lane,
`format('test-provider-{0}', matrix.shard)`, and each Cluster Runtime Tests
shard the lane its matrix entry names, `matrix.lane`.

| Workflow | Routed jobs | Fallback |
|---|---|---|
| `provider-tests.yml` (lanes requested by `provider-plan.yml`) | `test-provider` (lanes `test-provider-1` to `test-provider-5`, one per shard), `test-provider-gates`, `test-cluster` (lanes `test-cluster-1` for shard 1, `test-cluster-2` for shards 2, 3, 6 and 7, and `test-cluster-3` for shards 4 and 5), `test-cluster-focused` (one lane, `test-cluster-focused`, requested for both shards), `build-cluster`, `build-provider`, `cluster-release-checks`, `test-cluster-gpu` (lanes `test-cluster-gpu-1`, `test-cluster-gpu-2` and `test-cluster-gpu-3`, one per shard) | `blacksmith-12vcpu-macos-27` |
| `provider-tests.yml` (lane requested by `provider-plan.yml` on every run of the test jobs) | `ci-plan-checks` (Check the CI plans) | `ubuntu-24.04` (GitHub-hosted) |
| `ci-master.yml` (lanes requested by `provider-plan.yml`) | `release-integrity`, `docs` | `blacksmith-4vcpu-ubuntu-2404` |
| `docs-impact.yml` | `commit-signatures`, `docs-impact` | `blacksmith-4vcpu-ubuntu-2404` |
| `landing.yml`, `desktop.yml` | `check`, `frontend` | `blacksmith-4vcpu-ubuntu-2404` |
| `desktop.yml` | `desktop-package`, manual dispatch only | `blacksmith-12vcpu-macos-27` |
| `provider-release-cache.yml` | `warm`, pull requests only | `blacksmith-12vcpu-macos-27` |
| `release-qualify.yml` (job `qualify` of `release-dev-branch.yml` and `release-swift.yml`) | `qualify-sdk-shard`, shards 1 to 5 on one lane, `release-qualify`; not in tag runs | `blacksmith-12vcpu-macos-27` |

`nightly-linear-package.yml` runs its `test` job on
`blacksmith-4vcpu-ubuntu-2404` directly, with no route. On a Darkbloom Linux
sandbox, `actions/setup-python` cannot upgrade pip: the sandbox proxy answers
502 for PyPI (run 44696912484). The job is routed again when d-inference's
sandbox network template (the `d-inference-ci` template in the
darkbloom-sandbox repository) allows `pypi.org` and
`files.pythonhosted.org`.

`.github/workflows/darkbloom-watchdog.yml` is darkbloom-sandbox's GitHub-side
watchdog (`public/darkbloom-actions/.github/workflows/watchdog.yml` at
d6d257c2) with one change of this repository's own (commit d027a468a9): it
never cancels an attempt in which a Darkbloom job got a runner, runs or
succeeded. Every 10 minutes it looks for a run of this repository with a
stranded job: a job with a Darkbloom label that waited queued with no runner
for `DARKBLOOM_WATCHDOG_MINUTES`, counted from the job's own creation. It
rescues the run only when no Darkbloom job of the attempt got a runner, runs
or succeeded, and no Darkbloom job of the run got a runner in that time. A
stranded shard beside shards that ran on Darkbloom therefore does not cause a
rescue. The watchdog sees only GitHub: a job that
waits at the payer's concurrency or resource limit looks stranded to it. Set
`DARKBLOOM_WATCHDOG_MINUTES` above such waits. It marks the run with a
`Darkbloom watchdog` check run, cancels it and re-runs its route job
(`Select Runners`, here `plan / route / Select Runners`) and the jobs that
need it; the new route keeps every fallback. A run is rescued once; stranded
again, it is only cancelled. Its token has `actions: write` and
`checks: write` on this repository and nothing else. Only CI and the other
routed workflows carry Darkbloom labels, so release and signing runs are never
touched. `DARKBLOOM_WATCHDOG=off` turns it off.

`.github/workflows/darkbloom-route.yml` is darkbloom-sandbox's
`public/darkbloom-actions/.github/workflows/route.yml`, byte for byte
(last changed upstream in c79f29871). Update it only by copying a newer
upstream file; `scripts/test-darkbloom-route.py` pins its SHA-256.

Each caller lists its lanes in the route job's `lanes` input, one per line:

```text
<lane> <profile> <fallback-label> [count] [placement] [shape]
```

- The lane name has lowercase letters, digits and dashes, at most 63
  characters, and starts with a letter or a digit. A caller lists at most 32
  lanes.
- The profile is `linux_arm64` or `macos_arm64`.
- The count is the number of jobs of the lane (its matrix size), 0 to 16,
  default 1. A count of 0 keeps the fallback without asking.
- The placement is `balanced` (the default) or `cheapest`. Set the count
  before it.
- The shape is the size, `<vCPUs>x<GiB>` ([Job sizes](#job-sizes)). Set the
  count and the placement before it.

Every lane in this repository names all six fields, with `balanced`, for
example
`release-integrity linux_arm64 blacksmith-4vcpu-ubuntu-2404 1 balanced 4x16`.
The route job fails on a bad line before it sends a request.

Routing is off unless the repository variable `DARKBLOOM_ROUTING` is exactly
`on`. The route job reads no other repository variable except
`DARKBLOOM_SANDBOX_URL`: `DARKBLOOM_MACOS_LANES` and `DARKBLOOM_JOB_SHAPES`
have no effect. A lane gets the jobs of its whole matrix, so the two focused
shards share the lane name the approval lists.

While routing is off, and for pull requests from forks, every job keeps its
fallback and the plane is not contacted. When it is on, the route job sends one
`POST /v1/ci/routes` to `DARKBLOOM_SANDBOX_URL` (default
`https://api-sandbox.darkbloom.dev`) for the jobs that will run, retrying at
most once after a transient failure. It asks for run-scoped labels
(`X-Darkbloom-Run-Scoped-Labels: 1`): the plane then qualifies the last label
with this run's ID, after any size and placement
(`darkbloom-macos-arm64-4x24-run-<run ID>`),
and creates each runner with that label, so an idle runner of another run
cannot take this run's job and lose it when that run ends. It uses a grant only
when the grant repeats the exact Darkbloom labels for the job's profile,
qualified by the lane's size and placement when it sends them
([Job sizes](#job-sizes)), with
or without this run's ID; a plane that ignores the header answers the
unscoped labels. A re-run keeps the run ID, so its jobs still match the labels
the route saved. Errors, timeouts and
malformed replies keep the fallback. The plane never fails the route job
unless the caller sets `require-darkbloom: true`, and no caller sets it. The
router declares no `permissions`, so its job holds what the calling job
grants. Every calling job here grants `permissions: {}`. The route job
therefore requests no GitHub OIDC token, which only a private repository
needs.
Every job of a lane shares one `runs-on` value, so the plane grants a lane
whole, for its requested job count, or not at all. Each shard is therefore a
lane of its own and runs on a Darkbloom Mac whenever one is free,
independently of the other shards. The plane grants only the lanes its
approval names; any other lane keeps its fallback.

```mermaid
flowchart LR
  C["changes<br/>(classifier)"] --> Q{"routing on, same-repo<br/>run, lane count > 0?"}
  Q -- no --> F["Blacksmith fallback<br/>(macOS: blacksmith-12vcpu-macos-27)"]
  Q -- yes --> R["one POST /v1/ci/routes<br/>for all requested lanes"]
  R --> P{"plane grants the lane<br/>with the exact labels?"}
  P -->|"no, error or timeout"| F
  P -- yes --> D["Darkbloom Sandbox<br/>(darkbloom-macos-arm64)"]
  classDef dark fill:#d4f7dc,stroke:#1a7f37,color:#0b2e13
  classDef fallback fill:#fff4ce,stroke:#9a6700,color:#3b2300
  class D dark
  class F fallback
```

A push run asks exactly as a same-repository pull request does; the request
names only the repository, run and lanes, and the plane's approval decides
which pushed branches it admits. Other branches get `branch_not_admitted` and
keep their fallback, so a push saves caches on Darkbloom only from an admitted
branch and only in routed lanes ([CI Caching](#ci-caching)).
Release, signing, publication, model registration, review automation and
`master` or dispatched cache warming keep literal Blacksmith labels. The one
exception is the release's unsigned SDK qualification
([Release qualification on Darkbloom](#release-qualification-on-darkbloom)). In CI,
every macOS job reads its lane of the plan's one route request (the plane
routes a run attempt once); the plan's own bookkeeping (one job: the
classifier, the tree lookup and the component choice), the CI plan checks and
the `Provider Tests` gate run on `ubuntu-24.04`. A lane without a size gets the
approval's pinned image size for its profile (one for macOS, one for Linux).
The macOS one measured 12 vCPU / 32 GiB on 2026-11-05 (run 42105290034,
attempt 1), the class of the Blacksmith 12-vCPU fallback; it is not a fixed
default. Every lane here names its size, so no lane gets the pinned size
([Job sizes](#job-sizes)).

A job on a Darkbloom Sandbox uses the plane's Darkbloom cache, which keeps
each host's own entries, when the plane enables it for the job. Without it, the
job uses no Actions cache at all ([CI Caching](#ci-caching)). Either way, its
first runs on a host start without cached build products.
Darkbloom Linux sandboxes are ARM64; the Blacksmith Linux fallback is x64. The
decision is fixed for the run: **Re-run failed jobs** reuses it, so turn routing
off and use **Re-run all jobs** to move a run back to Blacksmith. See the
[routing checks](test.md#focused-tooling-checks).

### Release Qualification On Darkbloom

The plane refuses a routable job inside a reusable workflow call that passes
secrets, and it requires read-only permissions on the calling job. So the
release's SDK qualification is a workflow of its own, `release-qualify.yml`:
the five `qualify-sdk-shard` jobs, their `route` job and the gate
`qualify-sdk` ("Qualify provider with SDK 27", `ubuntu-24.04`). Each caller,
`release-dev-branch.yml` and `release-swift.yml`, calls it from one job,
`qualify`, with `permissions: contents: read` and no `secrets`. Each caller's
credentialed `release-provider.yml` call needs `qualify`. A resume skips
`qualify`, because its retained run passed it. So a run sends one route request,
and the gate passes before the source gate, the build and signing start.

- The route asks for lane `release-qualify` (profile `macos_arm64`, count 5,
  `balanced`, size 12x32). That is the size of the qualification lane of
  `provider-release-cache.yml`'s warm: each shard compiles the suite cold, runs
  three concurrent selections of the CI plan, and shard 1 runs the parallel
  class, so every shard has the headroom `test-provider-1` needs
  ([Job sizes](#job-sizes)). A tag run (prod) asks for nothing. Recovery of a failed tag run
  takes its retained unsigned artifact by name
  (`scripts/provider_release_resume/identity.py`), so a tag run never has a
  routed job. The plane does not admit tags either.
- A lane the plane does not grant keeps `blacksmith-12vcpu-macos-27`. An
  approval that lists lanes refuses an unlisted one with `lane_not_enabled`.
- A shard tests an unsigned build at the run's commit. It gets no secret, no
  OIDC token, only `contents: read`, and no signing keychain.
  `.github/actions/provider-release-build` reads no secret.

A shard on a host we do not own could upload anything under any artifact name.
So no job that signs, notarizes, stages, publishes or smoke-tests signed bytes
selects an artifact by name. The producing Blacksmith job exports its upload's
`artifact-id` and `artifact-digest`. The consumer downloads that ID with
`scripts/provider-release-publication.py download`. The downloader requires
the same ID, digest and run in the artifact's metadata. It then compares the
zip's SHA-256 with the digest before it extracts anything, and fails on a
mismatch. These pins are on `build-provider` to `build-and-release`,
`build-and-release` to stage, publish and the older-OS smoke, and in
`provider-signing-validation.yml`, `build` to `signing`.

No release job restores or saves an Actions cache. Every job of a run gets
the run's Actions cache token, and that token can write any cache key in the
branch's scope, a routed job's token too. GitHub cannot limit a key to
Blacksmith jobs, so no key is safe to restore into signed bytes or a release
gate. `release-provider.yml` and `release-qualify.yml` set
`CI_ACTIONS_CACHE: 'off'` at their top, which skips every cache step of
`.github/actions/provider-release-build`. Nothing in them turns it back on.
The desktop release (`release-desktop.yml`) uses no npm cache, for the same
reason. The route checks and the release pins fail if a release job restores
a cache.

Cost:

- The build no longer runs beside qualification.
- The build, each shard and the Metal library compile cold. With the Metal
  library cached but no Swift cache, the release lane took 16.9 minutes and
  the unsharded qualification 27.2 minutes (run 42918120844). A cold Metal
  library build adds to that; it was not measured.
- With caches, a dev release took 17 minutes from source gate to registration
  (run 42597808851). Expect roughly 45 to 60 minutes now.

A watchdog rescue of a stranded shard re-runs the route job and the jobs that
need it, the release call included. That call cannot have started yet. The
route checks (`scripts/test-darkbloom-route.py`) and the release pins
(`scripts/test-provider-release-pipeline.py`) refuse a routed job in a call
that passes secrets, a signing, staging or publishing download by name or
without its digest, and a release job that restores a cache.

### Job sizes

Every lane in every workflow names a size, `<vCPUs>x<GiB>`, after its count
and its placement (David, 2026-11-20). A lane without a size gets the
approval's pinned size for its profile, which can be the largest one
([CI Runner Routing](#ci-runner-routing)). The route job checks each size
against the plane's grammar and bounds before it sends a request: decimal, no
leading zeros, 1 to 256 vCPUs and 1 to 1024 GiB. It fails on a bad value. It
sends every size; no repository variable turns sizes off.

The lane table in the `route` job of `provider-plan.yml` is the one place that
names each CI job's lane and size. It lists the critical-path test shards
first, then the build jobs and Cluster Release Build Checks, then the GPU
shards.

Each size is the smallest signed size (4x16, 4x24, 8x16, 12x32) that holds the
job's used memory times 1.25, on which the job takes at most 5% longer than on
12 vCPUs; `test-cluster-1`, `test-provider-1` and `test-provider-gates` ask for
more, for the reasons in their rows. Used memory is app + wired + compressed, the peak that
`scripts/ci-resource-sampler.py` recorded ([Build Once](#build-once)). The
test jobs were sampled in the 20 full dev runs 42741850921 to 42921272802
(2026-11-10, Blacksmith, 12 vCPUs and 48 GiB) and in the 4 pull request runs
42905700276 to 42923410239 (Darkbloom, 12 vCPUs and 32 GiB). After the cache
bound below, they were sampled in runs 42926131340, 42932309477 and
42934886553 (both attempts) and 42939123765 of pull request 1988, on Blacksmith and on
Darkbloom. The build jobs and Cluster Release Build Checks were sampled in 12
runs of 2026-11-09 and 2026-11-10 whose build was cold, on Blacksmith and on
Darkbloom (12 vCPUs, 32 GiB). The value is the largest of all samples. A lane that two shards share
asks for the size that holds the larger. The time on fewer vCPUs is the
sampled time scaled to 4 and 8 vCPUs; for every test job the time scaled to
4 vCPUs is at most 4.1% above the sampled time. The file cache (up to 22.3 GiB)
is not counted: the kernel can reclaim it. Swap stayed at 0 and memory
pressure stayed normal. An idle runner already uses 5.7 to 7.1 GiB.

The tests that drove the runtime shards' memory run with MLX's freed-buffer
cache bounded (`BoundedBufferCache` in
`libs/darkbloom-cluster/Tests/DarkbloomClusterRuntimeTests/BoundedBufferCache.swift`).
MLX's default cache limit is its memory limit, and it reuses a freed buffer
only for a request of about the same size. Prefill frames over a growing
history free temporaries that no later request reuses, so the cache kept them:
the GLM-5.3 paged KV tests' process reached 18.5 GiB, of which at most 4.0 GiB
was live, and Qwen's prefix-depth test kept 6.4 GiB, of which 0.7 GiB was live.
The GLM-5.3 paged KV, row invariance, depth invariance and window census
tests and Qwen's prefix-depth test bound the cache at 4 GiB. That holds one
frame's temporaries. At 1 GiB the paged KV test took 2.4 times as long. The
Gemma 4 paged synthetic stages and the GLM-5.3 prefix SSD restore bound it at
1 GiB, the cache of a ready Qwen tensor-parallel rank. The bound changes no
result and no assertion. The shards' times did not change: shard 2 took 468 s
on Blacksmith (median 469 s before) and 443 and 438 s on Darkbloom (464 s);
shard 5 took 453 s on Blacksmith (458 s).

| Lane | Jobs | Size | Used memory (GiB) |
|---|---|---|---|
| `test-cluster-2` (runtime shards 2, 3, 6 and 7, the concurrent groups) | 4 | 4x24 | shard 2 14.64 (26.51 before the bound, in `glm53-paged-kv`); shard 3 10.71 (13.21 before, in `glm53-prefix-ssd`); both before the 2026-11-20 rebalance moved three GPU selections from shard 2 to shard 3 and qwen-tp-aqv-gpu from shard 3 to shard 1 |
| `test-cluster-3` (runtime shards 4 and 5, each two concurrent groups of model-free base selections) | 2 | 4x16 | shard 4 9.11 (no bound; 8.52 after); shard 5 11.48 (15.33 before, in the Gemma 4 paged synthetic stages); both with one process per shard, before the two groups |
| `test-cluster-focused` | 2 | 4x16 | 8.14, 7.80 |
| `test-provider-2`, `test-provider-3`, `test-provider-4`, `test-provider-5` | 1 each | 4x24 | 13.93 on Darkbloom (run 42939123765); 13.03 on Blacksmith (run 42754786821), both of shard 2 of 2. The peak is one 5 s sample, 105 to 176 s into the job, while selections 4, 5 and 6 of 6 run together; no process of the runner user held it (the largest had 0.44 GiB). Most runs peak at 10 to 12. Each of the five shards runs 3 of 15 selections, a smaller part of the suite; they keep this size until sampled |
| `test-cluster-1` | 1 | 4x24 | 11.99. Its GLM-5.3 resident-stage tests need more than 16 GiB of physical memory: `ClusterStageResidency` keeps max(16 GiB, a tenth) for the system and refuses at or below it ("Stage residency requires a GPU device and its recommended working set"). At 4x16 it failed 10 of 10 Darkbloom runs on 2026-11-20 |
| `test-provider-gates` | 1 | 4x24 | 7.92 in the last shard of run 44771184962 (4x24, Darkbloom), 7.63 to 7.75 while its gates ran there and in runs 44828405682 and 44832255099; at most 3.25 of 4 vCPUs busy, 1.4 on average. The memory would fit 4x16, but the complete-prefix, media admission, retained-fault and lifecycle drain gates size their KV budget from the host's physical memory (`GlobalKVCacheBudget` over `ProcessInfo.physicalMemory`, with 5.5 GiB of activation and 4 GiB of config reserve), and they have run only on 24 GiB and more. On 4x24 the gates took 172 to 230 s, about as long as a shard's tests; 12x32 would not end the run sooner |
| `test-provider-1` | 1 | 12x32 | 11.52. It runs the parallel class after selection 1, one process whose tests run concurrently. On 4 vCPUs the bounded waits of its fan helper and hardware-load tests (2 s, and 5 s for the fan read gate) timed out in 14 of 14 Darkbloom runs on 2026-11-20, also in run 44678601420, in which the class ran after the job's serial selections had ended. At 8x16 (16 GiB) the memory-budget suites that share its selections (`NemotronSuperLocalPrefixCacheTests`, `EngineV2ResliceFloorWiringTests`) failed: they size their budgets from physical memory. 12x32 is the signed size with more than 4 vCPUs and more than 16 GiB |
| `build-cluster` | 1 | 8x16 | 13.60 cold (run 42855511039; a Metal library link, `air-lld`, used 6.5 of it), about 7.5 with a reused build. A cold build takes 1 to 9% longer on 8 vCPUs. With 12 compile jobs the peak is above 16 / 1.25; on 8 vCPUs SwiftPM runs 8 |
| `build-provider` | 1 | 12x32 | 20.39 cold (run 42918933020), about 8.2 with a reused build; 8x24 is not signed, and a cold build takes 17 to 31% longer on 8 vCPUs |
| `cluster-release-checks` | 1 | 8x16 | 13.61 for a cold release compile (run 42905700276), about 7 with a reused build; a cold compile takes 3 to 11% longer on 8 vCPUs. With 12 compile jobs the peak is above 16 / 1.25, as for `build-cluster` |
| `test-cluster-gpu-1` (GPU shard 1) | 1 | 4x24 | 14.33 in run 42737118357, on Blacksmith with 48 GiB; at most 2.6 busy vCPUs |
| `test-cluster-gpu-2` (GPU shard 2) | 1 | 4x24 | 17.42 in run 42924487818, on Darkbloom with 32 GiB, during `glm53-depth-invariance-widths` (one process of 10.23); 40.99 before the bench's cache bound (run 42917194201) |
| `test-cluster-gpu-3` (GPU shard 3) | 1 | 4x24 | 14.72 in run 42737118357, on Blacksmith with 48 GiB |

The lanes of the other workflows name a size too.
`desktop-package` (`desktop.yml`, dispatch only) asks for 4x16:
it took 60 to 241 s on a 12-vCPU Mac (runs 42924473533 to 43422901730).
`warm` (`provider-release-cache.yml`, pull requests only) asks for 12x32: SDK
27 release and SDK 27 qualification take over 10 minutes even on 12x32 (p90
1,363 s and 2,180 s). Every Linux lane (`ci-master.yml`, `docs-impact.yml`,
`landing.yml`, `desktop.yml` frontend) asks for
4x16, the signed 4 vCPU / 16 GiB Linux size. Its fallback is the 4-vCPU
Blacksmith runner. darkbloom-platform's CI on its `dev` branch asks for 4x16
on every Linux lane too. `scripts/test-darkbloom-route.py` fails if any lane in any workflow has
no count, no `balanced` placement, no size, or a size outside the signed set
of its profile: 4x16 on Linux; 4x16, 4x24, 8x16 and 12x32 on macOS.

A run that tests every component asks for 18 macOS jobs. Each GPU shard has
a lane of its own and falls back alone; shards 1 and 3 each run half of the
real-geometry rows check. GPU shard 2 used 40.99
GiB in run 42917194201, 34.26 GiB of it in the one process of
`paged-verify-bench`. That bench attends random K/V of 4 layers at 30,720
tokens (0.5 GiB of KV), but MLX's freed-buffer cache kept every prompt chunk's
attention temporaries: they grow with the history, so the cache reuses none
of them, and its default limit is MLX's memory limit. The bench now bounds
the cache as a ready Qwen tensor-parallel rank does (1 GiB,
`QwenTensorParallelLaunch.freedBufferCacheBytes`). In run 42924487818 its
process peaked at 3.75 GiB (2.78 GiB active, at most 1.05 GiB cached) and the
shard at 17.42 GiB used. CI no longer runs the bench: it runs only by hand
(`RUN_BY_HAND` in `scripts/cluster-test-plan.py`).

A lane sent with a size uses a grant only when the grant's labels are its
profile's labels with the last one qualified by the size, such as
`[self-hosted, macOS, ARM64, darkbloom-macos-arm64-4x24]`. A `cheapest` lane
adds `-cheapest` after the size; no lane here uses it. The job then runs on
that `runs_on` value as the plane sent it. Otherwise the lane keeps its
fallback. The plane names its reason, for example `shape_not_signed` (no signed
image of that size), `unavailable` (the plane cannot read its image catalog),
`unsupported_runner_class` (the size has no price), `image_not_available` (the
image is not staged) or `lane_not_enabled` (the approval does not name the
lane). A new lane routes only after the operator adds it to the approval's
`lanes`; until then it keeps its fallback. On 2026-11-10 the approval named
`test-cluster-gpu-1` and `test-cluster-gpu-2` but not `test-cluster-gpu-3`
(run 42924487818).
For each lane, the route job's log and step summary show the runner and the
decision with its reason. They do not show the request body. The size
appears only in a granted lane's last label; the lane table of the caller
names every lane's size.

## CI Caching

`.github/workflows/provider-tests.yml`, `.github/workflows/ci-master.yml` and
`.github/actions/provider-ci-build/action.yml` restore caches in every run.
Only pushes to `master` and `dev`, and dispatches on `dev` (the hourly full
run), save them, when the exact key missed: the workflow's `SAVE_CACHES` is
`(github.event_name == 'push' && (github.ref == 'refs/heads/master' || github.ref == 'refs/heads/dev')) || (github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/dev')`,
and `provider-tests.yml` passes it to the composite action as `save-caches`
(CI (master)'s own jobs save only on `master` pushes). An entry saved
by a pull request is scoped to its merge ref, so only that pull request could
restore it, and it evicted its base branch's entries from the repository's
10 GB quota. A pull request restores its base branch's newest compatible entry,
then `master`'s. Blacksmith runners keep their own colocated cache, so an entry
saved there never reaches a Darkbloom Sandbox, and the reverse: a push warms
the caches of the runners it ran on.

Every cache step is skipped on a Darkbloom Sandbox that the plane gave no
Darkbloom cache. When the plane enables the cache, the guest sets
`DARKBLOOM_CACHE_URL` (the cache server on the guest's loopback) and its
preload sends the job's `actions/cache` calls there. Without it, the guest
sets nothing, and `actions/cache` would read and write GitHub's own Actions
cache through the gateway: a `master` push on 2026-11-05 (job 127018716621)
saved `.git`, a 1.69 GiB Swift build, the SwiftPM repositories and a Metal
library to GitHub's `refs/heads/master` scope from a Darkbloom host. So the
first step of every routed job that uses a cache, `Choose this job's Actions
cache`, sets `CI_ACTIONS_CACHE=off` when the runner's name starts with
`darkbloom-` (the plane names each runner `darkbloom-<id>`) and
`DARKBLOOM_CACHE_URL` is empty. Every `actions/cache`, `actions/cache/restore`
and `actions/cache/save` step starts its condition with
`env.CI_ACTIONS_CACHE != 'off'`, and `actions/setup-node` gets `cache: ''`.
Blacksmith and GitHub-hosted runners never set the flag and keep their caches;
so do the release workflows, which run only on Blacksmith and do not run the
step. The routed jobs are those of `provider-tests.yml`, Release Integrity and
Docs Lint in `ci-master.yml`, the pull-request warm of
`provider-release-cache.yml`, and the `desktop.yml` and `landing.yml` checks,
with the composite actions `provider-ci-build` and `provider-release-build`;
`scripts/test-provider-ci-workflow.py` checks that every cache step anywhere
under `.github` is gated and that each routed job sets the flag first.

The fixture caches hold downloads pinned by SHA-256, so their keys hash the
pins, not the run or the branch. The scripts use a restored entry only if its
bytes still have the pinned digest, and download any other; a restore never
skips a check. A Darkbloom host serves only the entries it saved itself
(10 GiB per repository, least recently used first), so a fixture cache warms
one host at a time, through the dev pushes that run the provider tests there.
The prompt fixture downloads are 104 MB before compression (87 MB for the 7 v1
contracts, which share their tokenizers, and 17 MB for Nemotron); the MiMo
audio codec entry is 1,575 MiB compressed.

| Cache | Path | Key; restore prefixes | Saved by, on pushes to `master` and `dev` |
|---|---|---|---|
| Git objects | `.git` | `git-v1-<os>-<YYYY-MM-DD>`; `git-v1-<os>-<YYYY-MM>-`, then `git-v1-<os>-` | every job that checks out |
| Full-history Git objects | `.git` | the same under `git-full-v1-`, so shallow jobs never restore it | `docs` |
| SwiftPM repositories | `/private/tmp/dinf-ci/swiftpm-repositories`, which `~/Library/Caches/org.swift.swiftpm/repositories` links to | `spm-repos-v1-<os>-<layout>-<lane>-<Package.resolved hash>`; `spm-repos-v1-<os>-<layout>-<lane>-` | each build lane |
| Swift test build | each lane's `.build` directory | `swift-key` (`swift-prefix` and the commit), or on a Darkbloom host `swift-prefix` and `day-<YYYY-MM-DD>`; `swift-prefix`, then `swift-loose-prefix`, then `swift-mlx-prefix`, from `scripts/provider-ci-cache.py` | each build lane |
| Metal library | `/private/tmp/dinf-ci/metallib-cache` | `metallib-key`, exact only | each build lane |
| MiMo metadata downloads | `/private/tmp/dinf-ci/mimo-metadata-cache`, one file per pinned SHA-256 | `mimo-metadata-v1-<hash of the pin scripts>`, exact only | each provider shard and Provider Gates |
| MiMo audio codec | `/private/tmp/dinf-ci/mimo-audio-source` | `mimo-audio-source-v2-<sha256>`, exact only; fetched only when the audio gate runs ([test guide](test.md)) | Provider Gates |
| Prompt fixture downloads | `/private/tmp/dinf-ci/prompt-fixture-cache`, one file per pinned SHA-256 | `prompt-fixtures-v1-<hash of the v1 and Nemotron prompt-contract manifests>`, exact only | provider shard 1, after both parity steps pass |
| Cluster metadata build | `$RUNNER_TEMP/cluster-native-metadata` | `cluster-metadata-release-v2-<base>-<pins>-<commit>`; `...-<base>-<pins>-`, then `...-<base>-` (not on CI (master)) | `cluster-release-checks` |

The Swift test build has three nested restore tiers. `swift-prefix` binds the
toolchain, the dependency manifests and pins, the checkout path and the CI
recipe (the workflows and scripts in `RECIPE_PATHS`). `swift-loose-prefix`
leaves out the recipe, which changes often and rarely changes an object, so an
edit to a workflow or a CI script no longer makes every build cold.
`swift-mlx-prefix` keeps only the toolchain, the checkout path and the MLX
gitlinks (`libs/mlx`, `libs/mlx-swift`, `libs/mlx-swift-lm`), so a change to
`Package.swift` or another pin still restores the compiled MLX. Every tier also
binds the lane's purpose (`LANE_PURPOSES`), which names a build flag that
changes every object: the provider lane's purpose names its build without DWARF
(`-debug-info-format none`), so no tier restores a build made with DWARF, which
SwiftPM would recompile in full while keeping its stale `.dSYM` bundles. Source
timestamps are restored only for unchanged files, so SwiftPM rebuilds what
changed. If a build
restored from the loose tier fails, `scripts/provider-ci-cold-retry.sh` deletes
the restored builds and the step builds once more from nothing; a failure over
an entry of the job's own recipe fails the step at once. CI (master) restores
only the first tier (`strict-cache`), so a build that may be released never
reuses objects of another recipe or dependency set. A Darkbloom host keeps
the entries it saved (10 GiB per repository), so there a push saves at most one
build per lane and UTC day; other runners key the build by commit.

The cluster metadata build of Cluster Release Build Checks (a release build of
the cluster runtime and MLX) has two nested restore tiers. `<base>` binds the
Swift, Xcode and SDK versions, the cluster manifests and `native-metadata.sh`,
the paths, and every submodule pin except `libs/mlx-swift-lm`'s; `<pins>` binds
all the pins. `libs/mlx-swift-lm` moves most often (18 pin changes on `dev`
from 2026-11-05 to 2026-11-19) and is mostly Swift (its libraries hold 937 Swift
files and the 20 C++ files of a grammar library). After its pin changes, a run
restores the last build of the previous pin and compiles only what changed, not
MLX's C++ again. Source timestamps are restored only for unchanged files, as in
the Swift test build. CI (master) restores only the `<pins>` tier.

Every checkout uses the same five steps, after the fixed-path step in the jobs
of the test products ([Build Once](#build-once)). The job computes the UTC day
(`date -u +%F`) and restores `.git`. A step that cannot fail then deletes the
restored `.git` if it could run anything at checkout: if it is not a directory,
holds a symbolic link, holds any hook but git's `*.sample` files (in `.git` or
in a submodule's `.git/modules` directory), or has a config that sets
`core.fsmonitor` or `core.hooksPath` or includes another file. It reads these
with `find` and `git config --file`, which run nothing, before any git command
reads the `.git`. It then deletes the `.git` unless `git rev-parse --verify HEAD`
and `git fsck --connectivity-only` accept it. One ordinary `actions/checkout`
follows: it fetches only the objects `.git` lacks, and its failure fails the
job. In the macOS jobs, `scripts/ci-checkout-submodules.py` then checks out the
submodules, as `submodules: recursive` would. `submodules: recursive` clones
each submodule's default branch at depth 1 and then fetches its recorded
commit, one submodule after another: two round trips each, 36 s for the five on
Darkbloom (run 44873769645). The script first fetches each missing submodule's
recorded commit at depth 1, all at once, and a nested submodule as soon as its
parent is checked out. `git submodule absorbgitdirs` moves those repositories
to `.git/modules`, and the same `submodule sync` and `submodule update --init
--force --depth=1 --recursive` as actions/checkout's then only check them out.
They reuse the repositories a restored `.git` holds, which the script does not
fetch again. A failed fetch fails the job. `scripts/test-ci-checkout-submodules.py`
checks that the result matches the standard update's. No step uses
`continue-on-error` (only the report-only upload of the resource samples
does). A `.git` that passes fsck but still breaks the checkout
fails the job; change the key version, such as `git-v1`, to start over. The
`.git` key names the day, not the commit, so a branch saves `.git` once a day:
later runs that day restore the exact key and save nothing. Checkouts set
`persist-credentials: false`, so the saved `.git/config` holds no job token.

Checkouts download only what their job reads. Every checkout but Docs Lint's
skips the `.gz` tarballs under `docs/reports/evidence` and `landing/public/media`
(`CHECKOUT_SPARSE`, 408 MB of evidence tarballs and landing videos): a sparse
checkout fetches commits and trees without file contents (`blob:none`), then
only the files it checks out. The reports and the rest of the evidence stay: a
provider test hashes `docs/reports/2026-10-31-public-cluster-models.md`, and
`scripts/provider-ci-cache.py` hashes every tracked `Package.swift`, including
one under `docs/reports/evidence`. Docs Lint
checks link targets on disk, so it checks out every file, but fetches history
with `filter: blob:none`; the provenance check then fetches the old document
versions it reads (about 29 MiB for its 12 checks). Docs Impact
(`.github/workflows/docs-impact.yml`) needs commits, trees and the docs, so it
uses both settings.

```mermaid
flowchart LR
  W[UTC day] --> R["Restore .git<br/>(today, else newest)"]
  R --> V{"no hook, no hook or monitor config,<br/>and git fsck accepts .git?"}
  V -- no --> D[Delete .git] --> K
  V -- yes --> K[actions/checkout]
  K --> U["Check out the submodules<br/>(parallel fetch, then submodule update)"]
  U --> G{"master or dev push,<br/>no exact hit?"}
  G -- yes --> S[Save .git]
  G -- no --> B
  S --> B["Build job: restore SwiftPM,<br/>build and Metal caches; build"]
  B --> M{"master or dev push,<br/>no exact hit?"}
  M -- yes --> T[Save each cache]
  classDef save fill:#d4f7dc,stroke:#1a7f37,color:#0b2e13
  classDef fail fill:#ffe1e1,stroke:#cf222e,color:#3d0a0a
  class S,T save
  class D fail
```

- Swift build prefixes contain no pull-request data; the commit is only the
  key's suffix. A pull request that changes a CI recipe file, a manifest, a
  lockfile or a submodule pin has a new `swift-prefix`; on `dev` it restores
  a looser tier and rebuilds what changed, on `master` it builds cold.
- `actions/cache` stores a path outside the workspace relative to the
  workspace, so the SwiftPM key includes `<layout>`, a hash of `$HOME` and the
  workspace path. It unpacks with `tar -C <workspace>`, and in the jobs of the
  test products the workspace is a link to `/private/tmp/dinf`
  ([Build Once](#build-once)): there a relative path that climbs out of the
  workspace climbs out of `/private/tmp/dinf` instead. Those jobs therefore
  keep every cache outside the workspace in `/private/tmp/dinf-ci`, whose only
  common ancestor with any workspace is `/`, and never under `$RUNNER_TEMP` or
  the home directory (`scripts/test-provider-ci-workflow.py` checks it). The cluster key reads only each submodule's state, pin and
  path from `git submodule status`, because its `git describe` text depends on
  the refs a restored `.git` holds.
- `actions/cache` compresses with zstd when `zstd` is on `PATH` and with gzip
  otherwise, and the method is part of each entry's version: a runner without
  zstd never restores an entry saved with it. Each job logs
  `actions/cache compressor: zstd` or `gzip` before its first cache step.
- Concurrent jobs of one push save the same key; one wins, and the others log a
  `409 Conflict` warning.

## Dev Build Identity

A dev release build (`DARKBLOOM_RELEASE_ENVIRONMENT=dev`) has its own install
identity, so it runs beside a production provider on the same Mac. A `staging`
release build (`DARKBLOOM_RELEASE_ENVIRONMENT=staging`) is a third environment
with the same shape as dev: its own `darkbloom-staging` identity and the staging
coordinator, built from the same source. It is dispatch-only and does not
publish until its infra and `STAGING_RELEASE_KEY` exist (see
[provider-release.md](../operations/provider-release.md)). The only declaration
of the values is `provider-swift/identity/provider-identity.json`.
`scripts/generate-provider-identity.py` generates the Swift `BuildEnvironment`
properties (`provider-swift/Sources/ProviderBuildEnvironment/Identity.generated.swift`)
and the table below from it; run the script after you change the JSON.
`scripts/test-provider-identity.py` fails when they differ. Local builds and
tests use the production values.

The certificates that may sign Darkbloom code are not part of that identity.
They are one Swift list, `DarkbloomSigningIdentity.certificateSHA1s`
(`provider-swift/Sources/DarkbloomSigningIdentity/DarkbloomSigningIdentity.swift`),
in a target with no dependencies that the provider and the fan helper both
link. A local build is not signed by a listed certificate, so the production
signature checks refuse it; see
[signing certificates](../operations/provider-release.md#signing-certificates).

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

The code-signing identifier `io.darkbloom.provider` and the shared keychain
access group `SLDQ2GJ6TL.io.darkbloom.provider` are the same for both builds.
The keys live in the key epoch's group, which names the environment for a dev
or staging build (`SLDQ2GJ6TL.io.darkbloom.provider.dev.keys.e<epoch>`). The
Developer ID signature and the provisioning profile bind them, and notarization
and App Attest check them. Do not make them depend on the environment. The full
list is in
[Dev build identity](../operations/provider-release.md#dev-build-identity).

## App Attest Release Qualification

Build the local dispatch, worker and endpoint-resumption test targets through
`make provider-test`. Their loopback/software callback tests are not evidence
of Apple's service or a signed release. The
[native serving qualification](test.md#native-serving-qualification) entry is
compiled into the normal CLI but refuses without explicit opt-in and a verified
release app.

For physical diagnostics, use the separate
[local signed-app procedure](../../scripts/nativequalification/README.md#build-and-sign).
Freeze source and take exclusive ownership of its `.build` directory before
building. Do not replace the installed app or reuse a debug binary. The
default-off [worker selection](../reference/configuration.md#app-attest-worker-qualification)
also reaches background serving through the saved LaunchAgent plist;
diagnostic/fault flags are not forwarded. The staging helper neither publishes
nor notarizes, alters the installer/profile contract, or approves a build.

Use SDK 27 for Apple code-measurement extensions and set `SDKROOT` for both
compilation and linking. Verify the final executable's `LC_BUILD_VERSION` with
`xcrun vtool -show-build`, not merely the compiler's SDK argument. SDK 26 shadow
proofs do not establish replacement readiness. See the
[SDK and measurement contract](../reference/app-attest-shadow.md#macos-sdk-and-signed-code-measurements).
New source or diagnostic changes require new signed-artifact identity and
physical evidence; previous component, loaded-engine or Stage C passes do not
qualify a rebuilt binary, OS transition, reboot, update or fleet rollout.

After packaging the optimized provider with its resources, run:

```bash
DARKBLOOM_NO_UPDATE_CHECK=1 DARKBLOOM_GEMMA4_PREFILL_CHUNK_EVAL=18 \
MLX_GEMMA4_FUSED_WEIGHTED_UNSORT=1 MLX_GATHER_QMM_EXPERT_SLICES=1 \
Darkbloom.app/Contents/MacOS/darkbloom runtime-smoke
```

A dev release packages `Darkbloom Dev.app/Contents/MacOS/darkbloom-dev`. Require
the environment line
`build-environment-runtime-smoke: <prod|dev> cli=<darkbloom|darkbloom-dev> coordinator=<url> cdn=<url>`
to match the release environment, plus all four markers:
`app-attest-callback-runtime-smoke: ok`,
`gemma-optimizations-runtime-smoke: ok`, `paged-kernel-runtime-smoke: ok`, and
`qwen4-metal-resources-runtime-smoke: ok`. The inherited MLX latches match
installer/updater launches. Callback completion and expiry use no Apple service
or Keychain item; this linked-binary smoke is not physical Apple qualification.

## Verify

For changes to the trusted PR reviewer, no provider build is required. Run the
offline Python suites in [threat-review verification](threat-model-review.md#verify)
and validate changed workflow YAML. The review workflow uploads content-free
failure diagnostics and last-request progress, including scanner and canonical
context revisions. After merge, new runs use current default-branch scanner code
and separately read the PR base threat model. Integration replays bounded exact
source from each model's own reviewed scope. Native Bedrock response-format
compatibility requires the bounded live smoke check in addition to offline tests.
The local lifecycle checks inject invalid analysis/acknowledgment, native usage
failures, concurrent state writes and failed final-result delivery. They verify
bounded recovery, retained findings and denial of incomplete/stale clearance;
a successful normal response alone does not test recovery.
CI admits source, selected depth and integration work from the actual batch plan,
with an emergency ceiling and a bounded deadline that leaves time for reporting.
Native workload defaults allow larger reviews and output; maintainers can lower
the dedicated call ceiling and output settings without a code change.
Normal depth routing sends critical batches directly to Sol and other risky or
uncertain batches to Opus. Full Sonnet coverage and integration remain; clean
support files avoid filename-only extra passes, and integration findings target
their cited batches. Global uncertainty retains the human-review handoff.
Paid manual dispatches and job reruns are disabled; incomplete final reviews
explicitly hand off to a human. See the verification guide for the exact limits.

Follow [test](test.md) for provider, SDK and public fixture checks. Build success
does not prove runtime parity, real Apple attestation, model quality or a release.
Provider signing/publication follows [the release runbook](../operations/provider-release.md).
That pipeline registers exact official build identity automatically; runtime
Apple verification remains separate, and release execution still needs explicit
human authorization. It uses trusted-source checks, and its signing and
publication jobs run in
[GitHub environments](../operations/provider-release.md#github-environments).

Changelog checks use Python's standard library. Run `make changelog-check` and
`make changelog-preview`; neither edits `CHANGELOG.md`. Only authorized release
preparation renders selected fragments into history. See
[contribution guidance](../../CONTRIBUTING.md#changelog-entries-with-less-merge-contention).

The public provider must build without backend source or a private checkout.
Private cross-implementation qualification remains a platform-owned gate, not
a hidden prerequisite fetched by the public build. See [ownership](navigation.md)
and the [immutable platform build reference](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/developer/build.md).
That pinned reference is historical context, not current backend source authority.

## Troubleshooting

Use source-matched submodules, the documented Xcode SDK and fresh resources when
diagnosing native failures. Preserve cache identity checks; do not bypass them
to reuse incompatible artifacts. Run `make clean` only when its provider/landing
artifact removal is intended. Never erase live provider state as build cleanup.

Do not repair an old backend trigger by reintroducing backend build targets here.
Backend build and deployment configuration belongs in the platform repository.

## Flint native dependency build

1. Use `libs/mlx-swift-lm` at `65eaceb8b90bc65d01c2d2fb4a8801584f4ead7a`
   ([SDK #322](https://github.com/Layr-Labs/mlx-swift-lm/pull/322)) and
   `libs/mlx-swift` at `67dc752856ca3904e5de85b28e2f46ee3b182f62`.
2. Run `make provider-build`. It builds the metallib from the nested MLX source
   actually compiled by Cmlx. Preserve binary and metallib hashes with physical
   evidence; rebuilding tests alone does not refresh a release benchmark binary.
3. For Flint serving, select native live KV and native checkpoint precision,
   including when general configuration supplies `balanced` checkpoint storage:

   ```bash
   export DARKBLOOM_CBV2_KV_QUANTIZATION=native
   export DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION=native
   ```

   See [native Flint](../architecture/inference.md#native-flint) for the enforced
   precision contract. The official artifact remains unchanged; the provider
   executes in Swift/MLX without a Python inference process.

Verify with [Flint tests](test.md#flint-native-validation); see the
[SDK notices](../../libs/mlx-swift-lm/ThirdPartyNotices/Flint.md) for provenance.

## Nemotron Super component qualification

The [portable fixture harnesses](../../scripts/nemotron-qualification/README.md)
reproduce isolated native SDK/provider checks from the pinned gitlinks on a new
Apple Silicon machine. They include the original 88-shard checksum verifier and
require separate full-checkpoint admission/reservation calibration. Tiny fixture
passes do not qualify the shipping provider, MTP speed or full image support.

## Related

- [Prepare a publisher-precision GPT-OSS checkpoint](gptoss-checkpoint.md): the
  converter uses Python's standard library (Python 3.11+) and needs no native
  build; large checkpoint reads and writes still require a separate resource
  window.
- [Provider and SDK tests](test.md)
- [Native ownership](navigation.md)
- [Serving-performance qualification](serving-performance-qualification.md)
- [Landing](../../landing/README.md)

For background cluster qualification, stage the complete app and sign it with
an available Apple-issued development identity. An ad-hoc binary's Terminal or
SSH access does not establish background Local Network permission. Keep the
bundle identifier and signing team consistent; record post-signing hashes.
Development signing is separate from the Developer ID and notarization gates
in [provider releases](../operations/provider-release.md).

### Gemma batch arithmetic dependency

Build the cluster runtime together with the matching MLXLLM Gemma decode-scope
implementation; the stage calls `Gemma4BatchDecodeScope` directly. Both ranks
include its arithmetic marker in their batch load agreement. Build and test
against the pinned working SDK sources rather than an independently fetched
SDK revision. See [Gemma checks](test.md#gemma-per-request-decode-equality)
before running GPU and full-artifact qualification.

### Bundle Gemma catalog alias qualifications

Pass the original `darkbloom-cluster-pair-check record` JSONL files to
`scripts/cluster-bundle-pair-qualifications.sh`. The registered plain and 8-bit
Gemma 26B aliases may share their exact artifact digest; keep their separate
runtime IDs and original record lines. Do not relabel an 8-bit run as a plain
run. The script deduplicates identical lines and refuses unrelated identities
sharing one aggregate. See [inference](../architecture/inference.md#qualification-records-for-identical-catalog-files)
for the artifact and grant boundary.


The GPT-OSS independent-history batch primitive requires the matching
MLX-Swift-LM change that exports `GPTOSSPerRowAttentionCache`. Build both from a
reviewed source snapshot; the ordinary pinned SDK does not expose that API.
A concurrent GPT-OSS candidate must include the matching resident driver,
worker facade and installed lane policy as well as the SDK hook. The default
remains single-lane. Run the [native checks](test.md#gpt-oss-native-batch-prerequisite-checks)
and [owner checks](test.md#gpt-oss-batch-owner-checks) before preparing that candidate.

### Tensor-parallel qualification refusal regression

After changing installed generation-mode or qualification handling, run
`bash provider-swift/Tests/ClusterInstalledSessionChecks/run.sh` before building
a candidate. It includes actual negative no-cut TP metadata and both installed
rank checks, without loading weights or using a GPU. See [failed-shape tests](test.md#tensor-parallel-failed-shape-checks).


### Building the demand-driven local generation host

The optional `DistributedLocalBatchReplacement` factories live in ProviderCore and return fresh `DistributedInstalledSession` values; they must not start owners themselves. Rebuild both ProviderCore and the CLI wiring when integrating a planner/factory. Default construction supplies no replacement callback. Validate the host's lifecycle tests, then the separate planner/configuration/supervisor adoption path, before treating same-listener automatic mode switching as installed behavior. Keep previous-generation release proof and failed-candidate cleanup as hard barriers before every load.

### Automatic cluster placement checks

The automatic placement and setup transaction fixtures compile their actual
Swift source closure with `swiftc`; they do not require native model resources
or an installed provider. Run the [automatic batching CPU checks](test.md)
before the full provider/helper build. Provider and helper builds must still
use matching sources when verifying persisted lane activation on hardware.

### Native batch quote helper matching

Build the provider and placement helper from the same batch-quote sources.
The helper obtains the native allocator's scalar upper bound without allocating
model state or running a stream. Pure metadata checks inject an explicit bound
and keep MLX/device execution absent. MiMo page/history helpers and the native
owner must be integrated together; a zero or omitted page/workspace quote
cannot enable automatic widening. See [native quote checks](test.md#native-family-batch-quote-checks).

### Gemma o5 dependency adoption

The Gemma reopened thought channels conformance suite consumes the exact `libs/mlx-swift-lm` gitlink, including its parser tests. Use the normal recursive dependency checkout and test-product build; the [isolated conformance runs](test.md#gemma-o5-conformance) reuse those products without a second build. Native MLX and nested core pins are unchanged.

### Gemma request and paged restore checks

Rebuild `darkbloom-cluster-pair-check` after changing
`libs/darkbloom-cluster-worker/Sources/DarkbloomClusterPrompt/PromptTokenizer.swift`
before generating qualification requests. The
[Gemma prompt and prefix checks](test.md#gemma-paged-prefix-and-prompt-checks)
require the current control binary and source-matched native metallib. Keep
previous generated requests and their numerical evidence unchanged.

### MiMo paged mode dependency closure

Build the cluster runtime, worker and qualification tools against the same
SDK that supplies paged target rollback, phase restore and explicit trained-head
storage. Rebuild both MLXLLM and MLXVLM consumers after changing the assistant
initializer; a cached object compiled against the former initializer is not a
valid dependency. Run the [paged-mode checks](test.md#mimo-paged-speculative-and-phase-checks)
before installing a source-matched candidate. No capability or reference record
is generated by compilation alone.

The metadata-only placement check compiles `QwenVisionResidentBudget` alongside
the registered Qwen closure. This helper has no MLX dependency and performs no
tensor loading. Run `libs/darkbloom-cluster/Tests/PlacementChecks/run.sh` to verify
this source closure; native/media module and hardware checks remain separate.

The Qwen native media source closure needs the matching SDK `Qwen3VLMediaProcessor`,
`Qwen35VisionTower` and explicit-position Qwen language seams plus the
`ClusterQwenMedia` protocol carrier. Build these together with Runtime and Worker;
a worker gate without its protocol dependency does not compile. Preserve the
regular-file source manifest when preparing isolated validation mirrors.

Qwen27 TP batching needs the matching `MLXLLM` task-local row policy and projection
protocol, media `MLXVLM` seams, Protocol/Placement, Runtime and Worker modules.
Build that closure together; a worker lane setting alone does not install a
native batch owner. The standalone tiny probe also needs the source-matched
`mlx.metallib` beside its binary; its paged-attention source is built in. Preserve exact source
and resource hashes for both machines; see the [TP batch checks](test.md#qwen27-tensor-parallel-native-batch-checks).

The automatic Qwen27 TP-width change builds the Placement and Runtime targets
and the actual ProviderCore source closure. The installed-session contract
checks use a real sanitized child process without native weights or network;
see [the focused tests](test.md#automatic-qwen27-tp-width-checks).

Qwen27 TP batch prefix capture/restore changes the Runtime target only; it
reuses the pinned SDK owned-state APIs. Rebuild the worker and planner together
because the same complete LOAD budget prices the additional snapshot banks.
See [warm-prefix validation](test.md#qwen27-tp-warm-prefix-checks).

### Gemma o4 dependency adoption

The Gemma quoted numeric tool arguments conformance suite consumes the exact `libs/mlx-swift-lm` gitlink, including its parser tests. Use the normal recursive dependency checkout and test-product build; the [isolated conformance runs](test.md#gemma-o4-conformance) reuse those products without a second build. Native MLX and nested core pins are unchanged.
