# Desktop control API

> Last updated: 2026-12-23

The Electron app controls the Swift CLI/backend through its authenticated local
API. The backend owns provider operations, configuration, model state, credentials,
and coordinator requests. This contract is implemented by
`provider-swift/Sources/darkbloom/Desktop/` (`Desktop`, `DesktopHTTP`, `DesktopBackend`).

The [interactive before-and-after architecture diagram](../assets/desktop-api-architecture.html)
shows the local, account, and public-network data flows.

## Transport and discovery

`darkbloom desktop ensure` installs/starts the user LaunchAgent
`io.darkbloom.desktop-api`; `darkbloom desktop serve` runs the API directly.
Both accept `--config`. `darkbloom stop --uninstall` boots out and deletes the
agent along with the provider and watchdog agents (best effort). The API binds
an allocated port on `127.0.0.1` and writes `~/.darkbloom/desktop/connection.json`
with owner-only permissions. Discovery contains `version`, `port`, `token`, `pid`,
and `instance`. The token is generated on each API start and is distinct from
provider and inference credentials.
`DesktopStorage.write` creates files with mode `0600` before writing.

`ensure` succeeds when the API answers `GET /control/v1/state` with the invoking
CLI's `version` (`DesktopService.ensure`, `nextStep`). It compares the plist on
disk, not launchd's loaded copy, with the one it would write:

| Agent state | Action |
|---|---|
| Not loaded | Write the plist, bootstrap it |
| Loaded, plist on disk differs (any key, including `ProgramArguments`) | Bootout, rewrite, bootstrap |
| Loaded and current, API reports another version or does not answer within 10 s | `launchctl kickstart -k` |
| Loaded and current, same version | Ready; nothing is restarted |
| Loaded, a restart or reinstall is due, API reports a `running` operation | Ready; nothing is restarted |
| Loaded and current, API answers with an HTTP error (for example a broken config) | Fails at once; nothing is restarted |

