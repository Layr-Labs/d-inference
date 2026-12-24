# Provider CLI reference

> Last updated: 2026-12-22

Reference for the `darkbloom` command-line tool: every subcommand and flag, the
files and identifiers it creates, the `provider.toml` keys it reads with their
defaults, the environment variables it forwards to the daemon, and its runtime
constants, as declared in `provider-swift/Sources/darkbloom/` (`Darkbloom`,
version `ProviderCore.version` in
`provider-swift/Sources/ProviderCore/ProviderCore.swift`). For operators; types
and defaults are the ArgumentParser declarations; `—` means required.

`waiting_inventory` means a selected model's ordinary update introduced an ID
outside the Autopilot set. Enrollment remains saved, ordinary serving
continues, and the update's verified prefetch or `darkbloom autopilot models`
adds it to the set before control can resume. Waiting and shadow Autopilot preserve the normal picker and `--model` serving selection. Other verified cached models are reported separately for planning and cannot be loaded by ordinary routing. See [Autopilot architecture](../architecture/model-autopilot.md).

## Local GLM qualification

`darkbloom start --local --here --model EigenLabs/GLM-5.3-Flash-MLX-NVFP4-mtp`
can include the experimental GLM root only when
`DARKBLOOM_EXPERIMENTAL_GLM5_NEXT` names an absolute qualification JSON file.
Use `--here`: the variable isn't passed to Only me's background service, which
then serves no GLM.
Unset, empty, `1`, malformed selections and mismatched identities refuse GLM.
The file pins the exact catalog record, manifest and expected aggregate; see
[configuration](../reference/configuration.md#local-glm-qualification) for its schema.
GLM always uses its native paged KV backend: automatic selection resolves
`paged`, and an explicit `contiguous` selection or the `DARKBLOOM_CBV2_PAGED_KV`
kill switch refuses the load instead of falling back. GLM serves only through
its embedded-MTP engine, which is on by default: the default `mtp_mode = "auto"`
enables it without any setting (`MTPMode.enablesMTP`). `mtp_mode = "off"` or
the `DARKBLOOM_CBV2_MTP=0` kill switch skips the model at startup with a
message, because GLM cannot serve target-only. This opt-in does not select a performance profile,
bypass memory admission or qualify the model. It is not forwarded into launchd.
Stop the isolated local process to disable it. There is no target-only GLM
serving engine; target-only construction is limited to benchmarks.

Every GLM load uses the native `GLM5NextExecutionPolicy.serving` arithmetic
(absorbed sparse attention with native decode selection and sparse prefill kernels,
parallel-threshold selection, native KDA
recurrence, fused hyper-connections and routed-expert combine), recorded in the
encrypted checkpoint identity. The encrypted SSD prefix store defaults on for
`EigenLabs/GLM-5.3-Flash-MLX-NVFP4-mtp`; `DARKBLOOM_PREFIX_CACHE=0` opts out.
GLM MTP verifies up to three drafted tokens per round in one target forward with
an adaptive depth; its greedy output is not token-identical to target-only
decode. `DARKBLOOM_GLM_RECTANGULAR_VERIFY=0` selects serial single-proposal
verification instead.
Prefill chunks and steps are each at most 2,048 tokens, and solo prefill stripes are off, including
`DARKBLOOM_CBV2_SOLO_PREFILL_STRIPE`. While other requests decode, each prompt chunk is followed by
decode-only steps; `DARKBLOOM_GLM_DECODE_STEPS_BETWEEN_CHUNKS` sets how many
([default and range](../reference/configuration.md#engine-and-scheduler)), and `0` restores a chunk in
every step. Requests that omit sampling fields use the
artifact's `generation_config.json` (temperature 1.0, top_p 0.95). Image input
runs through the native GLM media path; the embedded-MTP serving engine accepts
prepared causal media, so image rows prefill and decode target-only (no MTP
speculation, no prefix reuse). Video input (`video_url` with an inline base64 `data:` URL holding an MP4 or QuickTime file, constant or variable frame rate) is sampled at 2 FPS and decoded target-only.
This variable never advertises the local identity to the coordinator
(`provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextLocalQualification.swift`,
`GLM5NextLocalQualification`). Coordinator-connected `darkbloom start` serves
only the catalog build `glm-5.3-flash`, downloaded by the normal revision path,
on Apple M5 Max or M5 Ultra with at least 256 GB; other Macs report the exact
refusal (chip and memory) in the load error and `doctor`
(`provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextCoordinatorServing.swift`,
`GLM5NextCoordinatorServing`; `provider-swift/Sources/ProviderCore/Models/GLM5NextHardwareRequirement.swift`).
`--local` does not serve the catalog build; use the selection file above.

## `darkbloom cache`

Persistent settings for encrypted inference caches; downloaded model weights use
[`darkbloom models location`](#darkbloom-models-location) separately. Changes apply
when serving starts again. Commands use `--config` and never migrate, erase,
format or mount a disk (`provider-swift/Sources/darkbloom/Cache/CacheCommand.swift`,
`Cache`; `Cache/CacheConfiguration.swift`, `updateCacheSettings`).

| Command / flag | Behavior |
|---|---|
| `cache status` | Read saved settings and inspect the selected volume without loading keys or creating cache directories |
| `cache status --json` | Emit directory, saved daily byte limit and unlimited flag (omitted when unset), limit source, selected volume details, storage problem and `saved_settings` scope |
| `cache set --daily-write-gb <number>` | Save the rolling-day write ceiling in decimal GB; `0` explicitly selects unlimited writes |
| `cache set --directory <absolute-path>` | Select an existing private directory and pin its volume UUID. Payloads live in its `darkbloom/kv3` subtree (a dev build: its own namespace) |
| `cache set --reset-directory` | Return to the built-in directory; preserve the daily write choice and existing cache files |

Both setting flags can be combined. The saved daily choice takes precedence over
`DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY`, including an older value baked
into launchd. When no daily choice is saved, the environment/default rules in
[configuration](../reference/configuration.md#ssd-prefix-cache) still apply.
Invalid, missing or changed selected storage disables SSD caching; inference can
continue cold. See [selecting cache storage](cache-storage.md) for disk preparation,
limits and verification. These checks do not certify disk firmware. A provider serving the
Darkbloom network (`start --foreground` for Darkbloom or Both) keeps its cache
key only in memory, so its caches start cold after each restart; Only me keeps
the persistent key ([cache keys](../reference/ssd-kv-cache.md)).

## Desktop frontend control

`darkbloom desktop serve --config <path>` runs the authenticated loopback API.
`darkbloom desktop ensure --config <path>` installs/starts its user LaunchAgent,
reinstalling it when the plist changed and restarting it once when the running
API reports a different version than the invoking CLI.
The desktop frontend sends validated actions to existing CLI operations and
keeps the provider independent of its window lifetime. On a Mac in a two-Mac
cluster its Stop and Restart run `darkbloom stop` and `darkbloom restart`, which
act on both Macs; its local mode serves this Mac alone, so `desktop start-local`
refuses there and says why instead of reporting a start (`Desktop.StartLocal.pairRefusal`). Internal
`desktop start-local --model <id>`, `stop-local`, and `restart-local` commands
(each accepting `--config`) retain the native provider owner and termination handler. `start-local` serves on
this Mac's one local API port (`Desktop.StartLocal.localAPI`, `LocalAPIPort.choose`): `[local] port`, else the one
its local API already uses, else one chosen, all before anything stops (no free port starts nothing). Only once the
service started does it save the app's choice, Only me (`[local] mode = "local"`), as `start --local` does, and a
port not saved yet (`Desktop.StartLocal.serve`): a refused drain or a failed install saves nothing. The app's Start,
Restart and Update then serve Only me, as login and the watchdog do. Its LaunchAgent runs `start --foreground --local --port <n> --bind
<address>` (`LaunchAgent.localProgramArguments`), which never asks or saves and prints no key. Cooling uses
`desktop configure-cooling --enabled <bool> --speed <percent> --temperature <celsius>`
to request macOS administrator authorization for the existing signed helper.
`darkbloom desktop login [--config <path>]` signs into the account
workspace through browser approval; `darkbloom desktop logout [--config <path>]`
signs out without changing provider linkage or serving state. Both use the same
CLI and native account store as Electron (`Desktop.Login`, `Desktop.Logout`).
It prefers a scoped account session and supports existing coordinator device-code
grants when the desktop scope is not reported. Dashboard credentials stay separate
from the running provider (`DeviceLoginScope`, `DesktopAccountCredential`).
See [desktop control](../reference/desktop-control.md) for the exact routes,
credentials, outcomes, and limits (`Desktop`, `DesktopBackend`).

## Global options

The hidden `--native-serve-qualification-v1 <ws-url> <private-directory>` entry
is an explicitly enabled physical diagnostic, not an installed-service command.
`NativeServeQualificationCommand` in
`provider-swift/Sources/darkbloom/NativeServeQualificationCommand.swift` runs a
separate diagnostic task without `Start`, APNs registration or daemon replacement.
It requires `DARKBLOOM_NATIVE_SERVE_QUALIFICATION=1`, a signed release app,
literal `127.0.0.1` WebSocket transport and owner-only inputs. It registers as
a private-only machine and signs App Attest with serving mode `diagnostic`. The
App Attest qualification diagnostic (`DARKBLOOM_NATIVE_APP_ATTEST_QUALIFICATION`,
[configuration](../reference/configuration.md)) signs `diagnostic` too, so
neither is authorized for public serving. A run that is not complete within
its deadline fails. See
[native serving qualification](../developer/test.md#native-serving-qualification)
for isolation, evidence and untested-scope limits.

Every `darkbloom` invocation on macOS below 27 prints an informational upgrade
warning to stderr before command parsing or serving, including help,
version and background commands. `MacOSUpgradeNotice.emit` in
`provider-swift/Sources/darkbloom/MacOSUpgradeNotice.swift` names the local OS,
says that this Mac cannot serve because Darkbloom verifies Macs with App Attest
only (macOS 27 or later), and how to update macOS.
The warning performs no network/config/profile operations and does
not change command execution, exit codes or stdout/JSON. macOS 27+ prints no
upgrade warning. It is independent of `DARKBLOOM_NO_UPDATE_CHECK`.

| Option | Type | Default | Effect | Source |
|---|---|---|---|---|
| `-c`, `--config <path>` | `String?` | `~/.config/darkbloom/provider.toml` | Provider TOML path. Accepted by the commands marked ✓ below | `provider-swift/Sources/darkbloom/Darkbloom.swift` (`ConfigOptions`); `provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift` (`defaultConfigPath`) |
| `--opencode`, `--hermes` | flag | — | With no subcommand, `darkbloom --opencode` is `darkbloom start --opencode` (likewise `--hermes`, or both): every other `start` option goes with it, in any order (`darkbloom --opencode --me-first`), and `start`'s errors and refusals apply. `start --opencode` keeps working; a subcommand keeps its own options (`darkbloom status --opencode` is refused). `darkbloom --help` shows both in one line each ([Set up OpenCode or Hermes](#set-up-opencode-or-hermes)) | `provider-swift/Sources/darkbloom/Darkbloom.swift` (`Darkbloom.expandingToolShortcuts`), applied by `main.swift` before it parses or hosts |
| `--version` | flag | — | Prints `ProviderCore.version` | `Darkbloom.configuration` |
| `-h`, `--help` | flag | — | Help; `darkbloom` with no subcommand prints help | `Darkbloom.run` |

Before most subcommands run, `runUpdateBannerIfEnabled`
(`provider-swift/Sources/darkbloom/Darkbloom.swift`) checks for a newer release
with a 2 s hard timeout and prints a one-line banner; `DARKBLOOM_NO_UPDATE_CHECK`
set to any value skips it. It compares versions with the updater's SemVer
precedence (`SemanticVersion`): a prerelease orders below its release and build
metadata does not order versions; loose partial versions keep the numeric-part
fallback. Logging goes to stderr so launchd captures it in
`~/.darkbloom/provider.log`, which is owner-only (0600): the install creates it
so, and every `start` makes the file behind its own stdout and stderr
owner-only (`ProviderLogFile`). In a release build, a line from any logger
outside a short list of request-independent ones (release checks, model
discovery, weight hashing, downloads, drafter selection, startup load and
warm-up) is written as a fixed line naming the logger and call site, without
its metadata, and MLX's own unified-log lines likewise
(`ProviderLogRedaction`). The local server's own two shutdown lines when its
owner ends it (`[HummingbirdCore] Server shutdown error: Already closed` and
`Waiting on child channel: CancellationError()`, at Ctrl-C) are left out
(`QuietShutdownLogHandler`); every other line is written as before.

Errors: a mistyped flag or option, or options a command refuses together before
it runs, print `Error: …` and that command's usage (exit 64). A refusal a
command makes once it runs prints only its own `Error: …` line, which names the
next step, and no usage block (exit 64, `Darkbloom.exit(afterRunWithError:)`).

In a terminal, `start`, `stop`, `restart`, `status` and `update` open with the
Darkbloom mark beside the command's name and show a one-row live line while
they wait (a drain, a restart, an update's download). It is look only: every
line they print is the same, in the same order. The live line, here and on the
cluster's screens, is always one row:
- It is fitted to the window's width at each redraw, minus 6 columns.
- Control characters in a reason become spaces, and a wide character counts as two columns.
- A long reason is shortened, keeping its time at the end.
- Line wrap is off while the row is drawn, so it is cut at the window's edge, never wrapped. The cluster setup's rules
apply (`DarkbloomCommandLook`, `provider-swift/Sources/ProviderCore/Terminal/DarkbloomCommandLook.swift`):
pipes, logs, the LaunchAgent's files, `NO_COLOR`, `CLICOLOR=0`, `TERM=dumb`, a
non-UTF-8 locale and windows under 40 columns get the plain bytes;
`DARKBLOOM_NO_ANIMATION` or `CI` keeps the mark and the line still. On a
paired Mac, `darkbloom start` opens the cluster's screen, which draws the mark
itself. A command that refuses before doing any work (an unreadable pairing
record, nothing to restart, flags that can't go together or an out-of-range
`--idle-timeout`, `update --rollback` as root), or finds nothing to do (`stop
--solo` with no single-Mac serving), prints only its lines, with no mark. The
mark appears once, at the top of the command you ran: `unenroll` and
`autopilot enable`/`models`, which run `stop --solo` and `start` inside
themselves, show none.

## Subcommands

Subcommands declared by `Darkbloom.configuration.subcommands`:

| Command | Purpose | `--config` | Source (`provider-swift/Sources/darkbloom/…`) |
|---|---|---|---|
| `cache` | Inspect or set encrypted-cache storage and daily write limits | ✓ | `Cache/CacheCommand.swift` (`Cache`) |
| `start` | Serve. Default: install and start the LaunchAgent; `--local` for Only me, with no coordinator. A first start asks nothing and serves Both, Darkbloom never paused, and saves that ([how this Mac serves](#how-this-mac-serves-no-question)) | ✓ | `StartCommand.swift` (`Start`) |
| `schedule` | Edit, show or disable saved weekly availability and startup loading; never start/stop the service | ✓ | `Scheduling/ScheduleCommand.swift` (`AvailabilitySchedule`) |
| `switch` | Gracefully replace hosted models in the running coordinator-connected provider, without restart or reconnect | | `SwitchCommand.swift` (`Switch`) |
| `addon` | Debug add-on holds on the running provider: `status` (default), `hold`, `release` | | `AddonCommand.swift` (`Addon`) |
| `sandbox` | Set up and manage [Darkbloom Sandbox](./sandboxes.md) CI jobs through its add-on: status (bare), `setup`, `pause`, `resume`, `logs`, `uninstall`; `setup` requires an approval from the [Darkbloom Sandbox waitlist](#darkbloom-waitlist) | | `Sandbox/SandboxCommand.swift` (`Sandbox`) |
| `stop` | Drain accepted requests, then stop the LaunchAgent; `--uninstall` removes the provider, watchdog and desktop API agents and keeps every file | | `StopCommand.swift` (`Stop`) |
| `uninstall` | Take Darkbloom off this Mac: remove everything, or everything but the models ([below](#darkbloom-uninstall)) | | `UninstallCommand.swift` (`Uninstall`) |
| `restart` | Drain, restart with recorded configuration, and confirm fresh authorization | ✓ | `RestartCommand.swift` (`Restart`) |
| `status` | Config, hardware, schedule, live daemon state (including the coordinator's last `Trust: <level> / <status>` message and the answers in progress), per-slot KV/MTP posture; `--json` prints the answers in progress only | ✓ | `StatusCommand.swift` (`Status`) |
| `doctor` | Diagnostics (see [troubleshooting](./troubleshooting.md#doctor-checks)) | ✓ | `DoctorCommand.swift` (`Doctor`) |
| `switch-matrix` | Read-only LaunchAgent switch forwarding activation matrix ([reference](../reference/provider-switch-activation-matrix.md)); `--key`, `--json`, `--markdown`, `--environment` | | `SwitchMatrixCommand.swift` (`SwitchMatrix`) |
| `models` | `list`, `catalog`, `download`, `remove` | ✓ | `ModelsCommand.swift` (`Models`) |
| `local` | Serve only you: start Only me where nothing serves, then print the local API's address and key; where Darkbloom serves, ask in a terminal before switching ([below](#darkbloom-local)) | | `LocalCommand.swift` (`Local`) |
| `route` | Where your requests go when this Mac's local API can't take them: `this-mac`, `my-macs` or `my-macs-first` saves `[local] route` ([below](#darkbloom-route-this-mac-my-macs-my-macs-first)); `key` saves the account API key | ✓ | `RouteCommand.swift` (`Route`), `RouteChoiceCommand.swift` (`RouteChoiceFlow`) |
| `cluster` | Set up two Macs to serve one model together ([guided setup](./two-mac-cluster.md)); `cluster local` serves without a coordinator. In a terminal it asks nothing about serving: the pair serves through Darkbloom with the leading Mac's local API beside it and Darkbloom keeps serving while you use it (once the pair switches, starts or is shown serving, it saves `[local] mode = "both"` and, where none is saved, `me_first = false`; a saved `me_first` stays, and `me_first = true` set by hand plus `darkbloom restart` turns the pair's pause back on; a run that changes nothing saves nothing; a pair saved as Only me or network switches and says so in one line; `darkbloom start` in a terminal opens the same screen but keeps how the pair is saved to serve), and it chooses tensor parallel unless that can't run on these Macs or was measured slower here (a stopped pair's own model keeps the mode it last served in) ([Both](./two-mac-cluster.md#both-me-first-the-pairs-own-api-beside-darkbloom), [tensor parallel or pipeline](./two-mac-cluster.md#tensor-parallel-or-pipeline)); without a terminal it sets nothing. The first Mac's wait ends on "→ Now run `darkbloom cluster` on the other Mac". Run again on a paired Mac it works like `darkbloom start` (which opens the same screen there): both Macs, the cable and the status, then the pair's models with the current one preselected (Enter keeps it and tests it, or starts it again), no mode and no speed, and **Start over** (`cluster local`'s list keeps its line to switch to Darkbloom); another model asks once before the serving one stops, and every start ends on one line, "✓ Serving <model> on both Macs", and "`darkbloom status` for details", then "Press Enter to exit." on an interactive terminal only ([the ending](./two-mac-cluster.md#the-ending)). It offers **Start over** after one question (also when the other Mac does not answer over the cable: the screen then names that Mac and what to run there), and **Pair again** without it only when the saved pairing was made with another Secure Enclave key; both take the steps of `cluster pair --forget` (`ClusterUnpairing`), then pair ([pairing again](./two-mac-cluster.md#pairing-again)) | ✓ | `ClusterCommand.swift` (`Cluster`) |
| `waitlist` | List the waitlists the coordinator offers and where the account stands (bare), or put the account on one and show where it stands (`waitlist cluster`, `waitlist sandbox`); waitlists are per account | ✓ | `Waitlist/WaitlistCommand.swift` (`Waitlist`) |
| `login` | Link the machine to an account (RFC 8628 device code) | ✓ | `LoginCommand.swift` (`Login`) |
| `logout` | Stop the provider, revoke its current saved token, then remove the local credential | ✓ | `LogoutCommand.swift` (`Logout`) |
| `benchmark` | Inference benchmarks and harnesses | ✓ | `BenchmarkCommand.swift` (`Benchmark`) |
| `update` | Self-update | ✓ | `UpdateCommand.swift` (`Update`) |
| `verify` | `doctor --strict` | ✓ | `VerifyCommand.swift` (`Verify`) |
| `enroll` | Hidden from help (`shouldDisplay: false`); still runs for older scripts: explains App Attest setup and downloads no profile | ✓ | `EnrollCommand.swift` (`Enroll`) |
| `unenroll` | Choose full exit, or removal of the old Darkbloom enrollment profile while serving | | `UnenrollCommand.swift` (`Unenroll`) |
| `logs` | Unified logs for subsystem `dev.darkbloom.provider` | | `LogsCommand.swift` (`Logs`) |
| `report` | Upload recent unified logs to the coordinator | ✓ | `ReportCommand.swift` (`Report`) |
| `autoupdate` | Toggle `provider.auto_update` | ✓ | `AutoUpdateCommand.swift` (`AutoUpdate`) |
| `beta` | `list`, `status`, `enable`, `disable` beta features | ✓ | `BetaCommand.swift` (`Beta`) |
| `idle` | Configure the saved idle-memory policy | ✓ | `IdleCommand.swift` (`Idle`) |
| `autopilot` | Experimental enrollment/status and residency policy; shadow by default | ✓ | `AutopilotCommand.swift` (`Autopilot`) |
| `fan` | Experimental fan control (`status`, `diagnose`, `enable`, `configure`, `disable`, `uninstall`) | | `Fan/FanCommand.swift` (`Fan`) |
| `watchdog` | Internal, hidden: crash-recovery watchdog process; binds candidate health and liveness checks to the launchd job's kernel PID and start time (`proc_pidinfo`), rejects excessive future clock skew, and requires advancing heartbeats before promotion | ✓ | `WatchdogCommand.swift` (`Watchdog`) |
| `runtime-smoke` | Internal, hidden: load packaged Metal runtime and exit | | `RuntimeSmokeCommand.swift` (`RuntimeSmoke`) |

### `darkbloom start`

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--coordinator-url <url>` | `String?` | `coordinator.url` (`wss://api.darkbloom.dev/ws/provider`) | Override the coordinator WebSocket URL. A release build serves only over TLS: a `wss://` or `https://` URL; any other (`ws://`, `http://`, no scheme) is refused before a start that would register reaches the network or replaces the running provider (`CoordinatorTransportPolicy`). Development and staging builds also accept `ws://`, so a local test coordinator needs one of them; a pen-test build keeps production's rule (`BuildEnvironment.keepsProductionServingRules`). During the TLS handshake the provider checks the build's coordinator host and pinned certificate authority keys (`CoordinatorServerPin`); a release build refuses a URL on another host or a certificate that does not chain to a pinned key, and a debug build logs the difference and continues |
| `--model <id>` | `[String]`, repeatable | `[]` | Select these startup models and skip the picker; compatible with Autopilot enrollment |
| `--all` | flag | `false` | Ordinary serving of every runtime-supported local model; skips the picker. Compatible with `--autopilot`, where only verified eligible downloaded network builds enroll |
| `--idle-timeout <mins>` | `UInt64?` | `backend.idle_timeout_mins` (`60`) | Override the idle unload timeout for this run |
| `--schedule` | flag | `false` | Open the interactive availability/loading wizard before background startup; rejects `--foreground` and Only me (`--local`) (`Start.run`, `StartCommand.swift`) |
| `--autopilot` | flag | `false` | Keep the normal startup selector, verify cached network inventory and save experimental enrollment; verification adds no downloads and the default rollout is shadow. Once enrolled, Autopilot downloads catalog models on the operator's behalf unless `autopilot downloads disable` turns that off; the interactive start prompt says so |
| `--no-autopilot` | flag | `false` | Save opt-out and retain ordinary idle-policy mode |
| `--foreground` / `--no-foreground` | flag, **hidden** | `false` | Serve in this process instead of installing the LaunchAgent; launchd passes it. A release build serves the network this way only in a process Darkbloom's launchd service started: the provider's job itself, or a part that a darkbloom launchd started runs (the always-on member's supervisor, a pair's cluster service). Any other start (`--foreground`, `--cluster-member`, `--supervise`), for example one typed into a terminal, says so, asks launchd to start the service when it is the refused kind (`launchctl kickstart`, which leaves a running one alone and a stopped one stopped; never for a pair's member, which its service starts) and exits 1; `start --local --here` is unchanged (`Start.requireServiceLaunch`, `ServiceLaunchCheck`). A network-serving start in which macOS does not check who answers its service lookups says so and exits 1 without asking launchd (`BootstrapLookupCheck`). Release network serving requires the internal disk (`ServingVolumeCheck`). A pair's cluster service kept only for the setup window's session (no login agent) does not serve Darkbloom traffic. A release build also requires macOS to report each process's original parent (`ServiceLaunchCheck.requiresOriginalParentInThisBuild`, on in current builds): it refuses every network-serving start before macOS 15.4, says to update macOS, and asks launchd for nothing. Debug builds serve from a terminal as before |
| `--local` | flag | `false` | Only me: [the local API](./direct-mode.md) with no coordinator, in the background (the provider LaunchAgent: at login, with the watchdog and updates); saved in `[local] mode` |
| `--here` | flag | `false` | With `--local`: serve Only me in this terminal for this session (Ctrl-C, or closing it, stops it) instead of the background service; saves no mode |
| `--network` | flag | `false` | Darkbloom network: no local API (a plain `start` without a terminal or a saved choice before 0.10.12); saved in `[local] mode` |
| `--me-first` / `--no-me-first` | flag | unset | `--me-first`: Both, me first: a local API beside Darkbloom, and Darkbloom pauses while you use it; saved in `[local] mode`. `--no-me-first`: Darkbloom keeps serving while you use the local API (saved as `[local] me_first = false`); `--me-first` undoes it |
| `--local-endpoint` | flag | `false` | Both, me first, the older flag: the local API beside Darkbloom, with me first on (Darkbloom requests pause while your local requests run and for `[local] me_first_idle_minutes` after) unless `--no-me-first` (`[local] me_first = false`); saved in `[local] mode`; mutually exclusive with `--local` |
| `--me-first-idle <min>` | `UInt64?`, 1–120 | `[local] me_first_idle_minutes` (`2`) | Minutes with none of your requests before Darkbloom comes back; saved. On a Mac with no choice saved it keeps the pause on (the default saves no `me_first = false` beside it). Not `--idle-timeout` (model memory) |
| `--route <route>` | `this-mac`, `my-macs`, `my-macs-first` | `[local] route` | Where your requests go when this Mac can't take them ([the local router](./direct-mode.md#when-this-mac-cant-take-a-request-the-local-router)); saved; needs an account key (`darkbloom route key`) |
| `--choose` | flag, **hidden** | `false` | Asks nothing (no start asks how this Mac serves): prints ``…`--choose` no longer asks: name how this Mac serves with --local, --network or --me-first, or run `darkbloom local` for local only.`` after the terms notice and serves as a plain start (`Start.chooseNote`); kept so scripts that pass it still run |
| `--opencode`, `--hermes` | flag | `false` | Set OpenCode 2 or Hermes Agent up to use this Mac's local API ([below](#set-up-opencode-or-hermes)); not with `--network`, `--no-auth`, `--cluster-member`, `--distributed` or `--foreground` |
| `--port <n>` | `UInt16?` | `[local] port`, else the port this Mac's local API already uses, else the first free port from `8001`; saved the first time | This Mac's local API port, for every local API it serves; a port named here is used and saved ([below](#how-this-mac-serves-no-question)) |
| `--bind <addr>` | `String?` | `[local] bind`, else `127.0.0.1` | Local server bind address |
| `--no-auth` | flag | `false` | Disable the local bearer-token check |
| `--cluster-member` | flag | `false` | Register a control-only cluster member from the saved setup, in the foreground ([coordinator-paired member](../reference/configuration.md#coordinator-paired-member)). With `--local-endpoint --port <p> --bind <address>`, which the cluster service passes for Both, me first, the member that hosts the pair's slot also serves the pair's local API, which takes this Mac's own key and the pair's; any other member runs none (its cluster service passes its own port to that API). Refused with `--no-auth`, `--always-on` or `--supervise` |
| `--always-on` | flag | `false` | With `--cluster-member`: install the member as the provider LaunchAgent run by the supervisor ([always-on members](./cluster-always-on.md)) |
| `--supervise` | flag, **hidden** | `false` | With `--cluster-member`: run the supervisor in this process; launchd passes it for `--always-on` |
| `--distributed` | flag | `false` | With `--local`: serve the saved cluster setup as its rank 0 and register with the coordinator as a control-only member; the cluster service starts it |
| `--no-coordinator` | flag | `false` | With `--distributed`: never contact a coordinator; the cluster serves on the local API only (`ClusterLocalServing.leaderArguments`). Rejects `--coordinator-url`. [`darkbloom cluster local`](./two-mac-cluster.md#serving-locally-only) starts it this way |
| `--timeout <seconds>` | integer, 0–3600 | `600` | Drain a running provider before replacing its process/configuration |
| `--force` | flag | `false` | Explicitly permit cancellation if the old provider cannot drain |
| `--solo` | flag | `false` | On a Mac in a two-Mac cluster: start single-Mac serving on this Mac instead of the pair |

#### How this Mac serves: no question

A single-Mac `start` decides how this Mac serves, and asks nothing about it, in
a terminal or not (`StartServingResolver`,
`provider-swift/Sources/darkbloom/Start/StartLocalFirst.swift`; for users:
[Use your Mac yourself, first](./local-first.md)):

1. A mode flag: `--local`, `--network`, `--me-first` or `--local-endpoint`.
   It is saved in `[local] mode` (`LocalFirstOptions.savesModeFlag`), so the
   background service, `restart` and `update` serve it from now on; `--local
   --here` (one terminal session) and the `--foreground` service save no mode. A
   plain `start --local` on one Mac saves it.
   **Beside `--solo`, a start changes none of the pair's `[local]` settings**
   (`LocalFirstOptions.solo`): on a Mac in a pair `[local]` holds the pair's
   settings, so a solo start saves no mode (nor the default's), and refuses
   `--route`, `--me-first-idle`, `--no-me-first`, and `--me-first` over a saved
   `me_first = false`, when one would change the pair's value, before anything
   starts or is saved (exit 64, ``… would change [local] route, which your pair
   reads too. …``, `StartServingResolver.soloSettingsRefusal`). Only a new or
   named port is saved there: this Mac's one port, the pair's API's too. Like
   every background start, a solo one still saves single-Mac serving's own
   choices outside `[local]`, which the pair doesn't read: the models it serves
   (`--model`, `--all` or the picker) in `[backend] enabled_models`
   (`ProviderModelSelection.withReplacement`), so the background service,
   `restart` and `update` serve the same models, and `--idle-timeout` in
   `[backend] idle_timeout_mins`. `--local --here` and the `--foreground`
   service save no model choice.
2. The saved choice, `[local] mode`, Only me included: every choice serves in
   the background. A saved Both keeps its pause as saved (`me_first` absent is
   on, as before).
3. Otherwise **the default: Both, Darkbloom never paused**
   (`ServingModeSource.default`): the local API beside Darkbloom, and Darkbloom
   keeps serving while you use it. It is saved as this Mac's choice, `mode =
   "both"` and `me_first = false` (no `me_first` is written over a saved one, nor
   with `--me-first-idle`, which keeps the pause on), so launchd's child, which
   reads `[local]`, serves it, and a later default never changes the Mac. No
   route is saved: with an account key your requests go to your other Macs
   (free) when this Mac can't take them, else they stay on this Mac
   (`LocalSettings.resolvedRoute`). Before the summary, once the start goes
   ahead, one line (`StartServing.defaultLine`):

   ```text
   Serving Darkbloom and your local API at http://127.0.0.1:8001/v1 (`darkbloom local` for local only).
   ```

   Starts without a terminal take it too: scripts, agents, and the desktop app's
   Start without its local API (`start --model <id>`), which on a Mac with no
   saved choice served the Darkbloom network alone before 0.10.12.
4. The `--foreground` service (launchd's child) never takes the default: its
   arguments say how it serves, and without a mode flag it serves the Darkbloom
   network exactly as before: no local port, no Keychain look-up, nothing
   written (`ServingModeSource.today`). `restart`, `update`, login and the
   watchdog restart an installed job as it is when nothing is saved, so an
   updated Mac never opens a local port by itself.

`--choose`, which asked the question earlier builds had, asks nothing: it
prints `Start.chooseNote` after the terms notice and serves as a plain start.

**The rule: the background service, `restart` and `update` always serve the
saved choice.** The mode (a flag's or the default's), `me_first` and the local
API's port are written to `[local]` once the start goes ahead (after the model
picker; for `--here`, once its server listens), so a cancelled or refused start
saves nothing; a saved "Only me" with `--schedule` or `--autopilot` is refused
before saving. Every choice then serves in the background, with the same model
picker (downloads included) and memory question:

- **Darkbloom network** and **Both** install the LaunchAgent with the
  arguments `--local-endpoint` has always used
  ([configuration](../reference/configuration.md#local-first-use-local)).
- **Only me** installs the same LaunchAgent the app's local mode uses, `start
  --foreground --local --port <n> --bind <address> --model <id>…`
  (`Start.launchOnlyMeService`, `StartCommand+OnlyMe.swift`): at login, with
  the watchdog and the update loop (`StandaloneServer+AutoUpdate`: a check 5
  minutes after it starts, then every 30 minutes), and models idle past the
  memory setting are unloaded (`StandaloneServer+IdleUnload`). Where a provider
  served Darkbloom, it says ``Darkbloom network serving stops: this Mac serves
  only you from now on (`darkbloom start --me-first` serves Darkbloom and
  you).`` When Darkbloom's catalog can't be read, it serves the models already
  on this Mac; without a terminal it asks nothing, not even the models (the
  last selection still on this Mac, else every one it serves,
  `Start.onlyMeModelsWithoutAsking`). With no model it can serve, it stops
  (exit 1) with ``No model to serve yet. See them: `darkbloom models catalog`.
  Get one: `darkbloom models download <id>`, then `darkbloom start`.``
  `darkbloom local` starts it this way ([below](#darkbloom-local)).
- **`--local --here`** serves Only me in this terminal (`runLocalStandalone`;
  Ctrl-C drains it) and saves no mode. When a background service runs, it says
  ``Darkbloom network serving stops while this runs; it starts again with
  `darkbloom start`.`` (or ``Only me's background service stops …``) before it
  takes the serving lock, and on the way out ``Only me in this terminal
  stopped; nothing serves on this Mac now. `darkbloom start` serves it again as
  saved: <choice>.``
- **AppKit** hosts only a start that serves in its own process (`--foreground`,
  `--local --here`, `--local --distributed`, or a service's `start --local`;
  `ProviderAppKitHost.shouldHost`). That process turns Ctrl-C into a drain and
  registers for [APNs](../architecture/security/encryption.md#legacy-apns-registration)
  itself; no start launches the APNs relay helper. Ctrl-C still ends Only me's
  background setup at the picker or a download.

- **One port per Mac** (`LocalAPIPort.choose`,
  `provider-swift/Sources/ProviderCore/Config/LocalAPIPort.swift`): every local
  API this Mac serves (the default's, a saved choice, `--me-first`, `--local`,
  `--local-endpoint`, `darkbloom local`, the desktop app's starts) takes the
  same port, so the
  address the tools were given never moves:
  1. `--port <n>`: used as given, and saved when it isn't the saved port:
     ``Local API port: 8007 (saved, instead of 8005: tools set up for 8005 need
     `darkbloom --opencode` or `--hermes` again).``
  2. `[local] port`: used as it is, never probed or moved, even `8000` or a
     port another program holds (the local API then says why it isn't up).
  3. Otherwise the port this Mac's local API already uses: its running API's
     (`local.json`), else the one its installed LaunchAgent's job serves on (the
     job's `--port`, or the build's default for an app job without one,
     `LaunchAgent.installedLocalAPIPort`). It is kept as it is, even `8000`, and
     saved: a Mac updated from 0.10.10, whose local API serves on `8000`, keeps
     it, so the tools pointed there keep working. Said once:
     `Local API port: 8000 (saved; this Mac's local API already uses it).`
  4. Otherwise, on a Mac with no local API at all, one chosen now and saved: the
     first free port from the build's default (production's `8000`, so `8001`),
     up to 20 ports on, never `8000` (where other local AI apps listen) or
     `47420`–`47423` (pairs), which are never even probed. Said once:
     `Local API port: 8001 (saved; 8000 is left for other apps).` With none
     free, the start stops and says so.

  The `--foreground` service (launchd's child) never chooses or saves: its
  arguments carry the port. So does `start --local` that a service runs (an
  app job an older version wrote, or the cluster service's solo part,
  `Start.isServiceChild`). A saved port is kept whatever the mode.
- **A local API that can't listen:** Only me stops (exit 1; for the background
  service, in its log):
  ``This Mac's local API couldn't listen on 127.0.0.1:8001: another program
  may use port 8001. Free it, or run `darkbloom start --port 8002`.`` Both
  keeps serving Darkbloom, and `status` and `local` say why its local API
  isn't up ([`darkbloom status`](#darkbloom-status)). On a Mac in a two-Mac
  cluster, where `start` takes `--port` only with `--solo`, these lines name
  `darkbloom start --solo --port <n>` for single-Mac serving. The pair's own
  API takes this Mac's saved port too, never moved, so its lines say to free
  it or set another `[local] port` in `provider.toml`, then run
  `darkbloom restart` (`LocalFirstWords.LocalAPIServer`).
- **Refused at parse (exit 64), before anything runs:** two different modes
  (`--local`, `--network`, `--me-first`/`--local-endpoint`), for example ``
  `--local` and `--me-first` choose different ways to serve. Use one: --local
  (only you, on this Mac), --network (the Darkbloom network) or --me-first (both,
  you first). ``; `--no-me-first` or `--me-first-idle` with `--local` or
  `--network`; `--no-me-first` with `--me-first-idle`; `--network` with
  `--route`, `--port`, `--bind` or `--no-auth`; `--me-first-idle` outside
  1–120; `--route`, `--no-me-first` or `--me-first-idle` with `--foreground`.
  `--local` with `--local-endpoint` is still refused after the terms notice
  (exit 1). `--choose` is never refused: it asks nothing.
- **No terminal, no model list:** no start asks a question without a terminal
  (stdin). One that names no models (`--model`, `--all`) for **Darkbloom
  network** or **Both** would ask in the model picker, so it stops
  before anything is stopped or started, in one line on standard error (exit
  64): ``Without a terminal, `darkbloom start` can't ask which models to serve:
  add --model <id> (`darkbloom models list` shows this Mac's models) or
  --all.`` **Only me** serves the models already on this Mac and needs none.
  On a paired Mac, `start --solo` says it before this Mac's part of the pair
  is touched (`Start.requireModelsNamedWithoutTerminal`).
- **The summary** gains, with a local API (the default's here; with me first
  on, `Serving: Both, me first — Darkbloom pauses while you use this Mac, back
  after 2 idle minutes`):

  ```text
    Serving: Both — Darkbloom keeps serving while you use this Mac (me first is off)
    Local:   http://127.0.0.1:8001/v1 — your requests: this Mac first, then your other Macs (free)
             (`darkbloom local` shows the key)
  ```

  With `--no-auth` the local router passes nothing on, so the summary says
  `your requests: this Mac only` and `(no API key: --no-auth, so requests stay
  on this Mac)`, whatever the route, and the start doesn't ask the Keychain.
  No start screen prints the key: the banner of `--local --here` says
  ``API key:  `darkbloom local` shows it`` and where your requests go
  (`Start.localServerBanner`). The `--foreground` service without a mode flag
  (step 4) prints today's summary.

#### Set up OpenCode or Hermes

`--opencode` and `--hermes`, usually run as `darkbloom --opencode` /
`darkbloom --hermes` ([global options](#global-options)), point the tools at
this Mac's local API with the config writers
([OpenCode and Hermes config writers](../architecture/tool-integrations.md);
`ToolIntegrationStep`, `provider-swift/Sources/darkbloom/ToolIntegration/ToolIntegrationStep.swift`).
They run once, at `start`:

1. **A local API already runs** (`local.json`, with a key, on the `--port` and
   `--bind` given, if any) and no option changes what serves (`--model`,
   `--all`, `--idle-timeout`, `--schedule`, `--autopilot`/`--no-autopilot`,
   `--coordinator-url`, `--no-me-first`, `--me-first-idle`,
   `--route`): nothing starts. `Darkbloom already serves at
   http://127.0.0.1:8001/v1; setting up OpenCode for it.` (the URL the tools
   use, `local.json`'s `base_url`: `127.0.0.1` for an API on `0.0.0.0`;
   `ToolIntegrationStep.alreadyServes`), then the tools
   (`Start.runningLocalAPI`). One without a key (`--no-auth`) is named
   instead, and nothing starts (exit 1):
   ``✗ Darkbloom's local API on :8001 has no key (--no-auth); tools need one:
   start it without --no-auth.`` This Mac's relay to a pair's API while it
   answers `503` (the pair's other Mac away) is named too, in `status`'s words,
   and nothing is set up (exit 1): ``✗ OpenCode wasn't set up on this Mac. Local
   API: http://127.0.0.1:8003/v1 on this Mac answers 503 for now. … Run
   `darkbloom --opencode` again once this Mac answers.``
2. **Otherwise `start` runs as above**, then: `--local` and Only me set the tools
   up beside the server once it is bound; a background start waits up to 30 s
   for its own local API (`Start.waitForLocalAPI`), and says at once when its
   `local.json` names a key that no key file holds; a paired Mac waits up to
   30 s too, for its local API for the pair (its part's on the Mac that runs
   it, its relay on every other Mac), and sets the tools up for it with this
   Mac's own key (`Start.setUpToolsBesidePair`). It says at once when the pair
   serves only the Darkbloom network (``✗ This pair serves only the Darkbloom
   network, so OpenCode has no local address to use …``) and, once the wait
   ends, when the pair's API stays on the other Mac (`--bind` loopback or one
   address). Where this Mac relays the pair's API and its port can't answer
   now, it says why at once, in `status`'s words
   (`ToolIntegrationStep.noMemberAddress`): Darkbloom doesn't have the pair
   yet, another program holds the port, or the other Mac is away. On a Mac that
   relays, `Requests: the pair, on its API on the other
   Mac; never the paid Darkbloom network`. A start that would serve no local API
   (Darkbloom network: no terminal and no saved choice, or the answer 2) is
   refused before anything starts or is saved (exit 64), naming `--me-first`
   and `--local`.
3. **Each tool:** found on `PATH`, else in `~/.opencode/bin` or `~/.local/bin`
   (`ToolLocator`), never installed; `opencode --version` below 2 is refused,
   and a Hermes older than v0.20.2 (`hermes --version`) is set up with one
   `Warning:` line, as it can't read the key yet (`HermesVersion.keyCommandWarning`).
   The endpoint's `GET /v1/models` (15 s, `ToolIntegrationStep.modelListTimeout`:
   well over the router's own wait for the coordinator's lists, which an
   unreachable coordinator runs out) and the catalog (5 s) give the models;
   `ToolIntegration.configure` writes the block with a backup. A model served
   here (this Mac, or the pair it leads or relays to) gets image input exactly
   when its `this-mac` entry lists `image` among its `input_modalities`,
   catalog or not; a model served elsewhere, or one whose pair slot isn't up
   yet, gets the catalog's, or the list's `image`. Reasoning follows the same
   rule from `supported_features`: a model served here reasons in OpenCode
   exactly when its entry lists `reasoning` (Qwen 3.8 27B does, though its
   catalog row lacks it); Hermes' block has no reasoning setting. Without the
   catalog (offline, or a model it doesn't list), a
   model the tool's file already lists keeps that entry's name, image input
   and reasoning (unless this Mac lists what the model takes and whether it
   reasons, or the list gives it images or reasoning), and limits
   (`IntegrationModel.keeping`), so a re-run changes
   nothing and says the catalog wasn't reachable; a model new to the file gets
   its ID, and text input unless the endpoint lists images, and one line says
   to run the start again online for names and image support.
   Each model's name says where it runs: `(this Mac)`, `(your pair)` when the
   local API is this Mac's part of a running pair (its pid is the part's, or the
   cluster service's for a member's relay; `IntegrationEndpoint.servesThePair`;
   never the cluster service's solo server, which serves this Mac alone while
   the other Mac is away), `(your Macs)` or `(Darkbloom network, billed)`.
   The result block names the file changed, the backup, the default model on a
   line of its own and a one-line undo. OpenCode's default is set only when
   OpenCode has none: neither of its global files (`opencode.json`,
   `opencode.jsonc`;
   [OpenCode's config order](../architecture/tool-integrations.md#opencodes-config-order))
   sets one, and its TUI remembers no `/models` pick (`model.json` in
   `$XDG_STATE_HOME/opencode`, else `~/.local/state/opencode`;
   `OpenCodeConfigPlan.rememberedPick`). Then: ``New OpenCode sessions now use
   Darkbloom's Qwen 3.8 27B. To go back, remove "model" from
   ~/.config/opencode/opencode.jsonc or run the Undo below.``; with a config
   default, ``Your default stays exo/llama-3.3-70b; pick Darkbloom with
   /models.``; with a remembered pick, ``Pick Darkbloom once with /models;
   OpenCode remembers it.`` Hermes' main model
   is always Darkbloom's, and the line names the one before: ``New Hermes chats
   now use Darkbloom's Qwen 3.8 27B (before: gpt-6-astra via opencodex). Switch
   back: hermes model``. Then `Requests:` (where your requests go) and
   `Other tools:` (`OPENAI_BASE_URL` and `OPENAI_API_KEY="$(cat <key file>)"`).
   No line or file holds the key, and no start screen shows it
   (`Start.localServerBanner`). The `--local` banner's `Your requests:` line
   and the tool block come from one Keychain read, of whether an account key
   is saved.
4. **Before it writes, it waits for this Mac's models** (`ModelLoadWait`,
   `provider-swift/Sources/darkbloom/ToolIntegration/ModelLoadWait.swift`):
   while the local API's own process (its daemon state, by the pid in
   `local.json`) still loads a model this Mac lists for its start
   (`startupPreloadPendingModels`), `/v1/models` gives none of that model's own
   limits. On a terminal one live line is drawn in place
   (`⠙ Loading Gemma 4 26B before setting up OpenCode… 42s`); without one, a
   line as it starts (`Waiting up to 10m for Gemma 4 26B to load before setting
   up OpenCode.`) and one as it ends (`Gemma 4 26B loaded after 42s.`). Then
   `/v1/models` is read again and the tools get the limits this Mac gives. A
   provider that names nothing loaded and nothing to load is asked once more a
   second later (it may not have said yet); Only me's server loads before it
   listens, so it isn't waited for. Nothing is written, and the start exits 1,
   when the model is still loading after `ModelLoadWait.defaultTimeout` (10
   minutes; ``✗ Gemma 4 26B is still loading after 10m, so OpenCode wasn't set
   up. Run `darkbloom --opencode` again once `darkbloom status` shows it
   loaded.``), when it didn't load (``… didn't load, so OpenCode wasn't set up:
   `darkbloom status` says why.``), or on Ctrl-C, which the wait alone takes
   (``Stopped waiting for Gemma 4 26B to load, so OpenCode wasn't set up;
   nothing was written. …``). It asks for Ctrl-C at every look before anything
   else, and once more as it ends, so one pressed as the model finishes loading
   writes nothing either (``Stopped before setting up OpenCode; nothing was
   written. Run `darkbloom --opencode` again.``). A model that isn't loading
   (unloaded when idle, or one that loads on a request) isn't waited for: it
   gets the catalog's limits, and one line says to run `darkbloom --opencode`
   again once `darkbloom status` shows it loaded. Which models those are, the
   process says (its `warmModels`), also when a route that dials out lists the
   catalog's limits for them; without its word, `/v1/models` does (a model it
   lists without a context). Single-Mac only for now: a pair's local API (its
   leader's part, a relay or `cluster local`) can't tell, so it isn't waited
   for.

A tool it can't set up prints `✗` and why, writes nothing and ends with
`Darkbloom keeps serving.`; the start then exits 1 (a background start keeps
running; `--local` keeps serving in the terminal). They are not single-Mac
options: on a paired Mac they apply to the pair's local API.

A start without `--opencode` or `--hermes` that serves a local API (Only me, or
Both, me first) reads the tools' configs and changes none: when Darkbloom's
provider in OpenCode's or Hermes' config points at another address than this
start's local API, or reads another key file than `local_token` (one that
doesn't hold the same key), one line says so and names the command
(`ToolAddress`, `provider-swift/Sources/darkbloom/ToolIntegration/ToolAddress.swift`):
``OpenCode points at http://127.0.0.1:8001/v1, not this Mac's local API
(http://127.0.0.1:8002/v1): `darkbloom --opencode` points it there.`` Two
addresses are the same with the same scheme, host and port in any case (the
scheme's own port when none is given) and path (one `/` at its end aside);
`localhost`, `127.0.0.1` and `::1` are one host, and so is this Mac's `.local`
name for an API on every address (`ToolAddress.sameAddress`). Single-Mac only
for now: a paired Mac's `start` starts the pair and says nothing about the
tools. `darkbloom doctor` judges each tool the same way
([the Local API section](#the-local-api-section)).

On a Mac in a two-Mac cluster (one that holds a pairing; a cluster service left
without one is a leftover, which `darkbloom cluster status` names), `start` starts the pair, as `darkbloom cluster` does
(`Start.pairStart`, `ClusterPairCommands`), whatever its state: running, stopped with `darkbloom stop`, or not running
here (its other Mac gone). It first says so in one line, in words for what it does:

- In a terminal it opens exactly the screen `darkbloom cluster` shows on this
  Mac (`ClusterPairCommands.openScreen`), whose title names this Mac's part:
  "Darkbloom cluster · Leading Mac" or "Darkbloom cluster · Joining Mac".
  Nothing starts there before a choice, so its line says what the screen does
  (`ClusterPairSummary.screenLine`): on the leading Mac of a stopped pair
  whose other Mac answers, `This Mac is in a two-Mac cluster with the other Mac
  (…), which is stopped. Press Enter to start it with Qwen 3.8 27B (last used),
  or choose another model.` (`Choose its model to start it.` before a model was
  chosen); otherwise `…: opening the pair's screen.`
  In a color terminal each finished step folds to one line, and the run's whole
  flow goes to `~/.darkbloom/cluster-setup/screens/` ("Full log: …" at the end);
  see [Two Macs as one provider](two-mac-cluster.md).
- Without a terminal (scripts) it says `…: starting the pair.` and starts the
  pair's saved model on both Macs
  (on the Mac that follows, through the leading Mac), waits up to 10 minutes
  until it serves or says why not, and ends with a result block shaped like
  single-Mac start's. While it waits it says so (`Waiting until the pair serves
  (up to 10 min).`), and a status that stays the same is said again once a
  minute (`Still waiting (up to 10 min in all): …`). The exit status is `darkbloom cluster status`'s (`0`
  serving, `3` not serving yet, `4` stopped, `5` the other Mac isn't
  answering); `1` when no model was chosen yet (only ``No model was chosen for the pair yet: choose one with `darkbloom cluster` in a terminal on <the leading Mac>.``,
  never `starting the pair` first: only the leading Mac's screen has the model
  list) or the cluster can't be reached. A pair that runs
  here and already serves, by one look at the status `darkbloom cluster status`
  reads, is kept as it is: `…: the pair already serves.` and the result block,
  exit `0`, with nothing asked of either Mac (`ClusterPairCommands.servingLook`).
  That look is taken only while this Mac's cluster service starts at login: one
  that runs from a terminal session gets the start, which moves it to its login
  agent, so the pair comes back after a restart.

A stopped pair started from a script, as on a DevNet pair (45 s):

```text
This Mac is in a two-Mac cluster with the other Mac (Apple M5 Max, 128 GB): starting the pair.
  Qwen 3.8 27B: registering both Macs with the coordinator for pairing.
  Waiting until the pair serves (up to 10 min).
  Qwen 3.8 27B is not serving yet: checking both Macs with Apple.
  Qwen 3.8 27B is not serving yet: the coordinator paired both Macs.
✓ Serving Qwen 3.8 27B through Darkbloom on both Macs (tensor parallel).
  Model:   Qwen 3.8 27B · tensor parallel · M3 Ultra 50% / M5 Max 50%
  Macs:    this Mac (Mac Studio) leads · the other Mac (Apple M5 Max, 128 GB) follows
  Serves:  through Darkbloom

  darkbloom stop     Stop both Macs
  darkbloom restart  Restart with the current model
  darkbloom status   Check status
```

`--solo` starts single-Mac serving on this Mac instead: it is the one way to
serve this Mac alone on a paired Mac. Single-Mac serving and this Mac's part of
the pair take the same serving lock, so `start --solo` while the pair runs here
is refused (stop the pair first). Single-Mac options such as `--model` and
`autopilot enable`'s need `--solo` too: without it nothing starts, and they are
named (exit 64, below). The desktop app's **Start serving** is the exception
(`Start.appStartOptions`): it runs `start --model <id> [--local-endpoint]
--config <path>` with no terminal, and has no `--solo`, so on a paired Mac it
starts the pair as a plain `start` does, never this Mac alone. The pair serves
its own model and its own way, and after a start that serves (exit 0) or isn't
serving yet (exit 3) the app's lines say what it asked for and the pair didn't
take (`ClusterPairSummary.appStartLines`):

- another model: ``This Mac serves in a pair: the pair serves <the pair's model>; `darkbloom cluster` changes its model.`` (exit 0), or ``This Mac is in a pair: the pair was asked to start with <the pair's model>, and isn't serving (above); `darkbloom cluster` changes its model.`` (exit 3);
- a local API (`--local-endpoint`) on a Mac the pair gives none (through
  Darkbloom only, or the Mac that follows when the pair's API is kept on the
  leading Mac, loopback or one address): ``No local API was added on this Mac: a pair's local API comes from how the pair serves (`darkbloom cluster` on the leading Mac changes it).``
  With **Only me** or **Both** on every address the Mac that follows
  has one, its relay (`ClusterPairSummary.givesThisMacALocalAPI`), so that line
  is never said there. When its relay can't answer, as read once the start is
  over, the line is `status`'s instead (`ClusterPairSummary.memberAPIDown`): ``Local API: http://127.0.0.1:<port>/v1 on this Mac answers 503 for now. Your pair's other Mac (…) isn't reachable; …``
  while the other Mac is away, ``Local API: none on this Mac while Darkbloom doesn't have the pair; …``
  before Darkbloom has the pair, or the line for a port another program holds.

The app's Autopilot enroll and its model refresh (`autopilot`,
`autopilot_models`) are refused on a paired Mac before any download, in one
line the app shows (`DesktopBackend.pairAutopilotRefusal`): the pair as this
Mac's own files tell it, then what works there, for example ``This Mac is in a pair, which is stopped; Autopilot isn't available for pairs yet. Use Start serving.``
It says "This Mac serves in a pair" only when this Mac's view says the pair
serves (`ClusterPairSummary.appPairSentence`). With no model yet, the no-model
line takes the place of "Use Start serving."; with an unreadable pairing
record, ``Run `darkbloom cluster` on this Mac to check it.``
Its snapshot then reports no `autopilot` capability, and the pair's model, state
and whether this Mac leads it (`pair`), so the app offers **Start serving**
instead, or the Terminal step first where Start serving can't start the pair
([desktop control](../reference/desktop-control.md)).

While the pair doesn't run here (`ClusterPairWatch`: stopped, or its other Mac
hasn't answered for 15 minutes, or it never served in its first 15 minutes),
a started pair's `status` says why in one line: "The other Mac (…) hasn't
answered for 15 min; …", or, when it answers but the pair never served, "The
pair hasn't served for 15 min since it started …". While the two Macs are known
to run different Darkbloom versions, `status` and `cluster status` keep naming
the versions and the Mac to update instead of either line, since that never
clears by itself. The same holds for every other reason that only a person
mends (`ClusterPairSummary.isFinalReason`): a Mac that isn't logged in, a Mac's
clock, a model the coordinator doesn't let a Mac serve in a pair, different
builds, a pair not offered to Darkbloom, and single-Mac serving on a Mac. A
reason the pair is waited through (memory that may free, a part that starts
again) still gives way to the 15-minute line.
`start --solo` serves this Mac alone (`Start.PairStart.serveAlone`). How this Mac
would serve alone is checked first: with **Only me** saved (by `darkbloom
start`, or by `darkbloom cluster` for the pair) and no mode flag, a start
without a terminal is refused in one line, as on one Mac (exit 64), before
anything here is stopped or cleared. A pair that is merely stopped gives one
line: ``This Mac is in a two-Mac cluster with the other Mac (…), which is
stopped: serving this Mac alone (`darkbloom start` starts the pair again).``
So does a started pair while this Mac's cluster service is down, as ``… which
isn't running here: serving this Mac alone (…)``: nothing asked the other Mac,
so it never says the other Mac isn't answering.
A started pair's part still running here is stopped first, and the pair's saved
start on this Mac is cleared (`ClusterService.releaseForSingleMac`, up to 5
minutes, after up to 10 for a cluster command that is running). It says
``This Mac is in a two-Mac cluster with the other Mac (…), which isn't running
here: stopping this Mac's leftover part and clearing its saved start
(`darkbloom start` starts the pair again).`` before, and ``This Mac's leftover
part of the pair stopped, and its saved start is cleared: serving this Mac
alone.`` only once that is done (`Start.releaseLeftoverPartToServeAlone`). A
part that doesn't stop in time starts nothing (exit 1) and names `darkbloom
cluster pair --status`, then `darkbloom cluster pair --forget <pin>`, then
`darkbloom start` (no longer paired). While a cluster command is running it
first says ``Waiting for the pair's running command to finish (up to 10
minutes; ^C stops waiting and leaves the pair as it is).``; one still running
after 10 minutes starts nothing (exit 1) and says ``The pair's command was
still running after 10 minutes, so nothing was stopped or started. Try again,
or run `darkbloom cluster` to see what's running.`` `stop`, `restart` and
`update` say the same when they stop a leftover part; `restart` and `update`,
which then serve this Mac alone, say the cleared line only once it is true too.
See [going back to serving on one Mac](two-mac-cluster.md#going-back-to-serving-on-one-mac). The
cluster's own starts (`--cluster-member`, `--distributed`, the cluster
service's solo part) and launchd's `--foreground` child are never redirected,
and a replacement drains only the provider service's process, never the
cluster's part (`ServiceDrain.soloProviderState`).

On a paired Mac, `darkbloom start` says first when it replaces a cluster service
running from a terminal session with the login agent. A service that holds its
lock while no pid file names its process is not replaced: the start fails with
``this Mac's cluster service is running, but no pid file names its process, so
it was not stopped; …`` (`ClusterService.stopDetached`). When macOS's Local Network
setting keeps this Mac's link follower off the cable, it ends its wait at once
with where to turn it on (System Settings → Privacy & Security → Local Network →
"Darkbloom", the row macOS lists for the DevNet app too; with no such row, Allow
on macOS's prompt on that Mac's screen at the next dial; through Screen Sharing
on a Mac with no display), and exits 1.

Options on a paired Mac (`Start.singleMacOptions`, `ClusterPairSummary.singleMacOptionsRefusal`):

| Options | Without `--solo` on a paired Mac |
|---|---|
| `--config` | Applies to the pair (its cluster service settings) |
| `--model`, `--all`, `--idle-timeout`, `--schedule`, `--autopilot`/`--no-autopilot`, `--coordinator-url`, `--timeout`, `--force`, `--local-endpoint`, `--network`, `--me-first`/`--no-me-first`, `--me-first-idle`, `--route`, `--choose`, `--port`, `--bind`, `--no-auth` | Refused by name in every state of the pair, nothing starts, exit 64: ``This Mac is in a two-Mac cluster with the other Mac (…): `--model` is for single-Mac serving, so nothing was started.`` then ``To choose the pair's model, run `darkbloom start` in a terminal; to serve this Mac alone with it, add --solo.`` Without a terminal, `--model` and `--local-endpoint` alone (the app's Start) start the pair instead, as above. With `--solo` they serve this Mac alone while the pair doesn't run here, as above |
| `--local` | Refused the same way, plus ``To serve the pair on the leading Mac's own API only: `darkbloom cluster local`.`` (also said for `--local-endpoint`) |
| `--cluster-member`, `--distributed`, `--foreground` | The cluster's own starts and launchd's child: never redirected to the pair |
| `--always-on`, `--supervise`, `--no-coordinator` | Valid only with `--cluster-member` or `--distributed` (refused at parse otherwise) |

A Mac whose pairing record can't be read is never taken for "not in a cluster"
(as `ClusterService.holdsNoPairing`): `start`, `stop` and `restart` change
nothing without `--solo` (`cluster stop`: without `--service` or
`--local-only`), and say why (`ClusterPairSummary.membership`):

```text
This Mac's pairing record couldn't be read (pairings.json is malformed; nothing is trusted from it), so it may be in a two-Mac cluster.
Single-Mac serving next to a cluster would compete for this Mac's memory. To serve on this Mac alone, run `darkbloom cluster` on this Mac to check the pairing first, or pass --solo.
```

Exit 1 (`ExitCode.failure`) when `--local` and `--local-endpoint` are combined,
a debugger is attached, RAM is below 8 GB, Metal is unavailable, hardware
detection fails, no model is selected, or the local server does not bind within
5 s (`StartCommand+Preflight.swift`, `StartCommand+Modes.swift`).
A start that serves Darkbloom also stops before any prompt or download when
SIP is not at Apple's default configuration or Startup Security Utility reports
Reduced or Permissive Security; it names each protection that is off and the
Recovery fix (`StartCommand+BootSecurity.swift`). An installed service that
starts on such a Mac stays up without connecting to Darkbloom. Only me
(`--local`) only warns.
A selection that would serve GLM-5.3-Flash below the macOS GPU wired-memory
limits prints a `warning:` with the fix and continues
([GLM-5.3-Flash GPU wired-memory limit](#glm-53-flash-gpu-wired-memory-limit)).

The picker opens with the last selection (`[backend] enabled_models`) still
downloaded selected, when it fits; else the largest downloaded model with room to
spare (half its load budget or less); else the smallest downloaded one that fits;
never a model only the catalog has, which selecting would download
(`Start.pickerPreselection`, `provider-swift/Sources/darkbloom/Start/StartCommand+Picker.swift`).

The ordinary catalog picker uses the selected models' shared activation reserve
when checking each model's load estimate. Adding an unmeasured model can raise
that reserve: the TUI refuses a toggle that would invalidate an existing choice,
and numbered input validates the complete requested set. `all` first excludes
models that cannot fit alone, then filters the remaining rows under their shared
reserve. Total selected weights may exceed the budget because models can take
turns. Each row must also meet the catalog's `min_ram_gb`: an already-downloaded
model above this Mac's memory stays visible but reads `⚠ needs at least N GB
RAM` and cannot be selected or preselected (`Start.entryMeetsMinRam`); numbered
input rejects it naming the catalog minimum. These are nominal estimates; [live admission](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/scheduling.md#shared-host-memory-admission)
still applies the configured reserve and current available memory. A resolved
Autopilot opt-in retains the conservative flat picker reserve used by its separate
inventory check (`Start.PickerReserveMode`, `Start.resolveFallbackSelection` in
`provider-swift/Sources/darkbloom/Start/StartCommand+Picker.swift`).

Autopilot inventory verification names each cached model before checking its bytes.
If another process holds that model’s update/verification lock, the check reports
the busy model immediately (`SelectedModelBusy`). An ordinary start with saved consent
keeps such a model: when at least one other enrolled model verified, it prints
`Keeping <model> in the recorded Autopilot inventory`, saves the recorded inventory
unchanged and starts; the serving process hashes that build again when it starts,
before it joins the Autopilot set it reports. When none verified, it fails before
changing enrollment or draining the running provider; retry after the update finishes.
`status` and `autopilot status` read the same daemon snapshot, including nested
Autopilot residents and load history. Enrollment does not make a live daemon disappear
from status. `autopilot status` prints `Adopted (serving outside the selection)` for
models an operation adopted and `Held: <model> until <UTC> (<time> left)` for each
placement hold (`provider-swift/Sources/darkbloom/Autopilot/AutopilotStatusCommand.swift`).

When a start with saved Autopilot consent cannot validate every enrolled model,
it refuses and names each enrolled model that did not verify with one reason:
`not downloaded on this Mac`, `not offered by the network catalog now` (absent,
inactive, or its build manifest answers 404 / 410), `not runnable on this Mac`,
`an older build; download the current one`, `the downloaded build failed
verification`, `could not be checked now; retry` (network, catalog or manifest
service), or `being downloaded or updated by another process`. The recorded
Autopilot inventory is left unchanged and no model is deselected; `darkbloom
autopilot models` stays the explicit refresh. An unreadable catalog refuses as
temporary ("could not be read now"), naming the failure's class only (for
example `HTTP 503` or `coordinator unreachable`); on a first `--autopilot`
start, with no recorded inventory yet, it says nothing was enrolled or changed
instead. The message never includes an error's own
text, a path or a URL; an enrolled entry that is not a printable model ID is
counted, not shown, and at most twelve models are named
(`AutopilotInventoryRefusal` in
`provider-swift/Sources/darkbloom/Start/StartCommand+Autopilot.swift`).

A replacement start, with or without Autopilot, completes the picker/preflight and saves the selected IDs
under `backend.enabled_models` while holding the lifecycle lease, before it
disables recovery or drains/stops the current provider. Failure of this initial
selection write leaves the current service unchanged. Autopilot additionally
verifies cached inventory before persistence or drain; selected startup models
must be in that verified inventory. Enrollment itself preserves other preferences. After drain acknowledgement,
Autopilot consent is saved before stopping the daemon and installing the chosen
configuration. If this later write fails, a gracefully drained daemon is left
running and drained, with recovery disabled; correct the configuration and retry
`start`. No replacement is installed (`Start.completeDaemonReplacement`). Foreground/local starts also require a drained handoff;
the process-lifetime kernel lock never silently sends SIGKILL after a short grace period.
On ordinary non-enrolled launchd-managed foreground starts (including restart and watchdog recovery),
an explicitly pinned `enabled_models` takes precedence over old `--model` plist
arguments. A directly invoked foreground `--model` still overrides config
(`LaunchAgent.usesPinnedModelSelection`, `Start.launchDaemon`). Whether launchd
runs the process is asked once per process (`LaunchAgent.isCurrentProcessJobOnce`),
so this selection and the shipping-profile decision made at process start agree.

The config sidecar lock spans persistence and synchronous drain setup. If
disabling recovery or publishing the request fails, the exact previous TOML
bytes (or original file absence) are restored, including whether the model key
was pinned. Restoration failures are reported. Once publication succeeds, a
later drain timeout retains the replacement intent; no config lock is held while
waiting (`ProviderModelSelection.withReplacement`,
`provider-swift/Sources/ProviderCore/Service/ProviderModelSelection.swift`).
Missing custom files are seeded from this invocation's resolved configuration,
not from the separate canonical config file.

After a successful provider `bootout`, the lifecycle waits for `launchctl print`
to confirm that the exact service label is absent before replacing its plist or
bootstrapping it. It polls at 100 ms intervals with a 10-second monotonic budget
and at most 101 probes. Unknown or permission errors fail the operation; an
unconfirmed removal leaves replacement unstarted. This also applies to stop,
uninstall and restart after drain. The budget includes returning probe calls;
the shared launchctl subprocess has no command timeout, so a hung subprocess
can exceed that wall time. Bootstrap error 37 (operation in progress) is a
failure, not confirmation that the replacement started.
Source: `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift`
(`unloadService`, `waitForServiceRemoval`, `loadService`).

When that relaunch fails after the old instance is gone, for example when
`loadService` throws, `restart` and a `darkbloom update` restart re-arm crash
recovery before reporting the error, so the watchdog can recover the provider
(`provider-swift/Sources/darkbloom/ServiceDrain+Recovery.swift`
(`ServiceDrain.relaunchDrainedProvider`)). A drain timeout is the exception and
still leaves recovery disabled pending a retry or `--force`.

`start --schedule` requires interactive stdin and stdout. Its confirmed draft
stays in memory until model selection succeeds; cancellation or an empty/failed
selection does not save the schedule or replace the running service
(`Start.run`, `Start.launchDaemon` in
`provider-swift/Sources/darkbloom/Start/StartCommand+Daemon.swift`). Ordinary `start`
does not add a schedule prompt; it uses saved settings. Saved availability also
controls Both, me first (`--me-first`, `--local-endpoint`), but Only me (`--local`) ignores it.

### `darkbloom schedule`

| Flag | Type | Default | Effect | Source |
|---|---|---|---|---|
| No flags | interactive editor | saved settings | Edit weekly availability and startup loading; requires interactive stdin/stdout | `provider-swift/Sources/darkbloom/Scheduling/ScheduleCommand.swift` (`AvailabilitySchedule.run`, `requireInteractiveTerminal`) |
| `--show` | flag | `false` | Read saved settings and local time zone, not live daemon state; no edits | Same file (`AvailabilitySchedule.run`) |
| `--disable` | flag | `false` | Disable scheduling while retaining windows and preload policy; mutually exclusive with `--show` | Same file (`AvailabilitySchedule.disabled`, `validate`) |
| `-c`, `--config <path>` | `String?` | default provider TOML path | Read/write this configuration; use the same path when starting it | Same file (`AvailabilitySchedule.configOptions`, `run`) |

The wizard offers these modes in `provider-swift/Sources/darkbloom/Scheduling/ScheduleWizard.swift`
(`ScheduleWizard.run`):

| Mode | Saved availability |
|---|---|
| Use saved windows | Re-enable existing windows; requires a saved window |
| Always available / disable scheduling | Serve whenever the provider runs; retain existing windows |
| Overnight | Mon-Fri starts, `22:00` to `08:00` the following day |
| Weekends | Full Saturday and Sunday, `00:00` to `00:00` the following day |
| Custom weekly windows | Start from saved windows and add, edit or remove windows |

Enabled modes open the add/edit/remove editor before confirmation. Days accept
comma-separated names, `weekdays`, `weekends`, `daily`, or ranges such as
`fri-mon`; days identify the window's start day. Enter keeps the displayed
default; `q`, `cancel`, EOF or declining confirmation discards the draft
(`ScheduleWizard.editWindows`, `editWindow`, `parseDays`, `ask`).

The loading choice edits only [`backend.startup_preload`](../reference/configuration.md#startup-model-preload):
preload at startup/window opening, or skip preload and load on demand. Coordinator
load commands can still load models in on-demand mode. The editor preserves
`backend.preload_models`, `backend.enabled_models` and `backend.idle_timeout_mins`
(`ScheduleSettings.apply`, `save` in
`provider-swift/Sources/darkbloom/Scheduling/ScheduleSettings.swift`). It reloads
under the config lock and refuses to overwrite concurrent schedule/preload edits.

`schedule` never starts or stops the provider. Saved edits apply on the next
start/restart, not live; use `darkbloom restart` for a running provider. The Mac
must stay awake. See [availability configuration](../reference/configuration.md#provider-availability)
and [calendar/window semantics](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/scheduling.md#provider-availability-windows).

### `darkbloom switch`

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--model <id>` | `[String]`, repeatable | `[]` | Replace the complete hosted selection with these local IDs; any invalid ID rejects the whole selection |
| `--all` | flag | `false` | Select all eligible local models; mutually exclusive with `--model` |
| `--timeout <seconds>` | integer, 0–3600 | `600` | Graceful drain deadline; `0` refuses unfinished work immediately but still acknowledges an already-settled drain |

With neither selection flag, this command reuses the `start` catalog picker and
downloader. It checks fresh daemon identity and switch capability before opening
the picker, and uses the running daemon's runtime capabilities rather than
initializing a second inference runtime. There is no `--force` or `--config`:
the daemon's own resolved config path, including a custom path, is authoritative,
and the command scans local models in that config's `model_cache_directory`.

The provider validates local artifacts before fencing new coordinator and
local API admissions, finishes accepted requests and terminal usage, and
asks the coordinator to validate the complete selection before unloading anything.
It then replaces its full model inventory on the existing coordinator session.
It does not restart the process, reconnect, re-attest, install a service, or
change watchdog/login recovery settings. Coordinator URL, authentication and
local API settings remain unchanged. Selected resident models can stay
loaded; new models load on demand under the existing memory safeguards.
The coordinator must support `models_replace`; deploy the coordinator upgrade
before enabling this command on providers. Unsupported or missing receipts fail
closed rather than forcing a reconnect.

With `--timeout 0`, an already-idle provider still waits up to 30 seconds for the
coordinator's terminal barrier; zero never skips usage settlement. Nonzero
deadlines retain their full drain-and-barrier budget. Artifact validation occurs
before this deadline and can be preempted by stop/restart or OS shutdown; a late
hash result cannot change provider state. Each switch request is atomically
consumed, so a later scheduled window in the same process cannot replay it.
Sources: `provider-swift/Sources/ProviderCore/ProviderLoop+ModelSwitch.swift`
(`drainForModelSwitch`, `cancelModelSwitchAndWait`),
`provider-swift/Sources/ProviderCore/Service/LifecycleMailbox.swift` (`claimSwitchRequest`).

Validation registers each snapshot's full weight digest as its live hash. A
later load still reads the weights in full before loading them, and loads only
bytes that match that read; file metadata never stands in for it
([loaded weight digests](../architecture/security/attestation.md#loaded-weight-digests)).
Rollback restores the previous hash
(`ProviderModelSwitchValidation`,
`provider-swift/Sources/ProviderCore/Service/ProviderModelSwitchValidation.swift`).

Eligible local off-catalog models can remain in the selection for owner-only
inference, just as at registration. They do not become publicly routable; tracked
models still need their pinned catalog hashes and required runtime capabilities
([coordinator/registry/provider_models_replace.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/provider_models_replace.go), `ReplaceProviderModels`).

Success requires a matching completion receipt from the running provider, not
just mailbox publication. The provider requires a matching
`models_replace_resumed` receipt from the coordinator before writing that
completion receipt. A successful selection is persisted for later restart,
watchdog recovery and scheduled serving windows. Stale/missing/older daemons and
Only me (`--local`) servers fail without launching anything. A provider that
applied the Qwen4-35B-A3B shipping profile at start refuses a selection with any
other model before validation, the old selection serving on; `darkbloom start`
naming the models decides the profile again
([configuration reference](../reference/configuration.md#qwen4-35b-a3b-shipping-profile)).
A drain timeout returns failure and
leaves admission closed while accepted work continues; retry `switch` after
the outstanding work finishes. Rejected selections are not partially applied.
Live rollback restores an originally absent model key/file when no other edit
intervened. Concurrent unrelated config changes are retained; a newer model
selection is never silently overwritten. An unavailable completion receipt is
reported as unconfirmed, never success, and coordinator routing stays fenced
when the committing `models_replace_ack` cannot be written. If the final
`models_replace_resumed` receipt is lost, routing may already have resumed;
`switch` reports the outcome as unconfirmed.
`status` displays the latest switch outcome, request ID, unfinished-request count,
message and selection; stale daemon snapshots are explicitly marked
(`Status.printDaemonStatus` in `provider-swift/Sources/darkbloom/StatusCommand.swift`).
Sources: `provider-swift/Sources/darkbloom/SwitchCommand.swift` (`Switch`),
`provider-swift/Sources/ProviderCore/Service/ProviderModelSelection.swift`
(`ProviderModelSelection.stageReplacement`, `ProviderModelSelection.restore`).
After provider readiness, the coordinator refreshes desired alias builds
for the current inventory; the provider preserves snapshots received during the
commit wait. It restores prefetching before sending readiness, so the refreshed
snapshot can converge even if it arrives before the routing receipt.
The provider publishes refreshed capacity immediately after reopening local
admission; the ready frame names that heartbeat's `capacity_seq`. The coordinator
waits for the matching sequence and ready frame before routing queued work.

Scheduled serving keeps the initial foreground selection, including manual
`--model` overrides, until a live switch or a change to `backend.enabled_models`
on disk. Each later window reads that selection from the same resolved config path.
It also reads the full current `backend.model_autopilot` settings and consent.
Disabling Autopilot between windows restores ordinary saved `enabled_models`
selection even when that list has not changed; an enrolled window uses its
current recorded inventory instead of stale startup consent.
An empty saved list selects all eligible local models found for that window;
explicit IDs select only those models. The provider validates and hashes the
result before reopening; an invalid selection fails instead of reverting to
startup models. The scheduled loop keeps the original window end while hashing
and skips startup if that window has closed. A late start serves only for the
remaining window time. Other provider settings outside model selection and
Autopilot settings, runtime
identity/capabilities and local API options remain frozen for the process
(`ScheduledWindowSelection` in `provider-swift/Sources/darkbloom/ScheduledWindowSelection.swift`;
`Start.runScheduled` in `provider-swift/Sources/darkbloom/Start/StartCommand+Modes.swift`).
When a window closes, the provider loop is cancelled and its end awaited before
the next window begins. An error other than `CancellationError` that it ends
with then ends the schedule, as one during the window does: a stop that left
native model owners pending needs a process restart, so no later window starts
another loop in that process
(`ScheduledWindowServing` in
`provider-swift/Sources/darkbloom/Scheduling/ScheduledWindowServing.swift`).


### Graceful stop and restart

Foreground start checks the PID and kernel start timestamp against the saved
provider identity. After a reboot, a reused PID with a different timestamp
is not signalled. Startup still has to acquire the provider instance lock.
An unreadable live identity is refused; do not delete the lock file.

While draining, the provider refuses new requests and cannot earn from new
work. Accepted requests can still finish. A timeout with none left can also
mean the coordinator, App Attest worker or native engine has not finished
shutdown. Wait for the old process to exit before starting a replacement.

```bash
darkbloom stop --timeout 600
darkbloom restart --timeout 600 --startup-timeout 180
darkbloom stop --force             # explicit interruption, including stalled work
```

Use the [stop flags](#darkbloom-stop) and [restart flags](#darkbloom-restart) below
for deadline recovery. Commands do not initiate graceful shutdown by killing the
serve task. `SIGTERM`, `SIGINT` and AppKit termination enter the same drain;
Only me (`--local`) also waits for active HTTP response bodies. A second `SIGINT`
(Ctrl-C) after any stop signal ends the process at once with status 130, without
finishing the drain, and says so on stderr; a second `SIGTERM` or `SIGHUP` only
joins the drain, because the cluster supervisor and launchd may send `SIGTERM`
more than once (`ProviderStopSignalState` in
`provider-swift/Sources/ProviderCore/Service/ProviderSignalHandler.swift`). `SIGHUP`
enters it too for a provider started by hand (`start --local --here`, or, in a
debug build, `start --foreground` typed into a terminal), so closing its terminal window
drains it instead of ending the process at once. `SIGHUP` is not a stop signal
in two cases: the provider's launchd job does not take it, so it has whatever
action launchd started the job with, and a start that arrived with `SIGHUP`
ignored, for example under `nohup`, keeps ignoring it. A provider that
re-executes itself in place for a self-update (one that is not the provider
LaunchAgent's own job; launchd relaunches that job) carries the same choice
into the new process (`ProviderStopSignals` in
`provider-swift/Sources/ProviderCore/Service/ProviderStopSignals.swift`). The signal
deadline is configurable with
[`DARKBLOOM_DRAIN_TIMEOUT_SECONDS`](../reference/configuration.md#provider-drain-deadline).
Once local HTTP admission closes, new POST requests receive HTTP 503 with the
OpenAI JSON error message `Provider capacity is temporarily unavailable.` and
the usual CORS header (a pair's API: its typed 503, `pair_api_unavailable`, and
the 401 without its key). Health reads and OPTIONS preflights remain available;
already admitted response bodies retain their drain ownership.
Signal-only shutdown disarms current watchdog recovery but preserves configured
login startup; use `darkbloom stop` for a persistent stop.
During distributed startup, `SIGTERM` and `SIGINT` are latched before the serving
task is attached. Closing the startup signal owner restores each signal’s prior
handler, flags and blocked-signal mask, including when one signal was already
ignored. Repeated close calls leave later signal changes alone.
Source: `provider-swift/Sources/darkbloom/DistributedStartSignals.swift`.
With no accepted work left, a graceful drain retries native MiMo owner
retirement until the owners retire or its deadline passes: after served
requests, the first attempt only starts joining their finished consumers
(`provider-swift/Sources/ProviderCore/ProviderLoop+Lifecycle.swift`,
`performLifecycleDrain`). A drain completes without the coordinator
acknowledgement only when no work is left and the provider has no registered
coordinator session, for example while it is reconnecting; the command then
reports the acknowledgement as `not needed (no coordinator connection)`. A
registered session must acknowledge before the deadline.
Newly installed or CLI-restarted jobs have launchd `ExitTimeOut = 3660`; an
existing job must be restarted to load that allowance. OS logout/shutdown may
impose its own limit. Crashes, power loss, SIGKILL and explicit force can interrupt
responses. The [protocol barrier](../reference/protocol-messages.md#provider-lifecycle-drain)
requires the updated coordinator before normal provider shutdown can be confirmed.

### `darkbloom status`

Only `--config`. Read-only. Prints the daemon snapshot (refresh cadence under
[Runtime constants](#runtime-constants)) and the last trust message the
coordinator sent; what the levels mean is in
[`architecture/security/attestation.md#trust-levels`](../architecture/security/attestation.md#trust-levels),
and how to read the line in [attestation → Verify](./attestation.md#verify).

On a Mac in a two-Mac cluster it starts with the pair, in `darkbloom cluster
status`'s words (who leads, the model with its mode and split, how it serves,
the outcome, the local API), then the rest of the card `darkbloom cluster`'s
ending points to (`ClusterPairSummary.statusCardLines`): `Logs:` with the
cluster service's log, whether this Mac's cluster service starts at login, and
`darkbloom stop` / `restart` / `cluster` ([the ending](./two-mac-cluster.md#the-ending)).

Beside the add-on hold line, a running provider's `Serving:` line says how
this Mac serves, read from its state and `local.json` (`Status.servingLines`,
`provider-swift/Sources/darkbloom/StatusCommand+LocalFirst.swift`):

| State | Line |
|---|---|
| Darkbloom network | `Serving: Darkbloom network only — this Mac has no local API` |
| Both, its local API couldn't listen (`DaemonState.localAPIFailure`) | ``Serving: Darkbloom and you, me first — the local API isn't up: port 8001 is in use (`darkbloom start --port 8002`)``; with no port free, ``(free it, or name another with `darkbloom start --port <n>`)``; for another failure, ``it couldn't listen on 100.64.0.9:8001 (Can't assign requested address); `darkbloom restart` tries again``. On a Mac in a two-Mac cluster: ``(`darkbloom start --solo --port 8002`)`` and `` `darkbloom restart --solo` tries again`` for single-Mac serving; for the pair's API, written by the cluster's part, ``(free it, or set `[local] port = 8002` in provider.toml, then `darkbloom restart`)``, or ``(free it, or set another `[local] port` in provider.toml, then `darkbloom restart`)`` with no port free (`LocalFirstWords.whyNotUp`) |
| Both, me first, open | `Serving: Darkbloom and you, me first — open to Darkbloom (none of your requests in the last 2 minutes)` |
| Both, me first, paused | `Serving: you first — Darkbloom paused for 10 minutes (your last request 1 minute ago; back in about 1 minute if you stay idle)`; while your requests run, `(your request is running; back 2 minutes after it ends)`; then, only while some finish, `         2 Darkbloom requests are finishing`. Times are said from now (`MeFirstWords`): `under a minute`, `1 hour 5 minutes`, `back in under a minute`, `back any moment now`; never a clock time, which another Mac or an SSH session would read in a zone it doesn't see |
| Both, me first off | `Serving: Darkbloom and you, shared — Darkbloom keeps serving while you use this Mac (me first is off)` |
| Only me (`--local`) | `Serving: only you, on this Mac — Darkbloom never contacts this Mac` |
| Only me while it loads its models, before its local API listens | `Serving: only you, on this Mac — starting: its local API opens once its models are loaded` |

With a local API it adds where your requests go and whether an account key is
saved, never the key: `Your requests: this Mac first, then your other Macs
(free) · account key saved`, or ``Your requests: this Mac only · no account key
(`darkbloom route key` saves one)``. A key `route key` saved for another
coordinator counts as none, since the local API never sends it to this one:
``Your requests: this Mac only · the saved account key is for another
coordinator, so it isn't sent to this one (`darkbloom route key` saves one for
it)``; `local` and `start`'s summary say the same (`AccountKeyState`). Only then
is the Keychain asked. A local
API without a key (`--no-auth`) passes nothing on: `Your requests: this Mac
only · no local key (--no-auth), so nothing is passed on`, without asking the
Keychain.

### `darkbloom doctor`

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--strict` | flag | `false` | Exit 1 on any WARN as well as FAIL |
| `--coordinator <url>` | `String?` | config URL | Coordinator for the network checks |
| `--support` | flag | `false` | Append coordinator URL, token presence, PID-file path |
| `--clear-backend-guard` | flag | `false` | Delete `~/.darkbloom/kv-backend-guard.json`, reset the crash-loop counter in `watchdog-state.json`, exit |
| `--hardware` | flag | `false` | Print the desktop hardware-load document (topology, one sample, counter capabilities) as JSON, exit |

Clearing restores model-aware `auto` on the next model load, not guaranteed
paged service. It preserves explicit settings, the kill switch and capability
vetoes (`provider-swift/Sources/darkbloom/DoctorCommand.swift`,
`runClearBackendGuard`). See
[guard recovery](./troubleshooting.md#kv-backend-crash-loop-guard).

Exit 1 when any detailed check or diagnosis line is FAIL (or WARN with
`--strict`). On macOS 27 or later the diagnosis includes an `APP ATTEST`
section. It shows the daemon's local key state and launch session, and the
diagnostics from the provider's last `ready`: how the process started, how the
previous one exited, SIP and authenticated root, signing preflight, key history,
the last native Apple error chain and APNs push history. The section also
reads local `devicecheckd` log evidence; macOS lets only administrator accounts read the system log.
The check names are listed in [troubleshooting](./troubleshooting.md#doctor-checks).
[`app-attest-shadow.md`](../reference/app-attest-shadow.md) defines the fields.
`sip` fails unless SIP is at Apple's default configuration and names each
protection a custom configuration turns off, with the exact value (for example
`not at the default configuration (0x24); off: Debugging Restrictions, DTrace
Restrictions`); `secure boot` fails for `Reduced Security` or `Permissive Security`;
when the report can't be read it names why (no answer in time, an
error exit, no `ibridge_secure_boot` value, …) and fails in a release build,
warning in a debug build; `authenticated root` fails when the kernel's SIP value
or `csrutil authenticated-root status` says it is disabled; when neither can be
read it fails in a release build and warns in a debug build;
`process sandbox` fails when the doctor process itself runs inside a macOS
sandbox Darkbloom didn't set up. An unread sandbox check fails in a release
build and warns in a debug build. On a
Mac set to Only me they are warnings (unless `--coordinator` is given). Each
serving process checks its own boot settings:
its refusal keeps that process from serving Darkbloom, and a sandboxed `doctor`
run says nothing about a clean service. A running service that holds Darkbloom
serving off reports the reasons from its own checks
(`DaemonState.bootSecurityHold`): `doctor` shows them as `service boot security`
with the remedy, and `status` names them. A release service that couldn't read
Secure Boot, authenticated root or sandbox status holds for `Secure Boot (unread)`,
`Authenticated root (unread)` or `Process sandbox (unread)`. Run `darkbloom doctor` until it
reads the setting, then `darkbloom restart`.

Every Darkbloom executable (`darkbloom`, `darkbloom-enclave`, the fan helper,
the cluster worker and planner) applies start-up hardening first, before any
key, request or model exists in the process. The release build links each with
a fixed 8 MiB main-thread stack, independent of the limit it is started with
(`-Xlinker -stack_size`, checked by `scripts/check-fixed-stack.sh`). The
`startup hardening` check
reports it for the `doctor` process itself. When that check fails, `doctor`
uses metadata-only diagnostics and skips the account token, local API key and
cluster link secret. The `provider log` check warns when
`~/.darkbloom/provider.log` is readable by other users; the service makes it
owner-only at its next start (`providerLogCheck`). If it cannot be applied, `darkbloom`
runs only `doctor`, `verify`, `status`, `logs`, help and `--version`, and every
other command (serving included) exits 1 saying so; the enclave helper and the
cluster worker exit 1 too
(`provider-swift/Sources/darkbloom/StartupHardeningGate.swift`,
`libs/darkbloom-process-hardening/`). The line also names the Mach IPC policy
the kernel reported: platform restrictions on (with its level and raw policy),
relaxed, off (the copy is not signed with them, or the macOS does not apply
them), or not reported (before macOS 26.4).

Right after it, `darkbloom` and the cluster worker (the two executables that
decode and render request images) hold Core Image's and ImageIO's diagnostics
off: each setting that writes, prints, captures or changes what they decode or
render (`CI_PRINT_TREE`, `IIO_SAVEINPUTDATA` and others) is set to `0` in
their own environment, which takes precedence over a stored preference, and
every other `CI_*` and `IIO_*` variable is removed
(`libs/darkbloom-process-hardening/Sources/DarkbloomProcessHardening/CoreImageDiagnostics.swift`).
If that does not read back, or a setting that cannot be held at `0` (such as
`CI_LOG_FILE` or `CI_FILTERS_DIR`) is stored in the `com.apple.coreimage` or
`com.apple.ImageIO` preferences, `darkbloom` runs only the same diagnostics and
the cluster worker exits 1. Both check again before each request image and
refuse it if one has been stored since. The `Core Image diagnostics` check
reports it for the `doctor` process, names any stored setting, and notes a
stored `CI_PRINT_TREE` that turns the diagnostic on for other apps.

`<executable> --report-startup-hardening` (that argument alone) makes any of
them print its startup record as one JSON line with sorted keys and exit 0
before it does anything else: `applied`, `clean`, the exception masks found at
launch (`inherited_task`, `inherited_thread`) and the identity-exposing ones
among them (`inherited_exposing_task`, `inherited_exposing_thread`; absent when
the handlers were not read), the masks left (`remaining_task`,
`remaining_thread`), the Mach IPC policy (`ipc_policy`, `ipc_policy_relaxed`,
`ipc_policy_version`, `platform_restrictions`) and `process_integrity_problems`,
the `ProcessIntegrity` problems by raw value (`traced`, `translated`,
`not_hardened`, `debuggable`, `no_aslr`, `externally_modified`; `[]` when there
are none). A local ad hoc build always lists `not_hardened`.

A release build serves the network only when its serving process is hardened
(`ServingHardening`, `provider-swift/Sources/ProviderCore/Security/ServingHardening.swift`):
platform restrictions on, no exception handler from its launcher that is not
identity-protected, not traced or translated, a valid hardened-runtime
signature without `get-task-allow`, a slid main image, and no modification
by another process since it started. `doctor`, `verify` and `status` name each
condition that does not hold as `Apple platform restrictions` or
`process integrity`, with a fix; a local or test build reports them as
warnings. A `start` that installs the service refuses for platform
restrictions, which come from the executable and macOS, but only warns about
its own process integrity: the service is a different process and checks its
own before it serves (`BootSecuritySnapshot.serviceInstallRefusals`). An
inherited handler counts when it would be sent the task port, or when its reply
would set the registers of a thread (every exception type but a corpse
notification); launchd's own identity-protected corpse-notification handler
does not. While serving, a release build checks the last two again before it
opens each request and, if either changed, stops (`ServingTripwire`); a fresh
process is checked again before it serves. A release-signed cluster worker
applies the same handler and integrity facts before it holds a rank's keys, and
the same two checks before each request or batch (`WorkerServingGate`). The
enclave helper does not: each key it uses is a fresh Secure Enclave key whose
private half never leaves the Secure Enclave, it receives no prompt, answer or
serving key, and it runs on every Mac during `install.sh`; its startup record
still reports the facts.

`mach ipc guard crashes` counts the last 7 days' crash reports of this
install's executables that ended with `EXC_GUARD`, the kernel's response to a
misuse of Mach ports or messages (fatal under Apple's platform restrictions,
whether in our code, MLX, Metal or another dependency). It names each
executable and its count, warns, and gives the remedy; `status` prints the same
counts only when there are any. Release network serving exits directly on
the fatal signals handled by `PanicHook`. `/Library/Logs/DiagnosticReports` can
be read only by root, `_analyticsusers` and
administrators. When it can't be read, or a report named for an install
executable can't be opened, `doctor` (INFO) and `status` say the crashes can't
be counted on this account rather than showing none, and point to `doctor` from
an administrator account. It opens only files named as those executables'
reports, reads at most 64 KiB of each and decodes only the header line and the
type and codes of the body's top-level `exception`, never threads, registers,
memory or the exception message; no count leaves the Mac
(`provider-swift/Sources/ProviderCore/Diagnostics/GuardCrashReports.swift`,
`provider-swift/Sources/darkbloom/Diagnostics/GuardCrashDiagnostics.swift`).
`verify` leaves it out, so an old crash can't fail it.

### `darkbloom verify`

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--coordinator <url>` | `String?` | config URL | Coordinator for the network checks |

Same checks as `doctor`; any WARN or FAIL exits 1.

### `darkbloom models`

| Subcommand | Flag / positional | Type | Default | Effect |
|---|---|---|---|---|
| `list` | `--json` | flag | `false` | Raw output |
| `list` | `--all` | flag | `false` | Include models filtered out by `backend.enabled_models` |
| `list` | `--hash <model-id>` | `String?` | `nil` | Compute the aggregate SHA-256 of one model |
| `catalog` | `--coordinator <url>` | `String?` | config URL | Catalog source |
| `catalog` | `--json` | flag | `false` | Raw output |
| `catalog` | `--type <t>` | `String?` | `nil` | Filter by `model_type` (e.g. `text`) |
| `download` | `<modelID>` | `String` | — | Catalog id (or S3 name) |
| `download` | `--coordinator <url>` | `String?` | config URL | Resolve the catalog entry |
| `download` | `--r2-cdn <url>` | `String?` | `DARKBLOOM_R2_CDN_URL` in a debug build, else the build default `https://models.darkbloom.ai` (`provider-swift/Sources/ProviderCore/Models/ModelDownloader.swift`, `resolveCDNURL`) | Mirror base URL |
| `remove` | `<modelID>` | `String` | — | Model to delete from the effective model cache |
| `remove` | `--force` | flag | `false` | Skip confirmation |
| `location` | `[PATH]` | `String?` | status/menu | Select an existing readable, writable cache directory; interactive changes require `yes` |
| `location` | `--check` | flag | `false` | Inspect PATH, or the effective cache, without changing config or weights |
| `location` | `--from-env` | flag | `false` | Explicitly import the current Hugging Face environment cache once and save its absolute path |
| `location` | `--reset` | flag | `false` | Clear the saved location and restore the legacy home cache, regardless of ambient variables |

All model subcommands accept `--config <path>`. Location behavior is implemented
by `Models.Location` in `provider-swift/Sources/darkbloom/ModelsLocationCommand.swift`;
cache precedence is specified in [model cache configuration](../reference/configuration.md#model-cache-location).

### `darkbloom local`

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--model <id>` | `[String]`, repeatable | `[]` | The models Only me serves when `local` starts it; without one, `start --local`'s (in a terminal the picker, without one the last selection), and a switch keeps the models Darkbloom's job served (`Local.switchModels`) |
| `--json` | flag | `false` | Print the raw `~/.darkbloom/local.json` record; only reads: starts and switches nothing |

`local` serves only you, and never stops Darkbloom by surprise (`Local.plan`,
`Local.servingNow`, `provider-swift/Sources/darkbloom/LocalCommand.swift`). How
this Mac serves now is read from the running provider (`DaemonState`), else the
loaded LaunchAgent's job (launchd starts it again after a crash), else a live
`local.json` (`start --local --here` in another terminal). With none of them the
Mac is stopped, and it is Darkbloom's when what `start` serves again is the
network or Both: the saved `[local] mode`, else the installed job (`stop`
unloads it and keeps its plist):

| This Mac | `darkbloom local` |
|---|---|
| Serves nothing (no Darkbloom choice saved or installed; a stopped Only me included) | Starts Only me in the background as `darkbloom start --local` does (terms notice, picker, drain, summary; saves `[local] mode = "local"`), waits for its API as `start --local --opencode` does (30 s plus `[backend] startup_preload_timeout_secs`), then prints the address and key |
| Serves Darkbloom (network or Both) | Prints the address and key, or, with no local API, ``This Mac serves the Darkbloom network, with no local API.`` and `` `darkbloom start --local-endpoint --no-me-first` adds one beside Darkbloom.``; then, only in a terminal (stdin and stdout), asks `Switch this Mac to local only (stops serving Darkbloom)? [y/N]`. Only `y` or `yes` switches (Only me, as above, with the job's models; Darkbloom's accepted requests drain first); Enter, any other answer or the end of input keeps Darkbloom serving. Without a terminal it never asks or switches (exit 1 with no local API) |
| Is stopped, saved as Darkbloom (network or Both) | ``Darkbloom is stopped on this Mac; `darkbloom start` serves it again.`` on standard error. Without a terminal that is all (exit 1): the saved choice and the job stay as they are. In a terminal it then asks `Switch this Mac to local only instead (Darkbloom stays stopped)? [y/N]`; only `y` or `yes` starts Only me as above, with the job's models |
| Serves Only me | Prints the address and key |
| Is in a two-Mac cluster | Prints what it always did, then ``This Mac is in a two-Mac cluster: `darkbloom cluster local` serves the pair on its local API only.`` (not when the pair already serves locally only); never starts, switches or stops anything |

Exit 1 (and `{}` in JSON mode) when no live local server is recorded
(`LocalEndpoint.readLiveInfo`, `provider-swift/Sources/ProviderCore/Server/LocalEndpoint.swift`);
it then names both ways to start one, `darkbloom local` (only you, on this Mac)
and `start --local-endpoint --no-me-first` (Darkbloom and you). When the running
provider's local API couldn't listen (`DaemonState.localAPIFailure`), it says
why instead: ``The local API isn't up: port 8001 is in use (`darkbloom start
--port 8002`).`` (`Local.notUpLine`), with the commands `status` names on a Mac
in a two-Mac cluster. On a Mac whose port relays a pair's API and has no working
address now, it prints the `Local API:` line `status` gives there instead
(`ClusterPairSummary.memberAPIDown`): Darkbloom doesn't have the pair yet, or
another program holds its port; never the pair's key. With the relay up while
the pair's other Mac can't be reached, or while the pair's API there doesn't
listen (`ClusterPairSummary.memberAPIRestarting`), the endpoint's lines are
followed by that `Local API: … answers 503 for now. …` line. While that port is
still starting, it says so in `status`'s words, ``Local API: not listening on this Mac yet; it
starts once the pair's API on the other Mac (…) answers.``, then the pair's key
as before, under ``The pair's API key (the same on both Macs, and taken on this
Mac's port once it listens):`` (`ClusterPairSummary.memberAPIStarting`), never
`No local server running.`
A server bound to `0.0.0.0` or `::` also prints a `network:` line with this
Mac's Bonjour (`.local`) URL (`Local.networkURL`). When the running provider
serves that endpoint, two lines follow `pid:`: `serving:` (how it serves, in
the start summary's words) and `requests:` (where your requests go)
(`Local.servingLines`). A server without a key says `requests: this Mac only
(…)` under its API key line instead, and only `serving:` follows `pid:`. A
keyed server adds `tools:    darkbloom --opencode · --hermes` (`Local.toolsLine`). `--json`
is unchanged.

### `darkbloom route this-mac`, `my-macs`, `my-macs-first`

| Command | Saves | A request this Mac can't take |
|---|---|---|
| `darkbloom route this-mac` | `[local] route = "this-mac"` | Gets this Mac's own answer; nothing is passed on. Needs no account key |
| `darkbloom route my-macs` | `[local] route = "my-macs"` | Goes on to your other Macs, free; never to the Darkbloom network |
| `darkbloom route my-macs-first` | `[local] route = "my-macs-first"` | Goes on to your other Macs (free), then to the Darkbloom network, billed to your balance |

Each takes `-c`, `--config` (the `provider.toml` to save in) and writes only
`[local] route` (`setLocalSettings`), so it replaces a hand edit of the file
and `darkbloom start --route`. It then says what the route means; with
`my-macs-first`, that requests from other machines (your LAN or tailnet) never
use the paid network ([the local router](./direct-mode.md#when-this-mac-cant-take-a-request-the-local-router)).
The same choice again writes nothing (`✓ Already saved. …`).

- **Without a saved account key,** `my-macs` and `my-macs-first` save nothing
  and exit 1: ``✗ Not saved: `darkbloom route my-macs` passes your requests on
  with your account API key, and this Mac has none saved.`` (with a key saved
  for another coordinator: ``… and the one saved on this Mac is for another
  coordinator, so it isn't sent to this one.``), then the command
  that saves one (`darkbloom route key`) and the one to run again. It only asks
  whether a key is saved, and never prints one.
- **A local API running now uses it from its next request,** with no restart
  and no model reload: `✓ Saved. Your local API uses it now.` With none
  running: `✓ Saved. It applies when your local API starts.` Its router reads
  `[local] route` again when `provider.toml` changes
  ([the local router](./direct-mode.md#when-this-mac-cant-take-a-request-the-local-router)).
  One without a local key (`--no-auth`) keeps every request on this Mac (on a
  pair's leading Mac, on this pair), whatever the route, and the command says
  so.
- **In a two-Mac cluster,** the leading Mac's route applies: the pair's local
  API runs there and passes on what the pair can't take, including requests
  from the other Mac. Those reach it from another machine, so with
  `my-macs-first` they never use the paid network, and both Macs say so. On
  the leading Mac the command says so, or, with `this-mac`, that the pair's
  local API passes nothing on. A pair's API without a local key
  (`cluster local --no-auth`) gets the `--no-auth` line instead. On the other
  Mac it saves the route for when that Mac serves alone (``It applies when
  this Mac serves alone (`darkbloom start --solo`).``), says that the leading
  Mac's route decides what the pair passes on (that Mac's route and key aren't
  known here), and names the command to run there. Refused for want of a key,
  it first names the leading Mac's `darkbloom route key` and route for the
  pair, then a key saved here for this Mac alone.
- A `provider.toml` that doesn't load is refused with its reason, and nothing
  is written (exit 1).

`RouteChoiceFlow` in `provider-swift/Sources/darkbloom/RouteChoiceCommand.swift`.

### `darkbloom route key`

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--stdin` | flag | `false` | Read the account API key from standard input (its first line) instead of hidden input at the terminal |
| `--remove` | flag | `false` | Remove the saved key; requests then stay on this Mac |
| `-c`, `--config` | path | the default config | The `provider.toml` whose `[coordinator] url` checks the key and whose `[local] route` the summary names |

`--stdin` and `--remove` can't be combined. The key is refused before any
check when it is empty, has spaces, line breaks or non-ASCII characters, is
over 512 characters, or is this Mac's local key (`dk-local-…`)
(`LocalRouterAccountKeyFormat`). It is then checked once with
`GET /v1/models` and `X-Darkbloom-Route: self`: a `401` or `403` saves nothing
and exits 1; an unreachable coordinator saves it with a note. It is kept in the
Keychain (service `<keychain prefix>.route`, account `account-api-key`; the
data-protection Keychain in signed builds, the login keychain otherwise) and
never printed (`RouteKeyFlow`, `provider-swift/Sources/darkbloom/RouteCommand.swift`;
`KeychainLocalRouterAccountKeyStore`). Beside the key it saves, in a second
item (account `account-api-key-issuer`, data-protection Keychain only), the
origin of the `[coordinator] url` it checked the key with, bound to a hash of
the key; the local API sends the key to that origin only, so after changing
coordinators run `route key` again. The success line names it: ``✓ Account key
saved in this Mac's Keychain. It goes to https://<host>:<port> only. …``. A
coordinator URL with user info gets no key (`✗ Not saved: the configured
coordinator URL can't be used with an account key.`, exit 1, nothing checked),
and neither does a provider configuration that can't be read (`✗ Not saved: the
provider configuration can't be read, …`, exit 1).
After it saves or removes the key, it
posts the Darwin notification `<keychain prefix>.route-key-changed`: a running
local API keeps the key in memory and reads it again on its next request that
needs it, so it says `Your local API uses it now.` (or, with none running, `It
applies when your local API starts.`). A key removed while the route passes
requests on says what the next request does: ``Your local API uses it now.
From its next request, one this Mac can't take gets this Mac's own answer
instead of going to your other Macs or the Darkbloom network.`` That answer
says an account key is needed (code `account_key_needed`, see
[the local router](./direct-mode.md#when-this-mac-cant-take-a-request-the-local-router)).

In a two-Mac cluster it says whose key the pair's local API uses, and on the
leading Mac its summary names the pair (`Your requests: this pair first, then
your other Macs (free).`):

| This Mac | Saved | Removed |
|---|---|---|
| Leads (the pair's local API runs here) | `In this pair, the pair's local API runs on this Mac and passes requests on with this key.` | ``From its next request, one the pair can't take gets the pair's own answer …``, then `In this pair, the pair's local API runs on this Mac, so the pair passes nothing on until a key is saved here again.` |
| Leads, with `[local] route = "this-mac"` | `In this pair, the pair's local API runs on this Mac and uses this Mac's key once its route passes requests on.` | `In this pair, the pair's local API runs on this Mac: once its route passes requests on, it needs a key saved here again.` |
| Follows | ``In this pair, the pair's local API uses the leading Mac's key (…), not this one: run `darkbloom route key` there.`` | ``… not this one: to stop the pair passing requests on, run `darkbloom route key --remove` there.`` |

When the local API running now has no local key (`--no-auth`), it says that
this API keeps every request on this Mac (on the leading Mac, on this pair) and
never uses the key; on the leading Mac it then says nothing of the pair's key. ^C at the hidden prompt
gives the terminal its echo back before the command ends
(`HiddenReadSignals`). See
[the local router](./direct-mode.md#when-this-mac-cant-take-a-request-the-local-router).

### Cluster placement request metadata

The native helper accepts
`darkbloom-cluster-plan request-scope --model-dir DIR --prompt-tokens N --output-tokens N`
and prints JSON with the registered family limits and conservative charge for
that request. It reads metadata only. `plan --model-dir` and the provider's
placement flow obtain this quote automatically when either requested axis
exceeds the layout reference. A saved `--layout` without an exact quote retains
its original limits. Sources: `ClusterPlacementTool.run` in
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Placement/ClusterPlacementTool.swift`
and `ClusterPlacementFlow.run` in
`provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementFlow+Run.swift`.

Without `--link LINK.json`, `darkbloom-cluster-plan plan` prices the link of two
devices as setup does: from the probes saved for that pair in owner-only
`~/.darkbloom/cluster/link-probes.json` (the median of the pair's last eight
loads within 30 days), or from `--link-probes FILE`. The two device labels must
be the pair's member IDs. The plan's first lines say which probes were used, or
why none were (no file, no probe for the pair, a file others can read), and the
plan is then unmeasured. A named file without the pair stops the command. The
tensor-parallel section prints the reductions' cost per decode step in ms or µs.
Each device's tensor-parallel share steps come from owner-only
`~/.darkbloom/cluster/share-probes.json` the same way (each Mac's newest timing
per share of this model within 30 days, by member ID), or from
`--share-probes FILE`; the plan's first lines name the shares used, and without
any every share is predicted as before. A named file that is not a share probe
history stops the command.

### `darkbloom cluster gpu-limit`

```bash
darkbloom cluster gpu-limit [--undo]
```

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--undo` | flag | `false` | Remove the job that keeps the limit raised and return `iogpu.wired_limit_mb` to the macOS default |

Lets this Mac's GPU keep its memory less 16 GiB resident, so GLM-5.3-Flash runs
on two 128 GB Macs with room for long requests (Apple silicon Macs with 128 GB
or more only; exit 2 elsewhere, with the reason, and where the Mac does not
report the limits). It prints the current and the new limit, asks once (`y`), and
then macOS asks an administrator to approve. Where the limits are already met,
it installs the boot job that keeps them if that job is missing or differs, and
changes nothing if it is in place. It needs a terminal; without one it prints
the commands an administrator can run and exits 2. Values, persistence and
undo: [GPU memory limit for a GLM pair](../reference/configuration.md#gpu-memory-limit-for-a-glm-pair)
(`provider-swift/Sources/darkbloom/ClusterGPULimitCommand.swift`).

### `darkbloom cluster local`

The setup response check uses the model's default reasoning controls. It does not send a binary thinking override; if its token budget ends during reasoning, it reports that the model is still thinking. This is a liveness check, not an answer-quality benchmark. Source: `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterSetupProbeRequest.swift` and `ClusterSetupWizardLiveOperations.prompt`.

```bash
darkbloom cluster local [<model>] [--bind <address>]
```

| Argument / flag | Type | Default | Effect |
|---|---|---|---|
| `<model>` | `String?` | none | Choose this model (its id or listed name, any case) without the list |
| `--bind <address>` | `String?` | `0.0.0.0` (`ClusterServingScope.localOnlyDefaultBind`) | Where the leader's API listens: `localhost` or a numeric IPv4/IPv6 address (`ClusterServingScope.isValidBind`) |
| `--model-dir`, `--worker` | `String?`, **hidden** | none | As for `darkbloom cluster` (developer) |
| `--private-glm-image-qualification` | flag, **hidden** | `false` | Select the bounded GLM image candidate on the current paired leader for local qualification; requires the exact cached GLM artifact, uses automatic placement, and does not grant coordinator or solo serving |

Runs the onboarding asking for Only me (`ClusterOnboardingRequest`),
saved in the leader's setup record (`ClusterOnboardingLeadership.localOnly`,
`localBind`) until `darkbloom cluster` on the leader (or **Switch to serving
through Darkbloom** in this command's own list) serves through Darkbloom again,
with the local API beside it. Its first Mac's wait ends on "→ Now run
`darkbloom cluster local` on the other Mac". For a model that runs both ways it
asks how both Macs split it: both modes, the one `darkbloom cluster` would
choose tagged **Recommended**, preselected unless the pair's own model last
served in the other mode, which is then preselected (a stopped pair keeps its
mode; [tensor parallel or pipeline](./two-mac-cluster.md#tensor-parallel-or-pipeline)).
It ends on "✓ Serving <model> on both Macs, on your local API at
http://localhost:<port>". It saves nothing in `[local]` itself.
The leader part then starts with `--no-coordinator`. Needs a terminal; exit 1
otherwise. On the Mac that joins a waiting leader it pairs, says to continue on
the leader with `darkbloom cluster local` (`ClusterOnboardingDriver.joinedLocalLine`) and, like
`darkbloom cluster`, follows the start there to its ✓ (exit 0) or ✗ (exit 1); q leaves (exit 0). Steps: [Only me: the pair for you alone](./two-mac-cluster.md#serving-locally-only)
(`provider-swift/Sources/darkbloom/ClusterLocalCommand.swift`).

### `darkbloom cluster status`

Says whether the cluster serves now, and if not, why and what to do. Nothing is
started or changed; on the Mac that follows, the leading Mac is asked over the
cable. The state and reasons are the status lines `darkbloom cluster` shows
(`ClusterOnboardingNotServing`), read as the other Mac's window reads them.

The commands these messages name are this build's own: the DevNet app's `status`, `stop`,
`start` and `restart` say `darkbloom-dev …`, never the production `darkbloom`.

```bash
darkbloom cluster status [--json] [--details] [--config <path>]
```

```text
Cluster: this Mac (Mac Studio) leads · the other Mac (Apple M5 Max, 128 GB) follows
Model: Qwen 3.8 27B · tensor parallel · M3 Ultra 50% / M5 Max 50%
Serves: through Darkbloom
✗ Not serving: The other Mac (Apple M5 Max, 128 GB) isn't verified by Apple yet; Darkbloom retries by itself at about 00:34. Don't restart either Mac until then.
Next: Leave both Macs running: Darkbloom retries by itself. Or serve locally only: `darkbloom cluster local` on this Mac.
```

That ✗ is for a check that is slow or held back (`ClusterOnboardingAppleCheck`). A part that just started has no
App Attest authorization from the coordinator yet; it lands about a minute after the part registers. Until a Mac's
part has run 2 minutes without one, or its key-generation safeguard holds it back (the time in the line), the status
says `… is not serving yet: checking both Macs with Apple.` (or names the one Mac), which reads `loading` (exit 3)
on both Macs, and a scripted `darkbloom start` waits through it.

A start the coordinator committed but a Mac's part ended says that part's reason (`ClusterPairStopCause`,
`ClusterOnboardingNotServing.words`), and `next` names what to run where a person can mend it:

| Reason | `✗ Not serving: …` | `Next:` |
|---|---|---|
| A Mac's load gate refused its share | `The other Mac doesn't have enough free memory for its share (needs 73.6 GiB, has 68.2 GiB).` | Quit apps on that Mac, or choose a smaller model |
| An earlier session's device journal is unresolved (`device_busy`) | `An earlier session still holds the cluster device of one of the Macs.` | ``Run `darkbloom cluster recover` on each Mac; the cluster starts again by itself.`` |
| The two ranks' workers speak different versions (`version_mismatch`) | `The two Macs run different Darkbloom versions.` | ``Run `darkbloom update` on both Macs; then check that `darkbloom --version` shows the same version on both.`` A start's wait ends on it, and it is kept over the 15-minute line |
| The leading Mac's session with the coordinator ended | `The pair stopped (committed start ended: the coordinator's grant expired).`, or another of its ends | The coordinator retries the pair by itself |
| Any other recorded cause | `The pair stopped (<guidance>).` | The coordinator retries the pair by itself |

| Exit status | `state` | Meaning |
|---|---|---|
| `0` | `serving` | The pair serves: through Darkbloom once the coordinator has it, or on the leading Mac's local API when it serves Only me |
| `3` | `loading`, `not_serving`, `unknown` | Not serving yet: loading, or a reason in `reason` (such as macOS keeping a Mac off the local network, or a pair not offered to Darkbloom, below). A load whose part keeps ending gives that end as its reason, as the start's screen says it: "this Mac's part ended (exit 1: deadline) and starts again by itself" |
| `4` | `stopped` | Stopped (Stop in `darkbloom cluster`, or `darkbloom cluster stop`), also while the other Mac isn't answering. `next` says that `darkbloom start` starts the pair again, and ends ``If the other Mac left the pair, `darkbloom cluster leave` here unpairs this Mac too.`` ([leaving](#darkbloom-cluster-leave)) |
| `5` | `other_mac_away` | The pair is started and the other Mac isn't answering over the cable (its cluster service is off, it sleeps, or waits for a login). On the leading Mac, while its part waits to start again, the next line says when: its wait doubles from 30 s up to 10 min while the other Mac is away, and ends when it answers (``This Mac's part starts again in 4 min, or as soon as the other Mac answers: …``, [if a Mac goes away](./two-mac-cluster.md#if-a-mac-goes-away)). Once this Mac's part was given up (15 minutes), `next` also says ``Or serve this Mac alone: `darkbloom start --solo`.``, and it ends with the line about the other Mac leaving, as for `4` |
| `6` | `not_paired` | This Mac isn't in a cluster |
| `7` | `pairing_unreadable` | This Mac's pairing record couldn't be read, so it may be in a cluster; `reason` says why when known |

While macOS's Local Network setting keeps a Mac's link follower off the cable, both Macs read `not_serving` (exit 3)
by the setup screens' rule and in their words (`ClusterLocalNetworkAccess.statusWords`), instead of a load that never
ends. The DevNet app names "Darkbloom Dev" and `darkbloom-dev`, and says that macOS lists it as "Darkbloom"
(`ClusterService.localNetworkRow`: both apps share one bundle ID).
- On the Mac that is kept off (its own cluster service's refusal), `reason` is "This Mac can't reach the other Mac over
  the cable: macOS keeps Darkbloom off the local network" and `next` is "On this Mac: System Settings → Privacy &
  Security → Local Network → turn on “Darkbloom”; if it isn't listed, click Allow when macOS asks on this Mac's
  screen, the next time Darkbloom dials over the cable (on a Mac with no display, through Screen Sharing); then run
  `darkbloom start` here, or choose Retry in `darkbloom cluster` on the other Mac."
- On the leading Mac, from about 20 seconds into its part (the ✗'s rule; it then asks the other Mac's status), and
  then steadily while the other Mac stays refused, also while its part ends on the missing link and starts again,
  `reason` is "The other Mac can't reach this Mac over the cable: macOS keeps Darkbloom there off the local network"
  and `next` names that Mac: "The other Mac (Apple M5 Max, 128 GB): System Settings → Privacy & Security → Local
  Network → turn on “Darkbloom”; if it isn't listed, click Allow when macOS asks on that Mac's screen, the next time
  Darkbloom dials over the cable (on a Mac with no display, through Screen Sharing). Then run `darkbloom start` here,
  or choose Retry in `darkbloom cluster`." Once the setting is on, it clears when that Mac's follower gets through.
- On both Macs, `lines` then holds that state's line, "Not serving: <reason>.", as the plain output's ✗ line does.

A pair set to serve through Darkbloom that serves on the leading Mac's local API has no cluster approval attached, so
the coordinator can't form it and it earns nothing. Both Macs read `not_serving` (exit 3), never `serving` or "earning
through Darkbloom" (`OnboardingLive.notOfferedLines`):
- `reason` is `not offered to Darkbloom (<why>)`: the leading Mac's latest approval check (for example `this Mac's
  check refused it: Unequal tensor-parallel shares serve local clusters only …`), `no cluster approval is attached to
  its setup`, or `the coordinator could not be reached or has no cluster support`.
- `lines` add where it answers meanwhile: `Meanwhile it answers only on the local API at http://localhost:<port> (no
  Darkbloom traffic).`
- The plain output says `Serves: through Darkbloom (not offered)`; `serves` stays `darkbloom`, the way it is set to
  serve.
- `next` is "To offer it to Darkbloom: `darkbloom cluster` on <the leading Mac>, then choose the model again (it is
  planned for Darkbloom). Or serve locally only: `darkbloom cluster local` on <the leading Mac>."
- `darkbloom start` without a terminal stops waiting at once on this reason (exit 3).

A pair that serves Both says `Serves: through Darkbloom, and on its local API` (`… with you first` when its pause is on, `[local] me_first = true`), and:
- whether Darkbloom is paused for you, under the pair's `✓ Serving …` line on both Macs, in `status`'s words for one
  Mac with `Pair:` (`Pair: you first — Darkbloom paused for 10 minutes (…; back in about 1 minute if you stay idle)`,
  `Pair: Darkbloom and you, me first — open to Darkbloom (…)`, or `Pair: Darkbloom and you, shared — …` with
  `[local] me_first = false`), and `N Darkbloom requests are finishing` under it. The leading Mac's status carries
  it, read from its part when that part runs rank 0 (`OnboardingLive.pauseLines`), so the Mac that follows says it
  too; nothing more crosses the cable, and nothing per request. Where the status doesn't carry it, the Mac whose
  part runs rank 0 says it from its own part (`ClusterPairSummary.localAPILines`);
- before `Next:`, on the Mac whose part runs rank 0, `Local API: http://127.0.0.1:<port>/v1 on this Mac` (with `, and
  port <port> of its LAN or tailnet address` on every interface), never the key (`darkbloom local` shows it), or
  `Local API: not listening yet` while the part starts, then `Members: the other Mac (…) is part of the pair; its own
  port passes your requests to this API` while this Mac's API listens on every interface (before it listens, the
  scope decides); otherwise `…; it runs no local API`, as while Darkbloom doesn't have the pair, when that API
  answers on this Mac only.
On the other Mac, with the pair's API on every interface, its own relay (`ClusterPairSummary.relaying`, the
discovery record its cluster service wrote) on that Mac's own saved port: `Local API: http://127.0.0.1:<port>/v1 on
this Mac, and port <port> of its LAN or tailnet address`, and `Members: the other Mac (…) runs the pair's API; this
Mac passes your requests to it, and Darkbloom pauses for them too`. Until it runs, from its cluster service's status:
- ``Local API: none on this Mac while Darkbloom doesn't have the pair; meanwhile the pair answers only on the other
  Mac (…) (`darkbloom local` there shows its address and key)`` (`ClusterServiceStatus.relayWaitsForOffer`);
- ``Local API: port 8001 on this Mac is held by another program, so this Mac doesn't answer for the pair; free it, or
  set another `[local] port` in provider.toml, then `darkbloom restart` `` (`relayPortHeld`);

  each with `Members: the other Mac (…) runs the pair's API; this Mac is part of the pair`; otherwise
  `Local API: not listening on this Mac yet; …` with the `Members:` line above. While it runs and the other Mac can't
  be reached (`ClusterServiceStatus.relayRankZeroAway`: 12 s without an answer over the cable; before any answer since
  this Mac's cluster service started, two failed status requests in a row), it answers every request a `503`, in words
  that name the other Mac only to a request with this Mac's key or the pair's (another key in the local key format,
  which this Mac can't judge, gets them without the name; any other the local API's own `401`; a liveness check or a
  CORS preflight the `503` without names or commands: `ClusterLocalRelay.Caller`). The line says so in the `503`'s words
  (`ClusterLocalRelay.Refusals`): ``Local API: http://127.0.0.1:8003/v1 on this Mac answers 503 for now. Your pair's
  other Mac (…) isn't reachable; this Mac relays to it. Requests resume when it's back, or run `darkbloom stop`, then
  `darkbloom start --solo`, to serve this Mac alone (`darkbloom start --solo` by itself is refused while this Mac's part
  of the pair holds its serving lock: up to 15 minutes after the other Mac last answered over the cable).``, with the
  same `Members:` line. `darkbloom local` there prints the same `Local API:` line (`ClusterPairSummary.memberAPIDown`),
  `start --opencode` says it at once (`ToolIntegrationStep.noMemberAddress`), also beside the running relay, and
  `darkbloom doctor` says it as a ⚠ on its `address` line. While the other Mac answers but the pair's API there doesn't
  listen (its part starts again: `ClusterServiceStatus.relayRankZeroAPIDown`), the relay keeps its port and answers
  every request the `503` for that, and the line says so the same way (`ClusterPairSummary.memberAPIRestarting`):
  ``Local API: http://127.0.0.1:8003/v1 on this Mac answers 503 for now. The pair's API on your pair's other Mac (…)
  isn't answering yet; this Mac relays to it. Requests resume when it answers, or run …``, never `not listening on this
  Mac yet`; `darkbloom local` and `darkbloom doctor` too, while `start --opencode` sets the tools up for the address.
With the API on loopback or one address: ``Local API: on the other Mac (…), which runs the pair's API; `darkbloom
local` there shows its address and key`` (with ``, and `darkbloom status` there whether Darkbloom is paused for you``
when the status didn't say it) and `Members: this Mac is part of the pair; it runs no local API`. `--json` is unchanged
(`serves` stays `darkbloom`; the `Pair:` lines are in `lines`).

A pair that serves Only me (`darkbloom cluster local`) on every address gets no `Local API:` line in `status` on a Mac
that relays it (`darkbloom local` there shows that Mac's own address), except when its port can't answer now. Then it
gets the line above, in the same words (`ClusterPairSummary.memberAPIDown`): ``Local API: http://127.0.0.1:8003/v1 on
this Mac answers 503 for now. …`` while the other Mac can't be reached or the pair's API there doesn't listen, or the
line for a port another program holds.
`darkbloom local`, `start --opencode`, the app's Start and `darkbloom doctor` say the same there.

While single-Mac serving runs on either Mac of a started pair, the pair can't start there and it doesn't stop by
itself. Both Macs read `not_serving` (exit 3), never "keep trying by themselves":
- `reason` is "The pair can't start: a single-Mac Darkbloom provider (process <N>) is serving on <Mac>, and the pair
  can't share a Mac with it".
- `next` is "Single-Mac serving doesn't stop by itself: run `darkbloom stop --solo` on each Mac named, then
  `darkbloom start` on either Mac. Or `darkbloom cluster` on <the leading Mac> offers to stop it and start the pair."
- `darkbloom start` without a terminal stops waiting at once on this reason (exit 3).

During a model or mode change, or while the pair updates Darkbloom, `status` and `cluster status` can read `stopped`
(exit 4) or `unknown` for a minute or two while the pair is actually reloading. If such a change happened recently,
or the status showed "Updating…", wait about a minute and check again before acting. Run `darkbloom start` only if it
still reads `stopped`.

A stopped pair reads `stopped` (exit 4) even while the other Mac isn't answering, as after a stop the other Mac asked
for before it left (its uninstall does): `lines` are "Stopped; last model …" and "The other Mac (…) isn't answering
over the cable.", with `other_mac.answers` `false`.

When the pairing record can't be read, the plain output is the reason and what
to do, and `--json` gives `paired`, `role`, `other_mac`, `model` and `serves` as
`null`:

```text
This Mac's pairing record couldn't be read (pairings.json is malformed; nothing is trusted from it), so it may be in a two-Mac cluster.
Next: Run `darkbloom cluster` on this Mac to check it.
```

The pairing's link key is kept in this Mac's data-protection Keychain (this Mac only, after its first unlock, never
synchronised), which stays locked after a restart until someone logs in. Until then the pair doesn't link (fail closed),
and the reason and the next step say so; the pair resumes by itself after the login:

```text
This Mac's pairing record couldn't be read (the pairing's link key is in this Mac's Keychain, which stays locked after a restart until someone logs in to this Mac), so it may be in a two-Mac cluster.
Next: Log in to this Mac once after its restart (at its screen or with Screen Sharing); the pair resumes by itself.
```

`--json` prints one object with the same exit status. Schema 1; every key is
present, `null` when unknown; keys are only ever added
(`ClusterPairSummary.JSON`):

| Key | Type | Value |
|---|---|---|
| `schema` | integer | `1` |
| `paired` | bool? | This Mac holds a pairing (a leftover cluster service without one is `false`); `null` when its pairing record couldn't be read |
| `role` | string? | `leader` or `member` |
| `this_mac` | string? | This Mac's own name (System Settings) |
| `other_mac` | object? | `name` (its hardware, as pairing showed it), `answers`: on the Mac that follows, whether the leading Mac answered; on the leading Mac, `true` while both run the cluster (or confirm its leader), `false` while the other Mac is away, `null` when not known |
| `model` | object? | `id`, `name` (catalog name, `null` when none) |
| `mode` | string? | `tensor parallel`, `pipeline`, `pipeline with speculative decoding`, … (`ClusterOnboardingDeployment.modeWords`), from the deployment line the leading Mac recorded at the start, whatever the model's name; without one, the mode the ✓ line marks (`tensor parallel` or `pipeline`). The plain output's `Model:` line shows it |
| `split` | string? | Each Mac's share, such as `M3 Ultra 40 layers / M5 Ultra 24 layers` (pipeline) or `M3 Ultra 50% / M5 Max 50%` (tensor parallel), from the same deployment line; `null` without one |
| `serves` | string? | `darkbloom` or `local` |
| `state` | string | `serving`, `loading`, `not_serving`, `stopped`, `other_mac_away`, `not_paired`, `unknown`, `pairing_unreadable` |
| `reason` | string? | Why it does not serve, in the screens' words |
| `next` | string? | What to do, in commands |
| `lines` | [string] | The status lines `darkbloom cluster` shows |
| `service` | object | `running`, `starts_at_login` (this Mac's cluster service) |
| `exit_code` | integer | The exit status above |

On the Mac that follows, the status lines are the leading Mac's answer over the
cable. `cluster status` and `status` wait at most 10 seconds for it: after 3
seconds they say `Waiting for the leading Mac's answer (up to 10 s).`, and past
10 seconds they show this Mac's own view (`The leading Mac didn't answer in
10 s; this is this Mac's own view.`), with `other_mac.answers` `null`. With
`--json` these lines go to standard error (`ClusterPairSummary.boundedStatus`).

`--details` prints the saved setup and the leading Mac's session for support, as
earlier versions printed by default; with `--json`, that report. It prints
`MTP: on (decode verifies drafts of the model's own speculative head)` when the
saved setup decodes with a head (the speculative pipeline, Qwen3.8 27B's
resident assistant, GLM-5.3-Flash in tensor parallel), otherwise
`MTP off: <reason>`. Code: `provider-swift/Sources/darkbloom/ClusterDiagnosticsCommand.swift`
(`Cluster.Status`), `provider-swift/Sources/darkbloom/ClusterPairSummary.swift`
(`ClusterPairSummary`).

### `darkbloom cluster stop` and `darkbloom cluster link --remove`

| Command | On a Mac in a cluster |
|---|---|
| `darkbloom cluster stop` | The same as `darkbloom stop` on a paired Mac: stops the pair on both Macs, which stay stopped after a restart while both cluster services stay up, idle (`Cluster.Stop.mode`). `--service` also stops this Mac's cluster service and keeps it from starting at login, the earlier `cluster stop`: on the Mac that follows a started cluster it asks the leading Mac to stop both Macs first (`This Mac follows the other Mac (…), which leads: \`darkbloom cluster stop\` stops the cluster on both Macs.`, `Cluster.Stop.pairStop`). `--local-only` stops only this Mac's service, without asking the other Mac. A service that holds its lock while no pid file names its process within 2 s is not taken for stopped: `--service` and `--local-only` fail with ``this Mac's cluster service is running, but no pid file names its process, so it was not stopped; …`` (`ClusterService.stopDetached`), and `cluster leave` and `uninstall` then keep the pairing |
| `darkbloom cluster link --remove` | Says first that it undoes the cable port setup that works now and that the cluster stops serving on both Macs until `darkbloom cluster` (or `link --fix`) sets it up again, then asks `Remove it? [y/N]`. `--yes` (`-y`) removes without asking; without a terminal, or with `--json`, it needs `--yes` (exit 1, nothing changed). When the other app on this Mac (the production Darkbloom or Darkbloom Dev) still holds the port in its link record (`ClusterLinkRepair.otherInstallsUsingCable`, read only), it also says `<app> on this Mac also uses this cable port for its own pair: …` and asks at a terminal even with `--yes`; without a terminal, or with `--json`, it refuses (exit 1, nothing changed): `--yes` doesn't answer for the other app. `--dry-run` never asks (`Cluster.Link.removalGate`). Without `--device` it undoes every port Darkbloom set up under one macOS approval, naming them (`Thunderbolt ports en2, en1 and en6`); `--device` undoes that one (`ClusterLinkRepair.removeIsolation`). Each port's service goes before the port goes back in its bridge (a port's only service through `scutil --prefs`, which `networksetup` refuses to remove), and the approval stops at the first command that fails: the message then says the commands after it did not run and which ports are still to undo (`--json`: `remaining`), exit 4 |

`darkbloom cluster --help` ends with these commands and what each is for
(`Cluster.commandList`).

### `darkbloom cluster leave`

Leave the pair on this Mac, from either Mac, in one command
(`Cluster.Leave`, `ClusterLeaveFlow` in
`provider-swift/Sources/darkbloom/ClusterLeaveCommand.swift`).

```bash
darkbloom cluster leave         # says what it does, then asks: Leave the pair? [y/N]
darkbloom cluster leave --yes   # scripts: no question
```

| Step | What it does |
|---|---|
| 1. Ask | Says the pair in one sentence (`ClusterPairSummary.pairSentence`) and what leaving does, then asks `Leave the pair? [y/N]`. Enter, `n`, anything but `y`/`yes`, or the input's end: `Nothing changed.`, exit 0. Without a terminal it needs `--yes` (`-y`): ``… there's no terminal to ask in: run it in Terminal, or add --yes.``, exit 1, nothing changed |
| 2. Stop this Mac's part | As `darkbloom uninstall` stops it (`Cluster.Stop.beforeUnpairing`): the pair stops on both Macs and this Mac's cluster service stops and leaves login, as `cluster stop --service`; when the pair can't stop together (the other Mac doesn't answer), only this Mac's part stops, as `cluster stop --local-only`. Its lines say only what stopped (`Cluster.Stop.finishStop`, `leaving`): not the pair stop's own ``Run `darkbloom cluster` to serve again.``, nor "start it again". On the leading Mac whose other Mac doesn't answer: `This Mac stopped serving.` and ``The other Mac (…) did not answer (…), so it was not asked to stop (…).`` A part that doesn't stop ends the command, exit 1: ``This Mac is still paired. Try `darkbloom cluster leave` again; …`` |
| 3. Forget the pairing | Each pairing of this install, as `cluster pair --forget <pin>` and **Start over** do (`ClusterUnpairing`): the leading Mac first tells the other Mac over the cable, which reclaims its pair cache and stops its part. When it isn't reached (it may have left the pair already): ``The other Mac was not reached (…). If that Mac is still paired, run `darkbloom cluster leave` there.`` (`ClusterService.memberNotReachedLine`; `cluster pair --forget` and `uninstall` say the same) |
| 4. Say what's next | ``✓ This Mac left the pair. Nothing serves on this Mac now: `darkbloom start` serves it alone, or `darkbloom cluster` pairs it again.`` (or ``Single-Mac serving keeps running on this Mac; `darkbloom cluster` pairs it again.``), then the other Mac's line (below), then ``To pair these two Macs again instead, run `darkbloom cluster` on each Mac; if the other Mac offers Start over, choose it.`` |

What the other Mac's line says follows what the stop did
(`ClusterLeaveFlow.otherMacLine`, `Cluster.Stop.BeforeUnpairing`):

| The stop | The line |
|---|---|
| The pair stopped on both Macs | ``The other Mac (…) stopped serving the pair too. It keeps its pairing until you run `darkbloom cluster leave` there.`` |
| The other Mac didn't answer (on the leading Mac, or forwarded to the Mac that follows) | ``The other Mac (…) didn't answer, so it wasn't asked to stop; it may have left the pair already. If it hasn't, `darkbloom cluster leave` there unpairs it too.`` |
| It wasn't asked: the Mac that follows a pair that isn't serving, or a pair that couldn't stop together | ``The other Mac (…) wasn't asked to stop. It keeps its pairing until …`` |
| No cluster service on this Mac | ``The other Mac (…) wasn't asked anything. It keeps its pairing until …`` |

On a Mac in no pair it says `This Mac isn't in a two-Mac cluster: nothing to
leave.` (exit 0), and names `darkbloom cluster stop --service` when a cluster
service from an earlier pairing is still there. When the pairing record can't
be read, nothing changes (exit 1). Single-Mac serving, the models and the
cable port setup stay (`darkbloom cluster link --remove` undoes the cable
setup). `darkbloom uninstall` takes steps 2 and 3 the same way, and its lines
no longer say to serve the pair or start the cluster service again either.

The other Mac stays paired until it leaves too, and can't tell this Mac having
left from this Mac being off. So where its `status`, `cluster status` and a
`start`'s result say how to start the pair (stopped, the other Mac not
answering, the pair not running there), they end ``If the other Mac left the
pair, `darkbloom cluster leave` here unpairs this Mac too.``
(`ClusterPairSummary.leftBehindLine`). Its `darkbloom cluster` adds ``If it left
the pair, choose Start over to pair again, or Quit and run `darkbloom cluster
leave` here.`` (`ClusterOnboardingDriver.otherMacSilentLine`).

Provider-local Chat Completions, Completions and Responses reject negative output
token limits with HTTP 400 before model invocation or streaming headers. Explicit
zero, positive and omitted limits retain their existing semantics. This local
SDK validation does not change coordinator normalization or model numerics
(`libs/mlx-swift-lm/Libraries/MLXLMServer/Runtime/OpenAIRequestValidation.swift`,
`OpenAIRequestValidation.preparedRequest`).

### `darkbloom login` / `darkbloom logout`

`login` takes `--config` only and runs `performDeviceCodeLogin`
(`provider-swift/Sources/ProviderCore/Auth/DeviceAuth.swift`): `POST
/v1/device/code`, print URL and code, poll `POST /v1/device/token`, write
`~/.darkbloom/auth_token`. Neither device call follows a redirect, so the token
response's URL, recorded in owner-only `auth_token.issuer.json` and bound to a hash
of the token as saved (without surrounding whitespace), is the configured
coordinator's. Everything that sends the saved token (`darkbloom start`'s
registration, the desktop app's account fallback, `darkbloom waitlist`) sends it only
to that issuer's origin (`AuthTokenStore.load(forOrigin:)`). A token with no record
file at all, saved before records were kept, counts as the build's own
coordinator's; a record that can't be read or names another token sends it nowhere.
`logout` and `report` use the token only with a matching record. With another coordinator
configured, `start` registers without the token and prints ``The saved login is for
another coordinator, so this Mac registers without it. …`` (`Start.providerToken`).
`login` opens the coordinator's sign-in link in the browser only when it is an
`https` link, without user info, on the coordinator's host, or, when the coordinator
is the build's own `https` origin, on its domain; any other link is only printed.
The printed link and code show anything outside printable ASCII as `?`
(`DeviceLoginBrowserLink`). The provider
token is not a consumer API key. A failed save removes newly written credential
files so login can be retried instead of leaving a partial local login.

`logout` uses `Logout.run` in `provider-swift/Sources/darkbloom/LogoutCommand.swift`
and `ProviderLogout.perform` in `provider-swift/Sources/ProviderCore/Auth/ProviderLogout.swift`:

| Flag | Type | Default | Effect / source |
|---|---|---|---|
| `--config <path>` | path | Global config default | Accepted for CLI compatibility; never overrides the saved token's issuer (`Logout.configOptions`) |
| `--timeout <seconds>` | integer, 0-3600 | `600` | Wait for accepted work and the coordinator drain acknowledgement (`ServiceDrain.swift`, `DrainOptions`) |
| `--force` | flag | `false` | Explicitly permit interruption of unfinished work; process exit must still be confirmed (`DrainOptions`, `Logout.requireExited`) |

The command disables watchdog/login recovery, drains and stops the provider,
confirms the captured process identities have exited, and acquires the
single-instance lock. It holds that lock and the lifecycle/update lease through
revocation and local token deletion, preventing start/recovery from reusing the
credential in between. A missing token file does not skip process shutdown.
Unconfirmed exit, lock failure or a normal drain timeout refuses logout without
removing the credential; a published drain remains closed with recovery disabled.

After shutdown, it sends the current saved token **itself**, not its hash, as
`Authorization: Bearer <token>` to `POST /v1/device/revoke` at its recorded issuer.
Changed configuration or a different running provider cannot retarget that
credential. Legacy credentials without matching issuer metadata are removed
locally with remote revocation explicitly unconfirmed; no URL is guessed.
Unreadable or malformed configuration does not prevent local logout.
`ProviderLogout.revokeToken` uses a ten-second request/resource
timeout, follows no redirects, and confirms remote revocation only for HTTP
`204`. Offline errors, cancellation, unsupported endpoints and every other status
leave remote invalidation unconfirmed but still permit local deletion. Output
distinguishes confirmed revocation, local-only logout with a warning, and no
saved credential. Tokens and response bodies are not logged. This requires a
matching platform endpoint; local completion does not establish remote support.
The request URL keeps the original coordinator's host and port while changing
only the WebSocket scheme and endpoint path; path text cannot become an authority.

This revokes only the current token, not every machine/account credential. It
does not remove App Attest/SE keys, model downloads or management profiles.
Automatic restart stays disabled until `darkbloom start`; link again with
`darkbloom login` when needed. The backend contract belongs in the sibling
[platform API reference](https://github.com/Layr-Labs/darkbloom-platform/blob/master/docs/reference/api-contracts.md),
not this repository; consult the platform's latest default branch for current
backend behavior. Immutable source links elsewhere are evidence snapshots.

### `darkbloom benchmark`

The throughput sweep installs the same `MLXMemoryGuard` allocator limits as
serving before it loads weights. Its progress log separates active allocations,
reusable cache bytes and the active-allocation peak at each decode cell and
shutdown (`provider-swift/Sources/ProviderBenchmark/ThroughputSweep.swift`,
`run` and `runDecodeBatch`). These counters are not OS process footprint.

| Group | Flags (type = default) |
|---|---|
| Throughput | `--model <id>` (`String?`), `--prompt <text>` (`ModelBenchmark.defaultPrompt`), `--iterations <n>` (`ModelBenchmark.defaultIterations`), `--max-tokens <n>` (`ModelBenchmark.defaultMaxTokens`) |
| Ordinary token scores | `--teacher-forced-input <json>` (`String?`, unset), explicit `--model <id>` and `--kv-backend contiguous\|paged` (`BenchmarkCommand.swift`, `teacherForcedOptionError`) |
| Runtime generation | `--runtime-generation`, optional `--runtime-prompt-file <utf8>`, `--runtime-prompt-date YYYY-MM-DD`, `--runtime-mtp`, `--runtime-assistant-directory <path>`, `--runtime-concurrency <sizes>`, `--runtime-prompt-list <path>`, `--runtime-stagger`; production slot output and memory as JSON, prefix cache off (`RuntimeGenerationBenchmark`; `provider-swift/Sources/ProviderBenchmark/RuntimeConcurrencyBenchmark.swift`, `RuntimeConcurrencyBenchmark`) |
| Live KV precision | `--kv-quantization balanced\|k8v4\|k8v8\|native`; overrides live config/environment for production benchmark engines; default resolves to native. Use `--runtime-generation`, teacher forcing, sweep or scheduler modes to exercise serving KV. Ordinary scalar `MLX.generate` benchmarks do not measure this representation. MiMo stays native. |
| Checkpoint KV precision | `--kv-checkpoint-quantization balanced\|k8v4\|k8v8\|native`; independently overrides checkpoint config/environment; default requests balanced (native for Nemotron 3.5 Lightning). Applies only to eligible complete stores and never forces the live backend. Cache-disabled modes do not measure checkpoint writes or restores. |
| KV quality gate | `--kv-quality-gate-reference <json>`, `--kv-quality-gate-candidate <json>`; evaluates a native and quantized teacher-forced report pair without loading a model or config; mutually exclusive with other benchmark modes and rejects `--assistant-model`/`--output`; JSON on stdout, exit 0 PASS, 1 FAIL, 2 INCONCLUSIVE (`provider-swift/Sources/ProviderBenchmark/KVQuantizationQualityGate.swift`, `KVQuantizationQualityGate`) |
| Scheduler prefill decision | `--scheduler-prefill-decision`, `--expected-model-aggregate-sha256`, `--expected-registered-binary-sha256`, `--expected-version`, `--source-sha`, `--decision-iterations` (`SchedulerPrefillDecisionReport.minimumLiveIterations`), `--output <path>` (`BenchmarkCommand+SchedulerPrefillDecision.swift`) |
| Sweep | `--sweep`, `--prefill-lengths` (`"128,512,2048"`), `--max-batch` (`6`), `--batch-sizes` (`String?`), `--decode-tokens`, `--decode-prompt-tokens`, `--decode-iterations` (`ThroughputSweep` defaults), `--kv-backend` (`"auto"`) (`BenchmarkCommand+Sweep.swift`) |
| Scheduler prefill | `--scheduler-prefill`, `--prefill-iterations` (`2`), `--prefill-fixed-prompt` (`false`; scheduler-prefill only) (`BenchmarkCommand.swift`, `BenchmarkCommand+Sweep.swift`) |
| Arrival invariance | `--arrival-invariance`, `--arrival-width` (`4`, range `1...16`), `--arrival-prompt-tokens` (`512`), `--arrival-prompt-lengths` (`String?`; exactly one integer ≥2 per row, overrides uniform length), `--arrival-decode-tokens` (`64`), `--arrival-iterations` (`3`) (`BenchmarkCommand.swift`, `Benchmark.arrivalPromptLengths`); requested width alone is not measured forward-width evidence |
| Backend parity | `--parity`, `--assistant-model <id>` (`String?`), `--parity-max-tokens` (`48`), `--parity-prefix-tokens` (`28672`) (`BenchmarkCommand+Parity.swift`) |
| Prompt preparation | `--prompt-prep`, `--prompt-prep-lengths` (`"2048,8192,32768"`), `--iterations`; CPU only, loads only the tokenizer, times uncached, first-sighting, next-turn and repeated prompt preparation and the body decode for chat, agent and tool-loop conversations with the prompt token cache's background comparisons off, prints JSON and exits 2 on any token-ID or decoded-field difference (`provider-swift/Sources/ProviderBenchmark/PromptPreparationBenchmark.swift`) |

Scheduler prefill defaults to rotating the seed tokens by `iteration * 17` for
measured iterations; both bootstrap and full-context warmups use offset `0`.
`--prefill-fixed-prompt` keeps offset `0` for every request, repeating identical
input tokens at each prompt length for sustained repeated-input measurements.
It preserves fresh engines, disabled prefix caching, chunk policy and timing.
The JSON report records `promptMode` (`"rotating"` or `"fixed"`),
`warmupPromptOffset`, and each sample's `promptOffset` before wrapping by the
seed length. These optional fields extend schema `4`; absent metadata in older
reports remains unspecified. The flag is rejected outside `--scheduler-prefill`
before runtime loading (`provider-swift/Sources/ProviderBenchmark/SchedulerPrefillBenchmark.swift`,
`run`, `makePrompt`, `SchedulerPrefillBenchmarkReport`). Schema `5` adds
`prefillChunkTokens` and `maxBatchedTokensPerStep`; with
`soloPrefillStripeTokens` they record the scheduler the production build handed
the warm-up engine, after serving, calibration and GLM policy
(`EngineV2Factory.ProductionBuild.prefillGeometry`), and a measured engine built
with different geometry fails the run.

Scheduler prefill installs `MLXMemoryGuard.configureOnce` before loading weights,
matching serving and the throughput sweep. Stderr records the selected allocator
limits and effective cache limit. Earlier scheduler-prefill runs omitted this
setup; account for that difference when comparing saved results. This does not
change memory reserves or establish wired weight residency.

Ordinary DiffusionGemma generation uses its production native block engine and
honors `--kv-quantization`. Its `NATIVE_BLOCK_BENCHMARK` records include resolved
precision, prepared prompt tokens/date, generated text/tokens and observed cache
memory. Runtime generation emits one autoregressive request; it does not use
`--iterations`. Cache capacity peaks sample the host before submission and on
delta/terminal events, so they do not capture every prefill transient.

With balanced live quantization, `--kv-backend auto` requires paged storage.
Missing required sweep cells return a nonzero exit status for balanced, `k8v4`
and `k8v8`, including `auto`. Scheduler-prefill lengths must exceed one token;
its producer and arrival invariance already reject incomplete measurements.
With `--kv-quantization native`, auto uses the
[exact qualified-artifact allowlist](../architecture/prefix-cache.md#kv-layouts)
and retains its observable contiguous fallback.
Explicit `--kv-backend paged` refuses construction failures rather than measuring
a fallback; kill-switch and capability/span-mask vetoes require native precision
to serve contiguous. Inspect the measured engine's `resolvedKVBackend` and report
`kvBackend` block (`provider-swift/Sources/darkbloom/BenchmarkCommand.swift`,
`Benchmark.kvBackend`). The
[five-artifact rollout](https://github.com/Layr-Labs/d-inference/blob/4230fa03ddbc84e34e2de150c89431744d6f1c55/docs/design/release-090-paged-qwen-cache.md) is **not yet
validated**; benchmark selection alone is not release evidence.

Environment inputs for the harnesses are in
[`reference/configuration.md`](../reference/configuration.md).
[Model verification I/O](../reference/configuration.md#model-verification-io)
uses reusable-buffer reads and up to four independent file readers by default,
retaining complete integrity checks. It affects load/verification work, not
ordinary resident decode; explicit overrides provide the original serial path.
For a pinned GPT-OSS matrix with aggregate B=2/B=4 decode, raw token timing,
and mixed prompt arrivals, see [the profiling workflow](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/developer/test.md#6-scripts-and-release-integrity).

### `darkbloom update`

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--coordinator <url>` | `String?` | config URL | Release source |
| `--check-only` | flag | `false` | Report; do not install |
| `--override-quarantine` | flag | `false` | Reinstall a quarantined version: one that failed 3 starts, or one rolled back with `--rollback` |
| `--rollback` | flag | `false` | Restore the release kept for rollback (the retained predecessor) and quarantine the installed release. Contacts no coordinator |
| `--yes`, `-y` | flag | `false` | With `--rollback`: do not ask for confirmation. Required when standard input is not a terminal |
| `--timeout <seconds>` | integer, 0–3600 | `600` | Drain the running service before activating the installed update or the rollback |
| `--force` | flag | `false` | Explicitly permit interruption during update or rollback activation |

Exit 1 on `quarantined`, `busy`, `cancelled`, `checkFailed`, `downloadFailed`, `hashMismatch` or
`replaceFailed` (`UpdateResult`, `provider-swift/Sources/ProviderCore/Update/SelfUpdater.swift`), and with
`--check-only` on `checkFailed` (`UpdateCheckResult`).

A `downloadFailed` or `replaceFailed` on a nearly full disk adds a line with the space free on the home volume and
about what the update needs, twice the running app's size plus 512 MiB for the download and its unpacked copy, in
decimal GB as macOS's storage settings show it (`Update.lowDiskLines`; the app is the one the running CLI resolves
into through the install's `bin/` link, optionally via `/usr/local/bin/`, `Update.appBundle(containing:)`). With more
free, or outside an app bundle, the
failure prints as before:

```text
failed to replace binary: process exited 1
This Mac's disk is nearly full: 1.8 GB free, and an update needs about 2.4 GB (the download and its unpacked copy). Free some space, then run `darkbloom update` again.
```

The release check, with or without `--check-only`, waits at most 15 s for each
answer and makes up to 3 tries while a try fails on the way: no answer in time,
a connection lost or refused, a name that didn't resolve, no network, a TLS
handshake that broke off. It pauses 0.5 to 1 s, then 1 to 2 s between tries. An
answer is final, a refusal (an HTTP error, a release for another platform)
included (`ReleaseCheck`). A check that still fails prints, on standard error,
what failed and what to do, and nothing is downloaded. Only a check that got no
answer points at the network (`UpdateCheckFailure`, `Update.checkFailedLines`):

```text
Couldn't check for updates: api.darkbloom.dev didn't answer within 15 s (3 tries). Nothing was downloaded or changed.
Run `darkbloom update` again in a minute. If it keeps failing, check this Mac's network connection.
```

| The check failed because | Its second line |
|---|---|
| No answer reached this Mac: none in time, a connection lost or refused, a name that didn't resolve, no network, a TLS handshake that broke off | ``Run `darkbloom update` again in a minute. If it keeps failing, check this Mac's network connection.`` |
| The coordinator answered, but not with a release this Mac can use: an HTTP error, an answer that isn't a release, a release for another platform or with a version it can't read | ``The coordinator answered, so this Mac's network connection works. Run `darkbloom update` again later.`` |
| This Mac didn't get as far as asking: its update record (`recovery/state.json`) can't be read, or the coordinator URL isn't one | ``This is on this Mac, not its network connection: fix it, then run `darkbloom update` again.`` |

With `--check-only` the first line ends after the reason and the second names
`darkbloom update --check-only`. The same check runs for the automatic updates
(single Mac and pair), the watchdog, the startup check and `darkbloom doctor`.
A pair's automatic cycle (at its update slot, or catching up with the other
Mac) makes one more round of 3 tries, 60 to 120 s after a first round without an
answer, within the same cycle (`ReleaseCheck.pairCycle`): a failed check there
costs both Macs the slot. Each failed try is logged at info level, in the
process's log (the provider's, the cluster service's, the watchdog's) or on
standard error for this command: which try, how long it took, the error's domain
and code, how it connected (HTTP version, a new or reused connection, direct or
through a proxy, the address reached; `URLSessionTaskMetrics`) and what follows.
It names the coordinator's host, never a URL:

```text
release check: try 1 of 3 to api.darkbloom.dev failed after 15.0 s: NSURLErrorDomain -1001 (h2, new connection, direct, 203.0.113.7:443); asking again in 0.8 s
```

After an install it restarts what serves in the background, as `restart` does:
the saved choice, Only me included (waiting for its local API, not for
authorization). With nothing in the background it says
``Nothing serves in the background now; your next `darkbloom start` serves
v<version>.``, or, beside Only me in a terminal, ``Only me serves in a terminal
now (`darkbloom start --local --here`): press Ctrl-C there, then `darkbloom
start` serves v<version> in the background.`` (`Update.nothingRestartedLine`).
Only me's background service also updates itself, as the network provider
does: a check 5 minutes after it starts, then every 30 minutes; it downloads
while serving, lets your requests finish, then restarts into the release
(`StandaloneServer+AutoUpdate`).

On a `darkbloom cluster` Mac it asks the cluster service to restart into the
release together with the other Mac; for a pair that serves only on its local API
it says it asked for the restart without waiting for the other Mac, and a service
that puts the restart off ends the command with "Not restarted now"
(`ClusterServiceUpdateRequest.restart`). A pair that serves only on its local API,
or a Mac whose cluster service serves alone, doesn't drain for that, so its
service keeps the earlier release while the pair sets itself up again on the
installed one. The first part the service starts from the installed release
(`darkbloom start` or `darkbloom cluster link-follower`, started by the
service) then restarts the service's launchd job once, before it takes a
request, and says so in the part's log: `cluster part: this Mac's cluster
service still runs v<earlier> while v<installed> is installed …`
([the coordinated update](./cluster-always-on.md#the-pairs-coordinated-update)).

Until an installed release is promoted (600 s of fresh heartbeats of it from one
provider process), the watchdog counts a failed start for a crash (the job
loaded and the provider gone through the restart grace) and for a provider that
sends no heartbeat of the release within its startup window,
`max(300, startup_preload_timeout_secs + 180)` s. The window runs from the
release's launch, or from the start of the process launchd runs when the
process it replaced stopped on request
(`WatchdogRecoveryService.startupWindowStart`). Before it exits, a provider
records in `provider-run.json` (beside the daemon state) that `darkbloom stop`
or `restart` stopped it (`lifecycle_command`), or that it restarted itself into
an update or out of a stalled App Attest call (`update`, `stall_restart`); the
next provider keeps that in its own record (`previous_exit_cause`). So
`darkbloom restart`, or `stop` then `start`, gives the new process the whole
window: the restart itself is never a failed start, but the new process still
is one if it sends no heartbeat within it. After a crash, a hang, a power loss
or any other stop (a reboot, a logout, a `kill`, a `launchctl kickstart -k`:
these record `shutdown`, or nothing), the window stays the launch's, whatever
started the provider again; so does it after a `--force` stop that kills the
provider (`ProcessLifecycle.terminate`, 1 s after its SIGTERM) before it records
its stop. Three failed starts restore the kept release and quarantine the new
one
(`UpdateRecoveryState.rollbackThreshold`). On a `darkbloom cluster` Mac its
cluster service supervisor counts them instead
([a rollback on one Mac](./cluster-always-on.md#a-rollback-on-one-mac)).

A release restarted more often than every 600 s is never promoted, and a restart
on request is no failed start, so it stays pending. The watchdog counts each
provider process that sends a healthy heartbeat of it after an earlier one did
(`UpdateRecoveryState.countCandidateRestart`) and, at 5, 10, 20, 40… restarts,
logs in `~/.darkbloom/watchdog.log`:

```text
warning: v0.10.12 restarted 5 times before its promotion: a release is promoted only once one process has served it for 600 s. Something may be restarting the provider: a script, a cron job or a login item
```

`--rollback` cannot be combined with `--check-only`, `--override-quarantine` or
`--coordinator`, and `--yes` applies only to it. It prints the plan (installed
version, restored version, the install generation it records) and asks
`Roll back to vX? [y/N]`. A loaded provider is drained, the layout is swapped
through the watchdog's journaled rollback under the update lease, and the
provider is restarted and the watchdog rearmed, as for an installed update; a
stopped provider, or one stopped while the prompt was open, is only swapped
(`provider-swift/Sources/darkbloom/UpdateRollback.swift`, `UpdateRollback`;
`provider-swift/Sources/ProviderCore/Update/SelfUpdater+Rollback.swift`,
`rollbackPlan`, `rollBackToPredecessor`). The prompt runs without a lock, so
the command decides every check again once it holds the update lease, before
the drain, and again at the swap for what the drain could let change. A
rollback interrupted after its journal was written is finished on the next
recovery pass: it installs the staged copy when intact, otherwise rebuilds it
from the retained predecessor, and records one install generation increase
either way (`UpdateRecoveryStore.recoverInterruptedTransaction`). Over the
swap it holds the cluster service lock, so no cluster service starts, and the
provider instance lock (or leaves it with the drained service process), so no
other provider starts. A pair's coordinated update holds the same lease from
its check through its install, and its cluster service login agent stays
loaded through its restart, so a rollback and a pair update never interleave.
It runs only as the user the provider runs as, not as root. It exits 1 and
changes nothing when
this Mac serves in a `darkbloom cluster` pair (a running cluster service, a
loaded cluster service login agent, or a loaded cluster-member provider job), a
provider runs outside launchd (`darkbloom start --local --here`; in a debug build
also `darkbloom start --foreground`, also when it replaced the service while the
prompt was open) or started after the plan was
shown, the installed release changed after the plan was shown, another update
or recovery holds the lease,
no release is kept for rollback, the installed release is already that
release, the installed `Darkbloom.app` is not the recorded release, or the kept
release fails its hash or signature check (`RollbackRefusal`). On a
`darkbloom cluster` Mac whose app an install outside the updater changed, the
cluster service removed the kept release at its next start, so no release is
kept until the next update
([an install outside the updater](./cluster-always-on.md#an-install-outside-the-updater)). A refusal at
the swap, after the drain, restarts the drained provider on the installed
release; when another provider took the instance lock during the drain, it is
not signalled and the service stays drained. On a `darkbloom cluster` Mac,
stop its cluster service first; once it runs again, the other Mac follows the
rollback to the same release
([a rollback on one Mac](./cluster-always-on.md#a-rollback-on-one-mac)). Steps are in
[installation → Roll back to the previous release](./installation.md#roll-back-to-the-previous-release).
See [installation → Update](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/provider/installation.md).

### `darkbloom enroll` / `darkbloom unenroll`

Darkbloom verifies Macs with App Attest only, on macOS 27 or later. `enroll` is hidden from help but still runs, because older scripts and
the served installer name it. `Enroll.guidance` in `provider-swift/Sources/darkbloom/EnrollCommand.swift`
prints App Attest setup guidance and never contacts the coordinator, writes a
profile or opens Settings. On macOS 26 or earlier it says the Mac cannot serve
until macOS is updated and exits 1. When this install's retired Darkbloom profile
is installed it adds the removal line of `RetiredMDMProfile`
(`provider-swift/Sources/ProviderCore/Diagnostics/RetiredMDMProfile.swift`).
`ProviderOnboardingPolicy` in
`provider-swift/Sources/ProviderCore/Auth/ProviderOnboardingPolicy.swift` owns the
OS choice and its wording; the OS choice never grants serving authorization.

`unenroll` choice 2 (`--keep-serving`) runs `Unenroll.guideRetiredProfileRemoval`
in `provider-swift/Sources/darkbloom/UnenrollCommand+KeepServing.swift`. It needs no
coordinator decision, no privileges and no minimum macOS; the only `profiles`
command the provider runs is the unprivileged `profiles status -type enrollment`
(regression check: `scripts/test-provider-profiles-unprivileged.py`). A server line
with a control or format character is never this install's and is printed escaped. A profile counts as this install's only
when its server is this build environment's coordinator host or another
`*.darkbloom.dev` / `*.darkbloom.ai` host; a configured coordinator URL never adds a
host (`parseMDMEnrollmentStatus` in
`provider-swift/Sources/ProviderCore/Security/MDMEnrollment.swift`). It names the
profile by its display name, "Darkbloom Provider Enrollment"
(`RetiredMDMProfile.displayName`), and the server that `profiles status` reports,
adding "If no profile has exactly this name, remove nothing." It opens System
Settings (`RetiredMDMProfile.openSystemSettings`) unless `--no-open`; you remove the
profile there. An employer's profile or the other install's profile is
never offered, and an unreadable enrollment state opens nothing and exits 1.

| Command | Flag | Type | Default | Effect |
|---|---|---|---|---|
| `enroll` | `--coordinator <url>`, `--config` | (hidden) | — | Accepted for older scripts; ignored |
| `enroll` | `--no-open` | flag (hidden) | `false` | Accepted for older scripts; nothing is opened |
| `unenroll` | `--force` | flag | `false` | Select full exit, stop the service and confirm local-data cleanup without prompting |
| `unenroll` | `--no-open` | flag | `false` | Do not open System Settings |
| `unenroll` | `--keep-serving` | flag | `false` | Select removal of the retired Darkbloom profile; keeps serving, account, keys and data |

### `darkbloom logs`

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--file` | flag | `false` | Tail `~/.darkbloom/provider.log` instead of unified logging |
| `-f`, `--follow` | flag | `false` | Stream new lines |
| `--last <duration>` | `String?` | `nil` | `log show --last <duration>`; with `--follow`, history first then live stream |
| `--debug` | flag | `false` | Include debug-level entries (unified logging only) |
| `-l`, `--lines <n>` | `Int` | `50` | Lines to show; only with `--file` |

Without flags: `log stream --predicate 'subsystem == "dev.darkbloom.provider"' --level info`.

Where `logs` and [`report`](#darkbloom-report) wait for a `log` child to finish, they take its exit from `ProcessExitObserver` (its termination handler), which does not run the calling thread's run loop.

| Flag | Description |
|------|-------------|
| `--coordinator-url <url>` | Override the coordinator WebSocket URL |
| `--model <id>` | Model to serve; repeatable (skips the interactive picker) |
| `--all` | Serve all downloaded models |
| `--idle-timeout <mins>` | Idle-memory policy, saved to `[backend] idle_timeout_mins` (0 = always ready); skips the memory prompt |
| `--foreground` | Run in the foreground (used by launchd; normally implicit). A release build serves the network only in a process Darkbloom's launchd service started (see the `start` options above) |
| `--local` | Only me: serve the local API only, in the background; do not connect to the coordinator. With `--here`, in this terminal |
| `--local-endpoint` | Both, me first (older flag): serve the local API beside the coordinator; Darkbloom requests pause while you use it and for `[local] me_first_idle_minutes` after (`[local] me_first`) |
| `--port <port>` | This Mac's local API port, used and saved (default `[local] port`, else the one this Mac's local API already uses, else the first free from 8001; saved the first time) |
| `--bind <addr>` | Bind address for local modes (default 127.0.0.1) |
| `--no-auth` | Disable local API-key auth (trusted/airgapped only) |

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--last <duration>` | `String` | `24h` | Window of unified logs to collect |
| `--dry-run` | flag | `false` | Print the report; do not upload |

After the model picker, an interactive `darkbloom start` asks how the machine
should treat its memory when nobody is sending requests:

```
Memory when idle
  1) Always ready    No unload just because a model is idle.
                     Memory and model-slot limits still apply;
                     some models may load on request.
  2) Free when idle  Unload after 60 min without requests; reload on demand
                     (~10-30 s cold start). Your Mac gets its memory back.
  3) Custom          Choose the number of idle minutes.
  Choice [2]:
```

Enter keeps the policy already in force (`Free when idle` on a fresh install).
The answer is written to `[backend] idle_timeout_mins` for ordinary coordinator-connected
idle unloading, and Only me's (`StandaloneServer.startIdleUnload`); `--model`/`--all`, `--idle-timeout`, non-interactive runs and the
launchd relaunch never prompt. Autopilot enrollment also skips this prompt and
preserves the saved policy. See [`darkbloom idle`](#darkbloom-idle).
Every `darkbloom start` mode preloads selected models with the default
`startup_preload = true`, regardless of the idle-memory policy. A scheduled
provider begins this loading at the window opening, not beforehand.
A coordinator-connected provider prioritizes previously loaded models and
defers registration for up to `startup_preload_timeout_secs`; Only me
(`--local`) finishes preloading before it listens. An explicit `[backend]
preload_models` list takes precedence. The slot limit and available memory
can leave models to load on a later request. `startup_preload = false`
disables preloading in either mode. The one-token `startup_selftest` and
`startup_selftest_fail_closed` settings apply only to coordinator-connected
startup; `--local` does not run a synthetic decode.

Enrolled Autopilot can advertise more cached models than the saved serving
selection. `startupPreloadPlan` preserves saved explicit or implicit preferences;
that larger inventory does not replace `enabled_models`/`preload_models` or ask
startup to load every advertised model
(`provider-swift/Sources/ProviderCore/ProviderLoop+StartupPreload.swift`, `startupPreloadPlan`).

Examples:

### `darkbloom autoupdate <action>`

| Positional | Type | Default | Effect |
|---|---|---|---|
| `action` | `String` | — (required) | `enable`/`on`/`true`, `disable`/`off`/`false`, or `status`; anything else exits 1 |

Writes `provider.auto_update` to the config file under the shared config lock,
reloading the file before saving so a concurrent live switch's model selection
is retained.

### `darkbloom autopilot`

Experimental enrollment for the verified downloaded network inventory; off by default.
Opt-in records interest/consent for the default shadow rollout, not active
memory-residency control.
Source: `provider-swift/Sources/darkbloom/Autopilot/AutopilotCommand.swift` (`Autopilot`) and
`provider-swift/Sources/darkbloom/Start/StartCommand+Autopilot.swift` (`saveAutopilotEnrollment`).
Every subcommand accepts `--config`.

| Command / option | Effect |
|---|---|
| `status`, `status --json` | Configured consent and fresh daemon state, including selected/ready models and transition result. `Also downloaded` lists the verified downloaded catalog builds the running provider adds to the Autopilot set; `Downloads` shows whether Autopilot downloads are on, their limits, the models and GiB Autopilot downloaded that are still on disk, and free disk (`downloads` and `download_usage` in JSON) |
| `enable` | Discover/verify all eligible downloaded network builds and safely save experimental enrollment; normal startup selector, verification adds no downloads, default shadow mode is inactive, and an already-enrolled provider's pause is preserved |
| `models` | Explicitly refresh the recorded cached network inventory through discovery, verification and safe drain/restart; normal startup selector and no implicit resume |
| `pause`, `resume` | Runtime participation update; pause preserves ready models and blocks new demand-based changes. Resume follows the coordinator's current mode and never promotes shadow to live. Retired, unadvertised residents may still unload when unpinned and unused |
| `pin MODEL_ID...`, `unpin MODEL_ID...` | Live unload protection during active control, explicit pause or an accepted operation; pins must belong to the selected set |
| `downloads enable [--max-storage-gb N] [--max-models N]` | Turn Autopilot downloads of catalog models on your behalf back on and set limits (on by default while enrolled). Each run replaces both limits: an omitted flag means no limit; on an interactive terminal without flags it asks for both, and a blank answer means no limit. Writes `[backend.autopilot_downloads]` and never changes consent ([configuration](../reference/configuration.md#provider-model-selection)) |
| `downloads disable` | Stop Autopilot downloads; models it downloaded stay on disk and in the Autopilot set |
| `disable` | Revoke new commands and restore the saved idle policy after any accepted operation finishes |
| `start --autopilot`, `start --autopilot --all` | Explicit scripted enrollment of all verified eligible downloaded network builds; `--all` cannot include arbitrary local/off-catalog models |
| `start --no-autopilot` | Explicitly save the ordinary idle-policy mode |

Every normal interactive `start` that serves the Darkbloom network asks about
experimental Autopilot again, explicitly naming shadow mode as not activated and
a later live rollout. Autopilot is for the Darkbloom network: Both, me first
never asks and keeps the saved answer (`resolveAutopilotChoice`), and
`autopilot enable` enrolls it; Only me has no Autopilot, and there
`autopilot enable` (`start --autopilot`) is refused with
`Autopilot requires a network provider. Nothing was saved.` The question's
first default is No (`[y/N]`); later prompts use the saved choice (`[Y/n]` when
enrolled). Enter keeps that default. Explicit enrollment flags and automatic
restarts do not prompt. Both answers follow the ordinary model picker and
idle-policy prompt. Yes records consent, not activation; the normal selector may
download models the operator explicitly chooses.
It discovers all already-downloaded active network-supported catalog models and
verifies their manifest or matching registry weight hash. Arbitrary local,
off-catalog, retired, ineligible, malformed, stale or unverified builds are excluded;
verification failures warn and skip the build. Empty eligible inventory fails
before persistence, drain or restart; verification adds no downloads.
The normal selector saves the chosen startup models and idle policy. Enrollment
itself leaves other preferences unchanged; explicit `--idle-timeout` remains a
requested override. Autopilot does not change residency in the current shadow
rollout. Live rollout can later choose cached models for utilization, not an
earnings guarantee.

Discovery filters empty or over-`256`-UTF-8-byte IDs before verifying builds.
Inventory validation deduplicates and sorts the verified result, then requires
`1...256` approved IDs through the shared `ModelAutopilotSettings.hasConsent`
predicate before persistence or drain (`validatedAutopilotSelection`,
`verifiedAutopilotInventory` in
`provider-swift/Sources/darkbloom/Start/StartCommand+Autopilot.swift`). Invalid
bounds fail without stopping the existing daemon or installing a replacement.

The recorded inventory is an exact-build allowlist. Ordinary starts with saved
enrollment validate all recorded IDs before persistence or drain, and nothing a
start does shrinks consent. A recorded build that is on disk and eligible but whose
write lease another process holds now (a download or update in progress) is kept
unchanged and named, and the start goes on while another recorded build verified.
A build that fails its check (corrupt, unreadable, not the catalog's build, or a
manifest error), a missing or ineligible build, or no verified build at all, fails
the start. The saved selection never grows by itself, but
with saved consent the running provider adds every verified catalog build in
the cache, including builds Autopilot downloads on the operator's behalf and
verified coordinator-desired replacements, to the Autopilot set it reports
([Autopilot set](../architecture/model-autopilot.md#the-autopilot-model-set)).
Explicit `--autopilot`, `enable` or `models` refreshes eligible cached inventory
without downloading and may exclude/prune failed or ineligible builds.
`saveAutopilotEnrollment` retains `paused` when consent already exists, including
ordinary starts and explicit refresh/`enable`; only `resume` resumes that
enrollment. New or previously disabled enrollment starts unpaused.
While enrolled, `darkbloom switch`
returns a busy receipt with that guidance; disable Autopilot to use manual switching. Optional MTP may fall back to
target-only serving without an Autopilot download. Files stay on disk.

A valid shadow lease produces `shadow`, explicitly not activated, with
`active=false` and `observe_only=true`. `waiting` means no valid lease is
acknowledged. Consent and shadow control retain ordinary loading and idle behavior.
Only a matching live lease after an operator permits live rollout and selects
the verified machine can produce `active`; providers have no shadow/live mode
command. The coordinator-issued `Machine ID` in `darkbloom status` is the cohort
selector, not a provider connection ID or serial. An unselected machine stays
shadow even when other machines are live. `paused` retains ready
models; `recovering` means an accepted transition is still settling. Policy changes
are consumed at the next capacity poll. `models` uses the existing safe restart.
See [architecture](../architecture/model-autopilot.md) and
[operator procedures](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/operations/model-autopilot.md).

## `darkbloom beta`

| Subcommand | Flag / positional | Type | Default | Effect |
|---|---|---|---|---|
| `list` (default) | `--json` | flag | `false` | Table or JSON of every feature with `on`/`off`/`auto` |
| `status` | `[feature]` | `String?` | all | Details for one or all features |
| `enable` | `<feature>` | `String` | — | Write the feature's config key on |
| `disable` | `<feature>` | `String` | — | Write it off |

Feature ids and semantics: [beta features](./beta-features.md).

## `darkbloom config-schema`

Read-only schema introspection for the three reviewed provider switch
registries: `Qwen4KillSwitches.all`, `Gemma4KillSwitches.all` and
`BetaFeatures.all`. It projects them into one versioned catalog
(`darkbloom_provider_switch_schema_v1`) and changes no setting; the matrix in
[provider switch schema](../reference/provider-switch-schema.md) is generated
from it. LaunchAgent passthrough-only switches (for example
`DARKBLOOM_PREFIX_CACHE`, `DARKBLOOM_CBV2_MTP`),
`Gemma4KillSwitches.ignoredServingProfileKeys` and beta environment
alternatives are outside this schema.

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--format <markdown\|json>` | enumeration | `markdown` | Print the switch matrix or the versioned JSON document |
| `--validate` | flag | `false` | Check schema invariants; exit non-zero and list every violation |

### `darkbloom fan`

| Subcommand | Flag | Type | Default | Effect | Needs `sudo` |
|---|---|---|---|---|---|
| `status` (default) | `--json` | flag | `false` | Helper install/load state, policy, temperatures | no |
| `diagnose` | `--json` | flag | `false` | Fans and GPU sensors detected | no |
| `enable` | `--speed <pct>` | `Double` | `80` | Target, % of each fan's maximum; `60`–`90` accepted | yes |
| `enable` | `--temperature <C>` | `Double` | `45` | Engage threshold; release is `--temperature − 5` | yes |
| `configure` | `--speed <pct>` | `Double?` | `nil` | Change speed only | yes |
| `configure` | `--temperature <C>` | `Double?` | `nil` | Change threshold only; at least one of the two is required | yes |
| `disable` | — | | | Restore automatic control; keep the helper installed | yes |
| `uninstall` | — | | | Restore automatic control; remove helper and LaunchDaemon | yes |
| `test-lease` (**debug builds only, hidden**) | `--seconds <n>` | `Int` | `30` | Hold a provider activity lease for 1–300 s | no |

## `darkbloom idle`

Manage the idle-memory policy: whether a model stays loaded while the machine
receives no requests, or is unloaded to give the memory back and reloaded on
demand. The single source of truth is `[backend] idle_timeout_mins` in
`provider.toml` (0 = always ready); `darkbloom start`'s memory prompt and
`--idle-timeout` write the same key, and the launchd plist never carries it.

```bash
darkbloom idle status                 # current policy and where it is set (default)
darkbloom idle keep-loaded            # always ready: no idle timeout
darkbloom idle unload-after <minutes> # free when idle: unload after N idle minutes (1..10080)
```

| Policy | `idle_timeout_mins` | Effect |
|--------|---------------------|--------|
| Always ready | `0` | Turns off the idle timeout. Memory and model-slot limits still apply. |
| Free when idle (default) | `60` | A model with no requests for 60 min is unloaded; the next request reloads it (~10-30 s cold start) |
| Custom | `N` | Same as above with an `N`-minute window |

Changes are saved with the same locked read-modify-write as `darkbloom beta`
and take effect after `darkbloom restart`. The provider reports the policy in
its heartbeat (`idle_unload_mins`) so the dashboard shows an empty slot as
"sleeping, wakes on demand" rather than as a fault. `--json` prints the policy
machine-readably.

## `darkbloom addon`

Operator debugging of [add-on holds](../architecture/addon-hold.md): inspect,
place or release the hold a local add-on uses while its VMs run. The commands
reach the running provider through its owner-only lifecycle mailbox, bound to
the live process identity; add-ons themselves use the
[local socket](../reference/addon-hold-ipc.md).

```bash
darkbloom addon [status]
darkbloom addon hold [--lease-seconds <30...600>]
darkbloom addon release [--force]
```

| Subcommand / flag | Default | Effect |
|---|---|---|
| `status` | default subcommand | Active holds (add-on, `draining` or `held`, start time, lease) and whether an add-on holds the machine lock |
| `hold --lease-seconds <n>` | `600` | Hold as add-on `operator`, exactly like an add-on: admission closes, accepted work finishes (up to 120 s), every model unloads. Repeating renews the lease |
| `release` | — | Release every active hold; the provider serves again at once on the same connection |
| `release --force` | `false` | Release even while an add-on holds the machine lock, so its VMs may still be using memory |

Without `--force`, `release` refuses while the machine lock is held. A provider
without add-on support (older, or an Only me `--local` server) is refused
before anything is sent. The command waits up to 10 seconds for the provider's
answer. `darkbloom status` prints `Not serving: held by add-on …` while held.

`hold` and `release` can also be scripted as a pause and resume (for example from
a macOS Shortcut) that keeps the provider connected instead of using `stop` and
`start`. `hold` closes admission and starts an asynchronous drain. After
120 seconds the provider cancels remaining network requests. It tries to
unload every model; a faulted model can stay resident. Check
`darkbloom addon status` rather than treating a successful command as proof of free memory.
Rerun `hold` before expiry for a longer pause. `release` ends **all** active holds,
including other add-ons’ holds, subject to the machine-lock check above.
When serving resumes, models can load again on the same connection. Code:
`provider-swift/Sources/darkbloom/AddonCommand.swift` (`Addon`),
`provider-swift/Sources/ProviderCore/Addon/ProviderLoop+AddonHold.swift`
(`handleAddonControl`).

## `darkbloom sandbox`

Set up and manage [Darkbloom Sandbox](./sandboxes.md) on this Mac: approved
GitHub Actions jobs in Linux and macOS VMs, run by the separately installed,
closed-source add-on `DarkbloomSandbox.app` in `~/DarkbloomSandbox`. Every
subcommand runs the add-on's own command; only `setup` contacts the sandbox
service, to download the add-on release, which it verifies before it runs
anything from it. Code:
`provider-swift/Sources/darkbloom/Sandbox/SandboxCommand.swift` (`Sandbox`).

```bash
darkbloom sandbox [status [--json]]
darkbloom sandbox setup [--yes] [--no-browser] [--linux-slots <n>] [--macos-slots <n>] [--disk <volume>]... [--wait-ready] [--server <url>]
darkbloom sandbox pause | resume
darkbloom sandbox logs [-f] [-n <lines>]
darkbloom sandbox uninstall [--yes]
```

| Subcommand / flag | Default | Effect |
|---|---|---|
| none, `status` | — | One screen: the state, what it means for inference, free slots, images, host, last update check and console. Without the add-on: what sandboxes are and how to set them up. `darkbloom sandbox --help` shows the group's help |
| `status --json` | `false` | The add-on's `status --json` output, unchanged. Without the add-on, a schema 1 `not_installed` document; an add-on that cannot answer exits `1` |
| `setup` | — | Check, explain, confirm, install and summarize; see [Setup](#setup) |
| `setup --yes`, `-y` | `false` | Skip the confirmation |
| `setup --no-browser` | `false` | The installer does not open the approval page; open the printed link |
| `setup --linux-slots <n>`, `--macos-slots <n>` | what fits the Mac | Jobs at a time: Linux `0`–`16`, macOS `0`–`2`; both `0` is refused. The plan and the install take a chosen count as it is; setup shows it as `(your choice)` |
| `setup --disk <volume>` | none: the internal disk | Repeatable. A work disk for the VM images and jobs, such as `/Volumes/FastSSD`; `~` keeps the internal disk as well. Setup makes each path absolute, checks it (see [Setup](#setup)) and passes it on in order. Every release setup installs takes it. The add-on, its settings and logs stay in `~/DarkbloomSandbox` |
| `setup --wait-ready` | `false` | The installer waits until the images are downloaded and the Mac takes jobs |
| `setup --server <url>` | `https://api-sandbox.darkbloom.dev` | Where the add-on release comes from: an `https` URL without credentials, query or fragment. Its releases must still verify under the release keys the CLI pins |
| `pause` | — | `darkbloom-sandbox pause`: running jobs finish, no new jobs; then prints how many still run |
| `resume` | — | `darkbloom-sandbox resume` |
| `logs` | `-n 50` | `tail` of `~/DarkbloomSandbox/agent/agent.log`; `-f`/`--follow` runs `tail -F`; `-l` is the same as `-n`/`--lines` |
| `uninstall` | — | Says what stops (running jobs end unpaid), asks, then runs `darkbloom-sandbox uninstall --yes` with the terminal. `--yes`/`-y` skips the question; without a terminal it is required |

### Ctrl-C

`logs`, `uninstall`, the plan and install steps of `setup`, and `status` for an
add-on older than `status --json` run a command and wait for it. Foundation
starts that command in a process group of its own, which the terminal's Ctrl-C
does not reach, so the CLI passes Ctrl-C on: SIGINT goes to the command's
process group, as the terminal would send it, and the CLI reports how the
command ended (`logs -f` and `setup` exit `130`). A second Ctrl-C while
the command still runs sends SIGKILL to that group, so a command that ignores
Ctrl-C cannot hold the terminal; the CLI reports that as a stop by Ctrl-C too.
SIGTERM sent to the CLI goes to the command
(`provider-swift/Sources/darkbloom/Sandbox/SandboxChildProcess.swift`,
`SandboxChildProcess`).

### Setup

1. **Waitlist.** Setup refuses `sudo`. A first setup then asks the coordinator of `provider.toml`
   whether Darkbloom approved this account from the `sandbox` waitlist
   (`GET /v1/waitlists/sandbox` with the `darkbloom login` token) before it
   checks or installs anything. Approved, or a coordinator without that
   waitlist (it answers `404`, as one without waitlists does): setup goes on.
   Not on the waitlist: setup offers to join it (`--yes` joins without asking)
   as [`darkbloom waitlist sandbox`](#darkbloom-waitlist) does, with the body
   `{}`, and then treats the join's answer the same way; declined, or without
   a terminal and without `--yes`, it prints the join command and stops.
   Waitlisted or revoked: setup shows the status and stops. Not logged in
   (`401`) or refused (`403`): setup says to run `darkbloom login` and stops.
   No usable answer (unreachable, a 10-second timeout, or any other answer):
   setup says why, says to check the network and run it again, and stops. A
   `404` prints `<coordinator> has no Darkbloom Sandbox waitlist; going on.`
   first. Its lines name the waitlist by the coordinator's `title`, and
   `Darkbloom Sandbox` when there is no answer. Each stop exits `1`; a setup
   that continues, repairs or updates an installed add-on does not ask
   (`provider-swift/Sources/darkbloom/Sandbox/SandboxSetupCommand.swift`,
   `SandboxSetupFlow.requireApproval`; the outcomes are
   `provider-swift/Sources/darkbloom/Waitlist/FeatureWaitlistGate.swift`,
   `FeatureWaitlistGate`, which [`darkbloom cluster`](#the-cluster-waitlist-gate)
   shares).
2. **Check.** Prints chip, macOS, desktop session, network, power and sleep
   in the `doctor` style (`[PASS]`, `[WARN]` with a `↳ fix:` line, `[FAIL]`). A
   refusal (table below) prints `Not eligible` and stops before anything is
   downloaded
   (`provider-swift/Sources/darkbloom/Sandbox/SandboxEligibility.swift`,
   `SandboxEligibility`; measurements in `SandboxHostProbe`).
   With `--disk`, one `Work disk` line follows per disk, from `statfs` on the
   path (or its nearest existing parent). A path under `/Volumes/<name>` must be
   on the volume mounted there, and the volume must be APFS with ownership on.
   A disk that fails stops setup before anything is downloaded, with the fix:
   for ownership off, the exact command, such as
   `sudo diskutil enableOwnership /Volumes/FastSSD`. At a prompt and without
   `--yes`, setup then asks `Turn ownership on for /Volumes/FastSSD now?`
   (default no). On yes it runs that command in the terminal's foreground
   process group, so sudo asks for the password itself; the CLI never reads it.
   Then setup checks the disk again. If the command fails, setup prints
   `Ownership is still off on …` and stops. With `--yes` or without a terminal,
   setup prints the command and stops. Setup never formats a drive. The
   installer checks each disk again by the add-on's own rules (local, writable,
   not a disk image)
   (`provider-swift/Sources/darkbloom/Sandbox/SandboxWorkDisk.swift`,
   `SandboxWorkDisk`).
3. **Download and verify.** Setup runs nothing from the service until the
   release passes every check below
   (`provider-swift/Sources/darkbloom/Sandbox/SandboxBootstrap.swift`,
   `SandboxBootstrap`). A failed check prints why and that nothing changed,
   and exits `1` (`2` for macOS).
   - **Manifest.** `GET <server>/v1/addon/install`, the release the service
     names for new Macs; on `404`, `GET <server>/v1/addon/release`, the newest.
     `409` (releases held) stops setup. A response must be HTTP 200 over
     `https`, after redirects only to `https`, and at most 48 KiB. The
     manifest is a signed `addon_release` document: its Ed25519 signature over
     `darkbloom.sandbox.v1`, `addon_release`, its key ID and the payload bytes,
     separated by NUL bytes, must verify under a release key the CLI pins, and
     its payload, decoded strictly, must name the bundle `io.darkbloom.sandbox`
     and the team `SLDQ2GJ6TL`
     (`provider-swift/Sources/darkbloom/Sandbox/SandboxRelease.swift`,
     `SandboxRelease`). The keys are a rotation list in the add-on's
     `release-keys.json` format, by key-ID prefix: production's
     (`prod-addon-release-<n>`, `prod-k8s-addon-release-<n>`) in every build,
     development's as well in dev and staging builds
     (`provider-swift/Sources/darkbloom/Sandbox/SandboxReleaseKeys.swift`,
     `SandboxReleaseKeys`). A build that pins no key refuses setup.
   - **Version.** The release must be 1.3.8 or later, the oldest the sandbox
     service places jobs on, and not older than the add-on app installed in
     `~/DarkbloomSandbox/app`. When it is older, setup takes the newest
     release only if that is the installed version, and otherwise stops. This
     Mac's macOS must be at least the release's `minimum_macos`.
   - **Archive.** `GET <server>/v1/addon/releases/<version>/DarkbloomSandbox.zip`,
     redirects only to `https`, is streamed into a `0600` file in a new `0700`
     directory. A byte past the manifest's size stops the download, and the
     size and SHA-256 must equal the manifest's before `ditto` unpacks it.
   - **App.** `DarkbloomSandbox.app` must pass a strict check of its code
     signature and nested code against the add-on's designated requirement
     (Developer ID, identifier `io.darkbloom.sandbox`, team `SLDQ2GJ6TL`;
     `provider-swift/Sources/ProviderCore/Addon/AddonPeerPolicy.swift`,
     `AddonPeerPolicy.sandbox`), its main executable must be
     `Contents/MacOS/darkbloom-sandbox`, and its SHA-256 code directory hash
     must be the manifest's agent build (`SandboxAppSignature`).

   The plan and the install then run the app's own installer,
   `DarkbloomSandbox.app/Contents/MacOS/darkbloom-sandbox install --manifest
   <the verified manifest> --server <server>`, which verifies the manifest
   again under the keys the app pins
   (`provider-swift/Sources/darkbloom/Sandbox/SandboxInstaller.swift`,
   `SandboxInstaller`). The directory is removed when setup ends.

   **Drive choice.** On a first setup without `--disk`, at a prompt and
   without `--yes`, setup lists the drives that can take the VM images and
   jobs, under `Where the VM images and jobs go`:
   `1) This Mac's internal disk`, then one line per drive with its free space,
   and a note when its ownership is off. A drive is listed when it is mounted
   at its own `/Volumes/<name>`, shows in Finder, is local, writable and APFS,
   and has room for its floor (a tenth of the drive, 50 to 100 GiB) plus a
   Linux job and its images (34 GiB). Setup asks `Choose 1-N [1]:`;
   Enter or the end of input keeps the internal disk, and any other answer
   that is not a listed number asks again. A chosen drive gets the `Work disk`
   check above (with the ownership offer) and goes to the plan and the install
   as one `--disk`. The plan's lines then follow under `The add-on's plan for
   this Mac`.
4. **Plan.** The app's installer runs with `--plan --json-progress` and the
   owner's slot options, without `--yes` and with stdin closed. It checks the
   release again, runs the add-on's own checks and sizing, installs nothing
   and prints one [`plan` event](#installer-progress-events). The CLI prints
   the plan's CPU, memory and disk lines, such as `Disk: 157 GiB free; 100 GiB
   stays free for you; Linux images 4 GiB + 30 GiB per Linux job; macOS images
   46 GiB + 40 GiB per macOS job`, then a verdict and the jobs this Mac can run
   at a time (`SandboxSizingPlan`). Ctrl-C or a signal during the plan stops
   setup. A failed plan or a run without a `plan` event gets the CLI's
   fallback estimate instead, after an `[INFO] Sizing` line
   (`SandboxEligibility.estimatedPlan`). The add-on's rules as of 1.1.1, which
   the fallback repeats:

   | Rule | Value |
   |---|---|
   | Kept for the owner | A quarter of the cores (at least 2) and of the memory (at least 8 GiB) |
   | Kept for inference | Another quarter of the memory, when the provider runs or its add-on socket exists |
   | Linux job | 4 cores, 16 GiB and a 30 GiB scratch disk; at most 16 |
   | macOS job | 8 cores, 16 GiB and a 40 GiB disk budget; at most 2, macOS's limit, which counts the owner's own macOS VMs |
   | Order | Linux, macOS, Linux, macOS, then Linux only, while cores, memory and disk last |
   | Free-space floor | A tenth of the home folder's volume, between 50 and 100 GiB, stays free |
   | VM images | Charged with a platform's first job: Linux 4 GiB, macOS 46 GiB; nothing once installed |
   | Most requested macOS size | 12 cores and 32 GB: reported as fitting when 12 cores and 32 GiB are left for jobs, which takes 16 cores and about 64 GB beside inference |
   | Refused | Not Apple silicon, macOS before 27, no network, or this user not logged in at the Mac's desktop (`/dev/console` owner), where the add-on runs |
   | Warned, not refused | Wi-Fi, a laptop on battery, system sleep on the power adapter (`pmset -g custom`; `SleepDisabled 1` counts as off) |

   Examples: 16 cores and 128 GB run 1 Linux and 1 macOS job; 12 cores and
   32 GB run 1 Linux job; 8 cores and 16 GB are not eligible. With 157 GiB free
   on a 1858 GiB volume, 100 GiB stays free and the other 57 GiB hold the Linux
   images and one Linux job: 1 Linux job, no macOS job. When no job fits, the
   verdict gives the plan's message and the GiB to free for one Linux job and
   for one macOS job, and setup stops before installing.

   When the add-on's plan gives macOS no job and its `macos_limit` names disk,
   setup prints one more line under the verdict
   (`SandboxSizingPlan.freeSpaceNote`): the plan's free space is what `df -h ~`
   shows as Avail; Finder also counts purgeable space, which macOS frees only
   when it needs to (restarting, or removing Time Machine local snapshots, which
   `tmutil listlocalsnapshots /` lists, frees it now); then
   `A macOS job needs about N GB more`. N is `diskShortfall` for a macOS job
   beside the plan's slots: the floor, the disk the plan's slots take (each
   platform's images with its first slot, one job's disk per slot) and a macOS
   job with its images, less the free space, in GiB rounded up, which the CLI
   writes as GB like its memory figures. With 210 GiB free and 3 Linux jobs
   planned, a lone macOS job would fit above the floor, but beside the Linux
   jobs it needs about 70 GB more. When no job fits, N equals the verdict's GiB
   for one macOS job. The fallback estimate gets no such line.
5. **Confirm.** Explains that inference pauses while a job runs, that each job
   pays its price minus a 10% fee into the Darkbloom balance, the VM images and
   the one browser approval, then asks `[y/N]`. `--yes` skips it; without a
   terminal and without `--yes`, setup stops before installing.
6. **Install.** The app's installer runs with `--json-progress --yes` and the
   owner's `--no-browser`, `--wait-ready` and slot options and each
   `--disk <path>`, with stdin closed. Setup renders its own lines for the
   first two stages (this Mac, and the release it verified), then the
   installer's stages as [progress events](#installer-progress-events).
7. **Summarize.** Reads `status --json` again: the state, the jobs at a time and
   the next commands.

While the installer runs, Ctrl-C goes to the installer, not the CLI, and setup
exits `130`; an enrollment waiting for approval goes on. With add-on 1.1.2 and
later, whose approval and waitlist events say `background: true`, the wait
also survives a restart and the Mac enrolls by itself, so the window can close:
setup says so and points at `darkbloom sandbox status`. With an earlier add-on,
a rerun follows the waiting enrollment, and a restart ends the wait, so setup
must run again.
A failed installer's exit status becomes the CLI's, after the stage marked ✗,
its `failed` message and the last lines of its stderr that do not repeat it.

Rerunning `setup` decides from the add-on's answer
(`provider-swift/Sources/darkbloom/Sandbox/SandboxSetupCommand.swift`,
`SandboxSetupPlan`):

| Add-on answer | `setup` |
|---|---|
| No add-on, or `not_installed` | A first setup: check, plan, explain, confirm, install |
| `waiting_for_approval`, `waitlisted`, `enrolling` | Runs the installer again to continue, without the check or the question |
| `stopped`, `error`, no answer within 10 s, a failed status, an add-on older than `status --json` | Runs the installer again to repair or update the add-on |
| `ready`, `running`, `paused`, `downloading_images`, `updating`, an unknown state | Reports the state, then checks the plan again (below); with `--linux-slots`, `--macos-slots` or `--disk` it runs the installer to apply them, without the plan, after the `Work disk` lines. The report offers `--disk` only when the add-on's `status --json` has a `disks` member |

On a Mac that is set up, after the report, setup downloads and verifies the
release and runs its installer's plan as for a first setup, which changes
nothing, and compares the plan's `linux_slots` and `macos_slots` with the
installed `slots.linux.total` and `slots.macos.total` (`SandboxSlotChange`):

| Case | `setup` |
|---|---|
| Same counts, no plan (a failed plan, or a run without a `plan` event), a plan without a job, no `slots` in the status, or a release that could not be downloaded or failed a check | Today's report exactly: the state, then `To change how many jobs run at a time: darkbloom sandbox setup --linux-slots <n> --macos-slots <n>`, without the free-space line; a release that could not be used adds why it could not check |
| `jobs_running` above `0` | No plan: the add-on's installer refuses a slot change while jobs run (exit `4`; the CLI never passes `--force`), and their disk would shrink the plan. Setup says to run it again once they finish |
| Different counts, at a terminal | The plan's CPU, memory and disk lines and the free-space line when it applies, then `This Mac now fits <L> Linux + <M> macOS (installed: <l> Linux + <m> macOS). If a job is running, the installer refuses and changes nothing. Apply? [Y/n]`. Yes or an empty answer runs the installer with the plan's counts as `--linux-slots` and `--macos-slots`; no prints the command that applies it |
| Different counts, `--yes` or no terminal | The same lines, then `This Mac now fits …` without the question. Applies the plan only when it adds slots and removes none; otherwise prints `Not applied` and the command that applies it, and exits `0` |

A platform missing from `slots` counts as `0`: the add-on configures and
reports only platforms with a slot. When the installer finds that a job
started since the status, it refuses with exit `4` and changes nothing; setup
prints the exit `4` advice below and exits `4`.

### Installer progress events

These are the add-on's command contract as of add-on 1.0.1 (schema 1): new
fields and events may appear without a new schema, so unknown ones are
ignored; other stdout lines show as text, and stderr is kept for the error
report (`provider-swift/Sources/darkbloom/Sandbox/SandboxSetupProgress.swift`,
`SandboxInstallerEvent`, `SandboxSetupRenderer`). With `--json-progress` the
installer writes one object per line: `{"schema":1,"event":"stage","stage":…,
"step":n,"steps":8,"status":…,"message":…}` with the stage's own fields beside
them, and a successful run ends with one `{"event":"summary",…}`.

With `--plan --json-progress` (add-on 1.1.1) the installer exits 0 after one
`{"schema":1,"event":"plan",…}` line. The CLI reads `message`, `linux_slots`,
`macos_slots`, `linux_automatic`, `macos_automatic`, `linux_limit`,
`macos_limit`, `free_bytes`, `floor_bytes`, `linux_images_bytes`,
`macos_images_bytes`, `linux_slot_bytes`, `macos_slot_bytes`, `cores`,
`cores_kept`, `memory_bytes`, `memory_kept_bytes` and `provider_memory_bytes`
(`SandboxSizingPlan`), and from `disks` (releases with work disks) each
entry's `path`, `root_volume`, `free_bytes`, `floor_bytes`, `linux_slots` and
`macos_slots`. When the plan uses an external disk or more than one disk, an
`[INFO] Work disk` line per disk follows the `Disk` line, such as
`/Volumes/FastSSD: 900 GiB free; 93 GiB stays free; 2 Linux jobs, 1 macOS job`.
It ignores `root`, `volume_bytes` and unknown members. A line with another
schema or without one of the numbers is not a plan. With `--disk`, a failed plan
(exit `2` when the installer refuses a disk) stops setup with the installer's
last stderr lines and its exit status, since the CLI's estimate knows no work
disks; without `--disk`, setup falls back to the estimate as before.

| `status` | Meaning | The CLI |
|---|---|---|
| `started` | A stage begins; `message` is its title | The stage becomes the running line |
| `progress` | Something while the stage runs | The approval link and code or the waitlist print at once; download progress updates the running line; another `message` prints under the stage when it ends |
| `done` | The stage ended; `message` is its one-line result | `✓ Title`, then the stage's messages |
| `failed` | The last event of a failed run; `message` and `exit_code` | `✗ Title` and the message; stderr lines that only repeat it are dropped |

| `stage` | Line | Fields the CLI reads |
|---|---|---|
| `checking_mac` | Checking this Mac | — |
| `verifying_release` | Verifying release | — |
| `installing` | Installing | — |
| `waiting_for_approval` | Waiting for approval, or waiting for Darkbloom to approve the account | `progress` with `user_code`, `verification_uri`, `verification_uri_complete` (or `null`) and `browser_opened`; `progress` with `waitlisted: true`; on both, `background` (add-on 1.1.2 and later; absent or not a boolean reads as `false`) |
| `enrolled` | Enrolled | — |
| `starting` | Starting | — |
| `downloading_images` | Downloading images N% | `progress` (0 to 1) with `--wait-ready` |
| `ready` | Ready | — |
| another | its `started` message | — |

`background: true` on the approval or waitlist event says that the wait goes on
without the installer, also across restarts, and that the Mac enrolls by itself
once approved (`SandboxSetupRenderer.waitsInBackground`). The waitlist text
under the approval link then says that the window can close, that this Mac
keeps waiting and enrolls by itself once the account is approved, and that
`darkbloom sandbox status` shows where it is. Without it, the text says to leave
setup running, or to press Ctrl-C and run `darkbloom sandbox setup` again later.
The wait counts as over once the `enrolled` stage is `done`.

The summary's `slots` (`linux`, `macos`: `count`, `automatic`, `limit`) and
`console_url` feed the setup summary. On a terminal the running stage is the
last line, with a spinner, and turns into ✓ or ✗ when it ends; elsewhere each
stage prints once, when it ends, and `--wait-ready` download progress prints
every tenth.

| Installer exit status | `setup` says |
|---|---|
| `0` | The summary: state, jobs at a time (automatic and the limit, or your choice), next commands |
| `2` | This Mac cannot host Darkbloom Sandbox as it is (the failed stage says why) |
| `3` | Not enrolled: the code was denied or expired, or the waitlist request ended; run `setup` to start again |
| `4` | A job is running, so the installer changed nothing (it refuses rather than waits); run `setup` again when it finishes, `pause` meanwhile. Setup never passes the installer's `--force`, which would stop running jobs, and stopped jobs aren't paid |
| `130` | Stopped; an enrollment waiting for approval goes on, and a rerun follows it. While the Mac waits in the background (`background: true`, not yet enrolled): it keeps waiting, also across restarts, and enrolls by itself; `sandbox status` shows where it is |
| other | Setup did not finish; it is safe to rerun |

### Add-on commands

| Command the CLI runs | By | Bound |
|---|---|---|
| `darkbloom-sandbox status --json` | `darkbloom status`; `status`, `setup`, `pause`, `resume` and `uninstall` | 2 s for `darkbloom status`, 10 s otherwise; SIGKILL after it |
| `darkbloom-sandbox pause`, `resume` | `pause`, `resume` | 60 s |
| `darkbloom-sandbox uninstall --yes` | `uninstall` | none; terminal attached |
| `darkbloom-sandbox status` | `status`, for an add-on older than `status --json` | none; terminal attached |

`status --json` exits `1` when nothing is installed and still prints its
document, so the CLI reads stdout whatever the exit status. `pause` and
`resume` exit `0` (also when already so) and `1` when nothing is installed,
which the CLI reports as not set up. `status --json` (schema 1, every member
present, nullable ones as `null`) is decoded leniently: only an integer
`schema` of 1 or more and a string `state` are required, so older and newer
add-ons still render (`provider-swift/Sources/darkbloom/Sandbox/SandboxAddon.swift`,
`SandboxAddonStatus`).

| Field | Type | Use |
|---|---|---|
| `schema` | integer | `1` |
| `installed` | bool | `false` reads as not set up |
| `version` | string | Shown in the heading |
| `host_id` | string or null | Shown as `Host` |
| `state` | `not_installed`, `waiting_for_approval`, `waitlisted`, `enrolling`, `downloading_images`, `ready`, `running`, `paused`, `updating`, `stopped`, `error` | The heading; another value shows as text |
| `detail` | string | The line under the heading, except for `ready`, `running`, `paused` and `stopped`, where the CLI says what the state means for inference and which command to run |
| `slots.linux`, `slots.macos` | `{"total": n, "free": n}` | Free slots while the agent reports (`ready`, `running`, `paused`, `updating`); a platform without slots is left out |
| `jobs_running` | integer | `running N jobs` |
| `images` | `[{"platform": "linux" \| "macos", "state": "installed" \| "downloading" \| "missing", "progress": 0..1 or null}]` | Images line and the download percentage |
| `accepting` | bool | A ready Mac with `false` shows the add-on's `detail` |
| `last_update_check` | Unix seconds or null (milliseconds and ISO 8601 are read too) | `Updates` line |
| `console_url` | string | `Console` line and the setup summary |
| `disks` | `[{"path", "root_volume", "state", "detail", "free_bytes", "slots": {"linux": {"total"}, "macos": {"total"}}, …}]` (add-on releases with work disks) | The member's presence means the add-on takes `--disk`. When it lists an external drive or more than one disk, one `Work disk` line per disk follows `Images`, such as `/Volumes/FastSSD: online, 812 GiB free; slots: Linux 2, macOS 1`. A disk that is not `online` adds its `detail` in parentheses. An entry without `path` or `state` is skipped |

An add-on that answers with exit status `64` or its usage on stderr predates
the option or action: `status` then shows the add-on's own `status` output,
`pause` and `resume` say to update it with `setup`, and `darkbloom status` says
it is installed.

## `darkbloom waitlist`

Darkbloom opens some features, such as clusters and Darkbloom Sandbox, to the
accounts it approves from a waitlist per feature. A waitlist is per account:
the account joins it and Darkbloom approves the account, not a Mac, so a join
sends nothing about this Mac. The coordinator's catalog is the only list of
waitlists: the CLI asks it which waitlists exist and takes each one's title and
start command from its answer. Bare `darkbloom waitlist` lists every waitlist
and where the account stands; `darkbloom waitlist <name>`, such as
`darkbloom waitlist cluster` or `darkbloom waitlist sandbox`, puts the account
on one and shows where it stands. Admins approve accounts on the coordinator.
Code:
`provider-swift/Sources/darkbloom/Waitlist/WaitlistCommand.swift`
(`Waitlist`, `FeatureWaitlistCommand`, `FeatureWaitlistAccess`),
`provider-swift/Sources/darkbloom/Waitlist/FeatureWaitlist.swift`
(`FeatureWaitlistClient`, `FeatureWaitlists`, `FeatureWaitlistPlace`) and
`provider-swift/Sources/darkbloom/Waitlist/FeatureWaitlistView.swift` (`FeatureWaitlistView`).

```bash
darkbloom waitlist [--json] [--config <path>]
darkbloom waitlist <name> [--json] [--config <path>]
```

| Argument / flag | Default | Effect |
|---|---|---|
| no `<name>` | — | Every waitlist in the coordinator's order: its title and id, its summary and where the account stands (`not joined`, `#<n> in line`, `approved since <day>` with the start command, `not approved`), then `Join one: darkbloom waitlist <name>` while one is not joined |
| `<name>` | — | Puts the account on that waitlist, then shows where it stands: its place in line, or the approval with the waitlist's start command. Joining again keeps the place, and an approved or revoked account stays as it is; a revoked account's join exits `1`. The name is a waitlist's id ignoring case, or that id with a plural `s` or `es` (`clusters`, `sandboxes`); an exact id wins over another id's plural, and a plural that two ids share names neither. An unknown name prints the waitlists there are and exits `1` without joining |
| `--json` | `false` | The coordinator's answer as JSON, times in ISO 8601: `{"data": [...]}` without a name, else the waitlist's entry the join answered |
| `--config`, `-c` | the default `provider.toml` | Which coordinator to ask (`[coordinator] url`) |

```text
Clusters (cluster): not joined
  Serve one model with two to four of your Macs.

Darkbloom Sandbox (sandbox): #3 in line (joined Oct 29, 2026)
  Run Darkbloom Sandbox CI jobs on your Mac.

Join one: darkbloom waitlist <name>
```

| Status | Shown |
|---|---|
| `none` | Not on the waitlist, and the command that joins it |
| `waitlisted` | `#<n> in line` and the day it joined; Darkbloom reviews accounts in the order they joined |
| `approved` | Approved since the day of the decision, and the waitlist's `start_command` when it has one; a leading `darkbloom` becomes the installed command, such as `darkbloom-dev` |
| `revoked` | Revoked on the day of the decision; joining again does not restore it |

A waitlist's entry is
`{feature, title, summary?, start_command?, status, position?, requested_at?, decided_at?}`;
other fields are ignored, and `--json` leaves them out.
Every sentence names the waitlist by its `title`; an entry without one is
unreadable. A control, format or line-separator character in the
coordinator's text (a title, summary, start command or refusal message, such
as an escape sequence or a bidirectional override) prints as `�`, and
`--json` writes it as a `\u` escape, so that text cannot drive the terminal.
The list makes one `GET /v1/waitlists` call; `darkbloom waitlist <name>` reads
the list to find the waitlist, then sends `POST /v1/waitlists/{feature}` with
the body `{}`: no chip, memory or Mac count.
The requests go to the coordinator of `provider.toml` with the token of
`darkbloom login` as a Bearer credential. Only an `https` coordinator, or plain
`http` to this Mac's loopback, is asked; no redirect is followed, a call ends
after 10 seconds and an answer over 64 KiB is refused. When the coordinator
answers `401` (no token, or one it does not take), the command says to run
`darkbloom login` and exits `1`; a `403` says the coordinator refused the
account and to run `darkbloom login` again, and exits `1`. A coordinator without waitlists answers `404`,
with or without a token: the command says there is nothing to join there and
exits `1`. Another status exits `1` with that status and its message; an
unreadable answer, or none at all, exits `1` with the reason.
[Darkbloom Sandbox setup](#setup) requires an approved `sandbox` entry, and a
new pair of [`darkbloom cluster`](#the-cluster-waitlist-gate) an approved
`cluster` entry.

### The cluster waitlist gate

`darkbloom cluster` on a Mac that holds no pairing asks the coordinator of `provider.toml` whether Darkbloom approved this
account from the `cluster` waitlist (`GET /v1/waitlists/cluster` with the
`darkbloom login` token) before the setup screen opens, with the outcomes of the
[sandbox setup gate](#setup): approved goes on; a coordinator without the
waitlist (`404`) prints `<coordinator> has no Clusters waitlist; going on.` and
goes on; not on the waitlist asks `Join the Clusters waitlist now? [y/N]` (no
prints `Join it: darkbloom waitlist cluster`); waitlisted, revoked, `401`,
`403` and no usable answer say why and exit `1` with nothing set up; every
such stop ends with ``To use the pair just for yourself, run `darkbloom
cluster local` (no approval needed).`` The waitlist gates clustering through Darkbloom only:
`darkbloom cluster local` serves on the owner's own Macs, is never asked and
makes no waitlist call, so it works offline. A Mac that
holds a pairing, or one whose pairing can't be read, is never asked and makes no
waitlist call: a pair set up before the waitlist, or serving now, keeps working
across updates and restarts, and `darkbloom start`, `stop`, `restart`,
`status`, the cluster service, **Start over** and **Pair again** are unchanged
(`provider-swift/Sources/darkbloom/ClusterSetupWizardCommand.swift`,
`Cluster.Setup.requireNewPairApproval`).

## `darkbloom stop`

Drain accepted requests and their terminal usage before persistently stopping
the launchd service.

```bash
darkbloom stop [--timeout <seconds>] [--force] [--uninstall] [--solo]
```

| Flag | Type / valid range | Default | Effect |
|---|---|---|---|
| `--timeout <seconds>` | integer, 0–3600 | `600` | Wait for accepted coordinator requests, local response writes and the coordinator acknowledgement |
| `--force` | flag | `false` | Explicitly permit bounded cancellation and termination of unfinished work |
| `--uninstall` | flag | `false` | After draining or explicit force, remove the provider and watchdog plists and boot out and remove the desktop API agent (`io.darkbloom.desktop-api`, best effort). Every file, the cluster service and the pairing stay; [`darkbloom uninstall`](#darkbloom-uninstall) takes Darkbloom off the Mac |

The command disarms the watchdog and disables login/reboot startup before
requesting the drain. If setup fails before the mailbox request is published,
it restores the prior launchd/watchdog recovery state and retains its history. A normal drain timeout returns non-success and leaves the
process draining with automatic restart disabled. Repeat `stop` or `restart`
with a new deadline, or explicitly pass `--force`. A request its coordinator
already cancelled (its client left, or its first token was late) counts for at
most 30 s after that cancel (`ProviderLoop.orphanedRequestGrace`): its answer has
nobody to go to, so a task that never ends no longer holds the drain. Memory and
eviction still count it until its task ends. Interrupting the CLI does not
cancel accepted inference or reopen admission. A running provider without the
drain control protocol requires an upgrade or an explicit forced interruption.
After the drain, shutdown waits up to 15 seconds for each model's unload; a
model whose native retirement never finishes is left to process exit
(`ProviderLoop.unloadAllModelsForShutdown`).

On a Mac in a two-Mac cluster, `stop` stops the pair on both Macs, the same as
`darkbloom cluster stop` (`Stop.pairedStop`, `ClusterPairCommands.stop`): the
leading Mac drains and stops both Macs' parts, as Stop in `darkbloom cluster`
does, and the Mac that follows asks it to. The pair is saved as stopped, so
neither Mac serves it again at login or after a restart; both cluster services
stay up, idle with nothing loaded, so `darkbloom start` on either Mac starts the
pair again. It waits up to a minute until both Macs' parts have ended (each
Mac's memory check, `cluster verify-teardown`), then says so:

```text
This Mac is in a two-Mac cluster with the other Mac (Apple M5 Max, 128 GB): stopping both Macs.
Stopped on both Macs. They stay stopped after a restart; `darkbloom start` on either Mac starts the pair again.
Memory freed on both Macs ✓
```

A wait that runs on says what it waits for and how long at most: `Waiting for
both Macs to stop; accepted requests finish first (up to about 6 min).` while
the leading Mac drains (after 3 seconds; `cluster stop --service` too), and
`Waiting for both Macs' parts to end (up to 1 min).` while the parts end
(`restart`: up to 5 minutes).

These waits, the 10-minute wait of `start` on a pair, and the earnings
windows of the desktop app (7 days, 30 days and the last 24 hours) compare
times with `timeIntervalSince(_:)`. They do not use Date `>=` or `<=`. SDK 27.2
back-deploys those two operators as weak Foundation imports. Pre-release
macOS 27.2 builds (for example 26B5091g) do not export them, and a call through
one crashed the provider in a loop. The limits and results stay the same.
`scripts/check-date-comparisons.py` refuses the pattern in source, and the
release build refuses a binary that imports either symbol
(`scripts/check-provider-weak-imports.py`). The
[build guide](../developer/build.md#sdk-27-release-builds-and-caches) tells how
to fix a hit.

If a part hasn't ended by then, it says ``Asked both Macs to stop; they stay stopped after a restart, and `darkbloom start` on either Mac starts the pair again.``
and what each Mac has left (or `Memory: not checked (…)` when the check didn't
answer), exit 1. On the Mac that follows, the stop always goes to the leading
Mac. When that Mac never got it (refused, unreachable), nothing is stopped: it
names the Mac and says how to stop this Mac alone
(`darkbloom cluster stop --local-only`), exit 1. When it timed out, the leading
Mac may still be finishing, and `darkbloom status` shows where both stand; when
it answered with its own reason, that reason is shown
(`ClusterPairSummary.memberStopFailureLines`). When this Mac's cluster can't be
reached from the command, it says
``This Mac's cluster can't be reached from this command; run `darkbloom cluster` on this Mac to see it.``
(exit 1). `darkbloom cluster stop` refuses the same way as `stop` when this
Mac's pairing record can't be read, and points to `--service` to stop this
Mac's cluster service anyway (`Cluster.Stop.refusal`). After
`darkbloom cluster stop --local-only` it says to run
`darkbloom cluster stop --service` on the other Mac if it comes back.
`stop --solo` (and `--uninstall`) stops single-Mac serving on this Mac only and
never touches the pair; a daemon state the cluster's part wrote is never drained
(`ServiceDrain.soloProviderState`).

While the pair doesn't run here (`Stop.PairedStop.stopHere`), plain `stop` stops
what runs on this Mac: a leftover part of the pair (its saved start on this Mac
is cleared) and single-Mac serving. It never asks the other Mac. It takes the
cluster command lock first, as `darkbloom cluster stop` does (waiting up to 10
minutes for a cluster command that is running, and saying so at once, as
`start` does), so no automatic step of the cluster service starts the pair
again after it. While the
other Mac answers but the pair hasn't served yet, plain `stop` stops the pair
on both Macs, as while it runs.

Code: `provider-swift/Sources/darkbloom/ServiceDrain.swift` (`DrainOptions`,
`ServiceDrain.prepare`) and `provider-swift/Sources/darkbloom/StopCommand.swift`
(`Stop`). See [graceful lifecycle behavior](#graceful-stop-and-restart) for signal
handling and launchd's termination allowance.

## `darkbloom uninstall`

Take Darkbloom off this Mac. In a terminal with no flags it shows two choices
with this Mac's sizes and reads one key:

```text
Uninstall Darkbloom from this Mac

  1) Remove everything
     The app, settings, pairing, logs and all models · frees 412 GB
  2) Keep models
     Removes everything else; a reinstall reuses the 410 GB of models

  Choose 1 or 2 (Esc cancels):
```

The sizes are measured on this Mac. APFS clones (the cluster model store clones
the downloaded models) count once, and blocks a clone outside Darkbloom's
folders still uses are not counted. Each choice's line says what it removes on
this Mac (`ProviderUninstall.everythingRemoves`): no pairing while another install
shares it, and "all models" only when no model stays. Lines under the choices
appear only when this Mac has folders no choice deletes, or Darkbloom parts with
their own uninstall.

**1** asks once more, and only `y` or `yes` goes on; anything else changes
nothing (`ProviderUninstall.everythingQuestion`). **2** asks nothing more.

```text
  Remove everything, including 410 GB of models? This can't be undone. [y/N]:
```

Run as root (`sudo`), every form of the command, `--dry-run` included, prints
this and exits 64 before it lists or changes anything
(`ProviderUninstall.rootRefusal`):

```text
Run `darkbloom uninstall` as yourself, not with sudo: it removes your own Darkbloom, and asks for your password when a step needs it.
```

```bash
darkbloom uninstall                            # the screen: 1, 2 or Esc
darkbloom uninstall --keep-models --dry-run    # every action and path, with sizes; changes nothing
darkbloom uninstall --keep-models --yes        # a reinstall reuses the models
darkbloom uninstall --everything --yes         # nothing left behind
```

| Flag | Type | Default | Effect |
|---|---|---|---|
| `--everything` | flag | `false` | Remove everything: the app, settings, pairing, logs and all models |
| `--keep-models` | flag | `false` | Remove everything but the models, so a reinstall reuses them |
| `--yes`, `-y` | flag | `false` | Don't ask for confirmation |
| `--dry-run` | flag | `false` | List every action and path with sizes, and change nothing. Without a mode it lists both |
| `--json` | flag | `false` | With `--dry-run`: the plan as JSON (`darkbloom_uninstall_plan_v1`) |
| `--timeout`, `--force` | | | The [stop](#darkbloom-stop) drain options |

Without a terminal, a mode and `--yes` are required; otherwise the command
prints `Usage: darkbloom uninstall --everything|--keep-models [--yes] [--dry-run [--json]] (no terminal to ask which)`
and exits 64. Both modes together, `--json` without `--dry-run`, or an unknown
flag are refused with the usage before anything runs.

**The steps, in order, the same for both choices.** Each is idempotent; the
summary lists each one as `done`, `skipped` or `failed`, with the reason, and the
command exits 1 when one failed or when a folder of Darkbloom's was not removed.
A failed step does not stop the safe steps after it.

| # | Step | Through | Skipped when |
|---|---|---|---|
| 1 | Stop serving on this Mac | the [stop](#darkbloom-stop) drain (`ServiceDrain`) | the provider service was not running. When a cluster service serves here instead, the step says whose (step 2 handles it) |
| 2 | Stop this Mac's cluster part and remove its service | `darkbloom cluster stop --service`; when the other Mac does not answer, `cluster stop --local-only` (`Cluster.Stop.beforeUnpairing`, as [`darkbloom cluster leave`](#darkbloom-cluster-leave) takes it: its lines say only what stopped, not the pair stop's ``Run `darkbloom cluster` to serve again.``, and the summary says what to do on the other Mac). When the leading Mac's other Mac doesn't answer, the summary's step line ends `: the other Mac did not answer, so it was not asked to stop`; when the pair can't stop together, `: the other Mac was not asked to stop (…)`, as before (`BeforeUnpairing.outcome`). It stops a running cluster service whose command is `darkbloom cluster service`, launchd's or one a session started, wherever it runs from, even outside this install's app (`ClusterService.stopDetached`), and removes this install's own login agents only (`ClusterServiceAgent.installedLabels`, `ClusterServiceAgentPlan.isOwnAgent`). Each install has its own pair, service lock and agent, so another install's pair and agent are never touched. A service under another command name is not stopped: this step fails with that stop's own message, and nothing is deleted. Anything else holding the lock is refused, and nothing is deleted: a service from neither app, a pid that is no cluster service, or a lock or pid file that can't be read. So is a service that holds its lock while no pid file names its process (`ClusterService.stopDetached`): the pairing is kept. Whose a service is follows its executable with links resolved (`ProviderUninstall.owner`) | no cluster service on this Mac. The dry run says what this step does to a cluster service running here (`ClusterService.running`) |
| 3–5 | Remove the provider, watchdog and desktop API launch agents | what `stop --uninstall` runs (`LaunchAgent.uninstall`, `WatchdogAgent.uninstall`, `DesktopService.uninstall`) | not installed, or serving did not stop in step 1 |
| 6 | Revoke this Mac's account token, best effort | what `darkbloom logout` does (`Logout.revokeSavedToken`) | no saved token, the coordinator did not confirm it, or serving did not stop. It never fails the uninstall; the token file goes with `~/.darkbloom` |
| 7 | Forget the pairing with the other Mac | `darkbloom cluster pair --forget <pin>`, once per pairing of this install | this Mac is not paired |
| 8 | Undo the cable port setup | `darkbloom cluster link --remove` (macOS asks for an administrator's password) | nothing to undo, or another install is on this Mac, which may use the same cable (below) |
| 9 | Delete Darkbloom's folders, one step each (table below) | | already gone, refused (`not removed: <why>`), or a service did not stop in steps 1–5. Right before the first deletion, after steps 3–8, the run reads the cluster service lock again (its lock, its pid file, the process's executable and arguments): while a cluster service of this install, or one it can't tell apart, holds it, nothing is deleted, the summary says `Stop it first with darkbloom cluster stop --service, then run darkbloom uninstall again`, and the command exits 1. When step 8 did not complete, `~/.darkbloom` and the command link stay, so the command can run again |

**What is deleted**, from `ProviderUninstallPaths` and `ProviderUninstall.inventory`
in `provider-swift/Sources/ProviderCore/Service/Uninstall/ProviderUninstallPlan.swift`:

| Item | Path | 1) Remove everything | 2) Keep models |
|---|---|---|---|
| Settings | `~/.config/darkbloom` (`provider.toml`, saved cluster setups) | deleted | deleted |
| Encrypted prompt caches | `~/Library/Caches/darkbloom` | deleted | deleted |
| Each model Darkbloom downloaded | `~/.cache/huggingface/hub/models--<org>--<name>`, only folders holding Darkbloom's receipt (`.darkbloom-manifest.json`) or its unfinished download (`.local-staging-*`), and `.artifact-writer-locks` | deleted | kept, with their `refs/` and receipts, so a reinstall's scan finds them |
| Cluster model store | `~/.cache/huggingface/darkbloom-cluster-models` | deleted | kept |
| The command link | `/usr/local/bin/darkbloom`, only while it links to `~/.darkbloom/bin/darkbloom` | deleted | deleted |
| Darkbloom folder | `~/.darkbloom`: the app, `bin/`, logs, this install's pairing, account token, cluster setup and service state. Last, since the command runs from the app in it. When a models folder you chose is inside it, everything else in it is deleted, the app last | deleted | deleted |

What no choice deletes (the summary lists them):

- anything that resolves outside those folders. A target that is a link, or
  whose resolved path is elsewhere, is refused and reported, and a link inside a
  deleted folder is removed without following it. A folder that is another
  disk's mount point, or holds one, is refused too;
- a models folder you chose (`[backend] model_cache_directory`, set by
  `darkbloom models location`) and the cluster model store beside it
  (`darkbloom-cluster-models` in the same parent folder), in both choices and
  wherever they are. Inside Darkbloom's folders (for example
  `~/.darkbloom/models`) they stay with the folders that lead to them, and the
  screen, the dry run and the summary list them as `Kept:`; elsewhere, as
  `Never touched:`. After a reinstall, `darkbloom models location <folder>` uses
  the chosen folder again. When the chosen folder is `~/.darkbloom` itself (or
  holds it), the app folder stays with it: the summary's first line says
  Darkbloom is not fully removed because its app folder is your models folder,
  the step says to move the models out and run `~/.darkbloom/bin/darkbloom
  uninstall` again (the settings naming the folder are gone by then, so that run
  deletes the rest), and the command exits 1;
- caches in a folder you chose outside Darkbloom's folders
  (`darkbloom cache set --directory`), the default model cache when it is a
  link, and other tools' models;
- the models and the cluster model store while another Darkbloom install
  (`~/.darkbloom-dev`, `~/.darkbloom-staging`, `~/.darkbloom-pentest`) shares them;
- this Mac's cable port setup while another install is on this Mac: the
  production Darkbloom and Darkbloom Dev (`darkbloom-dev`) may use the same
  cable. The other install counts when its app or `bin/` command is in its
  folder (`ProviderUninstallPaths.otherEnvironment`). Step 8 is skipped
  (`kept: <the other install> on this Mac may use the same cable`). Each
  install keeps its own pairing, cluster setup and cluster service in its own
  folders (`ClusterUserPaths`), so steps 2 and 7 and the deletions take only
  this install's, and the other install's pair keeps serving. The screen, the
  dry run, `--json` and the summary say it, here for `darkbloom-dev uninstall`,
  and the summary's first line names the install it removed (`Darkbloom Dev is
  removed from this Mac.`):

  ```text
  Kept: this Mac's cable port setup: the production Darkbloom on this Mac may use the same cable. Run `darkbloom uninstall` there to undo it
  ```

  The other install's uninstall undoes all of it once that install's
  `cluster` has used the cable on this Mac: it then records a port this
  install set up with what the setup changed, read from this install's link
  record (`ClusterLinkRepair.Environment.otherInstallsIsolationEntries`). An
  install that never used the cable here removes Darkbloom's network service
  from the port; the port's other network services, and its place in Thunderbolt
  Bridge, are then turned back on in System Settings → Network.

- Keychain items (Secure Enclave and App Attest keys); a new install replaces them;
- the fan helper (`sudo darkbloom fan uninstall`), Darkbloom Sandbox
  (`darkbloom sandbox uninstall`), the old Darkbloom enrollment profile (`darkbloom unenroll`, choice 2) and
  the shell `PATH` line the installer added.

The summary says what was removed, what was kept and where, and the space freed
(the change in the home volume's free space). When a folder of Darkbloom's was
refused, its step reads `not removed: <why>`, the first line is `Darkbloom is not
fully removed from this Mac: some of its folders were not removed (see below).`
and the command exits 1. A command link the installer did not make is reported
the same way but is not Darkbloom's, so it alone does not count. After **Keep models** it ends with
the way back: the install command, then `darkbloom start` or `darkbloom cluster`;
the models are found automatically. On a paired Mac its last line names the other
Mac: run `darkbloom uninstall` there too, or `darkbloom cluster` on it to pair it
with another Mac.

Code: `provider-swift/Sources/darkbloom/UninstallCommand.swift` (`Uninstall`) and
`provider-swift/Sources/ProviderCore/Service/Uninstall/ProviderUninstall.swift`
(`ProviderUninstall.run`).

## `darkbloom restart`

Drain accepted work, reload the recorded launchd configuration, and confirm a
new provider process with fresh serving authorization (Only me: its local API
answering, `ServiceDrain.waitForLocalRestart`). The coordinator URL, model
selection and provider config arguments are preserved.

**It serves the saved choice** (`SavedChoiceService.align`,
`provider-swift/Sources/darkbloom/SavedChoiceService.swift`): with `[local]
mode` saved, a job an earlier build or start left serving another way is
rewritten to it first, with the same models, on this Mac's one port
(`LaunchAgent.rewriteInstalledJob`), and the restart says so: ``Restarting as
saved: Darkbloom network (the service was set up for Both, me first).``
Without a saved mode, the job restarts as installed. Only me in a terminal
(`start --local --here`) is never stopped: restart changes nothing, exits 1
and says ``Only me serves in a terminal now (`darkbloom start --local --here`),
and restart never stops it.`` / ``Press Ctrl-C there, then `darkbloom restart`
starts the background service again.`` (`Restart.terminalOnlyMe`). `update`
restarts the same way.

```bash
darkbloom restart [--timeout <seconds>] [--force] [--startup-timeout <seconds>] [--config <path>]
```

| Flag | Type / valid range | Default | Effect |
|---|---|---|---|
| `--timeout <seconds>` | integer, 0–3600 | `600` | Wait for accepted work and the coordinator acknowledgement before restarting |
| `--force` | flag | `false` | Explicitly permit interruption of unfinished work before restarting |
| `--startup-timeout <seconds>` | integer, 1–3600 | `180` | Wait for a new process identity and fresh App Attest, legacy, or owner self-route authorization; for Only me, for its local API to answer, once its models are loaded |
| `--config <path>` | path | unset | Override the config used to re-arm the watchdog; the provider keeps its recorded config arguments |
| `--solo` | flag | `false` | On a Mac in a two-Mac cluster: restart single-Mac serving on this Mac only |

On a Mac in a two-Mac cluster, `restart` restarts the pair: it stops serving on
both Macs, starts the current model again, waits until it serves, and ends with
the same result block and exit status as `start` without a terminal
(`Restart.pairRestart`, `ClusterPairCommands.restart`). `--solo` restarts
single-Mac serving on this Mac only. While the pair doesn't run here (stopped,
or the other Mac isn't answering), plain `restart` never starts the
pair: it restarts single-Mac serving that runs here, its launchd job loaded
(after stopping a leftover part of the pair). Single-Mac serving that `stop`
stopped keeps its plist on disk, but plain `restart` doesn't start it. With none
running, it restarts nothing, exit 1, and says `darkbloom start` starts the pair
again and `darkbloom start --solo` serves this Mac alone
(`ClusterPairSummary.idleRestartRefusal`). Before it restarts single-Mac serving
there it stops a started pair's leftover part, saying so before and after, as
`start --solo` does (`Start.releaseLeftoverPartToServeAlone`). After it restarts
single-Mac serving there, or after `--solo` there, it says ``The pair was not
started; `darkbloom start` starts it.`` (`ClusterPairSummary.restartRestartsPair`). A started pair there is named as
not running: ``This Mac is in a two-Mac cluster with the other Mac (…), which
isn't running here (the other Mac (…) isn't answering).``, without the
parenthesis while this Mac's cluster service is down, never "This Mac serves".

A drain timeout returns non-success and leaves the old process draining with
automatic restart disabled; repeat the command with a new deadline or explicitly
choose `--force`. A startup timeout returns non-success while the new service
keeps starting, without issuing another restart. Inspect `darkbloom status` to
check its progress. An installed, stopped service is started (on a Mac in a
two-Mac cluster, only with `--solo`); a missing service returns non-success.
The watchdog is re-armed according to `provider.auto_restart`.
A foreground/local process is explicitly terminated after draining before the
saved launchd configuration starts. If no launchd configuration exists, restart
refuses before disturbing that process; use `start` to choose a replacement.
Owner-only/preferred-owner connections may confirm `self_route` authorization;
this does not claim public-fleet eligibility.

Code: `provider-swift/Sources/darkbloom/ServiceDrain.swift` (`DrainOptions`,
`ServiceDrain.waitForRestart`) and
`provider-swift/Sources/darkbloom/RestartCommand.swift` (`Restart`).

## `darkbloom status`

Show local configuration, hardware, schedule, and live daemon state.

```bash
darkbloom status [--solo]
```

On a Mac in a two-Mac cluster, `status` starts with the pair in the words of
`darkbloom cluster status` (who leads, the model, whether it serves now and what
to do; on the Mac that follows, the leading Mac is asked over the cable), then
this Mac's configuration and hardware. The pair and single-Mac serving share
the Mac's one serving lock, so a paired Mac serves one or the other. When it
serves alone (`start --solo`), a line under the pair block says so plainly
(``This Mac serves alone (single-Mac serving, process <N>), not the pair; its
status is below.``, `Status.servingAloneLine`), and single-Mac serving's own
`Daemon:`, `Serving:`, `Trust:` and traffic lines follow, as `status --solo`
shows them. Otherwise those lines, which would be the cluster's own part's, are
left out. `status --solo` shows single-Mac serving instead of the pair, with the
pair in one `Cluster:` line (`ClusterPairSummary.statusLine`). `darkbloom status` exits 0;
`darkbloom cluster status` gives the same pair block with `--json` and exit
statuses for scripts. `darkbloom doctor` prints the same `Cluster:` line under
its `Daemon:` line, which reads `Daemon: single-Mac serving off (this Mac serves in its two-Mac cluster)`
when no provider runs (`Doctor.daemonLine`). Doctor's line reads the pair as
`status` does (`Doctor.clusterLine`): on the Mac that follows, the leading Mac's
answer, waited for up to 10 s. That Mac's own view can't tell a serving pair
from a loading one, since only the leading Mac's part writes the pair's state,
so `status --solo` says `started` there rather than `loading`. While the other
Mac isn't answering, the line names no roles: ``Cluster: this Mac is paired ·
the other Mac (…) isn't answering · …``.

Output includes:

- Provider version and config path.
- Coordinator URL and backend settings.
- Startup preload on/off, whether the explicit list or selected models drive
  it, and the registration timeout.
- Detected hardware (chip, RAM, GPU cores).
- `Inference memory` is the nominal hardware budget, **not** live free RAM.
- `Fan control (experimental)`, after the local boot checks: the
  [fan helper](./fan-control.md)'s mode; `helper not answering`; `installed,
  helper not running` after `fan disable`; `unsupported on this Mac` or
  `unavailable (…)`; or, on supported hardware without the helper,
  `off, macOS automatic` with the hottest GPU sensor and
  `sudo darkbloom fan enable`. It reads the same report as `darkbloom fan status`
  (`provider-swift/Sources/darkbloom/StatusCommand+FanControl.swift`,
  `Status.fanControlLine`), so `status` also runs `launchctl print` on the
  helper's job (5 s timeout) and a read-only SMC read, plus the helper's ≤ 2 s
  status query when it is loaded.
- Schedule state (active/inactive).
- Live daemon PID, uptime, trust verdict, and last model-load error with how
  long ago it was recorded (`Recorded … ago`); the readiness lines above it are
  live. A refusal that could not evict a resident model ends with
  `Not evictable: …`, naming each such model with its resident GB and every
  reason ([load gate](../architecture/hardware-support.md#load-gate-modelloadadmission)). A
  GLM-5.3-Flash error that reports a Metal command buffer out of memory adds
  the `→ fix:` line from
  [GLM-5.3-Flash GPU wired-memory limit](#glm-53-flash-gpu-wired-memory-limit).
- App Attest serving authorization can remain visible through its unexpired lease. An old Darkbloom enrollment profile is an informational `darkbloom mdm profile` row, shown only while it is installed. See [provider authorization](../reference/provider-authorization.md).
- `Last reported authorization: received <age> ago; not a fresh dispatch grant. …`: when no current decision is shown, an older `none` (a denial) or `legacy` report from the running daemon, as dated history. `darkbloom doctor` and `darkbloom verify` print it as `last reported authorization`, INFO for legacy and WARN for none, and still run the public attestation checks; `verify` fails on a WARN or FAIL, never on INFO. See [provider authorization](../reference/provider-authorization.md).
- `Answers in progress: N`, under the serving lines, while the engines write
  answers: one line each, longest first, with the model, the time since the
  engine took it, output tokens so far (thinking included) and the current
  rate (tokens since the previous sample, about every 2 s; `reading the
  prompt` before the first token), then a short hash of its request ID (`#…`,
  never the ID, the prompt or the answer), and
  `Credits post when a paid answer finishes; requests to your own machine are free.`
  The list includes your own local-API answers, which are free, and answers
  that end unpaid (see the ended-early causes below); the engine's own
  calibration and warmup probes are not listed. The served and token counters
  below move only when an answer finishes, so a Mac writing a long answer
  otherwise looks hung. The daemon samples its bridges' own counters each capacity tick
  (`ProviderLoop.refreshRunningRequests`, `RunningRequestProgressTracker`) into
  `running_requests` in the state file. A Mac that serves only you
  (`darkbloom start --local`) lists its answers too: its standalone server
  samples its resident models' bridges the same way, at most every 2 s, into
  the state file it rewrites every 250 ms
  (`StandaloneServer.runningRequestsForState`). On a two-Mac cluster that
  serves through Darkbloom the same lines sit under the pair's block on the
  leading Mac, from the pair's part. **Not listed:** a pair that serves only on
  its local API (`darkbloom cluster local`), whose part writes no state file,
  and Nemotron Super's requests, which bypass the bridge.
  `darkbloom status --json` prints only these, as JSON (`schema` 1; `daemon`
  `running`, `stale` or `not_running`; `pid`, `snapshot_age_seconds`,
  `cluster_part`; `answers_in_progress` with `model`, `ref`,
  `elapsed_seconds`, `output_tokens` and, after the first token,
  `tokens_per_second`; `note`).
- `Requests served since the daemon started (… ago)`: coordinator requests
  this daemon finished since it started, with output tokens only. The count
  restarts at zero when the daemon restarts or a scheduled availability window
  opens. It includes free [self-route](./self-route.md) requests to your own
  machine and requests that ended early: something stopped them after this Mac
  had sent output. When there are any, the next lines count them by what
  stopped them and whether the coordinator pays (`Status.endedEarlyLines`):
  - `paid for the work done: the requester left mid-answer`: a `cancel` whose
    `reason` is `client_gone_post` and whose `paid` is true. The coordinator
    holds the request's billing record for 30 s and settles the prompt and the
    output this Mac sent
    ([billing: settlement anomalies](https://github.com/Layr-Labs/darkbloom-platform/blob/3ee0560639291045b288801bd594154dd1d3230e/docs/architecture/billing.md#settlement-anomalies)).
  - `paid for the work done: stopped on this Mac (a drain or an add-on hold)`:
    this Mac stopped it itself (a forced drain or an
    [add-on hold](../architecture/addon-hold.md)'s drain bound). Its usage goes
    out on a live connection, and the coordinator settles it as a completion.
  - `paid for the work done: stopped by the network`: a `cancel` with `paid`
    and any other `reason`.
  - `unpaid: another Mac answered first`: `reason` `hedge_loser`. The
    coordinator sent the request to two Macs and kept the first to answer
    ([`CancelDispatch`](https://github.com/Layr-Labs/darkbloom-platform/blob/3ee0560639291045b288801bd594154dd1d3230e/coordinator/internal/inference/cancellation/cancel_operations.go)).
  - `unpaid: this Mac started too late`: `reason` `first_chunk_timeout` or
    `late_content`. Its first output reached the coordinator after the
    request's first-content deadline.
  - `unpaid: stopped by the network for another reason`: any other `reason`
    without `paid`.
  - `unpaid: the connection to the network dropped`: this Mac's connection to
    the coordinator dropped (`handleCoordinatorDisconnected`), on this Mac's
    side or because the coordinator restarted.
  - `stopped by the network: paid for the work done if the requester left
    mid-answer, unpaid if another Mac answered first or this Mac started too
    late`: a `cancel` without a `reason`, from a coordinator that sends none
    ([protocol: `cancel`](../reference/protocol-messages.md#cancel)).

  A daemon from before these counts prints one note for all of them instead. A
  paid stop (a `cancel` with `paid`, or this Mac's own stop) that arrives after
  the engine finished the answer on its own does not count: it is paid as
  delivered (`EngineV2RequestUsageSignal.answerFinished`). An unpaid stop, or a
  `cancel` without a `reason`, counts whenever it arrives. Paid jobs are on the
  console's Earnings page; the console's machine card adds these counters up
  across restarts
  ([coordinator/registry/heartbeat.go](https://github.com/Layr-Labs/darkbloom-platform/blob/10b8b4fabad60e20961b1b74a8672be41c5a0a2d/coordinator/registry/heartbeat.go),
  `cumulativeDelta`)
  (`provider-swift/Sources/darkbloom/StatusCommand+ServedRequests.swift`).
- `Enabled model filter` is the saved config; a running daemon applies a
  changed `enabled_models` only at its next start. `Configuration change needs
  a restart to apply: enabled_models adds …; removes …` appears when the saved
  filter differs from the one the running selection applies: the filter the
  daemon started with, or the one the last committed `switch` saved and applied
  (`enabled_models_at_start`, `enabled_models_at_last_switch` in the daemon
  state). `Serving
  outside the enabled model filter` names each warm or advertised model the
  filter omits and why it serves: an Autopilot operation's adoption, the
  running daemon's selection, or the live Autopilot lease. `Autopilot
  placements` lists adoptions and placement holds with each hold's UTC expiry
  and time left. `Retrying <model> when memory frees; next check in …
  (waiting …)` names each selected model the daemon keeps trying to load: one
  the startup preload left cold for memory or a slot, or one an Autopilot
  operation unloaded to load another model
  ([selected-model recovery](../architecture/hardware-support.md#load-gate-modelloadadmission)),
  followed by `Last check:` and what kept it out. After three memory refusals
  that came after the model's weights loaded, it says `next check after an
  unload or a configuration change` instead of a time. `Not evictable for a load
  now` lists the resident models no load can evict at the snapshot, with the
  same reasons a refusal gives (`provider-swift/Sources/darkbloom/StatusCommand+Residency.swift`).
- `Last unloaded:` names each advertised model that is not warm now with the
  cause and age of its latest unload, newest first, from the daemon state's
  `recent_unloads` (the latest eight unload decisions): `idle timeout
  (idle_timeout_mins)`, `every model slot in use for another load
  (max_model_slots)`, `memory needed to load another model`, `made room for a
  selected model`, `Autopilot command` or `older Autopilot build retired`; for
  example `Last unloaded: qwen3.6-35b-a3b (memory needed to load another model,
  12m ago)`. A model warm again is not listed; an older daemon records nothing.
  `Model slots: N (max_model_slots); M models advertised, so at most N can be
  warm at once` appears when more models are advertised than the saved
  `[backend] max_model_slots` (3 by default; the running daemon holds at most the
  smaller of it and the advertised count): a request for another model then
  unloads the least recently used idle one. Always Ready (`idle_timeout_mins =
  0`) turns off only the idle timeout; slot and memory unloads still happen and
  show here. See [Unload lines](#unload-lines)
  (`provider-swift/Sources/darkbloom/StatusCommand+Residency.swift`,
  `Status.unloadLines`, `Status.slotLimitLines`).
- `Traffic:` whether the coordinator can route work to this connection, judged
  from current evidence only; the provider re-registers on the same verdict.
  `eligible for coordinator work` names the App Attest lease or legacy
  verification, or a request the coordinator routed after its latest status
  (`received a coordinator request … ago`; state field
  `coordinator_connection.last_request_at`). `not yet eligible` covers the first
  90 seconds after connecting (`statusGraceSeconds`) while the coordinator has
  sent no status or one that does not authorize the connection yet.
  `NOT receiving coordinator work:` names the cause with a `→ fix:` line:
  disconnected, with how long the connection has been down across failed
  reconnect attempts; no coordinator status 90 seconds after connecting; an
  `untrusted` or `offline` status; an expired lease; or a refusal received in the
  last 60 seconds (`refusalMaxAge`) with the coordinator's reason, such as a
  locked login keychain, a stalled Apple call, App Attest unavailable on macOS 26
  or outside a logged-in GUI session, or a connection without a linked account.
  An older refusal reads `unconfirmed`, with its age and reason and no fix: the
  current coordinator sends no status when legacy verification authorizes a
  connection after the refusal it sends at registration. Omitted while a drain line
  is shown, while an add-on holds a connected Mac (its
  `Not serving: held by add-on` line says why no work arrives), for a stale
  snapshot, and for daemons that predate the `coordinator_connection` state field
  (`provider-swift/Sources/ProviderCore/Diagnostics/ServingReadiness.swift`,
  `provider-swift/Sources/darkbloom/StatusCommand+Traffic.swift`).
- `Not serving:` when the daemon is alive but a graceful drain has closed
  admission — draining, a drain that did not finish, or a drain whose relaunch
  never happened — with the commands that finish or interrupt it
  (`provider-swift/Sources/darkbloom/StatusCommand+LifecycleDrain.swift`,
  `Status.lifecycleDrainLine`).
- `Sandboxes:` after `Serving concurrency`, while the
  [Darkbloom Sandbox](#darkbloom-sandbox) add-on is installed: its state, the
  jobs running and the free slots (`Sandboxes: running 1 job; free slots Linux
  0/1, macOS 1/1`), or why it could not answer. Nothing without the add-on. The
  query starts with the command and gives up after 2 seconds, so the add-on
  never fails `status` (`provider-swift/Sources/darkbloom/Sandbox/SandboxStatusView.swift`,
  `SandboxStatusView.statusLine`).
- Runtime-integrity line, when the coordinator's most recent `runtime_status`
  marked this provider's runtime hashes outdated: the mismatch count, that
  the provider is excluded from routing, and the fix, `darkbloom update`.
  The coordinator only ever re-sends `verified:false` while the mismatch
  lasts, so the line clears itself once the record is more than 15 minutes
  old rather than waiting on an explicit `verified:true`.
- `Memory when idle`: the idle-memory policy in force (`always ready` or
  `free after N idle`). Advertised models without a resident engine are
  separated into `Startup preload pending`, `Not loaded (loads on request)`,
  `Preload skipped (no eviction)`, and `Cold load blocked (memory)`. A fresh daemon snapshot reports the no-eviction
  usable load memory beside a blocked model's scanner estimate, activation +
  minimum-KV serving reserve, required total and no-eviction shortfall. When
  request-time eviction still cannot fit the model, the cold-load shortfall
  (the amount to free) is shown separately. Older or stale snapshots and
  snapshots taken during active or queued requests, a model load or a reload withhold a
  definitive verdict. The daemon writes the load transition during startup
  preload even before its first backend-capacity snapshot.
  `always ready` turns off only the idle timeout. It does not make all
  advertised models resident: the provider can still evict an idle model
  to make room within its memory or model-slot limit.
  An eviction-aware allowance distinguishes a preload that preserves resident
  models from a cold request that can evict idle slots; only the latter earns
  the `Cold load blocked` label when it still cannot fit.
  A memory skip also writes a fixed public category to `darkbloom logs`; model
  loads refused at final admission, allocation recheck, or measured post-load
  KV headroom, or fleet KV re-slice serviceability use the same warning.
  Model names and exact load figures remain private there and appear in the owner's
  live `status` and `doctor` output instead.
- Per-slot posture: the KV backend each loaded model actually resolved to
  (`paged` / `contiguous`), the selection the config asked for, whether
  MTP is enabled, active, or enabled-but-inert, and the SSD prefix cache's
  status (`prefix_cache=`).

### Slot posture

```
Slot posture: state written 2s ago
  google/gemma-4-26b: kv=paged (requested paged) | mtp=enabled, active | … | prefix_cache=ready
  openai/gpt-oss-20b: kv=contiguous (requested auto) | mtp=enabled but INERT (inert_kv_unsupported)
  qwen3.5-35b-a3b: kv=paged (requested auto) | mtp=enabled, active | … | prefix_cache=FAILED (cache_init_failed: key_unavailable)
    → prefix cache: its encryption key could not be loaded from the Secure Enclave and Keychain
    → fix: run the signed release (`darkbloom update`); …
  big/model-70b: kv=NOT SERVING (requested paged) — load failed: …
```

`requested` is what `engine_v2_kv_backend` (or a per-model override in
`engine_v2_kv_backend_by_model`) asked for; the `kv=` value is what the
engine was actually built with. They differ when a request was vetoed,
degraded, or refused — an explicitly requested `paged` backend that cannot
be built REFUSES the load rather than serving contiguous, so that model
shows `kv=NOT SERVING`.

`mtp=enabled but INERT` means a drafter is resident and charging memory
while producing no drafts. It is not the same state as `mtp=enabled,
active`, and the reason is always named.

`prefix_cache=` is the slot's SSD prefix-cache status as the heartbeat reports
it: `ready`, `starting`, `off (<reason>)` for a model or slot that does not
cache by design, `closed (unloading)`, or `FAILED (<reason>: <cause>)` with the
cause and fix on the next lines. A failed cache serves the model uncached and is
built again when the model next loads. `doctor` reports the same failure as a
`prefix cache` check; the desktop app's diagnostics run `doctor`
(`PrefixCacheDiagnosis`,
`provider-swift/Sources/ProviderCore/Diagnostics/PrefixCacheDiagnosis.swift`).
Causes are listed in the
[SSD KV cache reference](../reference/ssd-kv-cache.md#status-and-outcome-vocabularies).

These values come from the daemon's state file
(`~/.darkbloom/daemon-state.json`; a debug build reads `DARKBLOOM_STATE_FILE`),
which the running daemon rewrites every `heartbeat_interval_secs / 2`
seconds — about every 2 s at the default. The header carries the snapshot's
age, and the block is prefixed `STALE` once it has gone unrefreshed for
four write cycles: a value from before a reload is worse than no value.

## `darkbloom doctor`

Run local diagnostics and fetch the coordinator's trust view.

```bash
darkbloom doctor [--strict] [--coordinator <url>] [--support] [--clear-backend-guard] [--hardware]
```

| Flag | Description |
|------|-------------|
| `--strict` | Treat warnings as failures |
| `--coordinator <url>` | Override coordinator URL for remote checks; on a Mac set to Only me, run them anyway |
| `--support` | Print local identifiers useful for support |
| `--clear-backend-guard` | Remove the crash-loop KV guard, reset its restart chain and exit; normal selection resumes on the next load |
| `--hardware` | Print one whole-machine load sample and which counters this Mac exposes, as JSON ([format](../reference/desktop-control.md#hardware-load)), and exit |

The report header prints `Build` (`prod` or `dev`, fixed at compile time),
`Coordinator` (the `--coordinator` value, else `[coordinator] url`) and
`Model CDN` (the build default; a debug build reads `DARKBLOOM_R2_CDN_URL` from the shell).
`Model CDN` does not read the LaunchAgent plist.

### The Local API section

The report opens with `LOCAL API   (how this Mac serves you and your tools)`
(`DoctorLocalAPI` in `provider-swift/Sources/darkbloom/Diagnostics/DoctorLocalAPI.swift`).
No line shows the key or a speed, and every problem names the next command:

| Line | What it says |
|---|---|
| `mode` | How this Mac serves, in the start summary's words: what the running provider serves (`serving now`, read as `status` reads it), else `[local] mode` (`saved`); a saved choice the running provider doesn't serve is named with `` serves at the next `darkbloom start` ``. Only me's server is Only me from its first load: `(starting)` until its local API listens. Nothing saved and nothing running: ``not chosen yet: `darkbloom start` serves Darkbloom and your local API, Darkbloom never paused, and saves that (`darkbloom local`: only you)``. On a paired Mac, the pair's way (**Only me (this pair)**, **Both, me first (this pair)** or **Darkbloom network (this pair)**, the start question's names) and the Mac that runs its API; before the pair has chosen, ``this Mac is paired, but how the pair serves isn't chosen yet`` (fix `darkbloom cluster`). A paired Mac serving alone (`start --solo`) is described by what it serves, with `(this Mac serves alone, not the pair)` |
| `darkbloom network` | Only with **Only me**: ``not needed (Only me): the account, trust, App Attest and coordinator checks are skipped; `darkbloom start --local-endpoint` (Darkbloom and you) or `--network` changes how this Mac serves`` (on a pair, `darkbloom cluster`; serving alone, `darkbloom start --solo --local-endpoint` … `changes how this Mac serves alone`) |
| `address` | With a local API: ✓ `http://127.0.0.1:8001/v1 — up on port 8001` once it answers `GET /health` (2 s); ✗ when its process runs but the port doesn't answer; ✗ `<address> isn't up` with the address that couldn't listen, fix in `status`'s words (``port 8001 is in use (`darkbloom start --port 8002`)``, with `--solo` on a paired Mac serving alone); `— starting: it opens once its models are loaded` while Only me loads; ⚠ `— not running`, fix `` `darkbloom restart` starts it again as saved `` when the background service is installed, else `darkbloom start`. On a pair: ⚠ while it is stopped (`darkbloom start` starts the pair); on the Mac that doesn't run the pair's API, where it runs; on a Mac that passes the pair's API on through its own port and can't answer for it now, ⚠ in `status`'s words (`ClusterPairSummary.memberAPIDown`): ``http://127.0.0.1:8003/v1 on this Mac answers 503 for now. Your pair's other Mac (…) isn't reachable; …`` while that Mac is away (never `restart`), ``… The pair's API on your pair's other Mac (…) isn't answering yet; …`` while that API starts again (`memberAPIRestarting`), or the line for a port another program holds |
| `key file` | ✓ the file the API's key is in (`~/.darkbloom/local_token`, `LocalEndpoint.keyFile`); ✗ when no file holds a running API's key, so tools that read it are refused; `none` for an API started with `--no-auth`, or before the first start |
| `OpenCode`, `Hermes` | Darkbloom's provider in the tool's own config (`~/.config/opencode/opencode.jsonc` or `opencode.json`, `~/.hermes/config.yaml`, as `darkbloom --opencode` / `--hermes` choose them), read and judged as `start`'s notice judges it (`ToolAddress.readPointer`, `ToolAddress.miss`): `localhost`, `127.0.0.1` and `::1` are this Mac, and so is its `.local` name for an API on every address; another file that holds the same key is the same key; Hermes' `key_cmd` names a key file only as `/bin/cat <full path>`. ✓ `points here`; ⚠ `points at <address>, not this Mac's local API (…)`, or at the right address but another key file, or a provider block with no address (fix `darkbloom --opencode` / `--hermes`); ⚠ a config Darkbloom can't read, with why (not valid, larger than 4 MiB); `not set up` with the command that sets it up. With no local API (Darkbloom network), only a tool still pointing at one is shown (⚠, fix ``…`darkbloom start --local-endpoint` (Darkbloom and you) or `darkbloom local` (only you)``; serving alone, `darkbloom start --solo --local`; on a pair, `darkbloom cluster`) |

The ✗ lines of a running local API (its port doesn't answer; no file holds its
key) name the command that starts it again as it serves now, never another way.
`restart` serves the saved choice and never stops Only me in a terminal:

| Running now | Fix |
|---|---|
| Only me in a terminal (`start --local --here`) | `` press Ctrl-C in its window, then `darkbloom start --local --here` `` |
| The background service, serving the saved choice (or nothing is saved) | `darkbloom restart` |
| The background service, serving another way than the saved choice | `darkbloom start` with that way's flag: `--local`, `--me-first`, or `--local-endpoint --no-me-first` |
| A paired Mac serving alone | the same with `--solo` (`darkbloom restart --solo`, `darkbloom start --solo --local --here`, …) |
| The pair's API | `darkbloom restart` |

With **Only me** (the running provider serves only its owner, from its first
load, or nothing runs and `[local] mode = "local"`; on a pair, a pair serving
locally only, unless this Mac serves alone), `doctor`
skips the Darkbloom network's checks: `account link`, `darkbloom mdm profile`,
`coordinator health` and the coordinator trust check in the detailed checks,
and the attestation key, App Attest, attestation readiness, trust, coordinator
traffic and billing sections (`DoctorRunner.buildOperatorDiagnosis`,
`networkChecks`). One detailed check stands for them:
`darkbloom network: not needed (Only me): …`. Model fit, runtime, version and
the hardware and security checks stay. `--coordinator <url>` runs the network
checks anyway. ✗ lines here fail the run like any other; ⚠ lines fail it with
`--strict`. `darkbloom verify` is unchanged.

`darkbloom doctor` is read-only except for the subprocess calls used by public
ProviderCore checks and the explicit `--clear-backend-guard` action
(`provider-swift/Sources/darkbloom/DoctorCommand.swift`, `runClearBackendGuard`).
On a Mac paired for a two-Mac cluster, the detailed checks also list the
checks `darkbloom cluster doctor` runs (installed metadata, trust files, the
Thunderbolt RDMA link, the saved setup), each named `cluster <check>`; a failed
one fails the run and points to `darkbloom cluster doctor` for its details. A
pair set up before this Mac updated, and stopped since, still pins the worker
of the release the update replaced: when that pin is the worker in the kept
rollback copy and every other pinned file verifies, `cluster
localInstalledMetadata` is a ⚠ (`warning` in `cluster doctor --json`, which
exits 0), because the pair's next start sets it up again
(`ClusterInstalledMetadataChecks`). A pair left stopped across more than one
update pins an older worker than the kept copy: it is a ⚠ too when the setup
names this Darkbloom's own worker, signed with the same certificate, and every
other pinned file verifies (the line names no release). A worker not signed so,
a setup naming another worker, or a build without the Developer ID, stay a ✗.
The
saved-setup check counts a provider configuration that other users can open
(the installer writes it so for a coordinator other than production's) as no
saved setup until a setup is saved, which makes the file private; one that
saves a setup fails with the fix, `chmod 600 <file>`
(`ClusterConfigurationStore.optionalInstalledReference`). A
Mac that is not paired gets none of them, and its link is not inspected
(`provider-swift/Sources/darkbloom/DoctorClusterChecks.swift`,
`buildClusterDoctorChecks`). On a Mac that serves its share of a cluster's
model, **model fits in RAM** says the single-Mac load check does not apply
and points to `darkbloom cluster doctor`, instead of weighing the whole model
against this Mac's memory (`ModelFitDiagnostic.clusterMember`).
The operator report begins with a readiness summary and the first concrete
action. A failed model-fit check names the live usable memory, the required
load budget and their shortfall; it tells the operator to free memory, rerun
`doctor` and restart to retry preload when enabled. Interactive terminals color section
headings and PASS/WARN/FAIL markers. Every advertised cold model is checked,
largest first, so a small fit cannot hide a larger model's failure.
Pipes, `NO_COLOR`, `CLICOLOR=0`, and
`TERM=dumb` retain plain text.
When the daemon's capacity snapshot is fresh, `doctor` uses its paired
no-eviction usable memory and serving headroom sample; otherwise it falls back to a local read-only memory
sample and does not claim to know the earlier startup decision.
An already resident target is reported as resident without pretending it needs another cold
load. When the fresh daemon reports that idle eviction could fit a cold model,
`doctor` warns about no-eviction preload instead of claiming request-time
loading is impossible. On a multi-model Mac, a selected cold model with a
recent load failure is diagnosed before an unrelated recently used resident
model, so the model-fit line explains the failure the operator came to check.

Two of the detailed checks cover the KV-backend rollout:

| Check | Fails when |
|-------|-----------|
| `daemon state freshness` | The daemon is running but has not rewritten its state file for eight write periods — it is wedged, and every live value below it is a guess. The bar is derived from `heartbeat_interval_secs` (the daemon writes every half-heartbeat) with a 90 s floor, so raising the heartbeat does not make a healthy daemon look wedged. |
| `kv backend posture` | An EXPLICIT `paged` or `contiguous` request was not honoured: refused (no engine built, the box serves nothing for that model) or silently degraded to another backend. |

The posture check compares explicit live-backend requests; an `auto` slot does
not fail this check. Native live precision is the default and keeps the
model-specific automatic backend policy. Explicit non-MiMo live `balanced`,
`k8v4` and `k8v8` `auto` require paged even outside the
[exact qualified-artifact cohort](../architecture/prefix-cache.md#kv-layouts),
and refuse construction if a veto or failure resolves contiguous. Native
`auto` retains its observable contiguous fallback; native precision can also
use explicit `paged`. Checkpoint compression never selects the live backend.
MiMo resolves both precision choices to `native` before overrides and keeps its
native backend path (`EngineV2KVQuantizationPolicy.resolve`,
`provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVQuantizationPolicy.swift`).

Current slot diagnostics add `live_kv`, `checkpoint_kv` and, for an active
complete store, `layout`. These are effective bridge/store values, not requested
settings. `checkpoint_kv=off` means no complete store is active in a current
snapshot; an older snapshot with no live precision field makes no precision
claim (`DaemonState.SlotPosture`, `KVBackendPosture.precisionPhrase`). The
same posture is shown by `status` and `doctor`; it is not a new heartbeat field.

For a guarded automatic AR paged retry, use
`darkbloom doctor --clear-backend-guard` before retrying construction; direct
Diffusion assembly does not consult this crash-loop guard. For explicit contiguous recovery, resolve
`native` precision before selecting `contiguous` or disabling paged storage
with `DARKBLOOM_CBV2_PAGED_KV=0`; see the
[precision settings](#providertoml-keys-read-by-the-cli).
`DARKBLOOM_CBV2_PAGED_KV=0` also fails the Nemotron Super load, which serves
paged KV only and ignores `engine_v2_kv_backend`
([configuration reference](../reference/configuration.md#engine-and-scheduler)).
A posture pass alone
does not qualify precision or the runtime. Explicit `paged` construction
failures refuse the load; a native policy veto that serves contiguous still
fails the explicit-request check (`KVBackendPosture.backendCheck`,
`provider-swift/Sources/darkbloom/Diagnostics/KVBackendPosture.swift`). When the
state file is past the wedge bar the backend verdict is WITHHELD rather than
asserted from a snapshot that may predate a reload.

An explicit `engine_v2_kv_backend` with no slot behind it — startup preload
off, or every slot idle-unloaded — WARNs rather than passes: nothing on the
box has loaded, let alone proved, the backend it was configured for. Under
`--strict` (and therefore `darkbloom verify`) that warning exits non-zero,
which is the point: an unproven paged rollout must not certify.

### Nemotron Super concurrent images

`DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_IMAGES` controls the image overlap (on by
default) when a Super owner is constructed. Its exact values, width requirement
and default are in the [engine configuration table](../reference/configuration.md#engine-and-scheduler).
The daemon allow-list forwards it: set an off word (`0`) before starting or
restarting the daemon to restore single-media admission.
`DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_VIDEO` (on by default, also forwarded) lets
a request with one video take one of those two rows; an off word keeps a video
exclusive with other media.
The [native image path](../architecture/inference.md#managed-nemotron-super-slot)
keeps encoding serial and memory charged through cleanup.

### GLM-5.3-Flash GPU wired-memory limit

On a 256 GB M5 Mac where GLM-5.3-Flash is downloaded, named in `[backend]`
`model`, `enabled_models` or `preload_models`, or served by the daemon, `doctor`
adds the `glm wired limit` detailed check. It compares `iogpu.wired_limit_mb`
(Metal's recommended working set while it is `0`, the macOS default),
`vm.global_user_wire_limit` and `vm.user_wire_limit` with the
[production values](./hardware-requirements.md). Below them it is ⚠, never ✗:
the detail gives the planned full-KV GPU memory and the
`sudo sysctl -w …` fix, and a `GLM-5.3-FLASH GPU WIRED-MEMORY LIMIT — ACTION
RECOMMENDED` block after the detailed checks prints the current values, the
fix, `darkbloom restart` and the copy-paste LaunchDaemon install (`sudo tee`
heredoc, then `sudo launchctl bootstrap system …`). At or above them it is ✓
with the current values. Other Macs, sizes and model sets show no line, and
`darkbloom verify` does not run the check
(`provider-swift/Sources/darkbloom/Diagnostics/GLMWiredLimitAdvice.swift`,
`GLMWiredLimitAdvice.doctorCheck`).

The same one-line fix also appears:

| Where | When | Source |
|---|---|---|
| `darkbloom start` stderr, as `warning: …` | The selection would serve GLM-5.3-Flash below the values; start continues | `GLMWiredLimitAdvice.startNotice` |
| `darkbloom status`, as `→ fix: …` under `Last model-load error` | The recorded GLM-5.3-Flash load error reports a Metal command buffer out of memory and the values are still low | `GLMWiredLimitAdvice.statusNotice` |
| Daemon stderr (`~/.darkbloom/provider.log`; the terminal of `start --local` or `--foreground`), plus the fixed `darkbloom logs` line `GLM-5.3-Flash hit the macOS GPU wired-memory limit. Run darkbloom doctor for the fix.` | Once per process, when a GLM-5.3-Flash load, startup preload, self-test or coordinator request fails with that error and the values are still low | `provider-swift/Sources/ProviderCore/Diagnostics/GLM5NextWiredLimitNotice.swift` (`GLM5NextWiredLimitNotice`) |

The error text is only matched, never logged. Failures the native engine
reports without the MLX error text cannot be matched; `doctor` and `start`
still flag the limit. None of these change admission, KV grants or capacity.
Steps: [troubleshooting](./troubleshooting.md#glm-53-flash-gpu-wired-memory-limit).

## `darkbloom verify`

Equivalent to a strict `doctor` run. Any warning or failure exits non-zero.

```bash
darkbloom verify [--coordinator <url>]
```

## `darkbloom models`

Manage locally cached MLX models.

### `darkbloom models catalog`

Show the coordinator's supported-model catalog.

```bash
darkbloom models catalog [--coordinator <url>] [--json] [--type <type>]
```

After the table, when there is at least one, the command names the catalog
models that are not downloaded and that this Mac could select:

```text
Not downloaded (this Mac meets their listed requirements)

  Nemotron 3.5 Lightning  [nvidia-nemotron-3.5-lightning]  ~19.1 GB download
  Qwen 3.5 9B  [Qwen3.5-9B]  ~6.1 GB download

  Not checked: free disk space, memory reserved or in use when a model loads, provider version and trust status.
  Download one: darkbloom models download <id>
  Then choose what to serve: darkbloom switch (darkbloom start when the provider is stopped)
```

The note only prints: it downloads, selects and saves nothing, and it is absent
from `--json` output and when hardware detection fails. It adds no request; the
table's one catalog request now also asks for the public aliases
(`include_aliases=1`, as the picker does), and the `--json` request is as
before. At most three models are named, larger first, and one more line counts
the rest. A model is named (`ModelsCatalogHint.candidates`) when the
`darkbloom start` picker would offer it to this Mac (this Mac has its required
runtime capabilities, and it is not a hidden build or one replaced under a
public alias), it is an active text model, its listed `min_ram_gb` is at most
this Mac's memory (the coordinator's comparison for a listed tier; a model with
no listed tier is not named), and it fits the provider's load budget alone
([RAM tiers and catalog models](hardware-requirements.md#ram-tiers-and-catalog-models)).
The note does not promise that a named model will download, load or receive
requests: free disk space, the configured `memory_reserve_gb`, memory in use at
load time, the coordinator's minimum provider version and the provider's trust
status are not checked. `darkbloom models download` does not edit
`backend.enabled_models`; with an empty `enabled_models` the provider serves
every local model it can run.

Under "Local only (not in current catalog)", a downloaded build that the
catalog's alias table lists as a public model's previous or retired build gets
one more line: which public model it was a build of, the build that model serves
now, and the download command when that build is in the catalog view
(`ModelsLocalOnlyHint`), for example
`a retired build of Gemma 4 26B [gemma-4-26b]; the network serves gemma-4-26b-qat-4bit for it now; download it: darkbloom models download gemma-4-26b-qat-4bit`.
Such a cached build gets no work for that public model: the coordinator resolves
a public model to its desired build (its previous build only while no provider
can serve the desired one) and routes only catalog builds. A build no alias
lists gets no extra line; nothing is inferred from build names. A catalog entry
marked inactive reads `(inactive: not served now)` in the table.

### `darkbloom models list`

List local models.

```bash
darkbloom models list [--json] [--all] [--hash <model-id>]
```

| Flag | Description |
|------|-------------|
| `--all` | Show every discovered model, ignoring `enabled_models` |
| `--hash <model-id>` | Compute an on-demand integrity hash for one model |

### `darkbloom models download <id>`

Download a model from the coordinator catalog.

```bash
darkbloom models download <id> [--coordinator <url>] [--r2-cdn <url>]
```

Before fetching any bytes, the command refuses a catalog model whose
`min_ram_gb` exceeds this Mac's unified memory or whose
`required_provider_capabilities` are missing, naming the requirement it misses
and exiting with failure (`Models.Download.refusalReason`); for example,
Qwen4-35B-A3B (`min_ram_gb` 96) is refused on an M5 Pro with 64 GB.

The download shows one progress line for the whole model, not one per file.
Downloads chosen in the `darkbloom start` picker print the same lines. In a
120-column window:

```text
  Downloading EigenLabs/Qwen3.8-27B-4bit-mtp  [███████████░░░░░░░░░░░░░░░]   43%   7.0/16.3 GB   125 MB/s   1m 14s left
```

| Standard output | What is printed |
|---|---|
| A terminal | That line, redrawn in place at most every `TransferProgressLine.redrawInterval` (`0.25` s). Its columns are set once for the window's width (`TransferProgressLine.layout(width:)`): each figure has a column as wide as its widest form for this download (`100%`, the total's bytes, `99.9 GB/s`, `23h 59m left`), right-aligned, so the bar and the figures stay put while the width stays the same. The figures whose columns do not fit are left out. While the files are checked against the manifest it reads `Verifying <id> (<size>)…`; then the last line (below) takes its place |
| Not a terminal (a pipe, a log, `TERM=dumb`) | Plain lines without a bar, padding or carriage returns: the first at once, the next only when both `TransferProgressLine.logInterval` (`30` s) and `TransferProgressLine.logPercentStep` (`10` points) have passed, one at 100% when bytes were transferred, then the same verifying and last lines. The desktop app takes its progress from the last percent (`DesktopBackend.downloadProgress`) |

The rate and the time left are blank for the first
`TransferProgressLine.estimateDelay` (`2` s) and until bytes arrive, and a time
left over `TransferProgressLine.maximumTimeLeft` (`24 * 60 * 60` s) is not
shown. Their columns stay reserved, so the line does not move when they appear.

Each download ends with one last line (`DownloadProgressRenderer`); `<name>` is
the catalog's display name:

| Outcome | Last line |
|---|---|
| Downloaded | `✓ Downloaded <name> (<size> in <time>)`; after a resumed download, `✓ Downloaded <name> (<size> in <time>; <size> of it was already on disk)` |
| Already on disk and verified | `✓ <name> is already downloaded (<size>)` |
| The transfer failed | `Download of <id> stopped at <percent> (<bytes>)`, then the error |
| The files failed their check against the manifest | `Verification of <id> failed: <reason>` |

`darkbloom models download` then prints `Cached at <path>`. The picker prints
nothing more for the model.

Sizes are decimal, as the catalog gives them. The rate leaves out bytes that an
interrupted download already had on disk; the download resumes from them. Code:
`provider-swift/Sources/ProviderCore/Models/ModelDownloadProgress.swift`
(`DownloadProgressRenderer`),
`provider-swift/Sources/ProviderCore/Models/TransferProgressLine.swift`
(`TransferProgressLine`).

If the model's `models--<id>` cache entry is a dangling symlink (for example,
to an unavailable external drive), downloading preserves it as a hidden sibling
`.models--<id>.unavailable-link-<UUID>` and creates a real model directory in the
selected cache. This also applies to downloads from `darkbloom start` and
background prefetch. Reconnect the drive before downloading if you want to keep
using its existing model directory. Valid directory symlinks are followed;
regular files and symlinks to files cause an error and are left intact.
Code: `provider-swift/Sources/ProviderCore/Models/ModelDownloader+Cache.swift`
(`prepareModelCacheDirectory`).

### `darkbloom models remove <id>`

Delete a downloaded model. The command returns a busy error if a download or
revision update currently owns that model's writer lease; retry after it finishes.
`--force` skips confirmation and does not bypass the lease. Code:
`provider-swift/Sources/ProviderCore/Models/ModelDownloader.swift` (`remove`),
`provider-swift/Sources/ProviderCore/Models/ModelArtifactWriteLease.swift`
(`acquireIfAvailable`).

```bash
darkbloom models remove <id> [--force]
```

### `darkbloom models location`

Inspect a cache or explicitly save its location in `provider.toml`
(`Models.Location`, `provider-swift/Sources/darkbloom/ModelsLocationCommand.swift`).
No beta flag is involved. Without a saved location, existing providers continue
using the legacy cache even if Hugging Face/XDG variables are exported.

```bash
darkbloom models location                              # terminal menu; status otherwise
darkbloom models location /Volumes/Models/hub           # explicitly save an existing hub root
darkbloom models location --from-env                    # explicitly import and pin the current HF cache
darkbloom models location --check /Volumes/Models/hub   # inspect only; never opts in
darkbloom models location --reset                       # restore the legacy default; retain all weights
```

The menu offers keeping the current location, restoring the default, choosing a
custom path, or importing the detected environment cache. Enter/EOF cancels;
terminal changes require `yes`. An explicit PATH or `--from-env` also works
noninteractively. `--from-env` cannot be combined with PATH, `--check`, or `--reset`.
An import pins the resolved absolute directory; later environment changes cannot
switch it. No valid cache variable means no import and no saved change. See the
[one-time import precedence](../reference/configuration.md#model-cache-location).

Empty writable directories are valid for future downloads. Missing directories
are not created: mount the external volume and create the intended directory
explicitly first. Nothing moves or deletes existing weights, downloads models,
or restarts a running provider. `--reset` returns to the legacy home cache even
when cache environment variables remain set.

Before applying a selection, inspect the chosen directory and confirm the
expected model IDs. `--check` can succeed for an empty writable directory; it is
discovery, not weight-integrity verification or network eligibility. Use
`models list --hash <model-id>` for an on-demand aggregate hash and `doctor` for
serving diagnostics.

After saving, apply the configuration with `darkbloom restart`, or `darkbloom
start` if stopped. Use the intended `--config <path>` on the location command and
`start` for a custom config; restart retains the installed job's config argument.
The CLI reports the selected config, not a running daemon's already-loaded state.

## `darkbloom benchmark`

Run a standardized local inference benchmark.

```bash
darkbloom benchmark [--model <id>] [--prompt <text>] [--iterations <n>] [--max-tokens <n>]
```

| Flag | Description |
|------|-------------|
| `--model <id>` | Model to benchmark (defaults to the largest model that fits) |
| `--prompt <text>` | Prompt text |
| `--iterations <n>` | Number of iterations (default from `ModelBenchmark`) |
| `--max-tokens <n>` | Maximum tokens to generate per iteration |
| `--runtime-generation` | Generate through the production CBv2 slot and emit tokens/text, resolved precision/backend, model/runtime identity, timings and memory as JSON |
| `--runtime-assistant-directory <path>` | Offline local Gemma assistant for `--runtime-generation --runtime-mtp`; normal artifact and target checks apply, with assistant hashes in the report |
| `--runtime-concurrency <sizes>` | Comma-separated batch sizes from 1 to 64 (for example `1,2,4,8`) for `--runtime-generation`; an empty, non-numeric or out-of-range entry refuses the whole list (`RuntimeConcurrencyBenchmark.batchSizes`). One production slot per size, warmed by one identical batch, then distinct greedy rows; a slot whose model policy lowers its width below the size is listed in `refusedCells` instead of measured. JSON carries the verified model hash, prompt hash, render date and per-row prompt-token hashes; per cell, the resolved backend, KV precisions, MTP state and assistant identity; per-row tokens, arrival times of the first, third and first eight tokens, decode rates, chained steps (measured batch) and MTP metrics (warmup included). Exit status 2 when a cell is refused or a row does not end with `length` at its quota or a configured stop token within it (`provider-swift/Sources/ProviderBenchmark/RuntimeConcurrencyBenchmarkReport.swift`, `RuntimeConcurrencyBenchmark.rowFailure`) |
| `--runtime-prompt-list <path>` | With `--runtime-concurrency`: a UTF-8 JSON array of 1 to 64 non-empty prompts, at most 4 MiB (`RuntimeConcurrencyBenchmark.promptList`). Row r of every batch, and its solo reference, gets entry r (wrapping) verbatim: no "Request i." prefix and no `DARKBLOOM_BENCH_LONG_ROW_RECORDS` records (`RuntimeConcurrencyBenchmark.rowPrompts`), so rows can be as different as real users' requests. The report's `promptSHA256` is then the SHA-256 of the list's JSON encoding and `promptListEntries` its length; rows keep their `promptTokensSHA256`. Excludes `--runtime-prompt-file`; without it each row is "Request i. <prompt>" as before |
| `--runtime-stagger` | With `--runtime-concurrency`: row i of a B-row batch stops after `max-tokens*(B-i)/B` tokens, so the decode cohort shrinks to one row (speculation resuming as concurrency drops). `--max-tokens` must be at least 3×B for every size, keeping the quotas distinct and at least 3 (`RuntimeConcurrencyBenchmark.rowMaxTokens`); a row that stops before its quota fails the cell |
| `--runtime-temperature <t>` | With `--runtime-concurrency`: the sampling temperature of every row, from 0 to 2 (default 0, greedy). Rows above 0 are seeded per row, so paired runs draw the same tokens |
| `--runtime-top-p <p>` | With `--runtime-concurrency`: `top_p` for every row, above 0 and at most 1 (default 1, off) |
| `--runtime-top-k <n>` | With `--runtime-concurrency`: `top_k` for every row, 1 to 1,048,576, sent as the request's `top_k` so the sampler gets it as a served request's does (default none, off; the served Qwen 3.5-family and Qwen4 default is 20, which this bench doesn't apply on its own) |
| `--runtime-bias-rows <n>` | With `--runtime-concurrency`: the first `n` rows of each batch carry a zero `logit_bias` on token 0, which changes no token. Without the logit-bias row opt-in (`DARKBLOOM_MTP_LOGIT_BIAS_ROWS`) such a row stays target-only. From 0 to 64 (default 0) |
| `--runtime-no-thinking` | With `--runtime-concurrency`: every row asks for an answer without thinking (`chat_template_kwargs` `enable_thinking` `false`) and is prepared as the server prepares such a request (Inkling 2: the prompt ends in the open answer and the thought opener is banned). Without it the model's own default applies. |
| `--kv-quantization <precision>` | Live `balanced`, `k8v4`, `k8v8` or `native`; overrides config/environment, otherwise the provider default is native |
| `--kv-checkpoint-quantization <precision>` | Independent complete-checkpoint request with the same values; overrides config/environment, otherwise defaults to balanced (native for Nemotron 3.5 Lightning); does not enable a cache or change the live backend |
| `--kv-quality-gate-reference <json>` | With `--kv-quality-gate-candidate`: reference native teacher-forced report JSON to evaluate. Requires no model, config, weights or GPU work; mutually exclusive with other benchmark modes and rejects `--output`/`--assistant-model` (`KVQuantizationQualityGate`, `BenchmarkCommand.swift`) |
| `--kv-quality-gate-candidate <json>` | With `--kv-quality-gate-reference`: candidate quantized teacher-forced report JSON. Must bind the same model aggregate, input hash, executable, metallib, paged backend, checkpoint precision, KV capacity, Gemma settings and forward activity as the reference; profile is `balanced`, `k8v4` or `k8v8`. Prints the verdict JSON and exits 0 PASS, 1 FAIL, 2 INCONCLUSIVE |

For paired live-cache comparisons, use the same artifact, public prompt and
`--runtime-prompt-date` with `--runtime-generation --kv-backend paged`, once
with `--kv-quantization native` and once with `balanced`. Target-only generation
is the default in this diagnostic; `--runtime-mtp` explicitly includes the
configured artifact assistant. Inline Qwen heads need no separate directory;
Gemma requires `--runtime-assistant-directory` pointing to a local assistant.
The diagnostic never downloads an assistant. A generation limit is reported as `length`,
not a correctness pass. Prefix caches remain off in these runs: emitted
`kvCheckpointQuantization` and a missing `checkpointBackendLayout` do not prove
checkpoint compression. Use the separate
[checkpoint-storage qualification](../developer/test.md#native-inference-checkpoint-storage-qualification)
for encrypted write/restore comparisons.

For native Qwen4 model types, the ordinary command uses the production CBv2
model/factory path with MTP and prefix caching off. It preserves model/tokenizer
EOS, checks complete weight integrity before and after load, and releases the
session between independent runs. Non-native model types keep their generic path
and JSON5 configuration support (`ModelBenchmark.run`,
`provider-swift/Sources/ProviderBenchmark/ModelBenchmarkNativeQwen4.swift`).
Iteration/output counts must be positive. The prefill column measures time to
the first generated token, including prompt preparation; model loading and
integrity hashing are outside the reported iteration time. An eight-token
smoke proves entry-point operation, not sustained decode performance.

For `diffusion_gemma`, the ordinary command uses the
[native block benchmark](../architecture/native-block-inference.md#ordinary-cli-benchmark).
`--kv-backend auto|contiguous|paged` selects live storage. Default native
precision leaves `auto` contiguous on this path. Explicit live `balanced`,
`k8v4` or `k8v8` makes `auto` paged. Explicit `contiguous` requires native live
precision, and an
unavailable paged route refuses quantized construction
(`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2SlotFactory+Native.swift`,
`EngineV2SlotFactory.makeProductionBundle`).
The independent checkpoint request retains native encoding for native-block
diffusion; these cache-disabled benchmark runs do not exercise a durable codec.
The prefill column is encoder prefill, not time to first output. Each
`NATIVE_BLOCK_BENCHMARK` JSON row separately reports first committed output,
generation including first-block work, completion usage including EOS, committed
tokens excluding EOS, resolved backend and the production KV grant. Native framing
can be included in committed tokens; the row does not certify a visible-token
performance target. Loading and its integrity hashes have a separate clock.
The numeric `promptTokens` usage count remains separate from the exact
`promptTokenIDs` array (`provider-swift/Sources/ProviderBenchmark/DiffusionGemmaBenchmarkRow.swift`,
`DiffusionGemmaBenchmarkRow`).
The row also exposes existing native execution/prefill quantum counts,
post-first-block commit count and quantum wall-time sum/maximum. Those are work
diagnostics, not output tokens or GPU-only timing. Prefill, refinement and
committed-block re-encoding all contribute native work; do not count the
execution-quanta total as refinement passes without separating those phases.
Emitting these counters adds no sampling or GPU evaluation step.
AR sweep, scheduler-prefill, arrival, teacher-forcing and parity modes reject this
architecture instead of substituting an autoregressive iterator.

Eligible native inference uses the SDK's
[ordered expert-output reduction](../reference/configuration.md#native-diffusiongemma-expert-reduction).
That reference defines `DARKBLOOM_DIFFUSION_EXPERT_UNSORT` and its explicit
rollback. Compare warmed original/optimized runs with unchanged artifact,
prompt, seed and denoising controls; cold JIT timings and isolated kernel
timings do not establish a request-throughput improvement.

For an exclusive native benchmark, the
[descriptor-route diagnostic](../reference/configuration.md#native-diffusiongemma-expert-reduction)
adds `DIFFUSION_PROVIDER_ROUTE` rows. It observes the first iteration and checks
that counters stay disarmed for subsequent iterations; it does not remove the
first sample from the ordinary output. Configure expert routing through
`[gemma_optimizations].weighted_r1`; the benchmark refuses conflicting low-level
environment overrides. DiffusionGemma's separate expert reduction control remains
independent of the Gemma-specific weighted-unsort setting.
The same reference documents opt-in soft-conditioning and native compiled-sampler
candidates. `softEmbeddingCalls` and `compiledSamplerCalls` prove dispatch in the
observed first iteration; subsequent iterations must retain the disarmed counts.
Report first-use compilation separately from warmed results. An environment value alone does not
prove shape eligibility or a request-throughput gain. Keep native weights,
sampling, canvas and output-count oracles identical when comparing either route.

### Teacher-forced scores

`--teacher-forced-input <json>` selects bounded ordinary target scoring with an
explicit model and backend. The UTF-8 JSON input is at most 1 MiB; fields are
defined by `provider-swift/Sources/ProviderBenchmark/TeacherForcedBenchmarkInput.swift`
(`TeacherForcedBenchmarkInput`):

| Field | Required value |
|---|---|
| `modelID` | Exact selected model ID |
| `expectedModelAggregateSHA256` | Verified model aggregate hash, 64 lowercase hexadecimal characters |
| `promptTokens` | Exact nonempty token-ID array, at most 32,768 IDs |
| `continuation` | Exact nonempty token-ID array, at most 256 IDs |

IDs must fit the model's declared vocabulary; the native request bounds and
actual logit geometry are checked by
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2TeacherForcedScores.swift`.
This mode disables prefix caching and MTP, uses a production single-slot KV
grant, and refuses backend fallback. It is mutually exclusive with the other
benchmark modes and rejects `--assistant-model` and `--output`; JSON goes to
stdout (`BenchmarkCommand.swift`, `teacherForcedOptionError`).

The report includes plain top-1 IDs, two diagnostic observations, forward
counts, runtime/input/model hashes and the production grant. `observed` means
finite scores and matching ordinary-forward controls; `inconclusive` preserves
evidence and exits 2. Neither status certifies free generation, model quality
or speculative verification
(`provider-swift/Sources/ProviderBenchmark/TeacherForcedBenchmark.swift`).
See the [developer test procedure](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/developer/test.md#ordinary-teacher-forced-score-diagnostics).

`--kv-quality-gate-reference <native.json> --kv-quality-gate-candidate <quantized.json>`
compares two observed reports from that command without loading a model. The
gate requires matching model aggregate, input hash, executable, metallib, paged
backend, checkpoint KV precision, KV capacity, Gemma optimization settings and
forward activity; it rechecks report controls and scores mean and worst-position
NLL drift, top-1 agreement, first divergence, and forced-token/matched-argmax
logit, log-sum-exp and top-two-margin errors against the strict quality-neutral
thresholds. Exit 0 is PASS only; 1 is a threshold FAIL; 2 is INCONCLUSIVE or an
invalid/unreadable report. The thresholds, metric definitions and GPU
qualification procedure are in
[KV execution and checkpoint quantization](../architecture/kv-cache-quantization.md#live-kv-precision-quality-gate).
The gate is evaluation-only and changes no serving default.

## `darkbloom benchmark-harness`

For Gemma qualification, pin each executable with `expectedExecutableSHA256`.
Set each arm's `workload` to `gemma4FullProjection` for the baseline or
`gemma4CertifiedHead` for certification. An omitted workload means `generic`.
The receipt records the policy and executable for each arm. Verification uses
only these recorded inputs and the measured evidence. For certified-head
qualification, set `DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE=0`
and set `DARKBLOOM_BENCHMARK_CERTIFIED_HEAD_ROWS` in the candidate environment
to the required shape (`1` or `3`), including when testing an implicit default.
The child must report measured counter deltas in its stdout JSON, for example
`"certifiedHead":[{"rows":3,"offers":4,"successes":4,"fallbacks":0}]`.
Declare the expected row count on every qualification arm, even when the
binary enables certification by default. Every `gemma4FullProjection` arm
requires exact `DARKBLOOM_GEMMA4_CERTIFIED_HEAD=0` after merging the plan and
arm environments. The arm value wins, including an empty value, which fails
validation. A generic receipt
cannot establish certified-head activation. Explicit multi-row enablement
requires three-row successes. Each reported shape must certify every offer and
have zero fallbacks. Run framed decode separately.

Run reproducible, paired provider benchmark plans with pinned artifacts and a
verifiable JSON receipt. The command is **off by default**: it is registered only
when `DARKBLOOM_BENCHMARK_HARNESS=1` exactly. With the variable unset or any
other value, the root command list, help output and behavior are the parent CLI
unchanged; the switch is CLI-only and is not forwarded to the daemon or
LaunchAgent. Hardware runs require an assigned GPU lane; the plan/verify paths
and synthetic-command tests are CPU-only.

```bash
DARKBLOOM_BENCHMARK_HARNESS=1 darkbloom benchmark-harness plan --plan plan.json
DARKBLOOM_BENCHMARK_HARNESS=1 darkbloom benchmark-harness run --plan plan.json --out receipt.json
DARKBLOOM_BENCHMARK_HARNESS=1 darkbloom benchmark-harness verify --receipt receipt.json
```

| Subcommand | Behavior |
|---|---|
| `plan --plan <path>` | Validate the plan, print its canonical JSON, `planSHA256`, `expectedRuns` and fixed ABBA `executionOrder`; launches nothing. Exit 0 on a valid plan. |
| `run --plan <path> --out <path>` | Re-validate the plan, check artifact/executable pins fail-closed before any launch, execute the ABBA blocks with isolated child environments, write the pretty canonical receipt atomically, print `{verdict, receiptSHA256, out}`. Exit 0 only for `PASS`; exit 2 for a `FAIL` receipt; validation errors exit non-zero. |
| `verify --receipt <path>` | Decode a receipt offline, recompute `planSHA256`, `receiptSHA256`, blocks, summary, gates and verdict from the recorded plan and runs, and print `{valid, verdict, issues, receiptSHA256}`. Exit 0 only when `valid` is true and the recomputed verdict is `PASS`; exit 1 otherwise. |

The plan schema is version 1 (`provider-swift/Sources/ProviderBenchmarkHarness/BenchmarkHarnessPlan.swift`,
`BenchmarkHarnessPlan`). Required fields are `name`, `baseline`, `candidate` and
`metric`; omitted fields take their defaults. Each arm is `{executable,
arguments?, environment?, expectedExecutableSHA256?}`; `executable` is an
absolute path and is launched directly without a shell. `metric` is
`{name, path, unit?, higherIsBetter?}` where `path` is a dotted/indexed JSON path
into the command's stdout object (for example `totalMilliseconds` or
`decode[0].perSequenceTokensPerSecond`) and the value must be a finite positive
number. `parity` is `{name?, path?}` defaulting to `{name: "parity"}` and points
to a JSON value in stdout whose canonical JSON SHA-256 must match across every
run; `requireTokenParity` defaults to `true`, so a parity path is required by
default. `blocks` defaults to 2 (1-64), `timeoutSeconds` to 300, `minSpeedup` to
1.0, `minPairedBlocks` to 2, `artifacts` to empty, `environment` to empty and
`sourceSHA` is an optional 40- or 64-character lowercase hex commit id.
`artifacts` entries are `{name, path, sha256}` (absolute path, 64-character
lowercase hex SHA-256).

```json
{
  "schemaVersion": 1,
  "name": "qwen4-runtime-generation-abba",
  "baseline": {
    "executable": "/Applications/Darkbloom.app/Contents/MacOS/darkbloom",
    "arguments": ["benchmark", "--model", "<model-id>", "--runtime-generation",
                  "--max-tokens", "64", "--kv-backend", "paged"],
    "environment": {"DARKBLOOM_EXAMPLE_SWITCH": "0"}
  },
  "candidate": {
    "executable": "/Applications/Darkbloom.app/Contents/MacOS/darkbloom",
    "arguments": ["benchmark", "--model", "<model-id>", "--runtime-generation",
                  "--max-tokens", "64", "--kv-backend", "paged"],
    "environment": {"DARKBLOOM_EXAMPLE_SWITCH": "1"}
  },
  "metric": {"name": "totalMilliseconds", "path": "totalMilliseconds",
             "unit": "ms", "higherIsBetter": false},
  "parity": {"name": "generatedTokens", "path": "generatedTokens"},
  "blocks": 2,
  "timeoutSeconds": 900,
  "minSpeedup": 1.02,
  "minPairedBlocks": 2,
  "requireTokenParity": true,
  "artifacts": [
    {"name": "model-manifest", "path": "/absolute/path/manifest.json",
     "sha256": "<64 lowercase hex characters>"}
  ],
  "environment": {},
  "sourceSHA": "<40 or 64 lowercase hex characters>"
}
```

Each block executes `baseline, candidate, candidate, baseline` (ABBA). Before any
launch the harness hashes every artifact pin and both arm executables; a missing
or mismatched path fails closed with no runs and a `FAIL` receipt. Children get
an isolated environment containing `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, the
invoking `HOME` and `TMPDIR`, then plan `environment`, then arm `environment`
overrides; other host environment values are not inherited. Each run records its
executable SHA-256, exit code, timeout state, duration, stdout/stderr byte counts
and SHA-256 digests, extracted metric and parity digest, not raw stdout/stderr.
`blocks` uses the two run means per arm in each block; its improvement is
`candidate/baseline` for `higherIsBetter` or `baseline/candidate` otherwise. The
summary reports per-arm medians and median/min/max block improvement. Four gates
must all pass for `PASS`: `execution` (all `blocks * 4` runs succeeded without
timeout or non-zero exit, stopping at the first failure), `artifacts` (all
preflight checks matched and run executable identities match), `tokenParity`
(complete runs all share one parity digest), and `speed` (paired blocks meet
`minPairedBlocks` and both median and minimum block improvement are at least
`minSpeedup`).

Receipts record schema version, UTC generation time, host facts (OS version/build,
architecture, chip, physical memory, logical CPUs, load average), the normalized
plan, `planSHA256`, preflight checks, runs, blocks, summary, gates, verdict and
`receiptSHA256` computed over the canonical sorted-key JSON with that field
omitted (`provider-swift/Sources/ProviderBenchmarkHarness/BenchmarkHarnessReceipt.swift`,
`BenchmarkHarnessReceipt`; `BenchmarkHarnessRunner` and
`provider-swift/Sources/ProviderBenchmarkHarness/BenchmarkHarnessRunner.swift`).
`verify` rejects inconsistent preflight flags, altered run/block/summary/gate or
verdict contents, a mismatched plan hash and any receipt digest mismatch. The CLI
wrapper is `provider-swift/Sources/darkbloom/BenchmarkHarnessCommand.swift`
(`BenchmarkHarness`, `BenchmarkHarnessCLI`). The command is unrelated to the
ordinary `darkbloom benchmark` modes above, which keep their behavior unchanged.

## `darkbloom update`

Check for and apply provider updates.

```bash
darkbloom update [--check-only] [--coordinator <url>] [--timeout <seconds>] [--force]
darkbloom update --rollback [--yes] [--timeout <seconds>] [--force]
```

| Flag | Description |
|------|-------------|
| `--check-only` | Report whether an update is available without installing |
| `--coordinator <url>` | Override coordinator URL |
| `--rollback` | Restore the release kept for rollback and quarantine the installed one ([details](#darkbloom-update)) |
| `--yes`, `-y` | With `--rollback`: do not ask for confirmation |
| `--timeout <seconds>` | Drain deadline: default `600`, valid 0–3600 seconds |
| `--force` | Explicitly permit interruption during activation; default `false` |

The update path verifies bundle, binary, and `mlx.metallib` hashes before
replacing the running binary (`provider-swift/Sources/ProviderCore/Update/SelfUpdater.swift`).

On a Mac whose `darkbloom cluster` service runs, the command then asks that
service's supervisor to restart into the installed release together with the
other Mac, after the pair drained, and prints its progress until the restart
(at most `--timeout` seconds); a deferral exits 1. It also ends as soon as this
Mac's cluster service runs the installed release (`This Mac's cluster service now
runs v<version>; the cluster sets itself up again once both Macs run it.`): the
restarted service may report that no update runs before the command reads the
restart
(`provider-swift/Sources/darkbloom/UpdateCommand.swift`, `ClusterServiceUpdateRequest`;
[updating Darkbloom on the pair](two-mac-cluster.md#updating-darkbloom-on-the-pair)).

## `darkbloom autoupdate`

Enable or disable automatic update checks at startup.

```bash
darkbloom autoupdate <enable|disable|status>
```

This toggles `provider.auto_update` in `provider.toml`. It reloads the file
under the same sidecar lock as `darkbloom switch`, preserving a selection saved
by a concurrent switch.

## `darkbloom beta`

Manage configurable beta features. Defaults are feature-specific: the selected
Gemma optimizations default on, while reserved/opt-in features default off.
Provider TOML is authoritative for every serve mode. The Gemma defaults and
missing-key decode are defined in
`provider-swift/Sources/ProviderCore/Config/GemmaOptimizationSettings.swift:16-34`,
with the missing-section fallback in
`provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift:397-400`.
The shared pre-Metal projection is
`provider-swift/Sources/darkbloom/ServeRuntimePreparer.swift:24-35`.

```bash
darkbloom beta list                 # all features + on/off (default subcommand)
darkbloom beta status [feature]     # details for all features, or one
darkbloom beta enable <feature>     # turn on (then: darkbloom restart)
darkbloom beta disable <feature>    # turn off
```

| Feature | Effect |
|---------|--------|
| `gemma-prefill-layer18` | Default-on layer-18 prefill submission; disable and restart for legacy submission behavior |
| `gemma-weighted-r1` | Default-on atomic weighted-unsort + safe-R1 pair; disable and restart to roll back both |
| `mtp` | MTP policy. Default `auto` requests validated embedded Qwen-family, native Qwen4 and native MiMo heads (Nemotron Lightning's embedded head needs explicit `on`, because its plain decode is faster), and the catalog `spec_dec` assistant for exact `gemma-4-26b-qat-4bit` and the exact Prism/Eigen Bonsai 9B identities under `prism_hadamard_qwen35`. Actual artifact/owner/budget checks remain required; explicit `off` is the rollback |

`enable`/`disable` read-modify-write the TOML config and report whether a restart
is required. Restart is the activation boundary for process-wide optimization
state. The durable locked write and restart instruction are implemented in
`provider-swift/Sources/darkbloom/BetaCommand.swift:201-235`. See
[Beta Features](beta-features.md) for the full guide. `darkbloom beta list` also
accepts `--json`. Under the default `auto` mode a served checkpoint that embeds its MTP head
drafts without any beta toggle. Exact `gemma-4-26b-qat-4bit` also resolves its
external assistant automatically; other checkpoints without an embedded
declaration stay target-only. Missing or invalid assistants fall back to ordinary
decode. Only me (`--local`) also downloads the verified assistant in the background,
using the configured `coordinator.url` catalog, and activates it only when the
current engine is idle. Existing requests keep their engine; insufficient memory
or preparation failure preserves target-only serving. Local parity results are not
a blanket M1-M3/unknown-chip certification.
The published assistant metadata is visible in the
[public production catalog](https://api.darkbloom.dev/v1/models/catalog?type=text)
under `gemma-4-26b-qat-4bit.metadata.spec_dec`.
`kv-quant` was removed in v0.8.0 and is no longer a valid feature id.

## `darkbloom fan` (experimental)

Inspect or opt into provider-only temperature-based fan control.

```bash
darkbloom fan status [--json]
darkbloom fan diagnose [--json]
sudo darkbloom fan enable [--speed 80] [--temperature 45]
sudo darkbloom fan configure [--speed 60...90] [--temperature C]
sudo darkbloom fan disable
sudo darkbloom fan uninstall
```

Ordinary Darkbloom installation leaves the bundled helper dormant. State changes
require explicit `sudo`; read-only status and diagnostics do not. The helper
applies a target only while a signed provider holds an activity lease and a
validated GPU sensor exceeds the threshold. Defaults are 80% of each fan's
reported maximum, engage at 45 C, and release below 40 C. See
[Experimental Fan Control](fan-control.md) for hardware gates and recovery
behavior.

## `darkbloom login`

Link this machine to a Darkbloom account via RFC 8628 device-code flow.

```bash
darkbloom login
```

## `darkbloom logout`

Stop the provider and remove its saved account credential. See the
[logout flags and confirmation rules](#darkbloom-login--darkbloom-logout);
local completion is not confirmation of remote invalidation.

```bash
darkbloom logout
```

## `darkbloom enroll`

Hidden from help; kept for older scripts and the served installer. Explains App
Attest setup (macOS 27 or later) and downloads no profile; see the [enrollment behavior](#darkbloom-enroll--darkbloom-unenroll).

```bash
darkbloom enroll
```

Older flags (`--coordinator`, `--config`, `--no-open`) are still accepted and ignored.

## `darkbloom unenroll`

Without a flag, ask whether to fully exit Darkbloom or remove only the old Darkbloom enrollment profile and keep serving. Enter or closed input cancels without changing anything. Choice 2 needs no coordinator approval and works on any macOS; it never falls back to cleanup.

Full exit stops the launchd provider and disables its automatic restart before profile-removal guidance and a separate local cleanup confirmation. If a foreground provider is still running, cleanup is refused. The cleanup removes the current (v2) Secure Enclave signing key; a leftover v1 keychain item is neither read nor removed. Model downloads and server-side account history remain intact.

Choice 2 names this install's old Darkbloom profile as "Darkbloom Provider Enrollment" with the server that the unprivileged `profiles status -type enrollment` reports, says to remove nothing if no profile has exactly this name, and opens System Settings, where you click Remove. It asks for no administrator access and never removes a profile itself. See [`attestation.md`](./attestation.md#remove-the-retired-darkbloom-profile).

Code: `provider-swift/Sources/darkbloom/UnenrollCommand+Choice.swift` (`chooseUnenrollmentMode`, `performUnenrollment`); `provider-swift/Sources/darkbloom/UnenrollCommand+KeepServing.swift` (`guideRetiredProfileRemoval`); `provider-swift/Sources/darkbloom/UnenrollCommand.swift` (`performFullUnenrollment`). Noninteractive use requires an explicit mode flag.

```bash
darkbloom unenroll [--force] [--no-open]
darkbloom unenroll --keep-serving [--no-open]
```

| Flag | Description |
|------|-------------|
| `--force` | Select full exit and confirm local cleanup; cannot combine with `--keep-serving` |
| `--no-open` | Do not open System Settings |
| `--keep-serving` | Select removal of the retired Darkbloom profile directly, retaining account/keys/data |

## `darkbloom local`

Serve only you, and print the local API's address and key: the
OpenAI-compatible server of **Only me** or **Both** on this Mac. Where nothing
serves it starts Only me first; where Darkbloom serves it asks, in a terminal
only, before switching ([what it does on each Mac](#darkbloom-local)).

```bash
darkbloom local [--model <id>]... [--json]
```

`darkbloom local` reads `~/.darkbloom/local.json`, but only advertises it if the
recorded server process is still alive. On a Mac of a pair whose local API runs
on another Mac, that record is this Mac's relay's (written by its cluster
service): its own address and its own key. Without it, or with the pair's other
Mac away, it says why, as `darkbloom status` does.

Under the key, a `key file:` line names the file that holds it, for tools that
read the key from a file: `~/.darkbloom/local_token`, this Mac's own key. On a
pair's API (the leading Mac's, or this Mac's relay to it), the pair's key works
too, and the line says so: ``key file: ~/.darkbloom/local_token (the pair's key,
in ~/.darkbloom/cluster_local_token, works here too)`` (`Local.keyFileLine`).

## `darkbloom route`

Where your requests go when this Mac's local API can't take them: this Mac
only, your other Macs (free), or your Macs first and then the Darkbloom network
(billed), from `[local] route` and a saved account API key.

```bash
darkbloom route this-mac       # your requests stay on this Mac
darkbloom route my-macs        # then your other Macs (free); needs the account key
darkbloom route my-macs-first  # then your other Macs (free), then the Darkbloom network (billed); needs the key
darkbloom route key            # ask for the key with hidden input, check it, save it in the Keychain
darkbloom route key --stdin    # read it from standard input
darkbloom route key --remove   # remove it: requests stay on this Mac
```

No output line contains the key. Details: [the three routes](#darkbloom-route-this-mac-my-macs-my-macs-first)
and [`darkbloom route key`](#darkbloom-route-key).

## `darkbloom logs`

Show provider logs from macOS unified logging or the legacy log file.

```bash
darkbloom logs [--file] [--follow] [--last <duration>] [--debug] [--lines <n>]
```

| Flag | Description |
|------|-------------|
| `--file` | Read from the legacy log file instead of unified logging |
| `--follow`, `-f` | Stream new lines |
| `--last <duration>` | Historical window, e.g. `1h`, `30m`, `24h` |
| `--debug` | Include debug-level messages |
| `--lines <n>` | Number of lines (only with `--file`) |

### Update lines

A single Mac's background update writes one fixed public line for each step
at the level unified logging keeps on disk (notice), so `darkbloom logs --last 24h`
still shows an update hours later. The progress lines beside them name the
versions and reasons; they are private info lines, which unified logging keeps
only in memory (`provider-swift/Sources/ProviderCore/ProviderLoop+AutoUpdate.swift`,
`autoUpdateNotice`; Only me's background service writes the same lines). A check
that finds this Mac up to date writes none. A pair's update is logged by its
cluster service.

| Line | Step |
|---|---|
| `Auto-update: a newer release is available; staging it while serving` | Download, verification and staging begin |
| `Auto-update: new release staged; draining requests before installing it` | Admission closes; in-flight requests finish |
| `Auto-update: a newer release is installed; draining requests before the restart` | An installed release is not running yet |
| `Auto-update: new release installed; restarting into it` | The restart is issued |
| `Auto-update deferred: requests did not finish in time; nothing installed` | The drain ran out of time; serving resumed |
| `Auto-update: the latest release is quarantined on this Mac; staying on this one` | The latest release failed here before |
| `Auto-update: release check failed; the next check tries again` | The release check failed |
| `Auto-update: download or staging failed; staying on this release` | Staging failed; serving never stopped |
| `Auto-update: installing the staged release failed; staying on this release` | The install failed after the drain |
| `Auto-update: restart into the new release failed; serving on this release` | The restart failed |

### Unload lines

Each time the provider unloads a resident model it writes, once the unload has
happened, one fixed public line naming the cause, at the level unified logging
keeps on disk (notice), so `darkbloom logs --last 24h` and a support report still
show it. The line never names the model: the model, the cause and the time go
to the daemon
state file's `recent_unloads` (the latest eight), which `darkbloom status` reads
(`provider-swift/Sources/ProviderCore/ProviderLoop+ResidencyEvidence.swift`,
`ResidencyUnloadCause`). The private info line beside each one still names the
model; unified logging keeps it only in memory.

| Line | Cause |
|---|---|
| `Model unloaded: idle timeout (idle_timeout_mins). Run darkbloom status.` | No request within `idle_timeout_mins` (never with Always Ready, `0`) |
| `Model unloaded: every model slot was in use for another load (max_model_slots)` | Another model loaded while every slot was in use |
| `Model unloaded: its memory was needed to load another model` | Free memory was short for another model's load |
| `Model unloaded: an idle model made room for a selected model` | A selected model waiting to load needed the room |
| `Model unloaded: an Autopilot command` | An Autopilot command unloaded it |
| `Model unloaded: an older Autopilot build was retired` | A release retired an older Autopilot build |

### Refusal lines

A request refused as a client error, before its inference task or while its
prompt is prepared, writes one fixed public line: the failure category, then a
reason from the closed `InferenceRefusalReason` set
(`provider-swift/Sources/ProviderCore/Inference/Engine/InferenceRefusalReason.swift`).
A private line pairs the request ID with the same reason; neither contains
request text. The `inference_error` frame sent to the coordinator carries the
same reason as `refusal_reason`, with one fixed sentence for it as
`refusal_message` (`InferenceRefusalReason.clientMessage`); its `error` text is
unchanged ([`inference_error`](../reference/protocol-messages.md#inference_error)).
A prompt-time refusal takes its reason from the typed
error (`InferenceRefusalReason.init(promptRefusal:)`): the `refusal` a prompt
policy attaches to `MultiModelBatchSchedulerEngineError.invalidToolPayload`, or
the error case itself. Other failures, and a client refusal that names no
reason, keep the bare category, such as `Inference failure: invalid request`
(`provider-swift/Sources/ProviderCore/Inference/Engine/InferenceFailure.swift`,
`InferenceFailureLogger`).

| Line | Refused because | Source |
|---|---|---|
| `Inference failure: invalid request (missing sender key)` | The sealed request has no 32-byte sender key | `provider-swift/Sources/ProviderCore/ProviderLoop+InferenceHandler.swift` (`handleInferenceRequest`) |
| `Inference failure: invalid request (undecryptable request)` | The body does not decrypt with this provider's key | same |
| `Inference failure: invalid request (reserved tool schema metadata)` | Tools carry coordinator-only schema metadata without its authenticated protocol, or GLM-5.3-Flash tools carry it at all | same; `GLM5NextPromptPolicy.RawControls` |
| `Inference failure: invalid request (sealed for a blind request)` | The body carries `_darkbloom_blind` on a frame that is not a [blind request](../reference/protocol-messages.md#blind-requests) | `provider-swift/Sources/ProviderCore/ProviderLoop+InferenceHandler.swift` (`handleInferenceRequest`) |
| `Inference failure: invalid request (malformed body)` | The body is not a JSON chat request object | `InferenceRefusalReason.init(chatDecodeFailure:)` |
| `Inference failure: invalid request (invalid messages)` | A message does not decode, such as a content part without its URL, or a content part has a type no engine serves (`input_file`, `input_video`, `refusal`, ...) | same; `provider-swift/Sources/ProviderCore/ProviderLoop+InferenceHandler.swift` (`unsupportedContentPartType`) |
| `Inference failure: invalid request (unsupported message role)` | A role other than `system`, `user`, `assistant` or `tool` and their aliases `developer` and `function` | same; `InboundChatNormalization` |
| `Inference failure: invalid request (invalid tool history)` | A history tool call or result does not decode, such as a call without `type` or a non-object legacy `function_call` | same |
| `Inference failure: invalid request (invalid tool arguments)` | A history call's `arguments` is not a string | same |
| `Inference failure: invalid request (invalid tool declaration)` | A declared tool does not decode, such as a function without a name | same; `GLM5NextPromptPolicy.RawControls` |
| `Inference failure: invalid request (invalid tool choice)` | `tool_choice` does not decode, such as a named choice without a name | same |
| `Inference failure: invalid request (unsupported response format)` | `response_format` does not decode, such as `json_schema` without `schema` | same |
| `Inference failure: invalid request (invalid request field)` | Another field has the wrong type, such as a string `temperature` | same |
| `Inference failure: invalid request (unsupported reasoning control)` | A reasoning or template control the model refuses: an unknown effort, a non-positive budget, `preserve_thinking`, an unknown `reasoning` member, `thinking` key or `chat_template_kwargs` key, or a non-Boolean switch; also a `reasoning` field that does not decode, such as a string `reasoning.enabled` | `ProviderPromptContractPipeline.nativeControlsRefusal`; `InferenceRefusalReason.init(chatDecodeFailure:)` |
| `Inference failure: invalid request (contradictory reasoning controls)` | Thinking-off beside a thinking-on switch, effort or budget, or a `reasoning.context` that contradicts `clear_thinking` | `ProviderPromptContractPipeline.nativeControlsRefusal` |
| `Inference failure: invalid request (unsupported tool type)` | A GLM-5.3-Flash tool declaration whose type is not `function` | same |
| `Inference failure: invalid request (invalid tool schema)` | A GLM-5.3-Flash tool schema nested too deeply or holding a number beyond a double, or, with `DARKBLOOM_GLM_REFERENCE_TOOL_HISTORY=0`, a number it cannot represent exactly | same |
| `Inference failure: invalid media (unsupported audio)` | Audio input to a model without native audio | `MediaIngest.rejectUnsupportedAudio` |
| `Inference failure: invalid request (unanswered tool call)` | A GLM-5.3-Flash or Gemma 4 history call has no result before the next non-tool message or the end of the conversation | `GLM5NextPromptPolicy.validateHistory`; `Gemma4TurnStructure` |
| `Inference failure: invalid request (unmatched tool result)` | A tool result names no pending call of the turn before it, repeats one, carries `tool_calls`, or follows no assistant `tool_calls` at all (every model), or a GPT-OSS result after split calls has no `tool_call_id` | same; `ChatTemplateFixes.validateGenericToolHistory`; `GPTOSSHarmonyTemplateFix`; `Gemma4TurnStructure` |
| `Inference failure: invalid request (native delimiter in history)` | With `DARKBLOOM_GLM_REFERENCE_TOOL_HISTORY=0` only: a history argument name or string value contains GLM tool-call delimiter text | `GLM5NextPromptPolicy.normalizedTextInput` |
| `Inference failure: invalid request (non-text content)` | Image, video or other non-text content on GLM-5.3-Flash's text path | same |
| `Inference failure: invalid request (unsupported forced tool choice)` | A required or named `tool_choice` the model cannot enforce: a schema outside the enforceable subset, or GLM-5.3-Flash image or video input | `ToolChoicePromptPolicy`; `MultiModelBatchSchedulerEngine` |
| `Inference failure: invalid request (request exceeds context)` | An output reservation is invalid; with `DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR=0`, also a prompt that alone fills the model's context window on one Mac (on by default, that prompt logs as `Inference failure: capacity`, as a pair's does) | `EngineV2Bridge` (`advertisedContextExceeded`, `promptExceedsContext`) |
| `Inference failure: invalid request (unsupported output control)` | An output control the model's engine cannot honor, such as logprobs on an engine without them | `EngineV2Bridge.nativeOutputControlRefusal` |
| `Inference failure: invalid request (missing user query)` | No user turn is more than a `<tool_response>` wrapper, such as a system-only conversation, on Qwen 3.5, 3.6 and 3.8 and Ternary Bonsai 2, whose templates raise "No user query found in messages." | `Qwen35TemplateFix.validateUserQuery` |
| `Inference failure: invalid request (media role not rendered)` | An image or video in a system, assistant or tool message that the model's chat template refuses (Qwen 3.5–3.8 raise on a system-message image) or leaves without a placeholder (Gemma 4 renders only the text of its first system message and of tool results), so the model could not see it. vLLM refuses the same request | `EngineV2VisionPrefill.prepare` (`isUnrenderedMedia`) |

Prompt-time refusals also use the earlier reasons: a GLM-5.3-Flash history call
with an empty or repeated ID, a bad function name or a non-assistant role, a
first history call without `function.name` on any model, a repeated GPT-OSS
call ID and an inconsistent Gemma 4 tool-result owner are
`invalid tool history`; required or named `tool_choice` with image or video
input is `unsupported forced tool choice`; history `arguments` that are not one JSON
object (malformed, a trailing comma, two objects, a number beyond a double; on
GLM-5.3-Flash with `DARKBLOOM_GLM_REFERENCE_TOOL_HISTORY=0` also duplicate keys
or a number that does not survive the round trip) are `invalid tool arguments`; an invalid or repeated
tool name is `invalid tool declaration`; a required choice without tools or a
named choice of an undeclared function is `invalid tool choice`; a JSON
`response_format` with image or video input on a GLM-5.3-Flash cluster pair is
`unsupported response format`;
and render-time control rechecks keep
`unsupported reasoning control` and `contradictory reasoning controls`.

Boot-security diagnostics pass only when SIP and authenticated root are both positively enabled. A missing reading produces a warning, and failed diagnostic commands time out with unknown fields. APNs history is rendered under APNs code-identity readiness on all supported macOS versions, even without an App Attest snapshot. An absent history file is omitted. Zero observed pushes is `[INFO]` with an indeterminate delivery result, not a warning: cached code identity may avoid APNs entirely. Informational results do not fail `--strict`. A recorded App Attest `environment_mismatch` fails the signing diagnostic even when the entitlement is a known production/development value. APNs token presence follows late callbacks; a recorded reply means the local WebSocket write completed, not that the coordinator verified it.

## `darkbloom report`

Collect recent Darkbloom provider unified logs and explicitly upload them to the
coordinator for troubleshooting.

```bash
darkbloom report [--last <duration>] [--dry-run]
```

| Flag | Description |
|------|-------------|
| `--last <duration>` | Time window, e.g. `1h`, `6h`, `24h` |
| `--dry-run` | Print the exact report locally without uploading |

The assembled upload reserves room for App Attest evidence within the coordinator's 10 MiB raw-body limit; older provider-log lines are trimmed as needed. `--dry-run` prints this same bounded payload.

The command runs only when invoked by the provider operator. It collects the
`dev.darkbloom.provider` subsystem, preserves macOS unified-log privacy
redaction, and does not include debug-level messages. Automatic report upload is
disabled.

The device-wide log collector allows 30 seconds, then a 250 ms termination grace before killing an unresponsive child. A timeout returns unavailable evidence without an unbounded wait (`DeviceCheckEvidence.runLog`). Reads retain at most the newest 8 MiB of stdout and 4 KiB of stderr. Parsing skips lines over 64 KiB and retains only the newest 200 matching events in a ring; the output describes the collected log tail rather than claiming complete two-hour coverage.

It also appends App Attest evidence as extra NDJSON lines:

- the daemon's local App Attest snapshot (`source`
  `darkbloom.app_attest_state`), with key history refreshed after each proof,
  ages advanced to report time, process start and the native error chain;
- the APNs push receipt/reply summary;
- device-wide `devicecheckd` / `com.apple.appattest` observations from the last
  2 h (`source` `darkbloom.devicecheck_evidence`). Every outcome carries
  `scope=device_wide` and `attribution=not_attributable_to_darkbloom`: other apps
  can cause these events, so they do not establish this provider's key state.
  Only timestamp, category, message type and closed-pattern numeric matches
  remain, such as `SecKeyCreateSignature failed`, `CryptoTokenKit Code`,
  `AKSError`, `Should fetch CD hash`, `invalidKey` and `unknownSystemFailure`.
  Message text, key identifiers and paths are dropped.

It also appends one line per darkbloom crash report (the provider or a CLI
command) from the last 7 days that is not a memory kill (`source`
`darkbloom.crash_summary`, at most 10), read from
`~/Library/Logs/DiagnosticReports`, `/Library/Logs/DiagnosticReports` and their
`Retired` folders (under `sudo`, the invoking user's). Only closed fields remain:
`exception_type` (such as `EXC_BREAKPOINT`), `signal` (such as `SIGTRAP`), the
faulting thread's queue label when it is the provider's own (`com.eigen.*` or
`io.darkbloom.*`), up to 8 symbol names from the provider executable's own frames,
the bracketed MLX error tag of a Swift fatal error (such as `[Event::Event]`),
`app_version` and the report's file name (only macOS's
`darkbloom-YYYY-MM-DD-HHMMSS.ips` form; an older name carrying the Mac's name is
dropped). The crash message itself, other threads, registers and paths are
dropped, and so is any symbol that holds a `/` or `~` (`FatalCrashReport` in
`provider-swift/Sources/ProviderCore/Diagnostics/`). The command prints how many
it found. On the next start after such a crash the provider logs the public line
`A darkbloom process crashed since the provider last started; darkbloom report
has its summary.` (memory kills keep their own OOM line).

It also appends one residency line from the daemon's state file (`source`
`darkbloom.residency_state`; `ReportResidencyEvidence` in
`provider-swift/Sources/darkbloom/Diagnostics/`): the models the daemon
advertised (`advertised_models`), selected (`selected_models`) and held warm
(`warm_models`); its latest unloads with their causes (`recent_unloads`, the same
causes as the [unload lines](#unload-lines)); the model and time of its last
model-load failure (`last_model_load_failure`, never its message); whether the
coordinator link was up and when the coordinator last sent work
(`coordinator_connected`, `coordinator_last_request_at`); and `requests_served`.
Times are epoch seconds. A model ID is included only when the daemon advertised
it to the coordinator and it is catalog-style (a name, or an organization and a
name, of ASCII letters, digits, `.`, `_` and `-`, each part starting with a
letter or digit); any other ID, such as a model loaded only on this Mac, is
counted in `unshown_models`, never included. The command prints `Residency: one
line from the provider's state (...)` before it uploads, and the report is sent
only when
the operator runs it. Without a state
file the line is `{"source":"darkbloom.residency_state","state":"absent"}`. The
provider's own load, unload and request lines are private info lines that
unified logging keeps only in memory, so this line is what lets a report tell a
model that failed to load from requests that failed or from no work being sent.

macOS lets only administrator accounts read the system log. From a standard
account, macOS answers `Operation not permitted`. The command reports this and
still uploads the App Attest snapshot. To include the logs, run it from an
administrator account, or run `sudo darkbloom report` if this account is allowed
to use sudo. Under `sudo` it reads the invoking user's daemon state and provider
config (unless `--config` is given), plus that user's `~/.darkbloom/auth_token`
through `AuthTokenStore.loadReadOnly`. It writes no config or token file as
root. In a debug build, an explicit nonempty `DARKBLOOM_AUTH_TOKEN_PATH` replaces that token
path. See `ReportAppAttestEvidence` in
`provider-swift/Sources/darkbloom/Diagnostics/`. `--dry-run` prints every appended
line before anything is uploaded.

In release builds (`ServiceLaunchCheck.enforcedInThisBuild`), authenticated report
uploads require an `https://` coordinator URL, attach `Authorization: Bearer` only
when the upload URL's normalized `(scheme, host, port)` matches the token's recorded
issuer origin (`Report.buildUploadRequest`, `ReportAppAttestEvidence.authTokenIssuer`),
and refuse cross-origin or HTTPS-downgrade redirects (`ReportRedirectDelegate`).

The internal `darkbloom cluster worker-owner --stdio` subcommand (`ClusterWorkerOwnerCommand.swift`)
applies the same release serving hardening (`Start.requireServiceLaunch(.part)`,
environment scrubbing, core-dump disabling, `PT_DENY_ATTACH`, and `ServingHardening.live().issues`)
before launching a rank worker.

## `darkbloom watchdog`

Internal command used by the launchd crash-recovery watchdog. Not intended for
manual use.

The watchdog checks every 60 s (`WatchdogAgent.checkIntervalSeconds`). A loaded
provider job that is down is restarted after a grace window, timed from the first
tick that saw it down (`WatchdogPolicy.graceSeconds`):

| How it went down | Evidence | Grace |
|------------------|----------|-------|
| Unexpected exit (a fatal error or trap, a crash signal, SIGKILL, jetsam) | launchd has no live process and `provider-run.json` still says `running`: the process never recorded a clean stop | 30 s (`confirmedExitGraceSeconds`): the next tick restarts it |
| Unexpected exit soon after the last restart (a crash loop) | as above, and the provider stayed up less than 15 min since the last restart | 5 min (`defaultGraceSeconds`), as before; the crash-loop guard is unchanged |
| Hung (alive, no fresh heartbeat) | launchd still has a live process | 5 min |
| Stopped cleanly but still loaded (an update relaunch, a SIGTERM shutdown) | `provider-run.json` says `clean` | 5 min |
| Stopped with `darkbloom stop` | the job is unloaded / disabled | never restarted |

The first log line names the case: `provider exited without a clean stop — will
restart in 30s if it stays down`, or `provider appears down — will restart in
300s if it stays down`. The restart itself takes the same recovery path, lifecycle
lease and update/rollback rules either way.

If the provider job is absent (launchd booted it out; `darkbloom stop` disables
it instead), recovery requires `provider.auto_restart`, an installed matching
`RunAtLoad` plist, an explicit enabled launchd override and no live provider
identity. After the normal grace period, the watchdog bootstraps that plist under
the lifecycle lease shared with stop and update. It never enables a disabled job,
so a deliberate stop stays stopped. It never does this for a cluster member's
job, or while the pair runs on this Mac (`ClusterService.pairServesHere`): the
pair's own supervision owns those. The watchdog checks both when its tick
starts (`Watchdog.recoversAbsentJob`), and every sample of the job under the
lease checks them again, the last one just before the bootstrap. Pending
candidates use the existing failed-attempt threshold, verified rollback and
refused-rollback retry backoff after grace. A confirmed attempt is charged once;
an expired refusal backoff permits one retry of the intact candidate. Rollback
errors reload durable state before recording the refusal, preserving a rollback
that committed before cleanup failed. This path downloads no update.

Its launchctl probes and its bootstrap each have a three-second bound. A
missing-service diagnostic must name the complete provider label; an error about
a different service does not authorize recovery. A successful registration
records the version-scoped restart count; it does not prove provider health. An
uncertain bootstrap result keeps any staged crash-loop protection without
recording a restart, and the next tick looks at launchd again. A candidate's
launch intent is saved before the bootstrap; an uncertain result keeps that
intent without charging a failure. On a loaded tick, run or process evidence can
confirm the pending attempt under the lease; a registration with zero runs alone
cannot. See `provider-swift/Sources/ProviderCore/Service/AbsentProviderRecovery.swift`
and `provider-swift/Sources/darkbloom/WatchdogCommand.swift`.

## Native pair batch diagnostics

The developer helper `darkbloom-cluster-pair-check run` accepts
`--batch-trace yes|no` (default `no`) and `--batch-logit-directory <absolute-path>`
(default unset). Both require an eligible Qwen plain-pipeline batch with 2...8
lanes and `--evidence none`. The trace writes one content-free geometry summary
on rank 0. The directory belongs to rank 1's Mac, regardless of `--local-rank`;
its parent must exist, and the helper creates a private final directory if needed.
It holds raw native logit rows and private request/frontier metadata at fixed
output ordinals 0, 1, 30, 37, 78 and 88. Capture is bounded and never overwrites.
These diagnostics neither change token selection nor establish normal final-row
qualification or performance. Sources:
`libs/darkbloom-cluster-worker/Sources/PairCheck/PairCheck.swift` (`PairCheck.run`),
`libs/darkbloom-cluster-worker/Sources/DarkbloomClusterQualification/PairConfiguration.swift`
(`validate`, `launchScript`), and [test boundaries](../developer/test.md#two-mac-cluster-checks).

## Pair batch lane parity

`darkbloom-cluster-pair-check run --batch-lanes N --batch-request REQUEST.json ...`
runs each batch request alone in the loaded session, then each `--batch-wave N`
starts the first N together (`--batch-stagger-ms` apart; `--batch-cancel-after T`
cancels a wave's last request after T tokens). A tensor-parallel run fails when a
lane's tokens differ from its request alone. In another mode the run records
the comparison (`matchesSolo`, `firstDifferenceIndex`, `allMatchSolo`) and fails
on it only with `--batch-require-parity yes`, which needs the requests run alone
first (`--batch-solo yes`, the default). Use it for a pipeline's lane
qualification: the pass rule is the same for every mode, each request's tokens
equal to its run alone at every width.

`--batch-logprobs K` (1...20, tensor parallel with batch requests only) makes
every batch request, alone and in its waves, ask for each committed token's
logprob and its K most likely alternatives, which tensor-parallel workers send
(a pipeline worker refuses such a request). The report keeps them per request as
IEEE-754 bit patterns (`logprobBits`, `[logprob, token 1, logprob 1, ...]` per
token, and their `logprobsSHA256`); a token sent without them, or with another
count, fails its request (`ClusterWorkerRequest`), so record i is token i's.
Each wave's are compared with the requests'
alone bit for bit (`logprobsMatchSolo`, `firstLogprobDifferenceIndex`,
`allLogprobsMatchSolo`); a cancelled lane is compared as far as it got. A lane
whose logprobs differ fails the run even when its tokens match.

A request that asks for logprobs may take another decode path than one that
doesn't: Qwen tensor parallel decodes it without its assistant, one token per
step, as the product does, and GLM checks its rounds' proposals by replaying the
draws. To qualify both paths, run once without the option (token parity) and
once with it (token and logprob parity).

Sources: `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterQualification/PairDriver.swift`
(`runBatchWave`, `compareLogprobs`), `PairConfiguration.swift` (`batchLogprobs`,
`batchRequireParity`, `batchSampling`) and `QualificationReports.swift` (`PairBatchRequestTiming`).
`bash libs/darkbloom-cluster-worker/Tests/QualificationChecks/run.sh` drives
these waves through two fake workers that serve batch lanes.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Success, `--help`, `--version` |
| `1` | `ExitCode.failure` — every runtime error listed above |
| `64` | swift-argument-parser validation error (unknown flag, missing positional, `fan configure` with no option) |
| `130` | `darkbloom sandbox setup` stopped with Ctrl-C while the add-on installer ran |
| `2`, `3`, `4`, other | `darkbloom sandbox setup` exits with a failing add-on installer's own status ([what each means](#installer-progress-events)); `sandbox logs` and `sandbox uninstall` with `tail`'s or the add-on's |
| `3`, `4`, `5`, `6`, `7` | `darkbloom cluster status`: not serving yet, stopped, the other Mac isn't answering, not in a cluster, this Mac's pairing record couldn't be read ([`darkbloom cluster status`](#darkbloom-cluster-status)) |
| `0`, `1`, `3`, `4`, `5`, `64` | `darkbloom start` without a terminal and `darkbloom restart` on a paired Mac: serving; not started (no model chosen, the cluster unreachable, a part still releasing); not serving yet; stopped; the other Mac isn't answering; single-Mac options without `--solo` ([`darkbloom start`](#darkbloom-start)) |
| `75`, `76` | `darkbloom start --cluster-member`: the JACCL guard tore a wedged collective down (`75`); the other Darkbloom app holds this Mac's GPU, or (DevNet) production serves here, so the member's start is refused with that reason on its `Error:` line (`76`, reserved for that alone). The `--always-on` supervisor restarts after `75` without counting a startup failure, and waits for the hold to end after `76` without counting anything ([always-on members](./cluster-always-on.md#what-the-supervisor-does)) |

## Paths and identifiers

The variables in parentheses move a file in a debug build only (tests,
development); a release build keeps every file in its install directory
(`LocationOverride`, `provider-swift/Sources/ProviderBuildEnvironment/LocationOverride.swift`).

| Item | Value | Source |
|---|---|---|
| Install root | `~/.darkbloom/` | `scripts/install.sh` (`INSTALL_DIR`) |
| App bundle | `~/.darkbloom/Darkbloom.app`; swapped atomically, backup in `.install-backup-*` during the swap | `scripts/install.sh` (`commit_staged_app`) |
| CLI symlinks | `~/.darkbloom/bin/darkbloom`, `darkbloom-enclave`, `mlx.metallib` → `../Darkbloom.app/Contents/MacOS/*`; best-effort `/usr/local/bin/darkbloom` | `scripts/install.sh` |
| Capability markers | `Darkbloom.app/Contents/Resources/darkbloom-runtime-capabilities/{paged-kernel-v1,fan-helper-v1}` | `scripts/install.sh` (`verify_staged_app`, `verify_fan_helper_capability`) |
| Config | `~/.config/darkbloom/provider.toml` (or `--config`); retired legacy locations are not read | `provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift` (`defaultConfigPath`) |
| Device token | `~/.darkbloom/auth_token` (`DARKBLOOM_AUTH_TOKEN_PATH`) | `provider-swift/Sources/ProviderCore/Auth/DeviceAuth.swift` |
| Local-mode token / discovery | `~/.darkbloom/local_token`, `~/.darkbloom/local.json` (`DARKBLOOM_LOCAL_DIR`), both `0600` | `provider-swift/Sources/ProviderCore/Server/LocalEndpoint.swift` |
| Daemon state | `~/.darkbloom/daemon-state.json` (`DARKBLOOM_STATE_FILE`) | `provider-swift/Sources/ProviderCore/Service/DaemonStateFile.swift` |
| Add-on runtime | `~/.darkbloom/runtime/` (`0700`): `addon.sock` (`0600`, test override `DARKBLOOM_ADDON_SOCKET`), `addon-hold.json` (`0600`, active holds) and the add-on's `ownership.lock` ([IPC reference](../reference/addon-hold-ipc.md#files)) | `provider-swift/Sources/ProviderCore/Addon/AddonHoldPaths.swift` (`AddonHoldPaths`) |
| Darkbloom Sandbox add-on | `~/DarkbloomSandbox/` (test override `DARKBLOOM_SANDBOX_ROOT`), owned by the add-on: the CLI runs its `darkbloom-sandbox` command and reads `agent/agent.log` | `provider-swift/Sources/darkbloom/Sandbox/SandboxAddon.swift` (`SandboxAddon`) |
| PID file | `~/.darkbloom/provider.pid` (`DARKBLOOM_PID_FILE`) | `provider-swift/Sources/ProviderCore/Service/ProcessLifecycle.swift` |
| Warm-model journal | `~/.darkbloom/loaded-models.json` (`DARKBLOOM_LOADED_MODELS_FILE`) | `provider-swift/Sources/ProviderCore/Service/LoadedModelsStore.swift` |
| Verified weight hashes | `~/.darkbloom/verified-weights.json` (`DARKBLOOM_VERIFIED_WEIGHTS_FILE`), `0600`; managed GLM load hashes bound to file identities, reused for startup registration | `provider-swift/Sources/ProviderCore/Service/VerifiedWeightHashStore.swift` |
| Watchdog state | `~/.darkbloom/watchdog-state.json` (`DARKBLOOM_WATCHDOG_STATE`) | `provider-swift/Sources/ProviderCore/Service/WatchdogState.swift` |
| KV-backend crash-loop guard | `~/.darkbloom/kv-backend-guard.json` (`DARKBLOOM_KV_BACKEND_GUARD`) | `provider-swift/Sources/ProviderCore/Service/KVBackendGuard.swift` |
| App Attest stall restart marker | `app-attest-stall-restart.json` beside the daemon state file, `0600`; time of the last automatic App Attest restart, for a stalled DeviceCheck call or for `is_supported_false` ([limits](../reference/app-attest-shadow.md#bounds-and-credential-lifecycle)) | `provider-swift/Sources/ProviderAppAttest/AppAttestStallRestart.swift` (`AppAttestStallRestartMarker`) |
| App Attest verified marker | `app-attest-verified.json` beside the daemon state file, `0600`; time of the last coordinator App Attest authorization, rewritten at most once per hour. When it is missing at serve start, it is seeded once from the previous daemon state (the last Apple success of an attested key, or an App Attest grant left by an unclean exit), with evidence from the last 7 days. It only allows the `is_supported_false` restart; it never authorizes serving | `provider-swift/Sources/ProviderAppAttest/AppAttestStallRestart.swift` (`AppAttestVerifiedMarker`) |
| Provider run marker | `provider-run.json` beside the daemon state file, `0600`. Set to `running` when a serve process starts and to `clean` (with cause) after its drain or before an update/stall relaunch. Explicit update/stall relaunch causes survive later generic termination callbacks; a failed hand-off restores running state and clears the cause. The next process derives `previous_exit` and `start_reason` from it, and keeps the previous process's clean-stop cause in its own record (`previous_exit_cause`). The watchdog reads it to time a pending release's startup window ([`darkbloom update`](#darkbloom-update)), and to tell a confirmed unexpected exit (still `running` with no live process) from a clean stop when it sizes the restart grace ([`darkbloom watchdog`](#darkbloom-watchdog)) | `provider-swift/Sources/ProviderCore/Service/ProviderRunMarker.swift`, `ProviderProcessRun.swift` |
| APNs push history | `apns-push-history.json` beside the daemon state file, `0600`. The last 50 code-identity push receipt times and reply times, plus whether a device token was present. No token, nonce or payload | `provider-swift/Sources/ProviderCore/Apns/APNsPushHistory.swift` |
| Provider LaunchAgent | label `io.darkbloom.provider`; `~/Library/LaunchAgents/io.darkbloom.provider.plist`; `RunAtLoad = true`, `KeepAlive = false`; stdout/stderr → `~/.darkbloom/provider.log` (owner-only, `ProviderLogFile`) | `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift` (`label`, `plistPath`, `logPath`) |
| Watchdog LaunchAgent | label `io.darkbloom.watchdog`; `~/Library/LaunchAgents/io.darkbloom.watchdog.plist`; log `~/.darkbloom/watchdog.log` | `provider-swift/Sources/ProviderCore/Service/WatchdogAgent.swift` |
| Unified-log subsystem | `dev.darkbloom.provider` | `provider-swift/Sources/darkbloom/LogsCommand.swift` (`Logs.subsystem`) |
| Model cache | Hugging Face hub layout under the [resolved model cache](../reference/configuration.md#model-cache-location) | `provider-swift/Sources/ProviderCoreFoundation/ModelScanner+CacheDirectory.swift` (`ModelScanner.resolveCache`) |
| Keychain KEK item | service `io.darkbloom.kv.kek.v2` in the key epoch's access group (`SLDQ2GJ6TL.io.darkbloom.provider.keys.e<epoch>`); the items earlier epochs left (the shared group `SLDQ2GJ6TL.io.darkbloom.provider`: `…kv.kek.v1` and `…kv.kek.v2`) are never read and are deleted at every load of the cache key | `provider-swift/Sources/ProviderCore/KVCache/WrappedKEKStorage.swift` (`defaultService`, `retiredEntries`); `provider-swift/Sources/ProviderBuildEnvironment/KeychainAccessGroup.swift` (`currentKeys`) |
| Secure Enclave key label | `io.darkbloom.provider.attestation-signing.v2`; a leftover retired `…v1` item is never read | `provider-swift/Sources/ProviderCore/Security/PersistentEnclaveKey.swift` (`defaultLabel`) |
| Apple Team ID | `SLDQ2GJ6TL` (pinned in installer requirements and fan IPC) | `scripts/install.sh`; `provider-swift/Sources/DarkbloomSigningIdentity/DarkbloomSigningIdentity.swift` (`teamID`); `provider-swift/Sources/DarkbloomFanProtocol/FanIPC.swift` (`teamID`) |
| Signing certificates | SHA-1 `95b67556e04653f56ba5411d20d33dd263ef6e2a` (Developer ID Application: Eigen Labs, Inc., serial `08B5180DB23D4C0B`). The installer, the self-updater and its rollback, `fan enable`, the fan helper and the desktop app accept Darkbloom code only when a listed certificate signed it; see [signing certificates](../operations/provider-release.md#signing-certificates) | `provider-swift/Sources/DarkbloomSigningIdentity/DarkbloomSigningIdentity.swift` (`certificateSHA1s`, `requirement`); `scripts/install.sh` |
| Fan helper files | `/Library/PrivilegedHelperTools/io.darkbloom.fan-helper`, `/Library/LaunchDaemons/io.darkbloom.fan.plist`, `/Library/Application Support/Darkbloom/fan-policy.json`, `…/fan-session.json` | `provider-swift/Sources/DarkbloomFanService/FanServiceConfiguration.swift` |

### `provider.toml` keys read by the CLI

Defaults are the `ProviderConfig` initialisers
(`provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift`); a missing
key decodes to its default, and that file is the complete schema (this table
lists the keys an operator is likely to set). Environment variables, which
override `provider.toml` for one process, are in
[`reference/configuration.md`](../reference/configuration.md#provider-cli-darkbloom).

| Key | Default | Effect |
|---|---|---|
| `[provider] memory_reserve_gb | 4 | GiB withheld from the selected OS-available/MLX load budget; the larger unified-cap reserve still applies. By default OS availability includes inactive pages or, when larger, the reclaimable file page cache, so this is not a free-page floor. Set process-start DARKBLOOM_MEMORY_AVAILABILITY=free-only for shared hosts; see [memory admission](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/scheduling.md#shared-host-memory-admission). |
| `[provider] auto_update` | `true` | Startup + periodic self-update; on a `darkbloom cluster` Mac, the pair's coordinated update at its update slot ([cluster service](cluster-always-on.md#the-pairs-coordinated-update)) |
| `[provider] auto_restart` | `true` | Arm the watchdog LaunchAgent |
| `[provider] pressure_signals` | `false` | Config-backed beta `pressure-signals` (`provider-swift/Sources/ProviderCore/Config/BetaFeatures.swift`; `ProviderSettings.pressureSignals`). `DARKBLOOM_PROVIDER_PRESSURE_PROTOCOL` (primary) or `DARKBLOOM_PROVIDER_PRESSURE_SIGNALS` (alias) explicitly overrides it for one process: `1`/`true`/`on`/`yes` enable, `0`/`false`/`no`/`off` disable, unset or unknown defers to config; both are on the LaunchAgent passthrough list. When `true` the provider publishes `pressure_protocol: 1` and the optional `pressure` snapshot on `register`/`heartbeat`, sheds new coordinator work early under thermal/memory/queue pressure with `retry_after_ms` (never cancelling active work), and may carry `drain_reason`/`drain_deadline_ms` on `provider_drain`. Off (default) keeps the parent wire and admission behavior byte-for-byte. Restart after changing; see [beta features](./beta-features.md) and [protocol messages](../reference/protocol-messages.md#pressure-and-drain-signals) |
| `[provider] update_jitter_seconds` | `300` | Max random delay before an automatic install or a network provider drains a model for a prepared MTP replacement; serving continues during the delay. `0` disables jitter; capped at `3600`. Only me's (`--local`) MTP upgrades skip this delay. Random staggering provides no fleet availability guarantee (`provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift`, `updateJitterSeconds`; `provider-swift/Sources/ProviderCore/Update/UpdateJitter.swift`, `delay`; `provider-swift/Sources/ProviderCore/ProviderLoop+MTPDrain.swift`, `waitBeforeMTPUpgradeDrain`) |
| `[backend] enabled_models` | `[]` | Advertise only these ids; empty = all serveable. When set, it also bounds coordinator model commands and rollouts ([operator filter](../reference/configuration.md#provider-model-selection)) |
| `[backend] model_cache_directory` | unset | Explicit saved hub directory; set or import once with `models location`, clear with `--reset`. Ambient cache variables never override it; hand-written relative paths are anchored to the config file (`provider-swift/Sources/ProviderCore/Config/ModelCacheConfiguration.swift`, `ConfigManager.modelCacheDirectory`) |
| `[backend] idle_timeout_mins` | `60` | Unload a model idle this long; `0` disables; paused during active or explicitly paused Autopilot |
| `[backend] max_model_slots` | `3` | Resident models |
| `[backend] engine_v2_max_concurrent` | Absent: automatic, legacy `4` (`8` on M5 Pro, Max and Ultra for models on the native `auto` paged allowlist); explicit values preserved | Concurrent requests per engine, bounded by exact reviewed profile or legacy `[1, 8]`, architecture and memory. Only an automatic setting may inherit a reviewed or M5 paged higher default; a width above the configured one returns to it under Low Power Mode or a thermal state above nominal (the automatic M5 width only at serious or critical; fair keeps it). `ServingPerformanceProfiles`, `BackendSettings` |
| `[backend] engine_v2_max_concurrent_by_model` | `{}` | Exact model ID → operator cap; overrides the default for that model under the same qualification, architecture and memory bounds. `status` and `doctor` show the default policy and all configured model overrides, with unknown-profile bounds when different from the requested cap (`provider-swift/Sources/ProviderCore/Inference/Performance/ServingPerformanceProfile.swift`, `ServingPerformanceProfiles.summary`) |
| `[backend] engine_v2_kv_backend` | `"auto"` | `auto` / `paged` / `contiguous`; per-model table `engine_v2_kv_backend_by_model` takes precedence. Only live packed precision requires paged. Native auto follows the [exact qualified-artifact allowlist](../architecture/prefix-cache.md#kv-layouts) and retains observable contiguous fallback; checkpoint compression does not change it (`EngineV2KVBackendPolicy.parseSelection`, `preferredBackend`) |
| `[backend] engine_v2_kv_quantization` | `"native"` | Live attention precision: `balanced` K4/V4, `k8v4` K8/V4, `k8v8` K8/V8 or `native`. Explicit live packed `auto` selects paged; unavailable paging refuses rather than silently serving native. Its durable reuse remains the existing complete packed contract; legacy resident/tensor prefixes stay disabled. MiMo remains native (`EngineV2KVQuantizationPolicy.resolve`). |
| `[backend] engine_v2_kv_quantization_by_model` | `{}` | Exact model-ID live precision overrides the global setting; `DARKBLOOM_CBV2_KV_QUANTIZATION` overrides both. Existing explicit live `balanced` settings remain live packed. MiMo exclusion precedes parsing. |
| `[backend] engine_v2_kv_checkpoint_quantization` | `"balanced"` | Independent complete-checkpoint encoding request with the same four values. Nemotron 3.5 Lightning (`nemotron_h`) stores native rows unless the switch, a per-model setting or a global value other than `balanced` says otherwise: a saved `provider.toml` spells out `balanced`, so that word is not a choice there. Nemotron 3.5 Super stores native rows unless the switch or its own per-model setting says otherwise; this global value doesn't apply to it. Eligible native paged and contiguous targets encode older attention rows and restore to native state. Unsupported layouts retain native encoding; live-packed targets keep their existing packed format. This does not enable caching, force paging or reduce native memory admission. See [numerical limits and fallback](../architecture/kv-cache-quantization.md#native-execution-with-quantized-checkpoints). On a two-Mac cluster it also sets the pair's SSD prompt-prefix record precision for the pair's public model; both Macs must resolve the same value ([cluster record precision](../reference/configuration.md#cluster-ssd-prefix-record-precision)). |
| `[backend] engine_v2_kv_checkpoint_quantization_by_model` | `{}` | Exact model-ID checkpoint request overrides the global setting; `DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION` overrides both. MiMo remains native before parsing. |
| `[backend] engine_v2_kv_checkpoint_quantization_by_model."nvidia-nemotron-3.5-super"` | absent: `native` | Nemotron Super's managed slot gives its own entry a built-in `native` default, so a cache hit restores exactly what a cold prefill computes; the global `engine_v2_kv_checkpoint_quantization` does not apply to Super. An explicit entry or `DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION` selects a profile ([Super's durable checkpoints](../reference/ssd-kv-cache.md#complete-checkpoint-payload)). |
| `[backend] mtp_mode` | `auto` | Written by `darkbloom beta enable|disable mtp` |
| `[backend] mtp_drafter_path` | unset | Local server (`darkbloom start --local`) only: a directory holding an external assistant's `config.json` and `.safetensors` files, used instead of the catalog assistant. Coordinator serving ignores it, drafting with the catalog assistant (verified against its catalog manifest) or the model's embedded head, and logs one startup warning when it is set (`provider-swift/Sources/ProviderCore/Inference/MTP/MTPServingPolicy.swift`) |
| `[backend] mtp_acceptance` | unset (resolves to `exact` for every model since 0.10.18) | Local server only; coordinator serving ignores it, accepts exactly and logs one startup warning for a `typical` value (`MTPServingPolicy`). `exact` / `typical` draft acceptance for eligible sampled target-prefix requests. `typical` keeps a draft when the target's filtered probability for it is above `min(1, 0.2 * exp(-H))` (`H` = the target row's entropy in nats); sampled output is approximate, not distribution-exact. Greedy requests never change. Native MiMo remains exact and does not apply this preference. This setting does not enable disabled MTP or widen eligibility. Parsing ignores case and surrounding whitespace; unknown values warn and resolve to `exact` (`provider-swift/Sources/ProviderCore/Inference/MTP/MTPAcceptancePolicy.swift`, `resolve`) |
| `[backend] qwen4_ngram_residency_by_model` | `{}` (written only when set) | Qualified native Qwen4 model ID to `memory` or `ssd`: where its n-gram table lives. Projected into `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` before models are scanned, so quotes and loads agree; an operator's value of that variable wins, and a map one value cannot honour keeps every default. A release build ignores `ssd` and keeps every table in memory (`provider-swift/Sources/ProviderCore/Config/Qwen4NgramResidency.swift`, `projection`; [configuration](../reference/configuration.md#native-qwen4-n-gram-residency)) |
| `[backend] mtp_acceptance_by_model` | `{}` | Local server only, like `mtp_acceptance`. Exact model ID to acceptance string; overrides `mtp_acceptance` for that model. An unknown override resolves to `exact`, not the global value. Same eligibility and native MiMo exclusion as above (`MTPAcceptancePolicy.resolve`) |
| `[backend.model_autopilot] enabled` | `false` | Experimental cached-inventory enrollment/consent, not activation; nonempty verified inventory is required, and only a live lease enables residency control (`provider-swift/Sources/ProviderCore/Autopilot/ModelAutopilotSettings.swift`) |
| `[backend.model_autopilot] min_dwell_seconds` | `1800` | Minimum residence before Autopilot replacement; runtime clamps to `60...86400` (`ModelAutopilotSettings.effectiveMinDwellSeconds`) |
| `[backend.model_autopilot] pinned_models` | `[]` | Models autopilot must retain; configured `[backend] model` is additionally pinned (`provider-swift/Sources/ProviderCore/Autopilot/ProviderLoop+Autopilot.swift`, `autopilotPinnedModels`) |
| `[backend] startup_preload` | `true` | Preload `preload_models` when set, otherwise selected models (previously loaded first on coordinator starts), within slot and memory limits |
| `[coordinator] url` | Build default: `"wss://api.darkbloom.dev/ws/provider"` for prod builds, `"wss://api.dev.darkbloom.dev/ws/provider"` for dev release builds, `"wss://api.pentest.darkbloom.dev/ws/provider"` for pen-test release builds (`provider-swift/Sources/ProviderBuildEnvironment/Identity.generated.swift`) | The installer binds it to the coordinator that served it: another coordinator, such as dev, writes its URL; the production installer removes the line so this default applies (`scripts/install.sh`, `bind_provider_coordinator`) |
| `[coordinator] heartbeat_interval_secs` | `5` | Heartbeat; state file refresh is half of it |
| `[coordinator] private_only` | `false` | Serve only the owner's [self-route](./self-route.md) traffic |
| `[gemma_optimizations] prefill_layer18`, `weighted_r1` | `true` | See [beta features](./beta-features.md) |
| `config_version` | retired | Ignored top-level key left by releases up to v0.9.9; no longer written |
| `[backend] continuous_batching`, `adaptive_prefill`, `engine_v2`, `legacy_compiled_decode`, `kv_quant`, `mtp` | retired | Parsed for presence only; one startup WARN each (`RetiredCodingKeys`). The boolean `mtp` is superseded by `mtp_mode` |

Both precision parsers ignore case and surrounding whitespace. `k4v4`, `int4`
and `on` mean `balanced`; `int8` means `k8v8`; `off` and `0` mean `native`.
An empty value selects that control's default. Invalid selected values fail
parsing except on the early-excluded MiMo path. Native live execution does not
make a lossy checkpoint exact; choose native checkpoint storage as well when
an exact-native replay control is required.

Exact acceptance is the default for every model, and coordinator serving
always accepts exactly. To use typical acceptance on the local server
(`darkbloom start --local`), set `mtp_acceptance = "typical"` under `[backend]`
in `provider.toml`, or set one model's exact ID to `"typical"` in
`[backend.mtp_acceptance_by_model]`, and restart it. Per-model entries take precedence over the global value.
Removing both settings restores exact acceptance. The benchmark default `--mtp-acceptance exact`
is unchanged; see the [benchmark-only environment rule](../reference/configuration.md#engine-and-scheduler).

To try sending signed completion before the final capacity refresh on a
single Mac, set `DARKBLOOM_COALESCE_TERMINAL_CAPACITY=1` when starting the
provider. Independently, `DARKBLOOM_COALESCE_ADMIT_CAPACITY=1` schedules
the post-admission refresh in the background. Both are off by default and
forwarded to the LaunchAgent. See the
[scheduler environment reference](../reference/configuration.md#engine-and-scheduler).

For foreground/local mixed-prefill tuning, `DARKBLOOM_CBV2_MIXED_PREFILL_CAP`
sets a process-wide token cap and `DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL`
accepts comma-separated exact overrides such as `gemma-4-26b-qat-4bit=128,gpt-oss-20b=256`.
Per-model values precede the global value, then a reviewed performance profile.
Positive Gemma caps retain the 128-token floor; `0` defers prefill while decoding.
Pure-prefill stripes are unchanged. These variables are not forwarded to a LaunchAgent;
see the [scheduler environment reference](../reference/configuration.md#engine-and-scheduler).

### Gemma o4 parser switch

`DARKBLOOM_GEMMA_SCHEMA_COERCION` is read once when the process starts; the LaunchAgent forwards an operator value to the installed service (`0` turns it off, `1` on). The [configuration reference](../reference/configuration.md#engine-and-scheduler) gives its default ([SDK feature defaults](../reference/configuration.md#sdk-feature-defaults)) and rollback.

### MTP penalty-row switch

`DARKBLOOM_MTP_PENALTY_ROWS` is read once when the process starts; the LaunchAgent forwards an operator value to the installed service. On the catalog Qwen 3.5/3.6 builds (card default presence 1.5), Gemma 4 26B QAT and Inkling 2 Mini, rows with a presence or frequency penalty speculate with exact acceptance by default; `0` (or `false`, `no`, `off`) keeps them target-only, as before these builds opted in. The [configuration reference](../reference/configuration.md#engine-and-scheduler) gives its scope.

### MTP repetition-penalty-row switch

`DARKBLOOM_MTP_REPETITION_PENALTY_ROWS` is read once when the process starts; the LaunchAgent forwards an operator value to the installed service. On the catalog Qwen 3.5/3.6 builds, Gemma 4 26B QAT and Inkling 2 Mini, rows with a repetition penalty speculate with exact acceptance by default, so their output is the same as without speculation; `0` (or `false`, `no`, `off`) keeps them target-only, as before these builds opted in. The [configuration reference](../reference/configuration.md#engine-and-scheduler) gives its scope.

### MTP stop-string-row switch

`DARKBLOOM_MTP_STOP_STRING_ROWS` is read once when the process starts; the LaunchAgent forwards an operator value to the installed service. On the catalog Gemma 4 26B QAT build and Inkling 2 Mini, rows with `stop` strings speculate by default and stop at the first match exactly as without speculation; `0` (or `false`, `no`, `off`) keeps them target-only. The [configuration reference](../reference/configuration.md#engine-and-scheduler) gives its scope.

### MTP logprob-row switch

`DARKBLOOM_MTP_LOGPROB_ROWS` is read once when the process starts; the LaunchAgent forwards an operator value to the installed service. On Inkling 2 Mini, rows that request `logprobs` / `top_logprobs` speculate by default (with exact acceptance only), and every token's logprob and top logprobs are the values the same request gets without speculation; `0` (or `false`, `no`, `off`) keeps them target-only. The [configuration reference](../reference/configuration.md#engine-and-scheduler) gives its scope.

## LaunchAgent environment passthrough

`LaunchAgentForwardingRegistry` forwards `DARKBLOOM_GEMMA_TOOL_FAST_PATH`;
see [Gemma tool configuration](../reference/configuration.md#engine-and-scheduler)
for its default and rollback values.

`DARKBLOOM_NATIVE_REASONING_BUDGET` is forwarded to the service when the operator
sets it (`0` turns budgets off for every family, `1` on); see [native reasoning budgets](../reference/configuration.md#native-reasoning-budgets)
for its default, values and supported request behavior.

The default-off [model hot-swap planner](../reference/configuration.md#model-loadunloadhot-swap-planner)
switch `DARKBLOOM_MODEL_HOTSWAP_ARCH` is forwarded verbatim when non-empty by
`LaunchAgent.inferencePassthroughEnvKeys`; an explicit empty value is dropped and
still means off. Unset or an off word restores the parent selection path in
foreground and launchd jobs.

The SDK's [Gemma row-mapped NAX route](../reference/configuration.md#gemma-4-row-mapped-nax)
is enabled by default within its hardware and model guards. The provider forwards
`DARKBLOOM_GEMMA4_NAX_ROW_MAP` verbatim, including an explicit empty value, when
creating the LaunchAgent environment. Its exact `0` rollback reaches background
jobs as well as foreground/local serving. It is a process-environment setting,
not a new CLI flag.

The runtime metallib is read into memory at startup, not copied to a
temporary directory, so `TMPDIR` does not affect it; see
[runtime metallib binding](../reference/configuration.md#runtime-metallib-binding).

The [MiMo candidate controls](../reference/configuration.md#native-mimo-v26-candidate)
are process-scoped settings, not new CLI subcommands or release switches. Native
attention and admitted grouping default on; other experimental kernels remain
opt-in. The native factory requests larger eligible solo-text chunks without
changing explicit stripe overrides or memory safeguards. Only the
standing-residency and complete-prefix controls are included in
`LaunchAgent.inferencePassthroughEnvKeys`; other MiMo overrides require
foreground/local serving. The native benchmark uses the managed
load/retirement route. Exact native MiMo ordinary dispatch is implemented;
benchmark success alone does not qualify API or catalog availability. `mtp_mode = "auto"` requests genuine inspected MiMo embedded heads by default;
`mtp_mode = "off"` or `DARKBLOOM_CBV2_MTP=0` disables speculation. Actual native
assembly and proposal/acceptance metrics—not the setting—prove activation.
Serial-target verification remains default; the rectangular flag does not
itself enable MTP. No documented flag enables missing paging,
media-prefix or coordinator audio capabilities.

Model-cache locations are read from `provider.toml`; Hugging Face/XDG cache
variables are neither forwarded nor runtime overrides. The optional
[`--from-env` import](#darkbloom-models-location) saves an absolute path once,
so the foreground CLI and daemon use the same explicitly selected directory.

The [Bonsai performance profile](../reference/configuration.md#bonsai-performance-qualification)
uses source-default-on eligible paths in foreground and daemon processes. It
leaves model bytes, native precision, context limits and MTP capabilities unchanged.
Explicit `0` restores the prior path; other explicit values except `1` also
disable it. These names are not daemon shell-environment passthrough entries:
foreground overrides work, but do not assume a shell setting reaches an installed
LaunchAgent. The generic constant-cache kill switch remains effective.

For native Flash-Next foreground/local serving, the lower-only
`DARKBLOOM_QWEN4_LISTING_CONTEXT` control bounds the complete request envelope.
Its parsing, default and mandatory PLE acceptance setting are in the
[candidate configuration reference](../reference/configuration.md#native-flash-next-candidate).
The same reference describes the default Qwen4 full-KV/PV32/layer-submission
profile and its explicit `0` rollback controls. It primarily affects decode and
short MTP verification, not larger prefill chunks. These Qwen-specific controls
are not in the daemon passthrough list below: source defaults apply there,
while shell overrides require foreground/local serving. This candidate adds
no release or catalog command.

`darkbloom start` copies only these variables from the invoking shell into the
provider plist's `EnvironmentVariables`
(`provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift`,
`passthroughEnvKeys` + `inferencePassthroughEnvKeys`,
`passthroughEnvironment`). Their allowlists, per-switch value rules and the
watchdog mirror live in
`provider-swift/Sources/ProviderCore/Service/LaunchAgentForwardingRegistry.swift`
(`LaunchAgentForwardingRegistry`); see the
[forwarding registry reference](../reference/configuration.md#launchagent-forwarding-registry).
Every other variable — including `PATH` and all the
media, remaining SSD-prefix and memory-cap tunables — reaches the engine only under
`darkbloom start --local` (`--here`) or, in a debug build, `darkbloom start --foreground`. The `DARKBLOOM_PREFIX_CACHE` switch
defaults to enabled for the exact Qwen, Nemotron Lightning and Bonsai 2 artifacts,
Gemma 4 26B QAT (`gemma-4-26b-qat-4bit`), GPT-OSS 20B (`gpt-oss-20b`) and the
exact native MiMo identities; see
[prefix-cache defaults](../architecture/prefix-cache.md#kv-layouts). Other models need an
explicit affirmative value for SSD caching. Resident payload retention requires
`DARKBLOOM_PREFIX_CACHE_MEMORY=1`; both switches are forwarded to the daemon,
and the global disable wins (`PrefixCachePolicy.isEnabled`, `isMemoryEnabled`). Coordinator cache preference separately requires
`EIGENINFERENCE_CACHE_ROUTING_MODE=on`; its default is `off`, and no provider CLI
cache setting enables it ([coordinator/registry/config.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/config.go), `ReadConfig`). Resident
routing also requires the separate live capability described in
[cache-aware-routing.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/cache-aware-routing.md). Effects and defaults are specified
once in [`reference/configuration.md`](../reference/configuration.md).

`DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY` overrides the compiled SSD
write budget when `[cache].daily_write_gb` is absent. A saved daily choice wins
over the environment, so `darkbloom cache set` also works with an older plist.
It and `DARKBLOOM_PREFIX_CACHE_DISK_GB` are also forwarded when
`darkbloom start` installs the launchd job. An ordinary `darkbloom restart` reuses
the saved plist and does not import newly exported shell variables; stop and
start with the intended environment to update them. See the
[SSD cache limits](../reference/ssd-kv-cache.md#size-and-eviction-rules).

`DARKBLOOM_CBV2_HYBRID_PREFIX_CACHE` and `DARKBLOOM_CBV2_HYBRID_PREFIX_BYTES`
control the explicitly opted-in recurrent checkpoint bank in foreground/local processes; they are
not forwarded into the LaunchAgent. Their defaults and budget semantics are
listed in the
[`resident cache configuration`](../reference/configuration.md#resident-recurrent-prefix-cache)
table (`provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Hybrid.swift`,
`hybridConfig`). They do not change `mtp_mode`; eligible persistent assistants
must support the checkpoint contract described in
[`prefix caching`](../architecture/prefix-cache.md#resident-tiers).

| Variable | Read by |
|---|---|
| `DARKBLOOM_PREFIX_CACHE_MEMORY` | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Activation.swift` (`memoryEnvironmentFlag`) |
| `DARKBLOOM_PREFIX_CACHE` | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Activation.swift` (`environmentFlag`) |
| `DARKBLOOM_MIMO_COMPLETE_PREFIX` | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Activation.swift` (`isMiMoCompletePrefixEnabled`); unset/empty uses the model default; `0` disables native MiMo text-prefix caching |
| `DARKBLOOM_PREFIX_CACHE_SSD_INCREMENTAL_CHECKPOINTS` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`incrementalCheckpoints`); a negative value writes complete checkpoints instead of deltas |
| `DARKBLOOM_PREFIX_CACHE_PARALLEL_STAGE` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`parallelStage`); on by default, `0`/`false`/`no`/`off` restores the sequential checkpoint stage and the one-thread row decode (SDK `CBv2NativeCheckpointRowDecoder`); forwarded to the daemon |
| `DARKBLOOM_PREFIX_CACHE_SSD_PINNED_RECOVERY_SCAN` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`pinnedRecoveryScan`); on by default, runs the startup SSD recovery scan and orphan-temp sweep through pinned no-follow directory descriptors (`0`/`false`/`no`/`off` restores the Foundation scan; forwarded to the daemon) |
| `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`terminalBeforePublication`); on by default for non-native-tracked donors, seeded or not, answers before the complete-checkpoint write settles (`0`/`false`/`no`/`off` disables; not on Nemotron Super, GLM-5.3-Flash or MiMo V2.6; forwarded to the daemon) |
| `DARKBLOOM_MIMO_PERSISTENT_WIRED_RESIDENCY` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/MiMo/MiMoV26WiredResidency.swift` (`isEnabled`) |
| `DARKBLOOM_GLM_PERSISTENT_WIRED_RESIDENCY` | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextWiredResidency.swift` (`isEnabled`); on by default, `0`/`false`/`no`/`off` rolls back to per-command-buffer residency |
| `DARKBLOOM_GLM_MEDIA_GEOMETRY_RESERVATION` | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextVisionBudget.swift` (`pricesGeometry`); on by default, `0`/`false`/`no`/`off` restores the ceiling-priced GLM media reservation |
| `DARKBLOOM_GLM_LONG_VIDEO_FIT` | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextVisionBudget.swift` (`fitsLongVideos`); on by default, `0`/`false`/`no`/`off` keeps GLM's 240,000-token video budget, so a clip past the prepared-pixel cap is refused with 400 again |
| `DARKBLOOM_GLM_LONG_VIDEO_SAMPLING` | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextVisionBudget.swift` (`samplesLongVideos`); on by default, `0`/`false`/`no`/`off` keeps GLM's full 2 FPS sample, so a clip past the decoded-frame cap is refused with 400 again |
| `DARKBLOOM_LOCAL_FIRST_TOKEN_WAIT` | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+OwnerMemoryWait.swift` (`OwnerMemoryWait.waitsForFirstToken`); on by default, `0`/`false`/`no`/`off` restores a pair's first-token allowance for its local API's requests |
| `DARKBLOOM_GLM_SHARED_GRANT_WAIT` | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+OwnerMemoryWait.swift` (`OwnerMemoryWait.waitsForSharedGrant`); on by default, `0`/`false`/`no`/`off` refuses a local GLM request that exceeds its share beside other models at once and restores 0.10.17's busy words |
| `DARKBLOOM_LOCAL_MEMORY_WAIT_SECONDS` | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+OwnerMemoryWait.swift` (`OwnerMemoryWait.limit`); a bound on how long your local request waits for memory, whole seconds (`0` refuses at once); unset, it waits as long as it takes. A request's own `X-Darkbloom-Max-Wait` header can shorten it |
| `DARKBLOOM_GLM_JSON_ANSWERS` | `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift` (`glmEnvironmentKey`); `0`/`off`/`false`/`no` turns off the JSON answer grammar for GLM-5.3-Flash JSON answers (on by default) |
| `DARKBLOOM_GLM_JSON_SCHEMA_MISS` | `provider-swift/Sources/ProviderCore/Inference/Prompting/GLM5NextResponseFormat.swift` (`GLM5NextSchemaMiss`); `release` exposes a GLM JSON answer that misses its schema at a natural stop |
| `DARKBLOOM_MLX_RESOURCE_DEBUG` | forwarded to `mlx-swift-lm` |
| `DARKBLOOM_TTFT_GDN_BLOCKED` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/GatedDelta.swift` (`GatedDeltaPrefill.mode`); `0` keeps the stock Qwen GDN prompt kernel |
| `DARKBLOOM_GEMMA4_NAX_ROW_MAP` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Gemma4RowMappedNAX.swift` (`requested`, `tryPair`); exact `0` restores the original Gemma expert-prefill graph |
| `DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS` | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4DecodeCommandBuffers.swift` (`speculativeEnabled`); any value other than `1`, `true`, `yes` or `on` (e.g. `0`) restores MLX's default command buffers for Gemma 4's MTP rounds |
| `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD` | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CompiledFeedforward.swift` (`Gemma4CompiledFeedforwardCache`); any value other than `1`, `true`, `yes` or `on` (e.g. `0`) runs Gemma 4's eager feed-forward |
| `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED` | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CompiledFeedforward.swift` (`Gemma4CompiledFeedforwardCache.sortedEnabled`); any value other than `1`, `true`, `yes` or `on` (e.g. `0`) keeps Gemma 4's decode steps of 8–16 rows and verification of 4–8 two-token rows on the eager feed-forward |
| `DARKBLOOM_QWEN35_DECODE_COMMAND_BUFFERS` | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35DecodeCommandBuffers.swift` (`Qwen35DecodeCommandBuffers`); `0`, `off`, `false` or `no` restores MLX's default command buffers for the Qwen 3.5 family's plain decode steps |
| `DARKBLOOM_MAX_IMAGES_PER_REQUEST` | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` (`maxImagesEnvironmentKey`, `imageCap(forModel:)`); one image cap for every model instead of the per-model defaults; `16` restores the earlier cap |
| `DARKBLOOM_TTFT_SHAPE_WARMUP` | `provider-swift/Sources/ProviderCore/Inference/Performance/ModelCalibrationPolicy.swift` (`shapeWarmupEnvironmentKey`); `0` disables the load-time shape warmup, `always` skips its shader-cache probe |
| `DARKBLOOM_CBV2_PAGED_KV` | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVBackendPolicy.swift` |
| `DARKBLOOM_CBV2_KV_QUANTIZATION` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedKVQuantizationPolicy.swift` (`resolve`, live), as `EngineV2KVQuantizationPolicy`; cluster pairs: `DistributedInstalledKVQuantization` |
| `DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedKVQuantizationPolicy.swift` (`resolve`, checkpoint), as `EngineV2KVQuantizationPolicy` |
| `DARKBLOOM_CBV2_MTP` | `provider-swift/Sources/ProviderCore/SpecDec/SpecDecArtifactFunnel.swift` |
| `DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS` | MTP verification policy (tighten-only cap) |
| `DARKBLOOM_GEMMA_MTP_TWO_DRAFTS` | MTP verification policy: `0` returns `gemma-4-26b-qat-4bit` on M5 Ultra, M3 Ultra and M5 Max from two drafts per round to the one-draft lone-row policy (other chips already use it) |
| `DARKBLOOM_GEMMA_MTP_M5_ULTRA_LONE_ROW` | MTP verification policy (while the two-draft policy is on): `0` lets `gemma-4-26b-qat-4bit` on M5 Ultra draft two tokens at one or two decode rows again (table `[2, 2, 0]`; default: a lone row only) |
| `DARKBLOOM_GEMMA_MTP_GROUP_DRAFTS` | MTP verification policy (while the two-draft policy is on): `1` lets `gemma-4-26b-qat-4bit` on M5 Ultra draft in company, two tokens a round for two decode rows, one for three or four, with all that such rounds need; a lone row drafts as without it (default: off) |
| `DARKBLOOM_GEMMA_MTP_JSON_DRAFTS` | MTP defaults: `1` lets `gemma-4-26b-qat-4bit` draft its JSON answers (`response_format`) while two or more requests write, their masks drawn in the verify step; `2` also one that writes alone (only with `DARKBLOOM_GEMMA4_MTP_EXACT_JSON=1`, otherwise ignored); tool calls stay without drafts (default: `2` on an M5 Ultra, otherwise off) |
| `DARKBLOOM_GEMMA_MTP_MAX_PROMPT_TOKENS` | MTP verification policy (while the two-draft policy is on): on M5 Ultra a `gemma-4-26b-qat-4bit` decode step whose rows all have prompts over the limit (default 16384 tokens) runs without drafts, so a long-prompt row decoding alone decodes plain; `0` lets every prompt draft again, a positive integer moves the limit |
| `DARKBLOOM_GEMMA_MTP_LONE_ROW` | MTP verification policy (where the two-draft policy is off or the chip has none): `0` lets `gemma-4-26b-qat-4bit` speculate at two to four decode rows again on M3–M5 (two on M1/M2; default: a lone row only) |
| `DARKBLOOM_GEMMA_NATIVE_ROWS_BEFORE_ASSISTANT` | Checkpoint layout (`provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVQuantizationPolicy.swift`, `gemmaNativeRowsBeforeAssistantEnabled`): `0` keeps `gemma-4-26b-qat-4bit`'s two assistant-access layers native only while the assistant is attached (the earlier rule), with MTP left on (default: native also while it is configured but not attached yet) |
| `DARKBLOOM_KV_BACKEND_GUARD` | `provider-swift/Sources/ProviderCore/Service/KVBackendGuard.swift` |
| `DARKBLOOM_MLX_CACHE_LIMIT_GB` | `provider-swift/Sources/ProviderCore/Inference/Memory/MLXMemoryGuard.swift` (`defaultCacheLimitGB`) |
| `DARKBLOOM_MLX_MEMORY_RESERVE_GB` | `provider-swift/Sources/ProviderCore/Inference/Memory/MLXMemoryGuard.swift` |
| `DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`maxPartialPrefillsKey`) |
| `DARKBLOOM_CBV2_PREFILL_CHUNK`, `DARKBLOOM_CBV2_STEP_TOKENS` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`prefillChunkKey`, `stepTokenBudgetKey`) |
| `DARKBLOOM_QWEN38_PREFILL_CHUNK` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`qwen38PrefillChunkKey`); `0` restores the 512-token chunk for Qwen3.8-27B |
| `DARKBLOOM_PREFILL_DEADLINE_MODE` | `provider-swift/Sources/ProviderCore/Inference/Engine/PrefillDeadlineMode.swift` (`environmentKey`) |
| `DARKBLOOM_TTFT_ADMISSION_FIXES` | `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift` (`DeadlineAdmissionFixes.environmentKey`) |
| `DARKBLOOM_DECODE_RATE_IDLE_MAX_AGE_SECONDS` | `provider-swift/Sources/ProviderCore/Inference/Performance/DecodeRateIdleAge.swift` (`DecodeRateIdleAge.environmentKey`); `1800` by default, `0` publishes an idle slot's last decode rate however old |
| `DARKBLOOM_TTFT_REFUSAL_PROBE` | `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift` (`DeadlineRefusalProbe.environmentKey`); `0` turns the refusal streak's idle probe off |
| `DARKBLOOM_TTFT_NATIVE_PREFILL_EVIDENCE` | `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift` (`NativePrefillEvidence.environmentKey`); `0` restores GLM's and MiMo's previous prefill estimate |
| `DARKBLOOM_TTFT_SHORT_PREFILL_FILTER` | `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift` (`ShortColdPrefillFilter.environmentKey`); `0` restores ordinary engines' previous `< 512`-token prefill EWMA updates |
| `DARKBLOOM_TTFT_IDLE_CACHE_SWEEP` | `provider-swift/Sources/ProviderCore/Inference/Memory/GlobalKVCacheBudget.swift` (`idleCacheSweepEnvironmentKey`) |
| `DARKBLOOM_TTFT_SEGMENT_RETENTION` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+SegmentedBackend.swift` (`segmentRetentionEnvironmentKey`) |
| `DARKBLOOM_TTFT_SEGMENT_HOST_ZEROS` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+SegmentedBackend.swift` (`segmentHostZerosEnvironmentKey`) |
| `DARKBLOOM_TTFT_MEDIA_PREP_STREAM` | `provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VisionPrefill.swift` (`mediaPrepStreamEnvironmentKey`); `0`, `false`, `no` or `off` keeps Qwen 3.5-family media preparation on the process default GPU stream (on by default), and Qwen4's and Gemma 4's too where a switch has them on a stream of their own |
| `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM` | `provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VisionPrefill.swift` (`gemmaMediaPrepStreamEnvironmentKey`); `1`, `on`, `true` or `yes` moves Gemma 4 media preparation to its own GPU stream (off by default) |
| `DARKBLOOM_NATIVE_SEGMENT_RELEASE` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/EngineLoopV2.swift` (`nativeSegmentReleaseIdleNanosDefault`); idle seconds (default 30), and any value that is not a positive number below a day (`0`, `off`) keeps an issued GLM pool's free segments until the pool retires |
| `MLX_GATHER_QMM_EXPERT_SLICES` | only when the shell value is exactly `1` (`GemmaOptimizationEnvironment.daemonDrainPassthrough`, `provider-swift/Sources/ProviderCore/Config/GemmaOptimizationEnvironment.swift`) |
| `DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION` | only when the shell value is exactly `1`; selects the [opt-in worker candidate](../reference/configuration.md#app-attest-worker-qualification) (`AppAttestWorkerSelection`, `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift`) |

To opt a background provider into the worker candidate, stop it and run
`DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION=1 darkbloom start`. Restart and watchdog
recovery reuse that saved choice; stop/start without the flag restores the default.
Native diagnostic/fault-injection flags are never forwarded to the daemon.

The watchdog plist carries its own list: `DARKBLOOM_NO_UPDATE_CHECK`,
`DARKBLOOM_STATE_FILE`, `DARKBLOOM_WATCHDOG_STATE`, `DARKBLOOM_KV_BACKEND_GUARD`,
[`DARKBLOOM_FLASH_NEXT`](../reference/configuration.md#flash-next)
(`provider-swift/Sources/ProviderCore/Service/WatchdogAgent.swift`). A release
build reads none of the three path variables, nor `DARKBLOOM_R2_CDN_URL`
(`LocationOverride`).
`DARKBLOOM_NO_UPDATE_CHECK` is **not** forwarded to the provider daemon; disable
automatic updates with `darkbloom autoupdate disable`.

### Gemma o5 parser switch

Set `DARKBLOOM_GEMMA_REOPENED_THOUGHTS` before `darkbloom start`, or before installing the service: the LaunchAgent forwards the operator's value to the provider job. The [configuration reference](../reference/configuration.md#gemma-o5-conformance) defines activation and rollback.

## Runtime constants

| Constant | Value | Source |
|---|---|---|
| Coordinator reconnect backoff | `ExponentialBackoff(base: 1.0, max: 30.0)` s | `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorReconnectPolicy.swift` (`CoordinatorReconnectPolicy`) |
| Backoff reset after a stable session | `stableSessionDuration = .seconds(60)`, counted from the `register` frame | same |
| Reconnect wait after the coordinator's planned close (code `1012`, reason `planned move`) | `plannedCloseRange = 0...0` s: none; the backoff does not grow. The coordinator paces these closes itself | same |
| Reconnect wait after any other close code `1001` (going away) or `1012` (service restart) | `fleetCloseDelayRange = 0...15` s, drawn at random; the backoff does not grow. The server side sends these codes to every provider at once, so the wait spreads the fleet's reconnects | same |
| First reconnect wait after a stable session (any other end) | `stableSessionRetryRange = 0...0.25` s, drawn at random; the backoff does not grow | same |
| WebSocket ping interval / dead-link bound | `pingInterval = .seconds(2)` / `deadAfter = .seconds(20)` (6 s in 0.10.13 to 0.10.19): no inbound frame (pong, ping or message) for more than 20 s declares the link dead, checked at each ping; the connection is read while a message is being handled (`CoordinatorFrameReader`) | `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorLinkLiveness.swift` (`CoordinatorLinkLiveness`) |
| Close code before dropping a link the provider judged dead | `CoordinatorLinkCloseCode`: 4001 after the dead-link bound, 4002 after a suspension, 4003 past the inbound backlog limits; sent with at most 0.5 s wait before the socket is closed | same |
| Inbound backlog limits (frames read and not yet handled, the one being handled included) | `CoordinatorInboundBacklog`: `maxBytes` 768 MiB, `maxFrames` 4,096, `maxAge` 20 s for the oldest; past any of them the reader stops reading and the link is closed with 4003, no frame dropped | `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorFrameBacklog.swift` |
| Suspension gap | `suspensionGap = .seconds(30)`: a ping tick this late (sleep) reconnects once; a shorter late tick restarts the silence window | same |
| Silence allowed before the coordinator's first frame | `firstFrameGrace = .seconds(30)`: a new connection is declared dead only after 30 s without any inbound frame; after the first frame the 20 s bound applies | same |
| Coordinator handshake deadline (TCP, TLS and WebSocket upgrade to `.ready`) | `defaultTimeout = 30` s; a stalled handshake is cancelled and retried with the reconnect backoff | `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorConnectionHandshake.swift` (`CoordinatorConnectionHandshake`) |
| State-file and capacity refresh | every `max(1, heartbeat_interval_secs / 2)` s; the heartbeat default is in the [`provider.toml` table](#providertoml-keys-read-by-the-cli) | `provider-swift/Sources/ProviderCore/ProviderLoop+Capacity.swift` |
| State-file stale threshold | `isStale(maxAge: 90)` s; `doctor` calls the daemon wedged after `max(8 × refresh period, 90)` s | `provider-swift/Sources/ProviderCore/Service/DaemonStateFile.swift`; `provider-swift/Sources/darkbloom/Diagnostics/KVBackendPosture.swift` (`wedgedAfterSeconds`) |
| Idle unload | `idle_timeout_mins` ([`provider.toml` table](#providertoml-keys-read-by-the-cli)); polled every 60 s; unloads the model, the daemon keeps running | `provider-swift/Sources/ProviderCore/ProviderLoop+IdleTimeout.swift` |
| Watchdog check interval | `checkIntervalSeconds = 60` | `provider-swift/Sources/ProviderCore/Service/WatchdogAgent.swift` |
| Crash-loop guard trip | `crashLoopTripThreshold = 3` restarts | `provider-swift/Sources/ProviderCore/Service/WatchdogDecision.swift` |
| Auto-update first check / interval / drain | `300` s / `1800` s / `120` s | `provider-swift/Sources/ProviderCore/ProviderLoop+AutoUpdate.swift` (`autoUpdateInitialDelay`, `autoUpdateInterval`, `updateDrainTimeout`) |
| Update quarantine | `rollbackThreshold = 3`; `defaultStabilizationSeconds = 600` | `provider-swift/Sources/ProviderCore/Update/UpdateRecoveryState.swift` |
| Release endpoint | `GET /v1/releases/latest?platform=macos-arm64` | `provider-swift/Sources/ProviderCore/Update/SelfUpdater.swift` |
| Release check: bound per try / tries / pauses | `15` s / `3`, after a failure on the way only / `0.5`–`1` s, then `1`–`2` s | `provider-swift/Sources/ProviderCore/Update/SelfUpdater.swift` (`ReleaseCheck`: `requestTimeout`, `attempts`, `backoff`) |
| Release check of a pair's automatic cycle: rounds / pause between them | `2` / `60`–`120` s (at most 6 tries, about 3.6 min) | `provider-swift/Sources/ProviderCore/Update/SelfUpdater.swift` (`ReleaseCheck.pairCycle`: `rounds`, `roundPause`) |
| Update banner timeout | 2 s | `provider-swift/Sources/ProviderCore/Update/UpdateBanner.swift` |
| Local chat body cap | `localInferenceMaxUploadBytes = 32 * 1024 * 1024` | `provider-swift/Sources/ProviderCore/Server/LocalChatUploadResponder.swift` |
| Local bind wait | 5 s | `provider-swift/Sources/darkbloom/Start/StartCommand+Modes.swift` (`waitUntilBound`) |
| Fan lease / renewal | `leaseDurationSeconds = 15` / `renewalIntervalSeconds = 5` | `provider-swift/Sources/DarkbloomFanProtocol/FanIPC.swift` |
| Fan policy defaults | trigger `45` °C, release `40` °C, speed `80` %, engage after `3` samples, release after `30`; speed range `60`–`90` | `provider-swift/Sources/DarkbloomFanCore/FanPolicy.swift` |
| Minimum RAM to serve | `hardware.memoryGb` floor — [`../architecture/hardware-support.md#context`](../architecture/hardware-support.md#context) | `provider-swift/Sources/darkbloom/Start/StartCommand+Preflight.swift` |

## Related

- [Installation](./installation.md) · [Quickstart](./quickstart.md) · [Troubleshooting](./troubleshooting.md)
- [Use your Mac yourself, first](./local-first.md) · [The local API](./direct-mode.md) · [Self-route](./self-route.md) · [Fan control](./fan-control.md) · [Beta features](./beta-features.md) · [Darkbloom Sandbox](./sandboxes.md)
- [`reference/configuration.md`](../reference/configuration.md) — every environment variable and config key.
- [Attestation](./attestation.md) — trust levels; [`architecture/security/attestation.md`](../architecture/security/attestation.md) for the mechanism.


GPT-OSS benchmark and foreground execution supports the [performance controls](../reference/configuration.md#gpt-oss-performance-controls). The full-projection and kernel rollback modes support paired comparisons with identical request inputs.

### Autopilot enrollment fields

Source: `provider-swift/Sources/ProviderCore/Autopilot/ModelAutopilotSettings.swift` (`ModelAutopilotSettings`).

| `[backend.model_autopilot]` key | Default | Meaning |
|---|---|---|
| `consent_recorded` | `false` | An explicit startup decision was saved |
| `selected_models` | `[]` | The saved selection: exact approved cached network build IDs; explicit inventory refresh updates it, ordinary restarts do not; empty cannot enroll. With saved consent the running provider adds every verified downloaded catalog build to the Autopilot set it reports ([Autopilot set](../architecture/model-autopilot.md#the-autopilot-model-set)) |
| `revision` | empty string | CLI-generated identity for the approved configuration |
| `paused` | `false` | Suspend new automatic changes while retaining ready models |
| `min_idle_seconds` | `60` | Inactivity guard, independent from minimum residence |

## GLM automatic finite-calibration placement

`darkbloom cluster glm-calibration-candidates --input /absolute/quote-template.json --planner-sha256 <installed-helper-sha256> [--speed /absolute/measurement.json ...]` scans every structural GLM boundary on this Mac using the installed plan helper. The owner-only template may omit `request.selection.cut`. The scan performs metadata reads and device queries, acquires local metadata exclusion, and loads no model. Its result is an observation, not an authorization.

Collect a snapshot on each Mac, retain both as owner-only files, then pass the same two snapshots on both Macs:

```sh
darkbloom cluster glm-calibration-run --input /absolute/dispatch.json \
  --placement /absolute/rank0.candidates.json \
  --placement /absolute/rank1.candidates.json
```

The command chooses a cut automatically, inserts it into the local quotation in memory, and follows the existing signed quote, pair agreement, owner, live admission and finite-run path. Snapshots expire after 120 seconds; a changed local template or lack of a common feasible cut refuses before launch. The quotation worker rechecks current memory, so a changed device can refuse a previously feasible choice. Resample both Macs instead of increasing bounds or forcing a cut. Omitting `--placement` retains explicit-cut diagnostic behavior. The JSON result includes `automaticPlacement` with the selected cut, prediction provenance and separate measured-best/calibrated flags.

The finite experiment accepts the following scope; these are calibration
ceilings, separate from general serving limits:

| Field | Bound | Validation source |
|---|---|---|
| Prompt / prefill chunk | `1...2048` each; chunk no greater than the actual prompt | `GLM5NextCalibration.Authorization.validate`, `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Qualification/GLM5NextCalibration.swift` |
| Output | `1...16` | Same authorization and the selection validators |
| Selected context | At least selected maximum prompt + maximum output, at most `2064` | `GLM5NextCalibrationDocument.validate`, `provider-swift/Sources/ProviderCore/Inference/Distributed/Calibration/GLM5NextCalibrationDocument.swift`; `GLM5NextAutomaticPlacement.scan`, `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Metadata/GLM5NextAutomaticPlacement.swift` |

A full 2048-prompt/16-output experiment requires context 2064. Obtain fresh
matching quotes and scope bindings from the source-matched installed helpers;
older lower-scope quotes cannot authorize the larger request. Experimental
workspace allowances do not become measured serving evidence. The
[GLM cluster prefill contract](../architecture/inference.md#glm-cluster-prefill-bounds)
retains separate logical-array, raw-frame and encrypted-record bounds.

These commands do not enable a public GLM endpoint. See [placement semantics](../architecture/inference.md#exact-quote-placement).

The `cluster` setup installs its background service with the enclosing app's
Local Network identity. A signed app keeps serving after the setup terminal
closes. A development fallback names its session lifetime limitation on screen;
keep that Terminal or SSH session open. See [cluster service
permissions](cluster-always-on.md#permissions-asked-once). When macOS keeps a
Mac's link follower off the local network, its log says `this process may not
reach the local network: macOS refused the dial before the cable was tried…`,
and the leading Mac's ✗ gives that as the other Mac's reason instead of asking
whether it is on.

## GPT-OSS native pair batch qualification

For the registered GPT-OSS text row, `darkbloom-cluster-pair-check --batch-lanes N`
accepts 2...8 in plain pipeline with `--evidence none`. Use the existing
`--batch-request`, `--batch-wave`, `--batch-solo` and `--batch-cancel-after`
options to compare requests alone and together and exercise lane retirement.
Qwen's `--batch-trace` and `--batch-logit-directory` diagnostics remain refused
for GPT-OSS. The default is one lane; an accepted configuration is not measured
correctness or throughput evidence. See [owner checks](../developer/test.md#gpt-oss-batch-owner-checks)
and [configuration](../reference/configuration.md#gpt-oss-cluster-batch-lanes).
Sources: `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterQualification/PairConfiguration.swift`
and `PairBatchCancellation.swift`.

### Automatic cluster batch selection

A managed `start --local --distributed` API can widen supported text pipeline
execution from queued demand without a batch environment setting. Explicit
`DARKBLOOM_CLUSTER_BATCH_LANES`, `DARKBLOOM_CLUSTER_FORCE_MODE` or
`DARKBLOOM_CLUSTER_HANDOFF_MODES` retains the selected diagnostic behavior.
See [automatic local cluster batching](../architecture/inference.md#automatic-local-cluster-batching)
for memory bounds, lifecycle and exclusions. Source:
`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/DistributedAutomaticBatchFactory.swift`.

### Installed tensor-parallel synchronization diagnostic

A local `MLX_METAL_FAST_SYNCH=0` or `1` in each Mac's cluster service
process reaches its fixed owner child and native TP worker as a typed boolean.
Only those exact values are forwarded; absence keeps the worker's normal default.
This is a diagnostic, not a placement or batch-width setting. Installed service
jobs do not inherit a later terminal's environment: supply the setting in each
service job and restart the service before the comparison. Verify fresh native
`darkbloom-collective-sync-v1` startup lines on both Macs, then restore the jobs
and restart after the diagnostic. See the [configuration contract](../reference/configuration.md#installed-tensor-parallel-synchronization).

The optional local `MLX_EAGER_FENCE_COMMIT=0|1` diagnostic uses the same restart
and restoration procedure. It leaves the default off and requires a fresh
`darkbloom-eager-fence-commit-v1 enabled=0|1 source=launcher` marker from each
native TP worker. A service-job setting alone does not prove forwarding. Keep
batch width and other guards fixed when comparing synchronization behavior.

### Qwen27 tensor batch planning metadata

The private `darkbloom-cluster-plan tensor-batch-scope --model-dir DIR
--prompt-tokens N --output-tokens N --batch-lanes N --chunk-size N` helper emits
the full native batch LOAD quotation of every registered Qwen TP row (9B, 27B,
Qwen3.5/3.6 35B A3B); it never loads model tensors
or selects a deployment. Automatic placement uses it before draining and
again after old-owner release. The normal measured mode comparison remains
authoritative. The [configuration reference](../reference/configuration.md#native-automatic-batch-quote)
defines the response and supported saved widths. Source:
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Placement/ClusterPlacementTool.swift`.

### Qwen27 TP assistant setup and native diagnostics

Run `darkbloom cluster local` for the catalog Qwen3.8 27B model to serve it with its embedded assistant. The assistant is discovered and fully priced under the existing `backend.mtp_mode` setting; no internal verification or inventory option is required in the normal flow. Verify the saved policy against both workers' actual READY before serving. Plain `darkbloom cluster` serves through Darkbloom, and under the default `auto` it plans the model without the assistant, because a setup registered with the coordinator carries none (the assistant is not qualified for public traffic). Explicit `on` keeps the assistant there too, and the pair is then not offered to the coordinator. Explicit `off` retains the ordinary target with its complete width-one quote. See [configuration](../reference/configuration.md#qwen27-tp-assistant-policy), [the speed tradeoff](two-mac-cluster.md#the-steps-once) and [native ownership](../architecture/inference.md#qwen27-tensor-parallel-resident-assistant).

The internal worker still accepts diagnostic `--mtp-depth N` in 1...4 for keyed 9B or 27B Qwen TP with paged KV (the A3B rows' heads are not loaded, so an explicit depth is refused for them). Installed launches also carry the pinned inventory and typed verification mode from the saved policy; these are implementation arguments, not user setup choices. Omitted policy preserves the legacy ordinary contract. Unsupported model, memory, backend, startup and conflicting speculative controls are refused before serving.

Code: `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterWorker/Startup/WorkerConfiguration.swift` (`WorkerConfiguration`) and `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementTensorAssistantSelection.swift` (`readAutomatic`).

### `cluster stop`: failed retirement

On a paired leader, `darkbloom cluster stop --service` waits for its owned part to retire
before asking the member to stop and removing the local login service. A local
retirement timeout exits with status 1 and prints the pair's reason (a runtime
failure, not a usage error, so no usage text follows), and retains the login service
and saved stopped intent. Run the command again after the reported condition clears;
retries repeat the drain/acknowledgement path. An already stopped local part does not
require another model load.

When this Mac has stopped serving but the other Mac does not answer (its cluster
service is already off, or the cable is down), this Mac's service still stops and
leaves login, and the command exits 0. It says what happened on each Mac:
`This Mac stopped serving.`, `The other Mac (…) did not answer (…), so it was not
asked to stop (its cluster service may already be off).`, the service line, and
a last line to run `darkbloom cluster stop --service` on the other Mac if its
service is still on. A stop forwarded from the Mac that follows to the leading
Mac that cannot finish still exits 1 and keeps this Mac's service.

On a leading Mac whose cluster service restarted, the stop first waits for the
service to confirm that this Mac leads (the other Mac answers, or the claim's
30 s window passes awake). The wait is 40 s, and longer when the service
publishes a window that ends later, up to 80 s (`confirmsInSeconds`,
`OnboardingLive.awaitConfirmedLeadership`). If the claim is still unconfirmed
and the service says the other Mac doesn't answer, this Mac's service stops
alone, as with `--local-only`, and the command exits 0: `This Mac's leadership
isn't confirmed yet and the other Mac doesn't answer over the cable, so the pair
wasn't stopped from here.`, `Only this Mac's cluster service stops, as
\`darkbloom cluster stop --local-only\` would.`, the service line, and the line to
run `darkbloom cluster stop --service` on the other Mac. While the other Mac
answers, the stop still refuses and keeps this Mac's service, as before.
`DARKBLOOM_CLUSTER_LEADERSHIP_WINDOW_WAIT=0` keeps the wait at 40 s, and
`DARKBLOOM_CLUSTER_STOP_ALONE_UNCONFIRMED=0` restores the refusal
(`ClusterUnconfirmedLeadership`).

When the other Mac is gone for good (wiped, sold, or no longer cabled),
`darkbloom cluster stop --local-only` stops only this Mac. It skips the drain and
the member acknowledgement, removes the login service, and says that the other Mac
was not asked to stop. If that Mac comes back, run `darkbloom cluster stop --service`
there too.

Source: `provider-swift/Sources/darkbloom/ClusterServiceCommand.swift`
(`Cluster.Stop.finishStop`). See [planned stop ordering](../architecture/inference.md#planned-cluster-stop-ordering)
for the bounds and process custody rules.

Qwen3.8 27B automatic cluster capacity changes keep the current tensor split and native request execution path. Widening occurs only when the complete reservation fits that split; otherwise the current capacity remains available. No additional command or user setting is required. Implementation: `DistributedAutomaticBatchPlanner` and `ClusterPlacementFlow` in `provider-swift/Sources/ProviderCore/Inference/Distributed/`.


## Qwen forced-call thinking

The daemon allow-list forwards `DARKBLOOM_QWEN_FORCED_TOOL_THINKING`; see its
[values, default and behavior](../reference/configuration.md#qwen-forced-call-thinking).
Set it before starting or restarting the daemon. An environment change does
not alter an already-running daemon.


## GPT-OSS commentary content

The daemon allow-list forwards `DARKBLOOM_GPTOSS_COMMENTARY_CONTENT`; see its
[values, default and behavior](../reference/configuration.md#gpt-oss-commentary-content).
Set it before starting or restarting the daemon. An environment change does
not alter an already-running daemon.


## Qwen stray thinking-close markers

The daemon allow-list forwards `DARKBLOOM_QWEN_ABSORB_STRAY_THINK_CLOSE`; see its
[values, default and behavior](../reference/configuration.md#qwen-stray-thinking-close-markers).
Set it before starting or restarting the daemon. An environment change does
not alter an already-running daemon.


## `darkbloom switch-matrix`

Prints the provider switch forwarding activation matrix: for every LaunchAgent
allowlist key, reviewed Qwen4/Gemma 4 switch catalog entry and special
forwarding path, it shows the value a foreground process sees, the value
`LaunchAgent.passthroughEnvironment` returns, the value the single-Mac service
plist writes, and whether reviewed serving profiles survive for non-Qwen4 model
types (`keepsReviewedProfile`) and for Qwen4-35B-A3B model types
(`keepsReviewedProfileForQwen4ModelTypes`; `profileModelTypeDependentValues`
names values such as the reviewed `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` widths
that differ between the scopes). `--key <KEY>` selects one key, `--json`
emits the summary and rows, `--markdown` emits the Markdown table and
`--environment` reports only operator-set known keys in the current
environment, excluding release defaults injected by `SDKFeatureDefaults` and
Qwen4 residency projected from `provider.toml` (`forwarded`, `canonicalized`,
`foreground-only` or `empty-dropped`). An unknown `--key` and the
`--json --markdown` or `--environment --markdown` combinations are rejected
with exit 64.

The command is read-only: it does not read or rewrite the installed plist, call
`launchctl` or touch a running service. A restart reuses the saved plist; stop
and start with the intended environment to regenerate it. See the
[activation matrix reference](../reference/provider-switch-activation-matrix.md)
and `provider-swift/Sources/ProviderCore/Config/ProviderSwitchActivationMatrix.swift`.