`ensure` never restarts an API that reports a running operation. The API reads
each CLI child's output through a pipe, so killing the API also kills the child
the next time it writes. A due restart is left to the API's replaced-executable
check (see [Lifetime and updates](#lifetime-and-updates)). A changed plist is
applied by the next `ensure` after the operation finishes. Restarting the same
plist cannot fix an API that answers with an HTTP error, so `ensure` reports the
status instead; a changed plist is still reinstalled.

At most one install, reinstall or restart happens per invocation. Afterwards a
new API instance must answer with the CLI's version within 25 s, otherwise
`ensure` fails with what it saw instead of retrying. A job that vanished before
its restart is bootstrapped instead, within the same budget. A job that is still
loaded 5 s after bootout fails `ensure` rather than being left running. A
relative `--config` is made absolute before it is written into the plist,
because launchd starts the API in `/`. The plist sets `ExitTimeOut` to 5 s so
open event streams cannot stall a restart. If an API dies anyway (crash or a
manual kill), its `running` operations are marked `interrupted` on the next start
(`DesktopBackend.init`). Inspect current state before retrying.

Every route requires `Authorization: Bearer <token>`. Browser `Origin` requests
and non-loopback authorities are rejected. The Electron main process reads
discovery and exposes a fixed preload bridge; the renderer receives no management
credential (`desktop-app/src/main/backend.ts`, `Backend`; `DesktopHTTP.authorized`).
Before copying or serializing a renderer action, the main process accepts only the
actions the app sends, with each one's own fields and types, and refuses one whose
strings and lists cannot fit in the 16 KiB action body; it also posts no body over
16 KiB by exact UTF-8 size (`desktop-app/src/main/security.ts`, `rendererAction`).
The runtime still validates every value. The main process counts each control-API
answer's bytes as they arrive and cancels it past 4 MB.

| Method and route | Result / behavior | Owner |
|---|---|---|
| `GET /control/v1/state` | Protocol/version, local machine, provider state, models, memory, settings revision, operations, linking state, and observed activity | `DesktopBackend.state` |
| `GET /control/v1/events` | Full `state` snapshots as SSE every two seconds; connection renews after 30 snapshots; maximum eight streams | `DesktopHTTP.respond`, `DesktopStreamLimiter` |
| `POST /control/v1/actions` | Validated operation; JSON body limited to 16 KiB; returns `202` and its operation ID | `DesktopAction.validate`, `DesktopBackend.submit` |
| `GET /control/v1/request-history` | Exact metadata from the current native usage journal, with settled money joined only by job ID; verified ledger fallback on older runtimes | `DesktopBackend.requestHistory`, `localRequestHistory` |
| `GET /control/v1/cloud` | Account and owned fleet projection through the coordinator; separates This Mac using native identity | `DesktopBackend.resource` |
| `GET /control/v1/insights-week`, `GET /control/v1/insights-month` | Settled earnings, lifetime output tokens, and 7/30-calendar-day analytics through the account-session-authenticated ledger API | `DesktopBackend.resource` |
| `GET /control/v1/network` | Public totals, approximate `provider_regions`, and optional seven-day `model_earnings` from `/v1/stats`, relayed unchanged including any per-chip `by_chip` rows and `by_chip_window` | `DesktopBackend.resource` |
| `GET /control/v1/release-history` | Latest release notes from `/v1/releases/latest`; no separate desktop release request | `DesktopBackend.resource` |
| `GET /control/v1/leaderboard` | Public earnings ranking over 24 hours (`metric=earnings&window=24h`); response includes `metric`, `window`, and `entries`; money and token counts remain decimal strings | `DesktopBackend.resource` |
| `GET /control/v1/release` | Latest registered runtime version and changelog | `DesktopBackend.resource` |
| `GET /control/v1/cooling` | Native fan diagnostics and helper state, including `enabled` and `observed_at`; concurrent and repeat reads within 10 s share one `fan status` run; a finished `cooling` action clears it | `DesktopBackend.cooling`, `projectCooling` |
| `GET /control/v1/endpoint-key` | Existing local inference credential for explicit reveal | `DesktopBackend.resource` |
| `GET /control/v1/hardware` | Chip topology and the latest whole-machine load sample (see [Hardware load](#hardware-load)); waits up to 1.5 s for a first sample | `DesktopHardware.resource` |
| `GET /control/v1/hardware/events` | One full `hardware` sample per SSE frame at 1 Hz; connection renews after 120 frames; shares the eight-stream limit with `/events` | `DesktopHardware.events`, `DesktopStreamLimiter` |

Failures return `{"error": "<message>"}` (`DesktopHTTP.errorResponse`):

| Status | Cause | Message |
|---|---|---|
| `400` | Malformed action body, or failed validation | `Invalid request body`, or the validation message verbatim (the app displays it) |
| `401` | Missing/wrong token, browser `Origin`, non-loopback authority | `Unauthorized local client` |
| `404` | Unknown route or resource | `Unknown route` / `Unknown resource` |
| `413` | Action body over 16 KiB | `Content Too Large` |
| `415` | Action without `Content-Type: application/json` | `JSON required` |
| `429` | A ninth concurrent event stream | `Too Many Requests` |
| `502` | Coordinator unreachable or returned an unusable response | `Coordinator request failed` |
| `500` | Any other internal failure | `Internal error` (details are not exposed) |

Snapshots replace client state rather than applying deltas. Reconnection always
obtains a full snapshot. Normal snapshots omit credentials. Missing/stale native
observations are not evidence of zero memory usage or zero historical activity.

The existing state snapshot adds `provider_status`, the fresh daemon trust status
from the coordinator (`DesktopBackend.state`). It is `null` when the daemon is
stale or only the local API is active (Only me). `readiness` retains the diagnostic
event reason for compatibility; Electron derives the primary readiness label
from lifecycle, loaded selected models, update requirements and `provider_status`
(`assessReadiness`). `untrusted` requires verification; `offline` waits for the
network. A ready Mac shows a loaded-model count, distinct from processing counts.

### Live model activity and account insights

`DaemonState.Capacity.modelActivity` and `activityObservedAt` are additive local
state-file fields, produced from the accepted native backend capacity in
`ProviderLoop.currentDaemonState`. They contain only model ID, state, running
and waiting counts. They do not change the provider/coordinator wire protocol.
`DesktopBackend.modelActivity` exposes them as `activity.models` in the local
snapshot only when daemon identity/liveness is valid and the capacity sample is
at most ten seconds old. The separate `activity.sampled_at` preserves the real
observation time; refreshing the control API cannot make old capacity fresh.
Missing fields on older runtimes remain unknown, rather than becoming zero.

`account_revision` is an opaque process-local session marker that changes when
the dashboard credential or coordinator changes. It contains no token or token hash. The renderer
uses it to discard old account analytics; `DesktopBackend.resource` also rejects
an in-flight private response if the credential changed while awaiting it.

The insights resources map to
`GET /v1/provider/account-earnings?window=7d|30d`. Swift owns the separate
dashboard account session; Electron receives no credential or configurable request URL.
Before the first dashboard sign-in, existing linked-provider earnings remain
available as a migration fallback. Signing out disables that fallback for account views.
Local session settlement backfill remains separate (`DesktopAccountCredential`, `accountRead`, `usageAccountRead`).
All money and token counters in the insights response cross the boundary as decimal strings. The renderer
uses `BigInt` for totals, shares, averages, milestones, and CSV serialization;
only normalized chart geometry and abbreviated labels use floating point.
The platform coordinator's [account earnings contract](https://github.com/Layr-Labs/darkbloom-platform/blob/d7c836b71c77b09dc3fcfa9590c9307a4f2c3a55/docs/reference/api-contracts.md#account-earnings-response)
(pinned at [darkbloom-platform#23](https://github.com/Layr-Labs/darkbloom-platform/pull/23))
defines data scope, retention and the distinction between running work and settled inference.

### Hardware load

The chip view reads real machine load from the desktop API process, never from
the provider daemon (`provider-swift/Sources/DarkbloomHardwareLoad/`,
`HardwareLoadMonitor`). Sampling is demand-driven: it runs only while a
hardware stream is open or for 10 s after the last one closes or a snapshot read.
A dedicated thread polls ANE power at 10 Hz and takes one full sample per
second; one sample costs about 3 ms of CPU, mostly IOReport's blocking PMP read.
No root, entitlement or helper is needed.

`GET /control/v1/hardware` returns `{"protocol": 1, "topology": {...}, "sample": {...} | null}`.
Each `hardware/events` frame is one `sample` object. Topology:

| Field | Meaning |
|---|---|
| `chip`, `model` | `machdep.cpu.brand_string`, `hw.model` |
| `cpu.tiers[]` | `{level, name, kind, cores}` from `hw.perflevelN`, fastest first; `kind` is `super`, `performance` or `efficiency` (M5 adds `super`) |
| `cpu.clusters[]` | `{id, kind, cpus}`; `cpus` are logical CPU ids from the device tree (`IODeviceTree:/cpus`), the indices of `sample.cpu.load` |
| `gpu` | `cores`, `groups` (enabled cores per GPU partition from the driver's core masks), `max_mhz` |
| `ane.present` | The Neural Engine driver exists |
| `memory` | `total_gb`; `peak_bandwidth_gbps` from the chip table, or `null` |

Sample:

| Field | Source | Tier |
|---|---|---|
| `sampled_at`, `interval_ms` | Epoch seconds; window length | — |
| `cpu.load[]` | Busy fraction per logical CPU (`host_processor_info` tick deltas) | Public |
| `gpu.utilization`, `gpu.memory_in_use_gb` | GPU driver `PerformanceStatistics` | Public |
| `gpu.provider_share` | The provider's fraction of all GPU time in the window (per-connection `AGXDeviceUserClient` `AppUsage`); `0` while the provider is stopped | Public |
| `ane.active` | Fraction of polls with the ANE powered; the driver holds power a few seconds after work stops | Public |
| `memory.used_gb`, `memory.wired_gb`, `memory.pressure` | `host_statistics64`, `kern.memorystatus_vm_pressure_level` (`normal`, `warn`, `critical`) | Public |
| `thermal.state` | `nominal`, `fair`, `serious` or `critical` | Public |
| `provider.running` | The daemon's recorded process is current, or an Only me local API is live | Public |
| `gpu.power_w`, `gpu.frequency_mhz` | IOReport Energy Model and GPU performance-state residency over the DVFS table | IOReport |
| `memory.bandwidth_gbps`, `ane.bandwidth_gbps` | IOReport PMP DCS histograms, estimated at each bucket's upper bound | IOReport |
| `ane.power_w` | IOReport Energy Model ANE channels | IOReport |
| `capabilities` | Per IOReport field and `gpu_provider_share`: `measured`, `estimated`, `pending` or `unavailable` | — |

`null` means unknown, never zero. A source that cannot be read is `null`, and
an IOReport counter stays `null` (`pending`) until it has advanced once, because
several channels exist on chips that never drive them. IOReport is a private
library bound at runtime from one file (`IOReportLibrary.swift`); if it is
missing, every IOReport field is `null` with capability `unavailable` and the
public tier is unaffected. On an M4 Max under decode-like GEMV load the DRAM
estimate reads about 450 GB/s against 431 GB/s measured by MLX.

Privacy: hardware counters are served on this loopback API only. They are not
logged, not added to heartbeats or the daemon state file, and not sent to the
coordinator. Other processes are never named; they contribute only anonymous GPU
time to the `provider_share` denominator. `darkbloom doctor --hardware` prints
the same document from a sampler started for that command.

## Actions

Every action supplies a UUID `id` and `action`. Up to 32 operation records are
retained. Reusing an ID with the same body returns the same operation within an
API-process lifetime; different input is rejected. On process restart, previously
running operations are marked `interrupted` for reconciliation. Clients must
inspect current state before retrying; there is no exactly-once guarantee across
an API crash (`DesktopBackend.init`, `submit`).

Cancellation keeps an operation `running` with `cancellable: false` while its
child exits or its native task unwinds. The mutation slot remains occupied until
that cleanup completes, then the operation becomes `cancelled`.

| Action | Additional fields | Behavior |
|---|---|---|
| `start` | `models`; optional `local`, `endpoint` | Existing start path; `local` (Only me, the app's "Local only") uses the same canonical provider LaunchAgent, on this Mac's one local API port (`[local] port`, else the one its local API already uses, else one chosen; `desktop start-local`), and saves Only me (`[local] mode = "local"`) and that port once the service started, and `endpoint` (Both, me first, the app's "Alongside the network") passes `--local-endpoint`. `models` may be empty only for a `start` without `local` on a paired Mac, which starts the pair with its own model; a pair with no model yet refuses it with the CLI's line (`DesktopBackend.startsThePair`) |
| `autopilot` | `models`, `pinned`; optional `downloads`, `endpoint` | Complete selected native downloads, then verified `start --autopilot --model …`; pin only after successful start. Fail before enrollment when a download fails. Every startup model must be a network model (`models[].network`). On a paired Mac, failed before any download, with the pair's state and what works there: ``This Mac is in a pair, which is stopped; Autopilot isn't available for pairs yet. Use Start serving.`` ("serves in a pair" only while it serves; the no-model line, or the check of an unreadable pairing record, instead of "Use Start serving.") (`DesktopBackend.pairRefusedActions`, `pairAutopilotRefusal`) |
| `autopilot_pin`, `autopilot_unpin` | `models` | Existing CLI pin/unpin; pin budget is rechecked against downloaded estimates and configured slots |
| `autopilot_pause`, `autopilot_resume`, `autopilot_disable` | — | Existing CLI policy commands |
| `autopilot_models` | — | Explicit saved startup selection through `start --autopilot`; same inventory verification and drain/restart as the CLI wizard, preserving live endpoint options. Failed on a paired Mac, as `autopilot` |
| `switch` | `models` | Existing validated live model-switch path |
| `stop`, `restart` | — | Existing native drain; an Only me owner uses its registered native termination handler |
| `download`, `remove` | `model` | Native model management; removal refuses models reported serving/resident |
| `settings` | `revision`, `name`, `idle_minutes`, `auto_update`; optional `schedule`, `startup_preload` | Expected-revision check and mutation under the existing configuration lock |
| `account-signin`, `account-signout` | — | Separate dashboard session; browser approval, owner-only storage, cache clearing; provider credentials remain independent |
| `link`, `unlink` | — | Native provider account linking/logout; UI does not retain the token. The snapshot's `linked` means a login the configured coordinator issued; `linked_elsewhere`, one another coordinator issued (or one saved before issuer records, with another coordinator configured), which isn't sent here. `link` then fails with ``This Mac's saved login is for another coordinator, so it isn't sent to this one. Unlink this Mac, then link it again.``, and Settings offers Unlink (`DesktopProviderLink`) |
| `update` | — | Existing verified native updater and lifecycle exclusion |
| `diagnose` | — | Existing `doctor` checks; result output is bounded |
| `cancel` | `operation` | Cancels supported download, diagnostic, or linking operations; does not force-stop provider work |
| `cooling` | `enabled`; optional `speed`, `temperature` | Signed native fan helper, with macOS administrator authorization |

The terminal commands remain independently usable. The API invokes validated
argument arrays in the same CLI binary for existing operations, without a shell
or parsing terminal output to determine state. Settings reuse `withMutableConfig`.
Process output is bounded diagnostic detail; the native exit status determines
operation success (`DesktopWorker`, `DesktopBackend.execute`).

Local debug review builds using `DARKBLOOM_DESKTOP_ATTACH_ONLY=1` run operation
children through the verified installed Darkbloom CLI, preserving the signed
serving installation (`Desktop.Serve.run`, `DesktopFanRuntime.resolve`). Release
CLI builds compile this branch out (`#if DEBUG`) and always invoke their own
shared CLI executable.

Each `Snapshot.models` entry reports `network`: whether the catalog lists it.
The list is the catalog plus every model found on disk, so a model outside the
catalog can be `eligible` for Only me (the app's "Local only") yet never be
advertised or enrolled in Autopilot (`DesktopBackend.state`).

Each entry also reports `registration`: what the live coordinator registration
carries for the model (`DesktopBackend.modelRegistration`).

| Value | Meaning |
|---|---|
| `routable` | In the registration's `models`. The network sends it requests. |
| `autopilot` | In `autopilot_inventory` only. Autopilot can load it. |
| `none` | In neither. The network does not know this Mac has it. |
| `null` | Not known: the daemon is stopped, stale, Only me (the app's "Local only"), not connected, a cluster member, or older. |

The daemon writes the set to `registered_models` in its state file: the
`register` sent on the live connection, plus each written `models_update`,
replaced by an accepted `models_replace` (`ProviderState.registeredModels`).
`serving` is different: it is the selection. The Models page warns when a selected
or pool model is `none` (`ModelRegistration`).

On a Mac in a two-Mac pair, `capabilities` leaves out `autopilot`, which serves one
Mac, and `Snapshot.pair` is `{ model, state, leads }` (`DesktopBackend.snapshotCapabilities`,
`pairSnapshot`, read again after 30 seconds):

- `model`: the pair's model name, or null before one was chosen;
- `state`, from this Mac's own files, with nothing asked over the cable
  (`ClusterPairSummary.appState`): `serving` only where they say the pair serves
  (the part that runs rank 0 says so), `started` where the pair runs here and
  this Mac can't tell (the Mac that follows), `not_running` for a started pair
  that doesn't run here, `stopped`, or `unreadable` when the pairing record can't
  be read;
- `leads`: whether this Mac leads the pair, and so chooses its model; null when
  not known.

It is null on a Mac that isn't paired. The app then offers its plain
**Start serving**, whose `start` starts the pair with its own model
([`darkbloom start` on a paired Mac](../provider/cli-reference.md#darkbloom-start)),
or, with no model yet or an unreadable record, the Terminal step instead.

`Snapshot.autopilot` contains `configured` (consent recorded), `enabled`, `paused`,
`selected` and `pinned`. Its `phase` is populated only by a fresh live daemon;
enrollment alone never implies active control (`DesktopBackend.autopilotSnapshot`).
`memory.pin_budget_gb` and `memory.max_model_slots` expose the shared startup
allowance and current/configured slot limit (`DesktopBackend.state`). Pins protect
from unloading while Autopilot controls residency; a cold pin is not reported as
loaded. Operations optionally report the current download `model` and `progress`
in `[0,1]` (`DesktopBackend.runAutopilot`, `downloadProgress`).

## Account session and refresh

`DesktopBackend.accountCloud` combines `/v1/me/providers`, `/v1/me/summary`,
and windowed `/v1/provider/account-earnings` reads. The owned fleet's SE identity
identifies This Mac; remote models come from loaded `running`/`idle` slots when
capacity exists. Missing per-machine money stays unknown. The renderer receives
only the UI projection (`DesktopAccountCloud.swift`, `projectAccountCloud`).

The account footer displays `state.account.email` with Signed in. Swift obtains
identity from the existing `/v1/provider/account-earnings` response's optional
`email`, persists it with the coordinator-scoped dashboard credential, and shares
the same cached ledger request with stats and earnings (`DesktopAccountIdentity`).
State polling hydrates older credentials even when the provider is stopped;
missing identity leaves Account as the label. Sign-out removes the identity,
and replies from another coordinator/session cannot update it. Coordinators must
include the authenticated owner's email in that response for the address to appear.

`account-signin` and `darkbloom desktop login` reuse the browser device-code flow
with `purpose=desktop_account`. The bottom-left account button opens a modal with
the snapshot's `link.code`, copy, explicit Continue in browser and cancellation controls
(`AccountControl`, `AccountSignInProgress`). Electron sets
`automaticallyOpenBrowser=false` in the shared login client; `darkbloom login` and
`darkbloom desktop login` retain the default automatic launch. Closing the dialog
preserves pending approval and Continue sign-in reopens it. Completion, failure or
cancellation hides the code; failure supports retry. No additional endpoint is needed.
The browser uses its Privy session to approve
read-only access on coordinators that acknowledge that scope. Older coordinators
that omit the purpose use their existing provider device-code grant; the browser
shows the standard device-link approval. Swift accepts only the matching token
prefix for the negotiated grant and never downgrades an acknowledged scoped grant
(`ProviderCore/Auth/DeviceLoginScope.swift`, `DeviceLoginScope`). This legacy token
has provider privileges on the server, but the dashboard uses it only for account
reads and stores it separately from the serving credential. Local dashboard use
expires after 30 days in both cases, in an owner-only, coordinator-scoped file
under `DARKBLOOM_DESKTOP_DIR`.
The session is bound to the origin that issued it. Sign-in converts the configured
address to its HTTP base once (`coordinatorHTTPBaseURL`, which changes only the path),
sends the code and token requests to that base's origin, refuses an address without one
(a user name, for example), and accepts a scoped or older grant only from a token answer
with that origin. The saved session records it as `issuer`. A session is used for reads,
identity refresh and remote sign-out only with that origin. One saved by an older build
records none and counts only when the address that build signed in at
(`DesktopAccountCredential.olderSignInBase`) has the base's origin; otherwise it is never
sent, and sign-out removes it locally. Explicit default ports are the same origin as none.
The renderer never receives it. Expiry or revocation requires sign-in again.
`account-signout` and `darkbloom desktop logout` clear the local credential and
account caches and attempt bounded server revocation for scoped sessions; offline
sign-out can leave them valid until expiry. Legacy coordinators have no account
revocation endpoint or server expiry, so legacy sign-out removes only local access.
Neither command changes the provider's
`AuthTokenStore` credential (`DesktopAccountCredential.swift`, `DesktopAccountCommands.swift`).
Without a dashboard session for the configured coordinator, account reads fall back
to the provider's `AuthTokenStore` token only while no dashboard sign-in or sign-out
there has turned that off, and only when the token's recorded issuer has the
configured coordinator's origin (scheme, host and port); a token saved without an
issuer record counts as the build's own coordinator's (`DesktopBackend.accountRead`).
The usage history and its settlement join keep using the provider token after a
dashboard sign-out, with the same origin check (`usageAccountRead`). Each read resolves the
credential and coordinator together, checks them again after any wait, and refuses
the provider token for a URL its issuer doesn't own just before sending
(`readUsageJSON`). Credentialed reads follow no redirect.

`DesktopResourceCache.swift` (`cachedResource`) coalesces reads and caches account
and public data for 30 seconds, releases for one hour. Failed reads back off
from 30 seconds to four minutes; credential changes discard old in-flight results. The local state stream
includes `resource_revision` on the native 30-second clock. Mounted views use it
as their refresh signal; unrelated pages make no resource reads (`pageResources`).
The catalog refresh runs independently of local snapshots. Legacy global identity
roster reads are cached for five minutes; authenticated account sessions use the
owned fleet instead (`refreshUsageHistoryIfNeeded`). Operation waiters consume
state events, falling back to a state read after ten seconds of stream silence
(`desktop-app/src/renderer/actions.ts`, `submitAction`).

The coordinator, now maintained in
[darkbloom-platform](https://github.com/Layr-Labs/darkbloom-platform), has no
`/v1/provider/desktop`, `/v1/provider/desktop/insights`, or `/v1/releases/desktop`
route. The app requests only the existing account, public and release reads
(`DesktopBackend.readRemoteResource`); the desktop account bearer is accepted
only on `GET /v1/me/providers`, `GET /v1/me/summary`,
`GET /v1/provider/account-earnings` and its own `DELETE /v1/device/token`
([device-code flow](https://github.com/Layr-Labs/darkbloom-platform/blob/d7c836b71c77b09dc3fcfa9590c9307a4f2c3a55/docs/reference/api-contracts.md#device-code-flow-5)).

## Lifetime and updates

Closing the Electron window hides it and retains the menu bar. On first packaged
launch the GUI registers a login item; subsequent launches preserve any choice
made in macOS Login Items. The app starts hidden when macOS reports
`wasOpenedAtLogin` or `--hidden` is passed (`desktop-app/src/main/loginLaunch.ts`,
`shouldStartHidden`). Explicitly quitting Electron does not stop the provider or
CLI API process. Stop/restart
buttons call the backend. The API process checks for native updates every four
hours when automatic updates are enabled and the serving provider is stopped
(`DesktopBackend.automaticUpdates`). The existing native updater owns verification,
draining, installation and quarantine. Electron's updater owns only the GUI.
Its feed exists only when `DARKBLOOM_DESKTOP_UPDATE_URL` is set at build time;
otherwise the app reports an explicit `unconfigured` update state and never
reads the provider's GitHub releases (`desktop-app/src/main/updateFeed.ts`).

The API restarts itself after its executable is replaced out of band (terminal
`darkbloom update`, provider self-update, the app's repair path). It records the
executable's identity (inode, size, modification date) at startup and checks it
every 30 seconds. When it differs and no operation is `running`, the API persists
its operations and exits, and launchd's `KeepAlive` relaunches the replacement.
A running operation defers the exit to a later check. An unreadable identity
never triggers an exit (`DesktopBackend.exitWhenExecutableReplaced`,
`shouldRestartForReplacedExecutable`). A `desktop serve` started by hand is not
relaunched; it just exits. Updates submitted through the API still exit as soon
as the update operation succeeds. The app's event stream drops, so it reconnects
and re-runs `desktop ensure`.

See [desktop development](../developer/desktop-app.md) for validation and current
release qualification gates, and [the implementation plan](../design/macos-electron-app.md)
for the intended full product.
