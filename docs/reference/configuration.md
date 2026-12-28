# Configuration reference

> Last updated: 2026-12-28

Provider CLI and native-runtime environment variables, compiled defaults and reading symbols. Secrets are named, never valued. Unless specified otherwise, values are read at process start.

Coordinator, console and admin settings belong to the [platform configuration reference](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/configuration.md).
Pinned platform links on this page are immutable evidence snapshots, not claims
about current platform behavior. For current settings and behavior, consult the
latest default branch of [darkbloom-platform](https://github.com/Layr-Labs/darkbloom-platform).

## Provider WebSocket transport

| Variable / field | Default / behavior | Consumer |
|---|---|---|
| `DARKBLOOM_COMPACT_FRAMING` | Unset/off: the provider registers and sends `inference_response_chunk` as JSON text. `1`: the provider offers `register.chunk_framing_protocol: 1` and, only after a coordinator with `EIGENINFERENCE_COMPACT_FRAMING=1` answers with `compact_framing`, sends the chunk as a v1 binary WebSocket frame ([protocol messages](protocol-messages.md#compact-binary-chunk-framing)). Rollback: unset restores JSON byte for byte; a coordinator of an earlier build never grants it. Forwarded to the LaunchAgent | `provider-swift/Sources/ProviderCore/Protocol/CompactChunkFraming.swift` (`providerOptIn`, `offeredProtocol`), `Coordinator/CoordinatorClient.swift` (`chunkFraming`), `Coordinator/ChunkFrameWriter.swift` |
| `DARKBLOOM_PROVIDER_WIRE_FAST_PATH` | On by default (`0`, `false`, `no`, `off` restore parent path): one padded plaintext buffer, request-lifetime shared-key and nonce buffers (the key copy is zeroed when the sealer is released), a precomputed base64 public key, raw `nonce ‖ box` digest update without a base64 round trip, and a direct sorted-key JSON writer for the `inference_response_chunk` envelope; fields whose JSON escaping could differ fall back to the standard encoder. Emits byte-for-byte the same JSON or compact binary frames with the same nonces and tags. Rollback: `0` restores the parent path byte for byte. Forwarded to the LaunchAgent | `provider-swift/Sources/ProviderCore/Config/ProviderWireFastPath.swift` (`isEnabled`), `Crypto/ResponseFrameSealer.swift`, `Crypto/NodeKeyPair.swift` (`encryptPayloadFastPrepared`), `Coordinator/CoordinatorClientCodec.swift` (`encodeFastInferenceChunk`), `Coordinator/CoordinatorClient.swift` (`wireFastPathOptIn`), `ProviderLoop+InferenceHandler.swift` |
| `DARKBLOOM_PROVIDER_NET_TUNING` | On by default (`0`, `false`, `no`, `off` restore parent path): the inbound flow-control backlog removes its oldest frame in O(1) through a ring buffer with the same byte, frame and age limits; the liveness ping task skips a ping while an inbound frame arrived within the last half ping interval (idle links still ping every tick and dead-link bounds are unchanged); TLS session resumption and tickets are enabled and TCP Fast Open is set on the coordinator connection. Rollback: `0` restores the parent path byte for byte. Forwarded to the LaunchAgent | `provider-swift/Sources/ProviderCore/Config/ProviderNetworkingTuning.swift` (`isEnabled`), `Coordinator/CoordinatorNetworkingTuning.swift`, `Coordinator/CoordinatorFrameBacklog.swift`, `Coordinator/CoordinatorClient+Connection.swift` (`connectionParameters`, ping task) |
| `DARKBLOOM_WIRE_V2` | On by default (`0`, `false`, `no`, `off` restore v1 path): the provider offers `register.wire_protocol: 2` with a fresh per-connection `wire_session_id` and ephemeral X25519 `wire_session_public_key`; only after the coordinator (with `EIGENINFERENCE_WIRE_V2=1` and a request-signing key) returns a verified `wire_v2` grant does it switch chunks and sealed usage to the session's derived keys and send binary wire v2 chunk-batch frames ([protocol messages](protocol-messages.md#wire-v2-streaming-session)). An old coordinator sends no grant and the provider stays on v1 automatically. Rollback: `DARKBLOOM_WIRE_V2=0` restores the v1 path byte for byte. Forwarded to the LaunchAgent | `provider-swift/Sources/ProviderCore/Protocol/WireV2.swift` (`providerOptIn`, `offeredProtocol`), `WireV2Handshake.swift`, `Coordinator/CoordinatorClient.swift` (`wireV2`), `ChunkSender.swift`, `ChunkBatcher.swift`, `Service/LaunchAgent.swift` |

## Local GLM qualification

Cluster image qualification is a separate local selection:
`darkbloom cluster local glm-5.3-flash --private-glm-image-qualification`.
`ClusterGLMImageCandidate.profileID` binds planning, request admission and worker
LOAD to the bounded image candidate. It requires the current paired leader and
the exact cached source; it does not enable images for the ordinary text profile
or admit coordinator or solo requests. The flag is defined in
`provider-swift/Sources/darkbloom/ClusterLocalCommand.swift`.

This process-local opt-in is independent of the coordinator supported-model set.

| Variable / field | Default / behavior | Consumer |
|---|---|---|
| `DARKBLOOM_EXPERIMENTAL_GLM5_NEXT` | Unset: disabled. Otherwise an absolute path to a regular JSON selection file, at most 4 MiB; not a boolean and not forwarded to launchd | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextLocalQualification.swift` (`selection`) |
| `catalog`, `manifest` | Required complete `CatalogModel` and `ModelManifest` objects using their ordinary JSON keys; dates are ISO-8601. Both identify exactly `EigenLabs/GLM-5.3-Flash-MLX-NVFP4-mtp`. The catalog's Hugging Face artifact binds that repository and a concrete revision. No network catalog request is made | `GLM5NextLocalQualification.selection` |
| `expectedAggregateSHA256` | Required lowercase 64-digit SHA-256 pin; must equal both catalog and manifest aggregates. This is the exact local artifact selection, not an assertion that bytes are verified or published | `GLM5NextLocalQualification.validate` |
| `maximumContextLength` | Optional positive enforced context bound, default `4096`; must not exceed the source model's maximum. Read once per LOAD together with the artifact plan; controls engine sizing and request admission, not source metadata. A request that omits `max_tokens` gets the smaller of the local default output (32,768) and half the bound (2,048 at the default bound). An output budget past what the prompt leaves of the bound is cut to fit, and a prompt that fills the bound is refused with HTTP 400 `context_length_exceeded` (naming the bound) before native admission | `GLM5NextLocalQualification.LocalPlan.boundedSizing`; `EngineV2Factory.makeBridge` |
| `tokenizer` | Not supported. A present field refuses the whole selection: the LOAD quotation covers only the tokenizer shipped in the pinned weight snapshot | `GLM5NextLocalQualification.Selection` |
| `DARKBLOOM_GLM_PERSISTENT_WIRED_RESIDENCY` | On: a published GLM engine holds standing wired residency for its weights, bounded by the MiMo safe ceiling (physical memory minus max(16 GiB, 10%)) and released only after proven retirement. Rollback: trimmed, case-insensitive `0`, `false`, `no`, `off`. Acceleration only, never load admission; without it 512-token prefill chunks measured 263–367 instead of 1,246 tok/s on a 256 GiB M5 Ultra. Forwarded to the launchd provider job | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextWiredResidency.swift` (`isEnabled`, `prepare`) |

The weight snapshot's `chat_template.jinja` must be the reviewed template
shipped in `EigenLabs/GLM-5.3-Flash-MLX-NVFP4-mtp`
(`GLM5NextPromptPolicy.templateSHA256`); any other template refuses the LOAD
even when it renders (`GLM5NextLocalQualification.requireShippedTemplate`).

The provider rechecks the selection before local LOAD, and the managed loader
verifies manifest-pinned bytes under ordinary pending-load admission. A stale
discovery hash refuses selection. The opt-in does not change coordinator
advertisement, MTP defaults or performance cohorts. Only use an isolated local
process and explicitly reviewed artifacts; publication and full-model numerical
or throughput qualification remain separate gates.

Inkling 2 Mini (`inkling2_loop`) declares its DSpark drafter in `config.json`
(`mtp_config`) beside the checkpoint as `mtp.safetensors`; `[backend] mtp_mode =
"auto"` (the default) requests it as an embedded assistant
(`MTPMode.automaticEmbeddedModelTypes`, `SpecDecArtifactFunnel.isInlineTarget`),
and `SpecDecStore.inspectInlineArtifact` bounds and pins its header. `"off"` or
`DARKBLOOM_CBV2_MTP=0` serves the target alone; image rows never draft.

GLM serves only through its embedded-MTP engine with a native operation owner;
target-only GLM has no checked completion receipt. MTP is therefore on for GLM
without any setting: the default `[backend] mtp_mode = "auto"` enables it, as
does `"on"` (`MTPMode.enablesMTP`). `mtp_mode = "off"` or the process kill switch
`DARKBLOOM_CBV2_MTP=0` (also `false`, `no`, `off`) disables it; local startup then skips the
model with a message, and the local server's model list omits it
(`GLM5NextLocalServing.partition`); any LOAD fails before weight allocation.
When a selection is missing or invalid, startup prints the specific reason
(`GLM5NextLocalQualification.localSelectionRefusal`).
Coordinator-connected mode needs no setting: it serves only catalog build
`glm-5.3-flash` with a 262,144-token enforced context, on Apple M5 Max or
M5 Ultra with at least 256 GiB, and only while MTP is enabled
(`ProviderLoop.coordinatorGLM5NextPlan`). The selection file is ignored there.
There is no assistant-floor,
post-build or wedge-recovery fallback to target-only: those paths unload or
refuse the GLM slot instead.

For the pinned local identity and `glm-5.3-flash` the encrypted SSD prefix store defaults on;
`DARKBLOOM_PREFIX_CACHE=0` disables it
(`provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Activation.swift`,
`PrefixCachePolicy.isEnabled`). The KV backend needs no setting: automatic
selection is paged, and `contiguous` or `DARKBLOOM_CBV2_PAGED_KV=0` refuses the
load (`EngineV2Factory.prepareProductionBackend`).

The local `/metrics` endpoint exports these gauges from
`provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextLoadFaultState.swift`
(`GLM5NextLoadFaultState`):

| Metric | Meaning |
|---|---|
| `darkbloom_glm5_next_retained_fault` | `1` after any unproven GLM native retirement |
| `darkbloom_glm5_next_retained_owner_objects` | Distinct in-process objects kept alive by GLM faults (bridges, newcomer containers, leases, activity markers); not a model count |
| `darkbloom_glm5_next_retained_resident_bytes` | Unpublished weight and KV bytes charged to retained owners; subtracted from fleet KV budgets |

A retained fault refuses new GLM work until process restart. Retained native
roots, the pending-load lease and memory claims are never refunded by that
signal. Other model families keep loading and reclaiming under their own
admission and native health gates when capacity remains, but their re-sliced
grants exclude the charged bytes, so survivors cannot regrow into memory a
retained GLM owner may hold. When a lone GLM slot held the whole fleet KV
budget, the retained charge leaves none, so other loads are refused. A
published GLM slot whose unload, eviction or shutdown cannot prove retirement
stays in place: its KV claim is charged, its grant is frozen, eviction skips
it and shutdown stays draining.

`DARKBLOOM_HARDWARE_TELEMETRY=1` (off by default) adds provider-local hardware
gauges from `provider-swift/Sources/ProviderHardwareTelemetry`
(`HardwareTelemetryPrometheusRenderer`):

| Metric family | Meaning |
|---|---|
| `darkbloom_hardware_cpu_busy_ratio` | Mean busy fraction across logical CPUs |
| `darkbloom_hardware_gpu_*` | GPU utilization ratio, frequency MHz, power W, provider GPU-time share and memory in use bytes |
| `darkbloom_hardware_ane_*` | ANE active ratio, bandwidth GB/s and power W |
| `darkbloom_hardware_memory_*` | Used/wired bytes, bandwidth GB/s and `memory_pressure_state` |
| `darkbloom_hardware_thermal_state` | Process thermal state (one series labelled `state`) |
| `darkbloom_hardware_fan_*` | Per-fan actual/min/max/target RPM and mode from read-only SMC reads |
| `darkbloom_hardware_gpu_temperature_celsius` | GPU sensor temperatures from read-only SMC reads |

Every family carries `chip_family` (`m1`...`m5`, or `unknown`); fan and sensor
lines add only a bounded fan index or SMC sensor key and closed enums. A reading
whose source is unavailable or not yet live is omitted, never reported as zero.

## Desktop app

| Setting | Default | Consumer and effect |
|---|---|---|
| `DARKBLOOM_DESKTOP_DIR` | `~/.darkbloom/desktop` (the build's install directory, e.g. `~/.darkbloom-dev/desktop` for dev builds) | `DesktopStorage.directory` in `provider-swift/Sources/darkbloom/Desktop/DesktopStorage.swift`; owner-only API discovery, operation journal, and coordinator-scoped dashboard credentials; useful for isolated tests |
| `DARKBLOOM_CLI_PATH` | `~/.darkbloom/bin/darkbloom` | `Backend.binary` in `desktop-app/src/main/backend.ts`; development-only CLI override, ignored by packaged apps |
| `DARKBLOOM_DESKTOP_ATTACH_ONLY` | unset | `Backend.connect` in `desktop-app/src/main/backend.ts` and `Desktop.Serve.run` in `provider-swift/Sources/darkbloom/Desktop/DesktopCommand.swift` (`#if DEBUG`); when `1` in development/debug review builds, attach to an already-running isolated API without creating a LaunchAgent and run operation children through the installed verified CLI; ignored in packaged apps and release CLI binaries |
| `DARKBLOOM_DEV_URL` | Packaged `darkbloom://app/index.html` | `desktop-app/src/main/index.ts`; development-only renderer URL, ignored by packaged apps |

Provider `auto_update`, `idle_timeout_mins`, schedule windows, and startup
preloading retain their existing native configuration. The app writes them
through the [versioned desktop API](desktop-control.md), using expected revisions.

The Models page reads which models the network registered from the daemon state
file (`registered_models`), not from configuration. It has no setting. See
[model registration](desktop-control.md) in the desktop API.

## Runtime metallib binding

Before the first GPU operation the provider reads the runtime `mlx.metallib`
(beside the executable, then `Resources/mlx.metallib`) once into anonymous
memory that it owns, makes that memory read-only and hashes it. MLX then
creates its default Metal library from those same bytes (`GPU.setDefaultLibrary`,
which uses `newLibraryWithData:error:`), not from a file, so the reported
`mlx_metallib` digest is the digest of the kernels Metal runs. A later change
to the file cannot change them. The cluster worker binds the `mlx.metallib`
beside it the same way before any GPU work.

The other GPU code compiled at run time, the paged-attention kernels and the
native Qwen4 kernel preambles that `MLXFast.metalKernel` compiles, comes from
Metal sources built into each binary (MLXLMCommon's `EmbeddedMetalSources`,
generated from the `.metal` files by
`libs/mlx-swift-lm/scripts/embed-metal-sources.py`, whose `--check` fails when
the generated file is stale). No process reads a kernel source from a file, and
nothing searches the working directory, the directory of `argv[0]` or other
bundles for one. The `.metal` files still ship, in
`Contents/Resources/mlx-swift-lm_MLXLMCommon.bundle` and as
`Contents/Helpers/pagedattention.metal` beside the worker, as the copies that
release checks and members hash.

The worker then compares what it runs with the digests its launcher checked,
and refuses to start when one differs: `--metallib-sha256 <hex>` with its bound
metallib bytes, and `--resource-library-sha256 <hex>` with the paged-attention
source built into it. The installed owner passes the digests of the
`mlx.metallib` and `pagedattention.metal` beside the worker it verified. A
member that starts the owner puts the digests it checked and registers
(`metallib_sha256`, `resource_library_sha256`) in the owner's
`DARKBLOOM_CLUSTER_WORKER_METALLIB_SHA256` and
`DARKBLOOM_CLUSTER_WORKER_RESOURCE_LIBRARY_SHA256`, and the owner refuses to
launch unless each is the same. A provider signed by the project's team refuses
to launch an installed worker that cannot compare both digests, such as the
worker of an earlier release, and a release-signed worker refuses to start
without both. A development worker started by hand without them runs what it
has and writes `darkbloom-metallib-v1 sha256=<hex> launcher=none` and
`darkbloom-resource-library-v1 sha256=<hex> launcher=none` to its standard error
(`launcher=matched` when a value was given and matched).

These checks cover what a process gives Metal: its bound metallib bytes and
the Metal sources built into its binary. They do not cover Metal's own per-user
cache of compiled GPU code, which Metal reuses across processes of the same
macOS user.

The binding refuses a source that is not a regular file, is empty, is larger
than 1 GiB, or changes size while it is read. A first bind after MLX has
already created its library is refused, because those bytes are unknown; a
rebind must name the same file, still holding the bound bytes. No environment
variable or temporary directory takes part: `TMPDIR` does not affect the
binding. Metal keeps the bytes for the life of the library, so the provider and
the worker each hold the whole metallib (about 220 MB) as anonymous resident
memory instead of file-backed pages.

## Provider drain deadline

| Setting | Default / bounds | Consumer |
|---|---|---|
| `darkbloom start/stop/restart/update/logout --timeout` | `600` seconds; 0–3600 | `provider-swift/Sources/darkbloom/ServiceDrain.swift` (`DrainOptions`) |
| `darkbloom switch --timeout` | `600` seconds; 0–3600; `0` means no waiting for unfinished work, with a 30-second barrier allowance when already settled; no force mode | `provider-swift/Sources/darkbloom/SwitchCommand.swift` (`Switch`); `provider-swift/Sources/ProviderCore/ProviderLoop+ModelSwitch.swift` (`drainForModelSwitch`) |
| `darkbloom restart --startup-timeout` | `180` seconds; 1–3600 | `provider-swift/Sources/darkbloom/RestartCommand.swift` (`Restart`) |
| `DARKBLOOM_DRAIN_TIMEOUT_SECONDS` | `600` seconds when missing/invalid; valid 1–3600 | Signal/AppKit and planned metadata-reconnect drain in `provider-swift/Sources/ProviderCore/Service/ProviderTermination.swift` (`timeoutSeconds`); launchd environment allowlist preserves it |
| launchd `ExitTimeOut` | `3660` seconds on install or CLI restart | `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift` (`makeServicePlist`, `refreshTerminationAllowance`) |

A start/stop/restart/update CLI deadline expiry leaves a running, non-admitting
process and disables watchdog/login restart. A `switch` timeout also keeps
accepted work alive and admission closed, but never changes recovery settings.
Signal-only shutdown preserves configured login startup. See [lifecycle commands](../provider/cli-reference.md#graceful-stop-and-restart)
for recovery and explicit force semantics. Existing loaded launchd jobs must be
restarted to adopt the new allowance. Local mailbox files are owner-only under
`lifecycle/` beside the daemon state file and bind PID plus kernel process-start
time; they are not network control endpoints or serving credentials.

## Add-on hold

Add-on hold settings are fixed in code except the two variables below; the
contract and files are in the [add-on hold IPC reference](addon-hold-ipc.md).

| Setting | Default / bounds | Consumer |
|---|---|---|
| `DARKBLOOM_ADDON_SOCKET` | unset: `<install directory>/runtime/addon.sock` (`~/.darkbloom/runtime/addon.sock` for production builds). Debug builds only: an absolute socket path whose parent the provider can create `0700`; `ownership.lock` and `addon-hold.json` then live beside it | `provider-swift/Sources/ProviderCore/Addon/AddonHoldPaths.swift` (`AddonHoldPaths.production`) |
| `DARKBLOOM_ADDON_DEV_IDENTITY` | unset. DEBUG builds only: one extra `TEAMID:identifier` add-on identity, for example `P7373SVQX6:io.darkbloom-test.sandbox`; release builds never read it | `provider-swift/Sources/ProviderCore/Addon/AddonPeerPolicy.swift` (`AddonPeerPolicy.current`) |
| `darkbloom addon hold --lease-seconds` | `600`; 30–600, the IPC lease bounds | `provider-swift/Sources/darkbloom/AddonCommand.swift` (`Addon.Hold`) |
| Drain bound for accepted work | `addonHoldDrainTimeoutDefault = .seconds(120)` | `provider-swift/Sources/ProviderCore/Addon/ProviderLoop+AddonHold.swift` |
| Load-transition settle bound | `addonHoldSettleTimeoutDefault = .seconds(60)`; a load still running after it is waited for, not abandoned | Same file |

Neither variable is in the LaunchAgent passthrough list; the installed
provider always serves the default socket.

## Darkbloom Sandbox CLI

`darkbloom sandbox` and the `Sandboxes:` line of `darkbloom status` drive the
separately installed add-on; their bounds are fixed in code except the variable
below. Commands, flags and the add-on contract are in the
[CLI reference](../provider/cli-reference.md#darkbloom-sandbox).

| Setting | Default / bounds | Consumer |
|---|---|---|
| `DARKBLOOM_SANDBOX_ROOT` | unset: `~/DarkbloomSandbox`. Tests only, though every build reads it: the add-on root whose `darkbloom-sandbox` command and `agent/agent.log` the CLI uses. `setup` still runs the installer, which installs where it installs | `provider-swift/Sources/darkbloom/Sandbox/SandboxAddon.swift` (`SandboxAddon.live`) |
| `setup --server` | `defaultServer = "https://api-sandbox.darkbloom.dev"`; `https` only | `provider-swift/Sources/darkbloom/Sandbox/SandboxCommand.swift` (`Sandbox`) |
| `darkbloom status` wait for the add-on | `statusLineTimeout: TimeInterval = 2` | Same file |
| Other status reads | `statusTimeout: TimeInterval = 10` | Same file |
| `pause` and `resume` | `actionTimeout: TimeInterval = 60` | Same file |
| Installer download | `downloadTimeout: TimeInterval = 30`; at most `maximumScriptBytes = 1 << 20` | `provider-swift/Sources/darkbloom/Sandbox/SandboxInstaller.swift` (`SandboxInstaller`) |

`DARKBLOOM_SANDBOX_ROOT` is not in the LaunchAgent passthrough list; the
provider service never runs the add-on.

## Provider endpoint resumption and logout

The separate physical diagnostic uses `DARKBLOOM_NATIVE_SERVE_QUALIFICATION`:
only exact `1` enables it; unset and every other value refuse before any proof
or model work. `NativeServeQualification.run` in
`provider-swift/Sources/ProviderCore/Diagnostics/NativeServeQualification.swift`
accepts no caller-provided signing key, binary hash, hardware or privacy claims.
It uses normal serving safeguards with private state, target-only contiguous
inference, no SSD prefix cache and no updater. This opt-in is not forwarded to
launchd and does not enable production coordinator resumption. See
[native serving qualification](../developer/test.md#native-serving-qualification).

| Setting | Behavior | Consumer |
|---|---|---|
| Endpoint-resumption capability | No new environment variable or config key. Normal serving installs a fixed process-key responder; registration advertises protocol 1 and a fresh nonce per socket. No responder means both fields are omitted. | `provider-swift/Sources/ProviderCore/ProviderLoop+Serve.swift` (`run`); `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClientCodec.swift` (`registrationMessage`) |
| `darkbloom logout --config` | Accepted for CLI compatibility, not used to retarget revocation. Logout uses issuer metadata bound to the saved token; missing metadata means local-only logout with a warning. Config parsing cannot block logout. | `provider-swift/Sources/darkbloom/LogoutCommand.swift` (`Logout.run`, `revokeSavedToken`); `provider-swift/Sources/ProviderCore/Auth/DeviceAuth.swift` (`AuthTokenStore.issuer`) |

The [wire contract](protocol-messages.md#app-attest-endpoint-resumption-candidate)
does not create local trust or change proof validity. The
[logout contract](../provider/cli-reference.md#darkbloom-login--darkbloom-logout)
defines stop-before-delete, force handling and remote confirmation. No worker
mode or update configuration changes are part of this addition.

## Provider model selection

| Setting | Default / precedence | Consumer |
|---|---|---|
| `backend.enabled_models` | `[]` means all eligible local models; a background `start` and a successful `switch` save their complete nonempty selection. A nonempty list, with the models the daemon started with, is the running daemon's operator filter: without Autopilot, coordinator `load_model`, `prefetch_model` and `desired_models` (including a selected build's alias successor) never load, download or advertise a model outside it. A live `switch` replaces the filter at once; a hand edit applies at the next start. `[]` filters nothing | `provider-swift/Sources/ProviderCore/Service/ProviderModelSelection.swift` (`save`); `provider-swift/Sources/ProviderCore/ProviderLoop+ModelSelection.swift` (`operatorFilterAllows`) |
| launchd-managed `start --foreground --model` | Explicitly pinned `enabled_models` overrides stale baked arguments, including restart and watchdog recovery. Whether launchd runs the process is asked once, so the shipping-profile decision at process start and this selection agree | `provider-swift/Sources/ProviderCore/Service/LaunchAgent+ServingJob.swift` (`LaunchAgent.usesPinnedModelSelection`); `provider-swift/Sources/ProviderCore/Service/ProviderLaunchSnapshot.swift` (`LaunchAgent.isCurrentProcessJobOnce`); `provider-swift/Sources/darkbloom/Start/StartCommand+Modes.swift` (`runForeground`) |
| direct manual `start --foreground --model` (debug builds; a release build serves the network only in a process Darkbloom's launchd service started, `Start.requireServiceLaunch`) | Explicit command-line IDs still override the saved selection | `provider-swift/Sources/darkbloom/Start/StartCommand+Modes.swift` (`runForeground`) |
| later scheduled serving windows | Read full current Autopilot settings/consent plus saved selection. Disabling between windows restores ordinary `enabled_models` even if unchanged; otherwise keep the initial foreground selection until a live switch or saved selection change. Resolve an empty ordinary list to eligible local models, validate/hash before reopening and retain the original window end. With consent, cached Autopilot builds verified at start or by the previous window's provider (downloads and background checks) stay while their bytes hash unchanged. All other inputs remain frozen | `provider-swift/Sources/darkbloom/ScheduledWindowSelection.swift` (`ScheduledWindowSelection`); `provider-swift/Sources/darkbloom/Start/StartCommand+Modes.swift` (`runScheduled`) |
| `backend.model_autopilot.selected_models` | With saved consent, the persisted part of the Autopilot set. The running provider adds every verified catalog build in the cache this Mac can run, including builds Autopilot downloaded, without a new consent step or revision change ([Autopilot set](../architecture/model-autopilot.md#the-autopilot-model-set)) | `provider-swift/Sources/ProviderCore/Autopilot/AutopilotStartInventory.swift` (`AutopilotStartInventory`); `provider-swift/Sources/ProviderCore/Autopilot/ProviderLoop+AutopilotModelSet.swift` (`autopilotModelSet`) |
| `[backend.autopilot_downloads] enabled` | `true` (table or key absent: on) | Let Autopilot download catalog builds on the operator's behalf; only with saved Autopilot consent. Provider configuration, not consent: changing any key here never changes the Autopilot revision. The running provider rereads it at its next policy refresh; `darkbloom autopilot downloads enable` and `disable` write it ([CLI](../provider/cli-reference.md#darkbloom-autopilot)) | `provider-swift/Sources/ProviderCore/Autopilot/AutopilotDownloadSettings.swift` (`AutopilotDownloadSettings`); `provider-swift/Sources/darkbloom/Autopilot/AutopilotDownloadCommands.swift` |
| `[backend.autopilot_downloads] max_storage_gb` | absent: no cap | GiB the builds Autopilot downloaded and still on disk may use together; a download past it is refused `storage_limit_reached` | `AutopilotDownloadSettings`, `AutopilotDownloadBudget` in `provider-swift/Sources/ProviderCore/Autopilot/AutopilotDownloadSettings.swift` |
| `[backend.autopilot_downloads] max_models` | absent: no cap | Builds Autopilot downloaded and still on disk; a new download at the cap is refused `model_limit_reached` | Same |
| `[backend.autopilot_downloads] reserve_gb` | absent: `50` GiB (`AutopilotDiskGuard.defaultReserveGiB`) | Free disk a download must leave on the model cache volume, or it is refused `insufficient_disk` | Same; `provider-swift/Sources/ProviderCore/Autopilot/AutopilotDownload.swift` (`AutopilotDiskGuard`) |
| `[backend.autopilot_downloads] join_operator_downloads` | `true` (key absent: on) | A build the operator downloads while the provider runs (`darkbloom models download`) joins the Autopilot set within about a minute, as a restart would: only a complete download whose bytes are the catalog's current build, never one this provider process downloaded itself (a coordinator prefetch or an Autopilot download) and never without the catalog. `false` keeps 0.10.24's behaviour: such a build waits for the next start. Written to the file only when `false` | Same; `provider-swift/Sources/ProviderCore/Autopilot/ProviderLoop+AutopilotModelSet.swift` (`rescanAutopilotOperatorDownloads`) |
| `autopilot-downloads.json` beside `provider.toml` | Written by the provider, owner-only from creation: the builds Autopilot downloaded (model, weight hash, size, time), at most 256. Usage against the caps counts those still on disk; it keeps them in the set across restarts when the catalog is unreachable; nothing deletes their files | `provider-swift/Sources/ProviderCore/Autopilot/AutopilotDownloadLedger.swift` (`AutopilotDownloadLedger`) |

Ordinary non-enrolled `start` saves its selected models under the lifecycle lease before disabling
recovery or draining/stopping the current daemon; persistence failure leaves it
running. Live [`switch`](../provider/cli-reference.md#darkbloom-switch) uses the running
daemon's resolved config path and does not optimistically write from the CLI.
The daemon persists the accepted selection using a stable config sidecar lock,
reloading before saving so unrelated settings survive concurrent config writes.
`darkbloom autoupdate enable` and `disable` use that lock and reload before
saving `provider.auto_update`, so they preserve a concurrent switch selection
(`provider-swift/Sources/darkbloom/AutoUpdateCommand.swift`, `setAutoUpdate`).
Other config changes remain process-start settings unless documented otherwise.
For replacement start, the same sidecar lock covers saving and synchronous
drain setup. Setup failure restores the original bytes or file absence, so
legacy unpinned selections stay unpinned; a timeout after publication retains
the new intent. The lock is released before waiting for drain completion
(`ProviderModelSelection.withReplacement` in
`provider-swift/Sources/ProviderCore/Service/ProviderModelSelection.swift`).
Missing explicit config paths use the already-resolved startup/loop configuration,
never another path's canonical config. Live switch stages a presence-aware
rollback snapshot, releases the lock for the network wait, and restores only its
model-selection key when other settings changed concurrently. A newer selection
causes a reported conflict instead of being overwritten (`stageReplacement`,
`restore` in the same module).


## Provider CLI (`darkbloom`)

Parsing convention: affirmative values are `1`/`true`/`yes`/`on`, negative values `0`/`false`/`no`/`off`, case-insensitive. Only the variables named in the [LaunchAgent environment passthrough](../provider/cli-reference.md#launchagent-environment-passthrough) reach an installed daemon; everything else applies to `darkbloom start --local --here`, to `darkbloom start --foreground` in a debug build, and to the benchmark and test binaries.

Every `DARKBLOOM_*` variable the provider sources read is declared once, as
forwarded or as not forwarded with a reason:

| Declaration | Code | Meaning |
|---|---|---|
| Forwarded | `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift` (`passthroughEnvKeys`, `inferencePassthroughEnvKeys`); `provider-swift/Sources/ProviderCore/Service/LaunchAgent+UnforwardedEnvironment.swift` (`valueConditionalPassthroughEnvKeys`, `forwardedEnvKeys`) | Written into the provider job's plist, and the cluster service job's, by `passthroughEnvironment` |
| Not forwarded | `provider-swift/Sources/ProviderCore/Service/LaunchAgent+UnforwardedEnvironment.swift` (`unforwardedEnvKeyGroups`, `unforwardedEnvKeyPrefixes`, `unforwardedReason(for:)`) | Stays out of the plist for one `UnforwardedReason` |

`UnforwardedReason` is closed:

| Reason | A variable with this reason |
|---|---|
| `cliOnly` | is read only by a command run in a terminal |
| `debugOnly` | is compiled or honoured only in a debug build; each is a [`DeveloperSwitch`](#build-posture-and-developer-switches) |
| `harness` | is read only by a benchmark, test harness or qualification diagnostic |
| `pathOverride` | moves a state file, socket or directory for tests and development; each is a [`DeveloperSwitch`](#build-posture-and-developer-switches) |
| `configBacked` | is set or replaced by the process from `provider.toml` |
| `processHandoff` | is written by a `darkbloom` process into the environment of a process it starts |
| `engineeringControl` | is a candidate, tuning, diagnosis or hardware-test control on code the service also runs, read in every build; not for a variable only a developer's build should honour |
| `retired` | is recognised only so startup can warn |
| `undecided` | is presented to operators as a limit, kill switch, rollback or start setting, is read by the service's own code, and does not reach the service; forwarding it is an open maintainer decision |

`ServiceEnvironmentReachTests`
(`provider-swift/Tests/ProviderCoreTests/Service/ServiceEnvironmentReachTests.swift`)
scans the string literals of `provider-swift/Sources` and fails on a variable in
neither declaration, in both, or still declared when no other source spells it,
and on an undeclared prefix that names are built from. It pins the `undecided`
set, which only loses variables. It keeps no second copy of the forwarded
lists: a change that forwards a new variable adds it in one place.
It does not read `libs/`: a variable only the SDK reads is covered when the
provider forwards it, not otherwise.

### Build posture and developer switches

Which builds honour a variable is declared apart from whether it reaches the
service. A build has two independent axes, `BuildPosture`
(`provider-swift/Sources/ProviderBuildEnvironment/BuildPosture.swift`):

| Axis | Values | Source | Builds |
|---|---|---|---|
| `configuration` | `debug`, `release` | the compiler's `DEBUG` condition, turned into a value only by `BuildPosture.Configuration.current` | Tests, development and the SDK qualification's test build are `debug`. Every signed build is `release` |
| `environment` | `prod`, `dev`, `staging`, `pentest` | `BuildEnvironment.current` | A signed DevNet build is `release` and `dev`. CI compiles the tests as `debug` and `prod` |

A variable that exists for tests, development or qualification is a
`DeveloperSwitch`
(`provider-swift/Sources/ProviderBuildEnvironment/DeveloperSwitch.swift`). The
case spells the variable, its `availability` names the builds that may read it,
and `value(environment:posture:)` returns nil in every other build. Individual
readers can restrict access further. No other
provider source spells the variable. Reads that a release binary must not
contain (a key file, a certificate pin, an extra signing identity) stay inside
`#if DEBUG` blocks.

`DeveloperSwitch.Availability` is closed:

| Availability | Axis | Permitted by the declaration |
|---|---|---|
| `debugOnly` | `configuration` | a debug build of any environment, and no signed build |
| `nonProduction` | `environment` | every build whose environment does not keep production's serving rules (`BuildEnvironment.keepsProductionServingRules`): a signed DevNet or staging build included, production's and the pen-test's excluded |
| `everyBuild(.undecided)` | none | every build, including production release builds. Restricting the declaration requires a maintainer decision |

| Variable | Availability | Read by |
|---|---|---|
| `DARKBLOOM_ADDON_DEV_IDENTITY` | `debugOnly` | `provider-swift/Sources/ProviderCore/Addon/AddonPeerPolicy.swift` (`current`) |
| `DARKBLOOM_DEBUG_CACHE_KEY_FILE` | `debugOnly` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDDebugCacheKeyFile.swift` (`selectedPath`) |
| `DARKBLOOM_DEBUG_CLUSTER_SOLO_GRACE_SECONDS` | `debugOnly` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterControlLeadership.swift` (`ClusterControlSoloGrace.seconds`): a number of seconds from 0 to 3600 in place of the 600 s absence grace |
| `DARKBLOOM_DEBUG_COORDINATOR_CERT_SHA256` | `debugOnly` | `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorDebugCertificatePin.swift` (`tlsOptions`), `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorServerPin.swift` (`observe`): 64 lowercase hex characters, the SHA-256 of the one leaf certificate a local test coordinator may present |
| `DARKBLOOM_DEBUG_OWNER_EXECUTABLE` | `debugOnly` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterSetupWizardLiveOperations.swift` (`ownerExecutable`): an absolute path a harness names in place of the installed owner executable |
| `DARKBLOOM_DEBUG_ROSTER_UNPAIRED` | `debugOnly` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Membership/ClusterMemberPreparation.swift` (`rosterWithoutPairingAllowed`): exactly `1` accepts a roster without the pairing |
| `DARKBLOOM_DEBUG_SE_KEY_FILE` | `debugOnly` | `provider-swift/Sources/ProviderCore/ProviderLoop.swift` (`clusterPairingSigner`, `createAttestationSigner`), `provider-swift/Sources/ProviderCore/Inference/Distributed/Pairing/ClusterPairingProvider.swift` (`existingPin`), `provider-swift/Sources/ProviderCore/Inference/Distributed/Pairing/ClusterLinkSecureEnclaveSigner.swift` (`existing`), `provider-swift/Sources/ProviderCore/Inference/Distributed/Calibration/GLM5NextCalibrationInstalledPair.swift` (`existingSigner`): the path of a file that holds a Secure Enclave key's handle |
| `DARKBLOOM_KEYCHAIN_ACCESS_GROUP` | `debugOnly` | `provider-swift/Sources/ProviderBuildEnvironment/KeychainAccessGroup.swift` (`ownKeys`) |
| `DARKBLOOM_DISABLE_SOVEREIGN` | `debugOnly` | `provider-swift/Sources/ProviderCore/Security/Sovereign/SovereignWeightVault.swift` (`SovereignWeightAdmissionPolicy.isDisabledByOperator`): exactly `1` lifts the sovereign weight-loader policy that `ProviderLoopConfig.enforceSovereignWeightAdmission` turns on |
| `DARKBLOOM_ADDON_SOCKET` | `debugOnly` | `provider-swift/Sources/ProviderCore/Addon/AddonHoldPaths.swift` (`production`) |
| `DARKBLOOM_CLUSTER_FORCE_MODE` | `debugOnly`; a release build refuses to plan while it is set | `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterForcedModeSetting.swift` (`mode`) |
| `DARKBLOOM_DEV_BENCH_CHIP` | `debugOnly`; a release build refuses to plan while it is set | `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/ClusterBenchChip.swift` (`chipName`, `planningChipName`): a chip name as the system spells it, which this Mac's ranks are checked and planned as |
| `DARKBLOOM_DEV_BENCH_PLANNER_CAP_GIB` | `debugOnly`; a release build refuses to plan while it is set | `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlannerBenchCap.swift` (`capBytes`) |
| `DARKBLOOM_STATE_FILE`, `DARKBLOOM_LOADED_MODELS_FILE`, `DARKBLOOM_VERIFIED_WEIGHTS_FILE`, `DARKBLOOM_PID_FILE`, `DARKBLOOM_WATCHDOG_STATE`, `DARKBLOOM_KV_BACKEND_GUARD`, `DARKBLOOM_AUTH_TOKEN_PATH`, `DARKBLOOM_LOCAL_DIR`, `DARKBLOOM_R2_CDN_URL` | `debugOnly` | `provider-swift/Sources/ProviderBuildEnvironment/LocationOverride.swift` (`value`), one case each ([paths](#operator-facing-daemon-paths-updates)) |
| `DARKBLOOM_CLUSTER_DEVELOPER_SSH` | `nonProduction` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledSession.swift` (`DistributedInstalledDeveloperSSH.enabled`): exactly `1` lets a setup that reaches the other Mac over SSH serve. A build that ignores it opens no SSH route to the other Mac (`ignored(by:)`) |
| `DARKBLOOM_CLUSTER_SUPERVISOR_STATE` | `everyBuild(.undecided)` | `provider-swift/Sources/ProviderCore/Service/ClusterSupervision/ClusterMemberHealth.swift` (`ClusterSupervisionFiles.statePath`): a nonempty path replaces the cluster supervisor's state file |
| `DARKBLOOM_DESKTOP_DIR` | `everyBuild(.undecided)` | `provider-swift/Sources/darkbloom/Desktop/DesktopStorage.swift` (`directory`) |
| `DARKBLOOM_CLUSTER_PREFIX_SSD_DIR` | `everyBuild(.undecided)` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledPrefixSSD.swift` (`environment`): in the owner's environment, an absolute path of at most 1024 bytes without `..` replaces the root a pair rank keeps its SSD prefix records under |
| `DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL`, `DARKBLOOM_PREFIX_CACHE_TEST_ROOT`, `DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY` | `everyBuild(.undecided)` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCacheFactory.swift` (`ephemeralAllowed`, `isolatedTestRoot`, `forceEphemeralKey`): explicit benchmark dictionaries work in every build. [`PrefixCacheTestEnvironment.honoredInThisBuild`](ssd-kv-cache.md) accepts the process environment only in debug builds or builds compiled with `DARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV` |
| `DARKBLOOM_DEBUG_LOCAL_ERRORS` | `everyBuild(.undecided)` | `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`CORSResponder`): only under `#if DEBUG`, exactly `1` writes up to 400 characters of a failed local request's error text to stderr after its code and kind. Release builds [remove the variable at startup](../architecture/security/provider-trust.md) |
| `DARKBLOOM_SANDBOX_ROOT` | `everyBuild(.undecided)` | `provider-swift/Sources/darkbloom/Sandbox/SandboxAddon.swift` (`live`) |

`DeveloperSwitchTests`
(`provider-swift/Tests/ProviderCoreTests/Config/DeveloperSwitchTests.swift`)
checks the reader against the declarations in every posture, pins by name
the variables that were gated before they became switches, and pins the
`everyBuild(.undecided)` set, which can only shrink. The declarations permit
that set in production and pentest release builds. Signed DevNet and staging
builds also permit `DARKBLOOM_CLUSTER_DEVELOPER_SSH`.
A switch added later needs no entry in the tests unless a signed build
honours it. With the same
source scan as `ServiceEnvironmentReachTests` it fails on a variable that is
`debugOnly` or `pathOverride` above, or that does not reach the service and
whose name has the word `DEBUG`, `DEV`, `DEVELOPER` or `TEST`, and is not a
`DeveloperSwitch`; on a switch's variable spelled in another source; on an
environment read through a switch's own `environmentKey` or `rawValue`, or
through a constant that holds either (the scan finds each constant and the
type that declares it); and on a second place that turns the `DEBUG` condition
into a constant.
`DeveloperSwitchBuildBehaviourTests`
(`provider-swift/Tests/ProviderCoreTests/Config/DeveloperSwitchBuildBehaviourTests.swift`)
records what a release build and a debug build do with each variable through
the functions that read it.

### Gemma 4 row-mapped NAX

This SDK route defaults on within its eligibility guards. Its setting uses exact
values, not the general boolean convention above; no `provider.toml` key is added.

| Variable | Values / default | Consumer and effect |
|---|---|---|
| `DARKBLOOM_GEMMA4_NAX_ROW_MAP` | Enabled when unset or exactly `1`; exact `0` restores the original graph. Other explicit values, including empty, also disable it. Read once by the SDK's static selection | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Gemma4RowMappedNAX.swift` (`requested`, `tryPair`); eligible stock Gemma expert prefill reads original token rows through the sorted assignment map. Hardware, shape, dtype, module and tracing guards still apply. |

`LaunchAgent.inferencePassthroughEnvKeys` and `passthroughEnvironment` in
`provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift` forward this
override verbatim, including empty, when creating the background provider job.
Foreground/local processes read it directly. Restarting an existing job reuses
its saved environment; stop and start with `DARKBLOOM_GEMMA4_NAX_ROW_MAP=0` to
persist the rollback, or without the override to restore the default. See the
[mechanism and measured scope](../architecture/inference.md#gemma-4-row-mapped-nax-prefill)
and [LaunchAgent boundary](../provider/cli-reference.md#launchagent-environment-passthrough).

### Gemma 4 decode paths

Two SDK paths for Gemma 4 decode default on and keep the outputs' bits. Each is
read once per process; no `provider.toml` key is added.

| Variable | Values / default | Consumer and effect |
|---|---|---|
| `DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS` | On when unset or `1`/`true`/`yes`/`on`; any other value (including `0` and empty) restores MLX's default command buffers for MTP rounds | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4DecodeCommandBuffers.swift` (`speculativeEnabled`); MTP rounds whose rows each carry at most 8 tokens commit a Metal command buffer every 100 operations, as plain decode steps do |
| `DARKBLOOM_GEMMA4_MTP_RECT_VERIFY` | Off by default. Exact `1` requests all three features below; `0` disables all three | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CBv2MTPDrafter.swift` (`Gemma4Wave4`): a set master takes precedence over each diagnostic. Leave it unset to test them independently. LaunchAgent forwards even an empty master (it vetoes individual opt-ins) and nonempty diagnostic values without injecting defaults. Restart after changing them. |
| `DARKBLOOM_GEMMA4_IDLE_WAKE` | Off; exact `1` opts in with the master unset | `Gemma4Wave4.idleWake` enables idle-engine wake and long backoff. |
| `DARKBLOOM_GEMMA4_PARALLEL_ARGMAX` | Off; exact `1` opts in with the master unset | `Gemma4Wave4.parallelArgMax` enables parallel argmax sampling. |
| `DARKBLOOM_GEMMA4_RECT_ATTENTION` | Off; exact `1` opts in with the master unset | `Gemma4Wave4.rectangular` enables rectangular verification only for Apple M5 Ultra with the supported `gemma4_text` expert and attention geometry. |
| `DARKBLOOM_GEMMA4_CB_OPS` | A whole number of operations (surrounding whitespace ignored); `0` or less keeps MLX's default command buffers; unset or any other value is the default, `100` | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4DecodeCommandBuffers.swift` (`configuredOperations`, `configuredLimits`); Gemma 4 only: operations per Metal command buffer for its plain decode steps and its MTP rounds whose rows each carry at most 8 tokens (`DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS=0` still gives those rounds MLX's defaults). The provider leaves `100` to the SDK; `400` is an explicit qualification setting. Read once per process. Forwarded by LaunchAgent. |
| `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD` | On when unset or `1`/`true`/`yes`/`on`; any other value runs the eager feed-forward | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CompiledFeedforward.swift` (`Gemma4CompiledFeedforwardCache`); decode-shaped mixture-of-experts layers reuse a compiled feed-forward trace, now including 4-bit QAT-lattice expert banks in groups of 32 |
| `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED` | On when unset or `1`/`true`/`yes`/`on`; any other value (including `0` and empty) keeps decode steps of 8–16 rows and verification of 4–8 two-token rows on the eager feed-forward; an empty value is not forwarded, so a background provider treats it as unset | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CompiledFeedforward.swift` (`Gemma4CompiledFeedforwardCache.sortedEnabled`, mlx-swift-lm #450); those steps (64 or more expert assignments at top-8, up to 16 tokens) reuse the compiled trace too, while `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD` is on |
| `DARKBLOOM_GEMMA4_FUSED_NORMS` | exact `1` enables; any other set value is off | **on on M5 Max and M5 Ultra** (`SDKFeatureDefaults.chipScopedOnByDefault`, process-wide); off on other chips; `0` keeps the reference path | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4FusedNorms.swift` (read once per process by the SDK) | Opts Gemma 4's decode-shaped forwards into the checked M5 kernels: the norm chains around the feed-forward, each paged attention layer's q/k/v norms and RoPE, the expert routing, the GeGLU product and the weighted sum of up to eight experts. Each kernel runs only on GPU family 17 (M5), for the shapes and dtypes it was checked on, and only after the runtime has measured that it reproduces MLX's own rounding (`RMSNormMeanForm`, `RoPEForm`, `SoftmaxForm`, `ExactGeGLU`); otherwise, or on a Metal error, the reference ops run. Outputs keep their bits. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA4_FUSED_ATTENTION_PROLOGUE`, `DARKBLOOM_GEMMA4_FUSED_ROUTING`, `DARKBLOOM_EXACT_GEGLU`, `DARKBLOOM_GEMMA4_FUSED_EXPERT_SUM` | exact `0` disables that component; unset or any other value leaves it on | on (while `DARKBLOOM_GEMMA4_FUSED_NORMS=1`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4FusedNorms.swift`, `libs/mlx-swift-lm/Libraries/MLXLMCommon/ExactGeGLU.swift` | Diagnostic kill switches for one component of the `DARKBLOOM_GEMMA4_FUSED_NORMS` opt-in each; no effect while the opt-in is off. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA4_JOINED_READS`, `DARKBLOOM_GEMMA4_EXPERT_FRONT`, `DARKBLOOM_GEMMA4_EXPERT_DOWN` | exact `1` enables; any other set value is off | off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4FusedNorms.swift`, `libs/mlx-swift-lm/Libraries/MLXLMCommon/GeGLUExpertFront.swift` (read once per process by the SDK) | Gemma 4's decode layers in fewer launches, on top of `DARKBLOOM_GEMMA4_FUSED_NORMS=1`: the joined attention reads, the front of the experts and their down projection. Outputs keep their bits. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA4_FEWER_LAUNCHES_FROM_ROWS` | 1 to 8; anything else is 1 | off (1: every step) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4FusedNorms.swift` (`takesFewerLaunches`; read once per process by the SDK) | The fewest requests in a step that takes the three switches above. `2` leaves a request that writes alone on the launches it had without them, in plain steps and draft rounds: how often it drafts follows their measured times, and near ties can fall the other way there. Requests that write together, and the exact rounds of a lone JSON answer, take them all the same. Outputs of a step keep their bits. The engine's `[cbv2-ways]` line counts the layers that kept their launches (`kept-launches`). Forwarded to the launchd job. |
| `DARKBLOOM_CBV2_TOPP_DRAW` | exact `1` enables; any other set value is off | off | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2TopPDraw.swift` (read once per process by the SDK) | Draws under top-p without sorting the vocabulary, for the 262,144-token vocabulary of Gemma 4 and only in steps without drafts; the same tokens. Forwarded to the launchd job. |
| `DARKBLOOM_CBV2_TOPP_VERIFY` | exact `1` enables; any other set value is off | off | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2TopPDraw.swift` (read once per process by the SDK) | The same draw for the steps that check Gemma 4's drafts, which `DARKBLOOM_CBV2_TOPP_DRAW` leaves to the sort; the same tokens. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE` | On only for `1`/`true`/`yes`/`on`; unset or any other value keeps the parent path | off | linked `mlx-swift-lm` SDK (`Gemma4BatchDecodeFrame.swift`), `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/SteppableAdapterV2.swift` | T3-CB opt-in: ordinary CBv2 decode forwards (`tokens [B,1]`, `B` 2–8) run inside `Gemma4BatchDecodeScope`, keeping each row's singleton projection arithmetic while rows share each dispatch. Unset creates no scope. Forwarded to the LaunchAgent at the operator's value. |
| `DARKBLOOM_GEMMA4_MTP_WIDE_WINDOWS` | `1` | off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CBv2MTPDrafter.swift` (`wideWindowsKey`) | Exactly `1`: a Gemma 4 verify window of 8 to 11 rows (requests times positions) stays with the programs of smaller steps. Otherwise MLX multiplies the large dense banks with another kernel there, which rounds differently from the plain steps of the same requests, and the experts are sorted first, which only costs time. Only seen to hold on an M5 Ultra; on other chips it may not. Only four requests with group drafts reach 8 rows. `[cbv2-ways]` counts `wide-windows`. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA4_MTP_EXACT_JSON` | `1` | off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CBv2MTPDrafter.swift` (`exactJSONKey`, `Gemma4PlainStepProjection.swift`) | Exactly `1`: the drafts of a Gemma 4 JSON answer that writes alone (`DARKBLOOM_GEMMA_MTP_JSON_DRAFTS=2`) are verified with the bits of plain steps, so the answer is the one without drafts. MLX multiplies the large dense banks of one position with another kernel than those of two or more. A kernel for all positions of the round is checked against the plain step on the model's own weights when the drafter is bound (`[gemma-exact-json]`); a shape that differs runs MLX's kernel for one row once per position. The drafted positions of such a round attend in one launch and the next drafts run behind it, which `DARKBLOOM_GEMMA4_MTP_COLUMNS_AS_ROWS` and `DARKBLOOM_GEMMA4_MTP_DRAFTS_AHEAD` leave off elsewhere; its measured times are kept apart from those of other rounds. Other rounds are untouched. `[cbv2-ways]` counts `exact-rounds`. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA4_MTP_ROUND_COSTS` | One to seven numbers from 1 to 10, separated by commas (`1.60,1.83`); anything else is off | off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CBv2MTPDrafter.swift` (`roundCostsKey`), `CBv2MTPDepthController.swift` (`loneRoundCosts`) | What a Gemma 4 round with one draft, two drafts and so on costs in plain steps, for a request that decodes alone, instead of the times this Mac measures. The places where she drafts then depend on the request only, so the same request gets the same text whatever ran before it. Requests that decode together keep today's rule. |
| `DARKBLOOM_GEMMA4_MTP_ROUND_COST_FACTORS` | One to seven entries separated by commas, each a number from 0.5 to 2 or two of them as `temperature 0/drawn` (`1.05,1.04`, `1.05/1.06,1.04`); anything else is off | off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CBv2MTPDrafter.swift` (`roundCostFactorsKey`), `CBv2MTPDepthController.swift` (`loneRoundCostFactors`) | What the measured cost of a Gemma 4 round with one draft, two drafts and so on is multiplied by, for a request that decodes alone. Kernels that make a round faster by more than a plain step move the places where she drafts, and there near ties fall the other way; the factors bring the measured costs back to the scale of the release they were taken from. The clock still decides, and the same costs are measured at the same moments. A factor holds for one chip and one state of the kernels. Without effect with `DARKBLOOM_GEMMA4_MTP_ROUND_COSTS`. Requests that decode together keep today's rule. |
| `DARKBLOOM_GEMMA4_MTP_DRAFTS_AHEAD` | `1` | off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CBv2MTPDrafter.swift` (`CBv2MTPDraftsAhead.swift`) | Exactly `1`: the drafts of Gemma 4's next round are built on the GPU from the running round's outcome and sent off behind it, instead of after the host has read the outcome. A round takes them only if every request went on as assumed, otherwise it drafts as before; answers are the same. Not while a prompt waits or is read. `[cbv2-ways]` counts `drafts-ahead` and `drafts-ahead-dropped`. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS` | On only for an on word; unset keeps the common width | off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CBv2MTPDrafter.swift` (`Gemma4MTPRowWidths.swift`) | T3-CB opt-in: a multi-row Gemma 4 MTP round commits each row's own accepted prefix instead of cutting every row to the shortest row's emitted count. Gemma 4 rectangular verify is not proven row-exact against plain decode: keep this off at B>1 until a row-exact verify projection scope is GPU-qualified; the token oracle is the common-width rectangular verify run. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA4_PARALLEL_ARGMAX` | On only for an on word; unset keeps MLX's reductions | off | linked `mlx-swift-lm` SDK (`Gemma4ParallelArgMax.swift`) | T3-CB opt-in: Gemma 4 argmaxes and decode/verify non-finite flags use `CBv2ParallelArgMax` (the same tokens and flags). Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA4_IDLE_WAKE`, `DARKBLOOM_GEMMA4_IDLE_WAKE_LONG_BACKOFF`, `DARKBLOOM_GEMMA4_IDLE_WAKE_COALESCE` | On only for an on word; unset keeps the 1 ms idle recheck | off | linked `mlx-swift-lm` SDK (`Gemma4IdleWake.swift`) | T3-CB opt-in: Gemma 4's CBv2 idle wake (enqueue kick and 25 ms recheck backoff; extensions add the 200 ms idle stage and the 0.4 ms / 1.5 ms burst coalescing window). Scheduling only; tokens identical. Forwarded to the LaunchAgent. |
| `DARKBLOOM_CBV2_STEP_HOTPATH` | On only for an on word; unset runs the parent per-step derivation | off | linked `mlx-swift-lm` SDK (`CBv2StepHotpath.swift`) | T3-CB opt-in for every CBv2 model: caches the paged pool's immutable ordered groups/quantized flag and the `CBv2ParallelArgMax` scalar dimension arrays instead of rebuilding them per step. No arithmetic or scheduling change. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA4_CERTIFIED_HEAD` | `1`, `true`, `yes`, `on` request the certified head; `0` restores full projection | off | SDK `Gemma4CertifiedHeadGate` | Requires a supporting SDK. The service omits test-only force-fallback controls. |
| `DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW`, `DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE` | Same on words under the parent gate; `0` disables each independently | off | SDK `Gemma4CertifiedHeadGate` | Extend eligible rows to multi-row or temperature-only sampling. Mixed sampled batches require both. A declined offer uses full projection. |
| `DARKBLOOM_CERTIFIED_TOKENS` | `0`/`false`/`off`/`no` disables the certified-token seam for every model; unset or any other value leaves it on | on | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2CertifiedTokens.swift` | Seam-wide rollback for certified tokens on Inkling 2 and Qwen4. Forwarded to the LaunchAgent; an off word drops reviewed serving profiles because it changes the decode path. |
| `DARKBLOOM_GEMMA4_NAX_GROUP32` | exact `1` enables; any other set value is off | **on on M5 Ultra** (`SDKFeatureDefaults.chipScopedOnByDefault`, process-wide); off on other chips; `0` keeps the parent kernel | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Gemma4RowMappedNAX.swift` (read once per process by the SDK) | Gemma 4's row-mapped NAX prompt kernel also takes experts stored in groups of 32, the layout of the 26B QAT build. Outputs keep their bits. Forwarded to the LaunchAgent at the operator's value. |
| `DARKBLOOM_GEMMA4_FUSED_EXPERT_REDUCTION` | exact `0` disables; `1`, `true`, `yes`, `on` enable | **on on M5 Ultra**, off on other chips; no effect on GPUs without accelerators (before the M5 family) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4Text.swift` (read once per process by the SDK) | Gemma 4's prompts put their expert rows back in order, weight and sum them in one GPU launch instead of three. Outputs keep their bits. Forwarded to the LaunchAgent at the operator's value. |
| `DARKBLOOM_GEMMA4_PREFILL_BLOCK_GROUP` | whole number up to `16`; `0` or `1` sends every block on its own | **`4` on M5 Ultra**, `1` on other chips; no effect on GPUs without accelerators (before the M5 family) | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/AttentionV1.swift` (read once per process by the SDK) | How many equal blocks of a prompt's sliding-window attention go to the GPU in one launch, for layers with head width 256: Gemma 4 and DiffusionGemma. Outputs keep their bits. Forwarded to the LaunchAgent at the operator's value. |

The LaunchAgent forwards each value it is given (`LaunchAgent.inferencePassthroughEnvKeys`),
so a rollback reaches a background provider after a stop and start. See the
[mechanism](../architecture/inference.md#gemma-4-compiled-feed-forward-dispatch).

### Qwen 3.5 family decode command buffers

One SDK setting, on by default, changes how the Qwen 3.5 family's plain decode steps
are submitted to the GPU without changing outputs. It is read once per process; no
`provider.toml` key is added.

| Variable | Values / default | Consumer and effect |
|---|---|---|
| `DARKBLOOM_QWEN35_DECODE_COMMAND_BUFFERS` | On when unset or any other value; `0`, `off`, `false` or `no` (trimmed, case-insensitive) restores MLX's default command buffers | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35DecodeCommandBuffers.swift` (`Qwen35DecodeCommandBuffers`); plain (non-speculative) decode steps of Qwen 3.5 9B and 35B-A3B, Qwen 3.6 35B-A3B and Qwen 3.8 27B on the single-Mac engine commit a Metal command buffer about every 100 kernel dispatches; MTP rounds, prefill, the Prism Hadamard pack and cluster sessions are unaffected |

The LaunchAgent forwards the value it is given (`LaunchAgent.inferencePassthroughEnvKeys`),
so a rollback reaches a background provider after a stop and start. See the
[mechanism](../architecture/inference.md#qwen-35-family-decode-command-buffers).

### Scheduler-prefill benchmark prompts

| CLI setting | Default / behavior | Consumer |
|---|---|---|
| `benchmark --scheduler-prefill --prefill-fixed-prompt` | Off by default: measured prompts rotate by `iteration * 17`. Enabled: warmup and measured prompts start at seed offset `0`, with identical inputs per length. CLI-only; no environment or `provider.toml` key. Other benchmark modes reject the flag before runtime loading. | `provider-swift/Sources/darkbloom/BenchmarkCommand.swift` (`prefillFixedPrompt`); `provider-swift/Sources/darkbloom/BenchmarkCommand+Sweep.swift` (`schedulerPrefillOptionError`, `runSchedulerPrefillBenchmark`); `provider-swift/Sources/ProviderBenchmark/SchedulerPrefillBenchmark.swift` (`run`, `makePrompt`) |

The [benchmark report metadata](../provider/cli-reference.md#darkbloom-benchmark) distinguishes
fixed repeated-input runs from rotating-fixture runs. This option does not
change the prefill stripe or enable prefix caching.

Scheduler prefill applies the existing `MLXMemoryGuard` memory/cache settings
before direct model loading, as serving and the throughput sweep do. It logs
the applied limits without changing their defaults, reserves or override rules.

### App Attest worker qualification

These are internal qualification opt-ins, **not production-ready configuration**.
They use exact `1`, not the general boolean parsing convention above. Only the
worker opt-in is forwarded by `darkbloom start` into the installed LaunchAgent;
native diagnostic and fault-injection flags are not. No `provider.toml` setting enables them.

| Variable | Values / default | Read in | Effect |
|---|---|---|---|
| `DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION` | Exact `1` enables; unset or anything else is `false` | `provider-swift/Sources/ProviderAppAttest/Worker/WorkerProtocol.swift` (`AppAttestWorkerSelection`); `provider-swift/Sources/ProviderCore/ProviderLoop.swift` (`usesAppAttestWorker`); `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift` (`passthroughEnvironment`) | Select the supervised worker candidate in foreground or background serving. Exact `1` is persisted in the provider plist; stop/start without it restores the default in-process path. Candidate failures do not fall back to in-process Apple calls or restart inference for a worker stall |
| `DARKBLOOM_NATIVE_APP_ATTEST_QUALIFICATION` | Exact `1` enables; unset or anything else is `false` | `provider-swift/Sources/darkbloom/AppAttestQualificationCommand.swift` (`runIfRequested`); `scripts/nativequalification/stage-signed-app.sh` | Opt in to local signed-app staging/the private diagnostic entry; the diagnostic also requires the worker flag, signed resources and isolated loopback inputs. Does not enable serving or approve a build |

The [worker security boundary](../architecture/security/identity-binding.md#supervised-app-attest-worker-candidate)
and [native qualification status](../../scripts/nativequalification/README.md#qualification-status)
remain separate from configuration selection. Endpoint-resumption capability is
[advertised independently](protocol-messages.md#app-attest-endpoint-resumption-candidate);
setting either flag creates no local trust and changes no proof lifetime.

### Startup model preload

Serving concurrency is resolved after the model's KV backend and verified
artifact are known. `BackendSettings.engineV2MaxConcurrentIsExplicit`
distinguishes an absent `engine_v2_max_concurrent` key (automatic, legacy
default `4` until an exact reviewed profile applies) from any existing literal
operator cap. Without a profile, models on the native `auto` paged allowlist
(`EngineV2KVBackendPolicy.preferredBackend`) start at the legacy ceiling `8` on
M5 Pro, Max and Ultra and return to `4` under Low Power Mode or a serious or
critical thermal state; fair keeps `8`
(`ServingPerformanceProfiles.automaticConcurrency`,
`EngineV2Bridge.widthPostureAllowsExpansion`); a model paged only by an
explicit backend or live packed quantization keeps `4`. Serialization
preserves that distinction; historical literal values, including a stamped `4`,
are not silently raised. Per-model overrides remain explicit limits.
Daemon and Only me (`StandaloneServer`) engines use the same profile resolver and preserve
narrower architecture and physical memory constraints. `darkbloom status` and
`doctor` explain the selection. See [qualification](../developer/serving-performance-qualification.md).

Startup loading is independent of the idle-unload policy. The default
preloads selected models on coordinator-connected and Only me (`--local`)
starts and at each scheduled window opening, never before that opening; an
explicit list takes precedence within the selected serving set. All loads retain
the normal memory and slot admission checks, and a failed preload remains
request-loadable. The [availability wizard](../provider/cli-reference.md#darkbloom-schedule)
sets the existing `startup_preload` key, not a separate scheduling preload key.

| `provider.toml` key | Default | Effect and reader |
|---|---|---|
| `[backend] startup_preload` | `true` | Enable startup/window-opening loading in `ProviderLoop.runStartupPreloadGate` and `Start.runLocalStandalone`; wizard on-demand mode sets `false`, skipping preload but not coordinator load commands or request-triggered loads (`provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift`, `BackendSettings`). |
| `[backend] preload_models` | `[]` | Explicit startup order when nonempty; otherwise selected models, with the previously loaded set first on coordinator starts (`ProviderLoop.startupPreloadPlan`, `StandaloneServer.startupPreloadPlan`). |
| `[backend] startup_preload_timeout_secs` | `120` | Maximum delay before coordinator registration; remaining loads continue in the background. Only me (`--local`) finishes its preload before opening the listener (`ProviderLoop.runStartupPreloadGate`, `Start.runLocalStandalone`). |
| `[backend] startup_selftest` | `true` | Coordinator-connected startup runs a one-token serving-path decode after each load; Only me (`--local`) loads weights and the engine but does not run this decode (`ProviderLoop.runStartupPreloadGate`, `StandaloneServer.preloadSelectedModels`). |
| `[backend] startup_selftest_fail_closed` | `false` | Coordinator-connected self-test failures can retire the model when enabled; there is no synthetic self-test or fail-closed retirement in Only me (`--local`) (`ProviderLoop.runStartupPreloadGate`, `StandaloneServer.preloadSelectedModels`). |
| `[backend] idle_timeout_mins` | `60` | Controls later idle unloading for coordinator serving and for Only me, not whether models load at startup (`provider-swift/Sources/ProviderCore/ProviderLoop+IdleTimeout.swift`, `StandaloneServer+IdleUnload.swift`, `ProviderLoop.startupPreloadPlan`). |

A coordinator `load_model` preload cancelled without shutdown (an add-on hold, an
operator switch or a superseded request) now answers its terminal
`load_model_status` as `failed` with error `preload_cancelled` and untracks
itself before the task ends, so a duplicate request starts a fresh preload
instead of coalescing onto a finished task; shutdown keeps dropping the status
with the connection (`ProviderLoop+Preload.swift`, `preloadCancelledError`).
No setting is added: the previous behavior returns by reverting the change.

### Memory-pressure state and launch OOM attribution

The provider probes `kern.memorystatus_vm_pressure_level` on every capacity
refresh before publishing heartbeat telemetry, even with
`pressure_signals` off. A recovered warning or critical memory-pressure level
therefore returns to `normal` instead of staying latched after the dispatch
source's last event (`ProviderLoop+PressureSignals.swift`,
`refreshMemoryPressureLevel`; `ProviderLoop+Capacity.swift`).

On launch, a pre-death memory-pressure marker is consumed once. It is reported
as an OOM only when no memory-kill crash report already attributes the death and
no non-memory fatal crash report for this process was written at or after the
marker; a fatalError/SIGTRAP or bad-access crash is reported as that crash
instead (`OOMDetector.detectOnLaunch`, `hasNonMemoryCrashReport`). A controlled
exit still clears the marker. No setting is added; reverting the change restores
the previous attribution.

### Regrow after an unload

When a model unloads, the models that stay regrow into the freed KV budget as
[KV slot grants](../architecture/hardware-support.md#kv-slot-grants) describes.

| `provider.toml` key | Default | Effect and reader |
|---|---|---|
| `[backend] regrow_idle_unload` | `false` (an absent key reads as `false`; written only when `true`) | On: when the re-slice's split would leave a survivor below min(floor, previous grant) and the survivors' minimum grants exceed the durable fleet KV budget (the budget without MTP staging or a native MiMo retirement), a regrow unloads the least recently used idle survivor, never a busy one or the last one. Off: no model is unloaded; the survivors keep at least min(floor, previous grant) where those minimums fit the budget, and otherwise the re-slice's split stands and the shortfall is logged. Coordinator serving and Only me read it at start, and each regrow reads it once (`provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift`, `BackendSettings`; `ProviderLoop.resliceGrowSurvivorsLocked`, `StandaloneServer.resliceGrowSurvivors`). |

### Model load/unload/hot-swap planner

| Variable | Values / default | Consumer and effect |
|---|---|---|
| `DARKBLOOM_MODEL_HOTSWAP_ARCH` | `0`, `false`, `no`, `off` (trimmed, case-insensitive) disable; unset or any other value keeps enabled - default on | `provider-swift/Sources/ProviderCore/Inference/Memory/ModelHotSwapPlanner.swift` (`ModelHotSwapSwitch`), `ProviderLoop+ModelHotSwap.swift` (`applyModelSelectionHotSwap`), gate at the top of `ProviderLoop+ModelSelection.swift` (`applyModelSelection`). On by default: a selection change is planned before the first unload: target cap is checked before any retirement, survivors require a matching non-empty weight hash, retiring slots unload largest-footprint first, and a retirement failure before publication schedules restoration of previously resident models. The same Foundation-only planner also defines LRU load-admission eviction with feasibility-before-eviction and zero-gap or retire-first single-model swap plans, exercised by `ModelHotSwapSimulator` and tests; `evictUntilAvailable` and same-ID revision loading stay on their parent paths. `0` restores the parent selection path byte for byte. Non-empty values are forwarded verbatim to the launchd provider job. See [the architecture](../architecture/model-hot-swap.md). |

### Provider availability

Weekly availability lives in `provider.toml`; command behavior and presets are
in the [schedule CLI reference](../provider/cli-reference.md#darkbloom-schedule).

| `provider.toml` key | Default / accepted values | Effect and reader |
|---|---|---|
| `[schedule] enabled` | Schedule absent by default; `ScheduleConfig.enabled = false` | Disabled/absent means available while running. Enabled requires valid windows; disabled schedules retain windows without validating them (`provider-swift/Sources/ProviderCore/Scheduling/ScheduleConfig.swift`, `ScheduleConfig.validate`; `provider-swift/Sources/ProviderCore/Scheduling/Schedule.swift`, `Schedule.from`) |
| `[[schedule.windows]] days` | Nonempty array of case-insensitive short/full day names, `mon`/`monday` through `sun`/`sunday` | Days when the window starts; wizard shorthands/ranges are expanded before saving (`provider-swift/Sources/ProviderCore/Scheduling/Schedule.swift`, `DayOfWeek.parse`; `provider-swift/Sources/darkbloom/Scheduling/ScheduleWizard.swift`, `ScheduleWizard.parseDays`) |
| `[[schedule.windows]] start` | Required `HH:MM`, `00:00`-`23:59` | Inclusive opening in this Mac's local time (`provider-swift/Sources/ProviderCore/Scheduling/ScheduleConfig.swift`, `ScheduleWindow`; `provider-swift/Sources/ProviderCore/Scheduling/Schedule.swift`, `TimeOfDay.parse`, `Schedule.isActive`) |
| `[[schedule.windows]] end` | Required `HH:MM`, `00:00`-`23:59` | Exclusive close; earlier end crosses midnight, equal start/end spans a local-calendar day (`provider-swift/Sources/ProviderCore/Scheduling/Schedule.swift`, `Schedule.from`; `provider-swift/Sources/ProviderCore/Scheduling/ScheduleIntervals.swift`, `Schedule.intervals`) |

```toml
[schedule]
enabled = true

[[schedule.windows]]
days = ["mon", "tue", "wed", "thu", "fri"]
start = "22:00"
end = "08:00"
```

`darkbloom schedule --disable` preserves windows and `startup_preload`.
The editor changes only availability and `startup_preload`, retaining
`preload_models`, selected models and idle timeout (`ScheduleSettings.apply`
in `provider-swift/Sources/darkbloom/Scheduling/ScheduleSettings.swift`).
Both `schedule` and `start --schedule` support `--config`. Edits require the
next start/restart; they are not a live daemon update. Availability applies to
Darkbloom network and Both, me first (`--me-first`, `--local-endpoint`), not
Only me (`--local`)
(`Start.run` in `provider-swift/Sources/darkbloom/Start/StartCommand.swift`).
There is no saved timezone or wake-up setting: keep the Mac awake and use its
local timezone. [Scheduling architecture](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/scheduling.md#provider-availability-windows)
defines DST adjustment, merged windows, full-week coverage and fail-closed parsing.

### Local-first use (`[local]`)

`[local]` in `provider.toml` holds how this Mac serves its owner beside, or
instead of, Darkbloom ([Use your Mac yourself, first](../provider/local-first.md)).
`darkbloom start` reads `mode`, `port` and `bind`. A provider serving Darkbloom
with the local API beside it reads `me_first` and `me_first_idle_minutes`: they
decide the [owner pause](../architecture/owner-pause.md), which stops Darkbloom
requests while the owner's local requests run (`LocalSettings.meFirstIdle`), for
the mode that process serves. The local API's router reads `route` (see
[the local router](../provider/direct-mode.md#when-this-mac-cant-take-a-request-the-local-router)).
Every key is optional, and an absent key keeps the built-in behaviour
(`LocalSettings` in `provider-swift/Sources/ProviderCore/Config/LocalSettings.swift`;
`StartServingResolver` in `provider-swift/Sources/darkbloom/Start/StartLocalFirst.swift`).

| `provider.toml` key | Accepted values | When absent (`LocalSettings` resolver) |
|---|---|---|
| `[local] mode` | `"local"` (**Only me**), `"network"` (**Darkbloom network**), `"both"` (**Both**: the local API beside Darkbloom, paused for the owner unless `me_first = false`) | The launch flags decide for launchd's child, as before: no mode flag = `network`, `--local` = `local`, `--local-endpoint` = `both` (`launchMode`, `resolvedMode`). `darkbloom start` without a mode flag serves `both` and saves it with `me_first = false`, in a terminal or not (`ServingModeSource.default`); a mode flag saves its mode, and so do `darkbloom local` and the desktop app's "Local only" (`local`). The background service always serves it: `restart` and `update` rewrite a job serving another way to it first (`SavedChoiceService.align`) |
| `[local] me_first` | `true` or `false` | On with `mode = "both"`, off otherwise; `false` keeps Darkbloom serving while the owner uses the Mac (`meFirstEnabled`). A start that takes the default writes `false` unless a `me_first` is saved or `--me-first-idle` is given, so an absent key on a Mac saved `both` earlier (by the start question of 0.10.11 or `--me-first`) stays on. It applies only to Both, never to Only me (`--local`, `meFirstIdle`) |
| `[local] me_first_idle_minutes` | Whole minutes, `1`–`120` | `2` (`defaultMeFirstIdleMinutes`, `resolvedMeFirstIdleMinutes`): Darkbloom requests return this long after the owner's last local request ends |
| `[local] route` | `"this-mac"` (only this Mac), `"my-macs"` (only your Macs), `"my-macs-first"` (your Macs first, then the Darkbloom network) | `this-mac`; `my-macs` once an account key is saved with `darkbloom route key` (`resolvedRoute`). Without a saved key, or without a local key (`--no-auth`), nothing leaves this Mac, whatever the route (`LocalRouterConfig.effectiveRoute`); a saved `my-macs` or `my-macs-first` with no key then answers why, with code `account_key_needed` ([the local router](../provider/direct-mode.md#when-this-mac-cant-take-a-request-the-local-router)). `my-macs` sends `X-Darkbloom-Route: self`; `my-macs-first` sends `prefer`, then `self` once on a `402`, and only `self` for a client on another machine (a TCP peer that isn't loopback, `LocalRouterPolicy.route`). A running local API reads it again when the file changes, from its next request that needs it (`LocalRouterRouteFile`) |
| `[local] port` | Whole number, `1`–`65535` | This Mac's one local API port, for every local API it serves, a pair's API, this Mac's port for it and the solo server a pair falls back to included (`LocalAPIPort`, `provider-swift/Sources/ProviderCore/Config/LocalAPIPort.swift`; the cluster service reads it through `ClusterService.ownAPIPort` when a relay, rank 0's part or the solo server starts). When absent, the first start that serves a local API keeps the port this Mac's local API already uses: its running API's, else its installed LaunchAgent job's (`LaunchAgent.installedLocalAPIPort`), even `8000`, so a Mac updated from 0.10.10 keeps `8000`. Only a Mac with no local API at all chooses the first free port from the build's `defaultLocalPort` (production's `8000`, so `8001`), never `8000` or `47420`–`47423`. Either is saved (`LocalAPIPort.choose`); the desktop app's local mode saves it, with `mode = "local"`, once its service started (`Desktop.StartLocal.serve`). Once saved it is used as it is, never moved; only `--port <n>` replaces it (on a paired Mac, edit this key, then run `darkbloom restart`) |
| `[local] bind` | `localhost` or a numeric IPv4 or IPv6 address (`ClusterServingScope.isValidBind`); `--no-auth` requires a loopback address (`127.0.0.1`, `::1`, or `localhost`), refusing standalone starts and new service installs (`LocalBindPolicy.validateBind`) while an already-installed `--local-endpoint` service keeps coordinator serving online and refuses only its local HTTP API | `127.0.0.1` (`defaultBind`, `resolvedBind`) |

Who writes which key (`Start.saveServingChoice`, once the start goes ahead; a
cancelled picker or a refused start writes nothing):

| Writer | Keys |
|---|---|
| A start with no mode flag and no saved `mode`, in a terminal or not (`ServingModeSource.default`; not launchd's `--foreground` child) | `mode = "both"`, and `me_first = false` unless one is saved or `--me-first-idle` is given; no `route`; nothing beside `--solo` |
| A mode flag: `--local`, `--network`, `--me-first`, `--local-endpoint` (`LocalFirstOptions.savesModeFlag`) | `mode`, so the background service, `restart` and `update` serve it from now on (a plain `start --local` on one Mac included); never with `--local --here` (one terminal session), for a service's child, or beside `--solo` |
| The desktop app's "Local only" (`desktop start-local`), once its service started (`Desktop.StartLocal.serve`) | `mode = "local"`, as `--local` writes it; the app's other choices pass `--local-endpoint`, a mode flag |
| `--no-me-first`, `--me-first` (only to undo a saved `me_first = false`), `--me-first-idle <min>`, `--route <route>` | `me_first`, `me_first_idle_minutes`, `route`, as `--idle-timeout` writes `idle_timeout_mins`. Never beside `--solo`: on a Mac in a pair these are the pair's settings, so a solo start that would change one is refused, naming it (`StartServingResolver.soloSettingsRefusal`); beside `--solo` no `[local]` key changes but a new or named `port`, while the start's model choice (`[backend] enabled_models`) and `--idle-timeout` are saved as on any background start |
| `darkbloom route this-mac`, `my-macs`, `my-macs-first` (`RouteChoiceFlow`) | `route` only, at once and without a start, and a running local API uses it from its next request; `my-macs` and `my-macs-first` write nothing while no account key is saved |
| Any start that serves a local API (the default's Both, a saved `mode`, `--me-first`, `--local`, `--local-endpoint`, `darkbloom local`, the desktop app's starts), except a service's child (`--foreground`, or `start --local` a service runs) | `port`, when none is saved (the one this Mac's local API already uses, else the first free one, as above) or `--port <n>` names another |
| The cluster service of a paired Mac, when its port for the pair's API (its relay), rank 0's part or the solo server starts with no `port` saved (`ClusterService.ownAPIPort`) | `port`, the same way; never a new `provider.toml` |
| `--bind`, `--no-auth`, `--choose`, and every other start; the mode of `--local --here` | Nothing: launchd's `--foreground` child with no mode flag keeps the behaviour it always had (no local API, so no port) |

The LaunchAgent keeps the arguments `--local-endpoint` has always baked
(`--local-endpoint --port <n> --bind <address>`, plus `--no-auth`), built from
the resolved mode, port and address (`StartServing.launchAgentEndpoint`), so a
rolled-back older provider reads the same plist. **Only me** and the desktop
app's local mode bake `--foreground --local --port <n> --bind <address>` the
same way (`LaunchAgent.localProgramArguments`). The `--foreground` child serves as those
arguments say, reads `me_first`, `me_first_idle_minutes` and `route`, and never
asks or writes.

```toml
[local]
mode = "both"
me_first = true
me_first_idle_minutes = 2
route = "my-macs"
port = 8001
bind = "127.0.0.1"
```

- **Refusals:** a value outside these is refused when the file loads, with one
  plain line that names the key, what it takes and what the file has, for
  example `[local] me_first_idle_minutes must be a whole number of minutes from
  1 to 120, not 0.` (`LocalSettingsError`). Unknown keys in `[local]` are
  accepted when the file loads.
- **Writing:** `ConfigManager.updateLocal` (CLI: `setLocalSettings` in
  `provider-swift/Sources/darkbloom/ConfigMutation.swift`) changes only the
  `[local]` keys it is given, under the config lock. It edits the raw TOML table,
  so every other value keeps its value, unknown keys included. Like every
  config writer, it rewrites the whole file: comments are dropped and sections
  and keys are re-sorted. It refuses a bad value before writing, writes nothing
  when the file already holds the change, and writes an explicit value even
  when it equals the default. Other config writers (`ConfigManager.save`, used
  by `idle`, `beta` and `start`) re-encode only the keys this build knows, so
  they drop unknown keys, in `[local]` as in every section.

### Model cache location

Model-cache changes require explicit operator selection, not a beta flag.
Discovery, downloads, hashing and removal share `ModelScanner.resolveCache`
(`provider-swift/Sources/ProviderCoreFoundation/ModelScanner+CacheDirectory.swift`).
The selected directory is a hub root containing
`models--<org>--<name>/snapshots/<revision>`, not a single model snapshot.

Snapshot discovery accepts a directory symlink only when its canonical target
is a directory. It retains the original snapshot entry's modification-date
ordering and returns the canonical target. Broken, file, FIFO, hidden and cyclic
snapshot entries do not become model directories
(`provider-swift/Sources/ProviderCoreFoundation/ModelScanner.swift`, `findLatestSnapshot`).

| Runtime setting | Cache directory | Reader |
|---|---|---|
| `[backend] model_cache_directory` in `provider.toml` | Explicit saved path; unset by default | `ConfigManager.modelCacheDirectory`, `provider-swift/Sources/ProviderCore/Config/ModelCacheConfiguration.swift` |
| No saved location | Unchanged `~/.cache/huggingface/hub` | `ModelScanner.homeCacheDirectory` |

**Existing providers keep the legacy cache until a location is explicitly saved,**
even when Hugging Face/XDG variables are already exported. Those variables are
not runtime cache overrides and are not forwarded into the provider LaunchAgent.
Status, inspection, menu cancellation, and upgrading do not save a location.

[`darkbloom models location`](../provider/cli-reference.md#darkbloom-models-location)
saves an absolute path from a direct argument or confirmed menu selection.
`--from-env` explicitly imports the current environment-selected directory once
and saves its concrete path. Only that import uses `ModelScanner.resolveEnvironmentCache`
with the following first-valid-value precedence:

| Import priority | Variable | Candidate directory | Reader |
|---|---|---|---|
| 1 | `HF_HUB_CACHE` | The value itself | `ModelScanner.resolveEnvironmentCache` |
| 2 | `HUGGINGFACE_HUB_CACHE` | The value itself (legacy alias) | `ModelScanner.resolveEnvironmentCache` |
| 3 | `HF_HOME` | `<value>/hub` | `ModelScanner.resolveEnvironmentCache` |
| 4 | `XDG_CACHE_HOME` | `<value>/huggingface/hub` | `ModelScanner.resolveEnvironmentCache` |

No valid variable means the import fails without saving. Blank, NUL-containing
or unexpandable `~user` values are ignored; other paths retain significant
whitespace. An explicit `~user` requires an existing system account, including
when a process uses a fixed home directory (`ModelScanner.expandingTilde`). The selected candidate must be an existing readable, searchable,
writable directory. A missing/unusable higher-priority path does not silently
fall through to another directory. Later environment changes never redirect a
saved path; import again explicitly if that is intended. Hugging Face tools do
not read Darkbloom's TOML key.

`--reset` removes the saved setting and restores the legacy default, regardless
of ambient variables. Hand-written relative config paths are relative to the
TOML file. Invalid saved paths fail loading; reset or an explicit valid selection
can repair them. Inspection with `--check PATH` is independent of saved config.
Missing or empty selected caches never cause fallback to another cache. Symlink
resolution preserves filesystem traversal failures rather than erasing a missing
or non-directory component before `..`.

The command never moves weights or restarts a provider. Apply a saved change with
`darkbloom restart` (or `darkbloom start` if stopped). The CLI reports its selected
config, not proof that an already-running daemon has adopted a new setting.

The selected cache root also holds `.artifact-writer-locks`, whose persistent
per-model lock files coordinate downloads, revision activation and
[`models remove`](../provider/cli-reference.md#darkbloom-models-remove-id).
They remain outside removed model directories; do not delete them while a
provider or model command is running. Code:
`provider-swift/Sources/ProviderCore/Models/ModelArtifactWriteLease.swift`
(`openDescriptor`).

### Operator-facing: daemon, paths, updates

The path variables below (`DARKBLOOM_AUTH_TOKEN_PATH` to `DARKBLOOM_KV_BACKEND_GUARD`)
and `DARKBLOOM_R2_CDN_URL` are read by debug builds only (tests, development, the
SDK qualification's debug test build). A release build keeps every file at its
default in its install directory and downloads from its build's model CDN,
whatever the environment says. Code in the binary sets its own locations where it
needs them: the native serve qualification (`--native-serve-qualification-v1`)
keeps its state in its run directory, and `sudo darkbloom report` reads the invoking user's state file
(`LocationOverride`, `provider-swift/Sources/ProviderBuildEnvironment/LocationOverride.swift`).

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_SERVING_VOLUME_CHECK` | `refuse` (or `1`, `on`, `true`, any case) | release: enforced; debug policy: opt-in | `provider-swift/Sources/ProviderCore/Service/ServingVolumeCheck.swift` (`refuses`); `provider-swift/Sources/darkbloom/Start/StartCommand+ServiceLaunch.swift` | Release network serving requires all loaded images outside the system shared cache and the executable to be on the internal disk. The environment cannot disable it. The registration reports `privacy_capabilities.serving_volume`. |
| `DARKBLOOM_NO_UPDATE_CHECK` | any value | unset | `provider-swift/Sources/darkbloom/Darkbloom.swift`; `provider-swift/Sources/darkbloom/Start/StartCommand+Modes.swift`; `provider-swift/Sources/darkbloom/WatchdogCommand.swift`; `provider-swift/Sources/ProviderCore/ProviderLoop+AutoUpdate.swift`; `provider-swift/Sources/darkbloom/ClusterServiceCommand.swift` (`supervisorConfiguration`); forwarded by `provider-swift/Sources/ProviderCore/Service/WatchdogAgent.swift` | Skips the startup version banner, the in-daemon auto-update loop, the start-mode check, the watchdog's update check and the `darkbloom cluster` pair's update at its slot; `scripts/install.sh` sets it for the runtime smoke test. It does not stop a pair Mac from following the other Mac's rollback to the release it ran before ([a rollback on one Mac](../provider/cluster-always-on.md#a-rollback-on-one-mac)). |
| `DARKBLOOM_CLUSTER_LOCAL_UPDATE_RESTART` | on, or an off word (`0`, `off`, `false`, `no`, `none`, `disabled`) | on | `provider-swift/Sources/ProviderCore/Service/ClusterSupervision/ClusterLocalPairUpdate.swift`; read by the cluster service supervisor (`ClusterPairUpdateCycle`) and the cluster service (`ClusterService.checkForUpdate`, `resumesInterruptedUpdateReplan`, `ClusterRestartingStop.localUpdateRestart`); on the LaunchAgent allow-list, so `darkbloom start` and `darkbloom cluster` pass it to the cluster service | A pair that serves only on its local API (`darkbloom cluster local`): `darkbloom update` on a Mac restarts its cluster service into the installed release at once, and the leader's service puts the pair's start back when the update's restart ended it in the middle of setting the pair up again. Off restores 0.10.13: the update defers, and the pair comes back when the leader sets it up again on the new release, else after `darkbloom cluster stop --local-only --service` and `darkbloom start` on each Mac ([updating the pair](../provider/two-mac-cluster.md#updating-darkbloom-on-the-pair)). |
| `DARKBLOOM_CLUSTER_UPDATE_REPLAN_GUARD` | on, or an off word (`0`, `off`, `false`, `no`, `none`, `disabled`) | on | `provider-swift/Sources/ProviderCore/Service/ClusterSupervision/ClusterUpdateReplanGuard.swift`; read by the cluster service at its start (`ClusterService.updateReplanGuard`, `checkForUpdate`, `ClusterRestartingStop.hold`, `updateReplanGuard`) and by a registration's command (`OnboardingLive.localRegister`); on the LaunchAgent allow-list, so `darkbloom start` and `darkbloom cluster` pass it to the cluster service | Any pair, local-only too: while this Mac's coordinated update has drained or is restarting into a release the service doesn't run yet (its progress rewritten within a minute), the leader's update check doesn't set the pair up again (the service after the restart does), and its log says so once per wait ("this Mac's update to … restarts the cluster service next …"). The other steps that stop the pair only to start it again wait the same way: the memory re-plan and a change of the cluster approval say so in the log, and a registration stops nothing. A pair that doesn't serve only on its local API: every re-plan after an update also marks the setup record, so a service ended halfway puts the pair's start back at its next run (a local-only pair's mark follows `DARKBLOOM_CLUSTER_LOCAL_UPDATE_RESTART`; the other steps' mark follows no switch). Off: as before for the re-plan after an update (no wait and no such line; only a local-only pair's re-plan is marked), and no step waits ([cluster always on](../provider/cluster-always-on.md#the-pairs-coordinated-update)). |
| `DARKBLOOM_CLUSTER_MEMORY_REFUSAL_REPLAN` | on, or an off word (`0`, `off`, `false`, `no`, `none`, `disabled`) | on | `provider-swift/Sources/ProviderCore/Service/ClusterSupervision/ClusterMemoryRefusalReplan.swift`; read by the cluster service at its start (`ClusterService.memoryRefusalReplan`: `replanForMemory`, the part's restart wait); on the LaunchAgent allow-list, so `darkbloom start` and `darkbloom cluster` pass it to the cluster service | A pair whose split one Mac's memory check refused twice: the leading Mac's re-plan puts first the splits each Mac's free pages hold (`ClusterPlacementPolicy.freePagesFirst`), and its part refused for memory waits twice as long after each such end, up to 5 minutes. Off restores 0.10.14: the re-plan counts the file cache as before and the part starts again every 30 s at most ([the memory check](../provider/two-mac-cluster.md)). |
| `DARKBLOOM_CLUSTER_LEADERSHIP_WINDOW_WAIT` | on, or an off word (`0`, `off`, `false`, `no`, `none`, `disabled`) | on | `provider-swift/Sources/ProviderCore/Service/ClusterSupervision/ClusterUnconfirmedLeadership.swift`; read by the `darkbloom` command (`OnboardingLive.awaitConfirmedLeadership`) | On a leading Mac whose cluster service hasn't confirmed its claim yet, a command that acts as the leader (reading both Macs, a start, a stop) waits 40 s, and longer when the service publishes a confirmation window that ends later (`confirmsInSeconds`), up to 80 s. Off: the fixed 40 s. |
| `DARKBLOOM_CLUSTER_STOP_ALONE_UNCONFIRMED` | on, or an off word (`0`, `off`, `false`, `no`, `none`, `disabled`) | on | `provider-swift/Sources/ProviderCore/Service/ClusterSupervision/ClusterUnconfirmedLeadership.swift`; read by `darkbloom cluster stop --service` (`Cluster.Stop.finishStop`) | When that wait ends unconfirmed and the cluster service says the other Mac doesn't answer, `cluster stop --service` stops this Mac's service alone, as `--local-only` does, and exits 0. Off: it refuses and keeps this Mac's service. |
| `DARKBLOOM_CLUSTER_JOURNAL_AUTO_RECOVER` | on, or an off word (`0`, `off`, `false`, `no`, `none`, `disabled`) | on | `provider-swift/Sources/ProviderCore/Service/ClusterSupervision/ClusterJournalAutoRecover.swift`; read by the cluster service at its start (`ClusterService.journalAutoRecover`, `recoverRefusedJournal`) and by each save of the setup (`ClusterApprovalJournalRecovery.live`); on the LaunchAgent allow-list, so `darkbloom start` and `darkbloom cluster` pass it to the cluster service | A part whose start this Mac's device journal refuses ("Unresolved native ownership journal"): the cluster service runs `darkbloom cluster recover`'s recovery once per run of refused starts (cleared only when no owner, worker or epoch of the recorded session is alive; nothing signalled), removes unbound bootstrap directories, and starts the part again. A save of the setup the journal refused (the cluster approval's, right after its stop) runs the same recovery once and saves again (`ClusterApprovalJournalRecovery`); a part recovery that clears the journal after such a refused save asks the approval check again at once and replaces the status's `cluster recover` advice (`ClusterJournalAutoRecover.clearedSaveNote`). Off: every later start ends the same way until `darkbloom cluster recover` ([cluster always on](../provider/cluster-always-on.md)). |
| `DARKBLOOM_AUTH_TOKEN_PATH` | file path | `~/.darkbloom/auth_token` | `provider-swift/Sources/ProviderCore/Auth/DeviceAuth.swift` | Debug builds only: a nonempty explicit path replaces the token path. Without it, the token is read only from `~/.darkbloom/auth_token` (for `sudo darkbloom report`, the invoking user's, read-only through `AuthTokenStore.loadReadOnly`); there is no legacy-path fallback. |
| `DARKBLOOM_LOCAL_DIR` | directory | `~/.darkbloom` | `provider-swift/Sources/ProviderCore/Server/LocalEndpoint.swift` | Debug builds only: directory for `local_token` and `local.json` (the local API). |
| `DARKBLOOM_DIAGNOSTIC_REPORTS_DIR` | directory | `~/Library/Logs/DiagnosticReports` and `/Library/Logs/DiagnosticReports` (and their `Retired` folders) | `provider-swift/Sources/ProviderCore/Diagnostics/GuardCrashReports.swift` | Debug builds only: the one folder the `doctor` and `status` Mach IPC guard-crash count scans instead, so tests don't count the Mac's own crash reports. |
| `DARKBLOOM_STATE_FILE` | file path | `~/.darkbloom/daemon-state.json` | `provider-swift/Sources/ProviderCore/Service/DaemonStateFile.swift` | Debug builds only: daemon state snapshot read by `status`, `doctor` and the watchdog. |
| `DARKBLOOM_LOADED_MODELS_FILE` | file path | `~/.darkbloom/loaded-models.json` | `provider-swift/Sources/ProviderCore/Service/LoadedModelsStore.swift` | Debug builds only: warm-model journal. |
| `DARKBLOOM_VERIFIED_WEIGHTS_FILE` | file path | `~/.darkbloom/verified-weights.json` | `provider-swift/Sources/ProviderCore/Service/VerifiedWeightHashStore.swift` | Debug builds only: owner-only records of fully verified managed-load weight hashes, each bound to every file's device, inode, size and modification and status-change times; startup registration reuses a matching record instead of re-hashing. |
| `DARKBLOOM_PID_FILE` | file path | `~/.darkbloom/provider.pid` | `provider-swift/Sources/ProviderCore/Service/ProcessLifecycle.swift` | Debug builds only: daemon PID file. |
| `DARKBLOOM_WATCHDOG_STATE` | file path | `~/.darkbloom/watchdog-state.json` | `provider-swift/Sources/ProviderCore/Service/WatchdogState.swift` | Debug builds only: watchdog arm/disarm state. |
| `DARKBLOOM_KV_BACKEND_GUARD` | absolute file path | `~/.darkbloom/kv-backend-guard.json` | `provider-swift/Sources/ProviderCore/Service/KVBackendGuard.swift` | Debug builds only: crash-loop guard record; on the LaunchAgent allow-list so the watchdog and daemon share one file. |
| `DARKBLOOM_R2_CDN_URL` | URL | build default `BuildEnvironment.current.modelCDNURL`: `https://models.darkbloom.ai` for prod and dev builds | `provider-swift/Sources/ProviderCore/Models/ModelDownloader.swift` (`resolveCDNURL`) | Debug builds only: mirror model weights are downloaded from. On the LaunchAgent allow-list, so a debug daemon downloads from the same mirror. A release build downloads from its build's CDN; `models download --r2-cdn` still picks a mirror explicitly, and every download is checked against the catalog's hashes. |
| `DARKBLOOM_R2_CHUNKS` | `0` disables (exact); any other value and unset enable | on | `provider-swift/Sources/ProviderCore/Models/ModelDownloader+Chunks.swift` (`chunkDownloadsEnabled`, `downloadR2Chunks`) | A manifest file with `r2_chunks` downloads from R2 as its verified chunks over HTTPS, keeping one chunk and the assembled prefix on disk; the assembled file must match the file digest before it is promoted ([chunked transport](model-registry-format.md#chunked-transport)). `0` keeps the whole-file transport. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_GITHUB_RELEASE_MIRROR` | `0` disables (exact); any other value and unset enable | on (production builds) | `provider-swift/Sources/ProviderCore/Update/SelfUpdater.swift` (`withReleaseMirror`) | A production self-update whose release is the immutable, hash-bound `macos-arm64` bundle tries its GitHub release asset first, then the release URL; both attempts go through the same size cap and bundle SHA-256 check. `0` downloads from the release URL only. Forwarded to the LaunchAgent. |
| `DARKBLOOM_KEYCHAIN_ACCESS_GROUP` | access group | the key epoch's group, `SLDQ2GJ6TL.io.darkbloom.provider.keys.e<epoch>` | `provider-swift/Sources/ProviderBuildEnvironment/KeychainAccessGroup.swift` | Debug builds only: keychain access group for the Secure Enclave key items, the SSD cache key, the pairing's link keys, the App Attest shadow record and local router account key. Release builds always use their key epoch's group and ignore it. |
| `DARKBLOOM_MLX_RESOURCE_DEBUG` | `0` quiets | unset (telemetry on) | forwarded only, `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift` | MLX resource telemetry switch consumed by `mlx-swift-lm`. |

### Engine and scheduler

`DARKBLOOM_GEMMA_TOOL_FAST_PATH` defaults to on. Gemma 4 prepares its verified
tool vocabulary at slot load and compiles full integer suffixes as fixed-width
digit sequences. Set the fast path to `0`, `false`, `no` or `off` and restart to restore the
previous implementation. The LaunchAgent forwards the override. This switch
does not disable the grammar, orphan protection or schema validation.

`DARKBLOOM_COALESCE_ADMIT_CAPACITY=1` independently moves single-Mac
post-admission sampling off the first-frame path. The LaunchAgent forwards
it; unset or any other value keeps that refresh synchronous.

`DARKBLOOM_COALESCE_TERMINAL_CAPACITY` is retained for LaunchAgent compatibility; single-Mac coordinator streams now always coalesce their post-stream capacity refresh onto `ProviderLoop+Cancellation.swift` (`finishInflightRequest`) after sealing and sending `inference_complete`, avoiding pre-terminal refresh latency and double-rebuild self-throttling. Local usage journaling (`ProviderUsageHistory.enqueue`) is likewise enqueued off the `ProviderLoop` actor after terminal delivery.

Serving acceptance is config-backed, not an environment override. Its default
and rollback are defined in the [provider configuration reference](../provider/cli-reference.md#providertoml-keys-read-by-the-cli).

| Config key | Default | Read in | Effect |
|---|---|---|---|
| `[backend] mtp_acceptance`, `mtp_acceptance_by_model` | unset resolves to `exact` for every model (0.10.18; before, `typical` except a list of builds); `typical` (delta `0.2`) only where set; model map `{}` | `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAcceptancePolicy.swift` (`resolve`); `MTPServingPolicy.swift` | Read by the local server only: coordinator serving accepts exactly. Exact model override precedes global, then the built-in default (`exact`). Under `typical`, eligible sampled target-prefix MTP output is approximate, not distribution-exact; invalid values safely resolve to `exact`. Greedy behavior and native MiMo exact acceptance are unchanged. Does not enable disabled MTP or widen eligibility. |

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_CBV2_KV_QUANTIZATION` | `balanced`, `k8v4`, `k8v8`, `native` (aliases in the [CLI reference](../provider/cli-reference.md#providertoml-keys-read-by-the-cli)) | `native` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedKVQuantizationPolicy.swift` (`resolve`, `.live`), through `EngineV2KVQuantizationPolicy` | Overrides exact-model and global live precision settings. Only explicit live packed precision requires paged execution; native retains the model's automatic backend policy. MiMo resolves native before parsing. Forwarded to the LaunchAgent. A cluster pair resolves it the same way on each Mac; see [cluster stage KV precision](#cluster-stage-kv-precision). |
| `DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION` | Same four precision values and aliases | `balanced`; `native` for `nemotron_h` (Lightning) and for the Nemotron 3.5 Super slot (`NemotronSuperLocalPrefixCache.checkpointPrecision`, which the global setting doesn't reach) | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedKVQuantizationPolicy.swift` (`resolve`, `.checkpoint`), through `EngineV2KVQuantizationPolicy` | Overrides exact-model and global checkpoint settings independently. Eligible native paged/contiguous complete stores use lossy older-row encoding and native restore; unsupported cases retain native encoding, and live-packed stores keep their existing format. Does not enable caching, force a backend or grant serving RAM. MiMo resolves native before parsing. Forwarded to the LaunchAgent. |
| `DARKBLOOM_CBV2_PAGED_KV` | `0`, `false`, `no`, `off` disable paging | unset (policy decides) | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVBackendPolicy.swift` (`preferredBackend`, `killSwitchDisabled`) | Kill switch for paged KV; beats the backend setting. Nemotron Super, which serves paged KV only, fails its load instead (`DARKBLOOM_NEMOTRON_SUPER_KV_BACKEND`). Native live precision can serve contiguous; non-MiMo live-packed precision refuses construction when paging is unavailable. See [backend and precision controls](../provider/cli-reference.md#providertoml-keys-read-by-the-cli). A backend default is not runtime qualification. |
| `DARKBLOOM_CBV2_PAGED_KV_DTYPE` | `float16`, `float32` | unset: observed native per-layer types | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+BackendPreparation.swift` | Optional assertion for resolved paged storage; a nonempty value must match every measured native layer. Unsupported values or mismatches refuse explicit paged construction. |
| `DARKBLOOM_CBV2_PREFILL_CHUNK` | positive tokens | family policy: `2048` (`widePrefillChunkTokens`) for Gemma 4, `1024` (`qwen38PrefillChunkTokens`) for Qwen3.8-27B on an M5 Ultra, otherwise the SDK's `512` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`prefillChunkTokens`, `prefillGeometry`) | Plain prefill chunk, including prompt work beside decode rows, for every model except where a family policy replaces it: GLM5Next (`glm5NextServingScheduler`) and Nemotron Super local serving (`DARKBLOOM_NEMOTRON_SUPER_PREFILL_CHUNK`, `NemotronSuperLocalPrefill.Policy.apply`) set their own chunk and step, and calibrated Nemotron models cap the chunk at their calibrated prefill limit (`calibratedPrefillTokenLimit`). Requests with bidirectional media blocks (Gemma 4 images and video) keep `512` whenever the chunk is wider. On Gemma 4 a value that leaves `max(chunk, stripe)` below its largest media block is raised to `1120` (`gemma4MaximumMediaBlockTokens`), because a block rides one chunk. Zero, negative or malformed values restore `512`. The paged pool sizes windowed rings from `max(chunk, stripe)`, so a value above the default stripe raises KV charges. Set it to `512` with `DARKBLOOM_CBV2_STEP_TOKENS=2048` to roll Gemma 4 back. `2048` with `DARKBLOOM_CBV2_STEP_TOKENS=4096` opts GPT-OSS or dense Qwen into the measured wide geometry, which raises their long-context activation peaks above their floors ([prompt geometry](../architecture/inference.md#prompt-geometry)). Forwarded to the LaunchAgent. |
| `DARKBLOOM_QWEN38_PREFILL_CHUNK` | `0` / `off` / `false` / `no` (trimmed, case-insensitive) | unset: Qwen3.8-27B takes `1024` on an M5 Ultra (other chips keep `512`) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`qwen38PrefillChunkKey`, `usesQwen38PrefillChunk`) | Turns the Qwen3.8-27B builds' (`EigenLabs/Qwen3.8-27B-4bit-mtp`, `EigenLabs/Qwen3.8-27B-4bit`) 1,024-token plain chunk off, back to `512`; any other value keeps it. The step budget stays `2048` either way. An explicit `DARKBLOOM_CBV2_PREFILL_CHUNK` wins over both. Read at engine construction. Forwarded to the LaunchAgent. |
| `DARKBLOOM_CBV2_STEP_TOKENS` | tokens, at least the plain chunk | twice the plain chunk, at least `2048` (for Qwen4-35B-A3B, at least `max(chunk, stripe)` = `4096` by default) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`stepTokenBudget`, `prefillGeometry`) | Token budget per scheduler step. Smaller, zero, negative or malformed values restore `2048`, raised to the plain chunk. On Gemma 4 a budget below `1120` is raised to `1120`, because submit validation refuses a media block longer than the step budget. On Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) the budget is at least `max(chunk, stripe)` so the company-invariant fixed prefill grid (`4096` by default, or an explicit `DARKBLOOM_CBV2_SOLO_PREFILL_STRIPE`) is never clamped at `2048`. GLM5Next and Nemotron Super local serving replace it with their own budgets. Forwarded to the LaunchAgent. |
| `DARKBLOOM_CBV2_SOLO_PREFILL_STRIPE` | tokens | `4096` for dense Qwen3.5/3.8 and Qwen4-35B-A3B, `1024` for Muse Glimmer (its prompt grid), otherwise `2048` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`soloPrefillStripeTokens`, `museGlimmerSoloPrefillStripeTokens`, `validatePrefillGrid`) | Global foreground tuning only. Malformed values and widths at or below the plain chunk disable striping. Muse Glimmer refuses the load when `max(chunk, stripe)` is not a positive multiple of its 1,024-token grid. |
| `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` | exact `0`, `2048`, `4096`, `8192` | unset | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`qwen4A3BStripeOverride`); `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift` (`passthroughEnvironment`) | Overrides the global stripe only for `qwen4_moe` and `qwen4_moe_text`. The [M5 Ultra shipping profile](#qwen4-35b-a3b-shipping-profile) applies `2048` at serving-process start; `4096` rolls that back. Invalid values are ignored. `0` or a width at or below the plain chunk disables striping. Every accepted override drops reviewed profiles only for these models. Regenerate the plist on start to change or remove it; restart reuses the saved value. |
| `DARKBLOOM_CBV2_MIXED_PREFILL_CAP` | nonnegative tokens | reviewed profile cap; otherwise uncapped | `provider-swift/Sources/ProviderCore/Inference/Performance/MixedPrefillPolicy.swift` (`resolve`) | Caps prompt tokens in steps that also decode. Positive Gemma caps have a 128-token minimum; `0` defers prefill while decode is active. Does not change the pure-prefill stripe. Foreground/local only. |
| `DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL` | comma-separated `model-id=tokens` | unset | `provider-swift/Sources/ProviderCore/Inference/Performance/MixedPrefillPolicy.swift` (`resolve`) | Exact model-ID overrides take precedence over the global cap, then the reviewed profile. Same nonnegative parsing and Gemma minimum; malformed entries are ignored. Foreground/local only. |
| `DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS` | integer (`0` = unlimited) | `1` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` | Maximum concurrent partial prefills. |
| `DARKBLOOM_PROVIDER_SCHED_FAIRNESS` | `0`, `off`, `false`, `no` disable (any case, surrounding spaces ignored) | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/ProviderSchedulingFairness.swift` (`Configuration.resolve`), `EngineV2Bridge+SchedulingFairness.swift` (`acquireSchedulingFairnessAdmission`) | Default-on provider admission fairness gate, read once at `EngineV2Bridge` construction. `0` leaves `schedulingFairness == nil` and restores the parent submission path. On, each ordinary request is classified by its tokenized prompt length: at or below the short threshold is interactive, below the long threshold is standard, otherwise long prefill. Interactive and standard requests bypass; long prefills queue in a FIFO lane with at most the configured simultaneous prefill permits, released at the first token, terminal end, refusal or cancellation. Owner local requests, loop-exit continuations, calibration probes and task-local-marked pair warm-ups bypass. Forwarded to the LaunchAgent when non-empty. See the [design record](../design/provider-scheduling-fairness.md). |
| `DARKBLOOM_PROVIDER_SCHED_FAIRNESS_SHORT_PROMPT_TOKENS` | integer `1`...`1048576` | `2048` | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/ProviderSchedulingFairness.swift` (`Configuration.resolve`) | Interactive prompt-length ceiling for the fairness gate; invalid values keep the default. Read only when the switch is on. Forwarded to the LaunchAgent when non-empty; an explicit empty value is omitted like unset. |
| `DARKBLOOM_PROVIDER_SCHED_FAIRNESS_LONG_PROMPT_TOKENS` | integer at least the short threshold, at most `1048576` | `8192` (at least the short threshold) | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/ProviderSchedulingFairness.swift` (`Configuration.resolve`) | Long-prefill prompt-length threshold for the fairness gate; invalid values keep the default. Read only when the switch is on. Forwarded to the LaunchAgent when non-empty; an explicit empty value is omitted like unset. |
| `DARKBLOOM_PROVIDER_SCHED_FAIRNESS_MAX_LONG_PREFILLS` | integer `1`...`4` | `1` | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/ProviderSchedulingFairness.swift` (`Configuration.resolve`) | Most long-prefill permits one model bridge holds at once; queued long prefills promote FIFO as permits release. Invalid values keep the default. Read only when the switch is on. Forwarded to the LaunchAgent when non-empty; an explicit empty value is omitted like unset. |
| `DARKBLOOM_GLM_DECODE_STEPS_BETWEEN_CHUNKS` | integer `0`…`64` (surrounding spaces ignored; blank is unset) | `8` (`glm5NextDefaultDecodeStepsBetweenChunks`) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`glm5NextDecodeStepsBetweenChunks`) | Decode-only steps after each GLM prompt chunk while other requests decode; a step without decode rows is never held. `0` is the rollback to a chunk in every step. Any other value refuses the GLM load. First-token deadline admission charges the held steps ([deadlines](../architecture/inference.md#deadlines)). Forwarded to the launchd provider job. |
| `DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS` | integer `0`…`64` (surrounding spaces ignored; blank is unset) | `2` (`gemma4DefaultDecodeStepsBetweenChunks`) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`gemma4DecodeStepsBetweenChunks`, `productionSchedulerConfig`) | Decode-only steps after each Gemma 4 prompt chunk while other requests decode, so a decoding row no longer waits a whole 2,048-token chunk per chunk of an arriving prompt; a step without decode rows is never held, and chunk geometry and tokens are unchanged. `0` is the rollback to a chunk in every step; any other value (an off word, a negative number, more than `64`) also rolls back. First-token deadline admission charges the held steps ([deadlines](../architecture/inference.md#deadlines)). Read at engine construction. Forwarded to the launchd provider job. |
| `DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS` | integer `0`…`64` (surrounding spaces ignored; blank is unset); `on`, `true`, `yes` (any case) | `1` (`qwen4DefaultDecodeStepsBetweenChunks`) for Qwen4-35B-A3B (`qwen4_moe_text`, the text configuration's type); `0` for Flash-Next (`qwen4_exp_text`) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`qwen4DecodeStepsBetweenChunks`, `qwen4ModelType`, `productionSchedulerConfig`) | Decode-only steps after each native Qwen4 prompt chunk while other requests decode, so a short request beside a long prompt advances two steps per prompt chunk instead of one. The default was `2` before this change. On a bench Mac, beside three decoding requests, one held step brought about 7K- and 15K-token prompts their first token 4.2 % and 5.3 % sooner; modeled from measured rates, a reply streamed in 500 pieces ran 1.7 % slower beside the about 7K-token prompt and at least as fast beside the about 15K-token one. With one held step, beside a very long prompt: untested (tested prompts were about 7K-15K tokens). With two held steps, measured beside a 441K-token Qwen4-35B-A3B prompt, with the SDK keeping the prompt mirror across decode steps (`DARKBLOOM_QWEN4_PREFILL_MIRROR_KEEP`, its default): about 3 → 20.5 tokens/s with MTP (8.7 plain), for 8.0 % more first-token time on the long prompt (5.7 % plain; `0` costs 1.5 %); beside a 129K-token prompt, 21.2 tokens/s with MTP (10.3 plain) for 9.2 % (6.7 %). A held step costs about 10.9 ms with MTP and 6.5-7.0 ms plain, more with more rows decoding. A step without decode rows is never held, and chunk geometry and tokens are unchanged. `0` is the rollback to a chunk in every step; another value from `1` to `64` sets every Qwen4 type, Flash-Next included; an on word gives every Qwen4 type the default; any other value (an off word, a negative number, more than `64`) also rolls back. Other families never read it. First-token deadline admission charges the held steps ([deadlines](../architecture/inference.md#deadlines)). Read at engine construction. Forwarded to the launchd provider job. |
| `DARKBLOOM_GPTOSS_DECODE_STEPS_BETWEEN_CHUNKS` | integer `0`…`64` (surrounding spaces ignored; blank is unset) | `0` (`gptossDefaultDecodeStepsBetweenChunks`) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`isGPTOSS`, `gptossDecodeStepsBetweenChunks`, `productionSchedulerConfig`) | Opt-in decode-only steps after each GPT-OSS prompt chunk while other requests decode, so a decoding row no longer waits a whole 512-token chunk per chunk of an arriving prompt; a step without decode rows is never held, and chunk geometry and tokens are unchanged. Unset, blank or `0` keeps a chunk in every step (the default); `1` to `64` opts in; any other value (an off word, a negative number, more than `64`) also resolves to `0`. Other families never read it. First-token deadline admission charges the held steps ([deadlines](../architecture/inference.md#deadlines)). Read at engine construction. Forwarded to the launchd provider job. |
| `DARKBLOOM_IDLE_RESIDENCY_HEARTBEAT` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive); unset or any other value keeps enabled | on (`1000` ms) | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Qwen4WiredResidency.swift` (`IdleResidencyHeartbeat`, `adoptIdleResidencyHeartbeat`, `setIdleResidencyHeartbeatPaused`); `EngineV2SlotFactory.makeProductionBundle` | Enables `EngineV2.setIdleResidencyHeartbeat(interval: .milliseconds(1000))` by default on all resident non-native-shutdown `EngineV2` slots (skipping `tracksNativeShutdown` / `glm5NextNativeOwner` engines and slots governed by `DARKBLOOM_QWEN4_WIRED_RESIDENCY`), preventing macOS Metal from dropping residency sets after ~1.8–2.5 s of idle (~200–300 ms Token-1 re-wiring stall). It keeps only what those sets hold: without a wired limit or ticket (`DARKBLOOM_QWEN4_WIRED_LIMIT`, `DARKBLOOM_QWEN4_WIRED_RESIDENCY`) they are empty, and macOS lets go of a model's weights about 1 s after its last work. Temporarily paused on surviving slots while an Autopilot command or model load owns memory reclamation (`syncIdleResidencyHeartbeatSuppression`), resumed cleanly when the transition finishes, and stopped on idle unload and bridge shutdown (`stopIdleResidencyHeartbeat`). Forwarded to the launchd provider job. |
| `DARKBLOOM_QWEN4_WIRED_RESIDENCY` | `1`, `on`, `true`, `yes` (any case, surrounding spaces ignored) turn it on; any other value turns it off | on for Qwen4-35B-A3B on an M5 Ultra with 256 GB or more that may serve other models too (`SDKFeatureDefaults.slotEnvironment`, `sharedResidencyMemory`), off elsewhere | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Qwen4WiredResidency.swift` (`Qwen4WiredResidency.isEnabled`, `prepare`); `EngineV2SlotFactory.makeProductionBundle` | A Qwen4-35B-A3B slot (`qwen4_moe`, `qwen4_moe_text`) holds standing wired residency from publication until `shutdown()`, with GLM's lifecycle and safe ceiling (`DARKBLOOM_GLM_PERSISTENT_WIRED_RESIDENCY`): min(physical memory − max(16 GiB, 10 %), the recommended working set, the load cap). A ticket cannot choose buffers (raising MLX's wired limit adds tracked buffers in no particular order), so under that ceiling the weights, the KV pool and MLX's cache are all wired. Acceleration only: never an admission input, so token budgets and load quotes are unchanged. On a quiet M5 Ultra serving it beside Gemma, a 500-token prompt's first token took 250 ms once Qwen4 had not worked for about 1 s, also with Gemma working in between, and 76 to 83 ms after any pause with the ticket; Gemma's went from about 140 to 88 ms. About 51 GiB stay wired there while both models are loaded and idle, more with long conversations, up to the ceiling. Not part of a saved prompt's identity. Served alone, the profile's wired limit already does this. A start fault leaves the slot serving as with the switch off. Flash-Next and other families never read it. Read at engine construction; the load log says `wired residency held`. Forwarded to the launchd provider job. |
| `DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS` | integer milliseconds; `0` is off; other values clamped to 100…1200; unparsable keeps the default | `1000` (only while `DARKBLOOM_QWEN4_WIRED_RESIDENCY` holds its ticket) | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Qwen4WiredResidency.swift` (`Qwen4WiredResidency.heartbeatInterval`, `adoptQwen4WiredResidency`) | The engine submits one tiny command buffer after this long without GPU work (`EngineV2.setIdleResidencyHeartbeat`), and stops before it shuts down. Residency sets alone only delay the driver's unwire of an idle process (about 2.3 s instead of 1.1 s on sd2, earliest seen 1.8 s), after which the next request re-wires the slot (+~280 ms); a command buffer every 1 s held a 16 GiB set wired through 10 s of idle. Microseconds of GPU per tick; tokens unchanged. Forwarded to the launchd provider job. |
| `DARKBLOOM_QWEN4_NEAR_END_CHECKPOINT` | `1`, `true`, `yes`, `on` enable (trimmed, case-insensitive); unset or any other value disables | off | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+DemandedCheckpoint.swift` (`qwen4NearEndCheckpointEnabled`, `demandedLatestCheckpointMinimumTokens`); forwarded through `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift` (`inferencePassthroughEnvKeys`) | Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) with a paged complete-checkpoint store in an accepted layout opts into the near-prompt-end demanded checkpoint cut. The cut changes the Qwen4 prefill chunk partition, so cold-vs-warm token parity with and without MTP is a pending hardware qualification before enabling. Dense Qwen keeps its existing cut; Flash-Next (`qwen4_exp`, `qwen4_exp_text`), contiguous backends and other stores keep their previous behavior. Unset or an off value is forwarded unchanged and restores the parent partition and checkpoint placement. |
| `DARKBLOOM_GLM_JSON_SCHEMA_MISS` | `release` (trimmed, case-insensitive); anything else is `refuse` | `refuse` | `provider-swift/Sources/ProviderCore/Inference/Prompting/GLM5NextResponseFormat.swift` (`GLM5NextSchemaMiss`) | A GLM-5.3-Flash JSON `response_format` answer whose JSON value misses its `json_schema` is the typed 422 (`refuse`) or, when the model stopped by itself, is exposed as that value (`release`), for the caller's own validator to judge. Output with no complete JSON value, and output the token limit cut, are judged as with `refuse`. It applies to streamed responses (every coordinator request): a non-streamed local API request still gets the service's own schema check. Forwarded to the launchd provider job. |
| `DARKBLOOM_TTFT_FUSED_CAUSAL_PREFILL` | exact `0` disables | on | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/AttentionV1.swift` (`CBv2AttentionV1.fusedCausalPrefillEnabled`, `usesFusedCausalPrefill`) | Full-attention prompt chunks whose head geometry MLX serves with a fused kernel take one `.causal` SDPA call on either KV backend, except live packed paged KV ([eligible chunks](../architecture/inference.md#scheduler-and-loop-configuration)); `0` returns them to 128-query blocks. Read once per process; not forwarded to LaunchAgents. |
| `DARKBLOOM_CBV2_LEGACY_REQUEST_TIMEOUT` | affirmative | off | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` | Restores the legacy per-request timeout. |
| `DARKBLOOM_GEMMA_JSON_ANSWERS` | `off`, `0`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaJSONAnswerPolicy.swift` (`GemmaJSONAnswerPolicy.enabled`) | Gemma 4 answers to a JSON `response_format` are sampled under the request's JSON grammar after a free thought ([constrained Gemma 4 JSON answers](../architecture/inference.md#constrained-gemma-4-json-answers)); off restores prompt-only answers. Read once at launch. Forwarded by LaunchAgent. |
| `DARKBLOOM_JSON_ANSWERS_MEDIA` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on (since 0.10.21) | `provider-swift/Sources/ProviderCore/Inference/Tools/MediaJSONAnswers.swift` (`MediaJSONAnswers.enabled`); applied on the media path of `MultiModelBatchSchedulerEngine` | A JSON `response_format` request with images or video takes the same grammar as on the text path: Gemma 4 ([constrained Gemma 4 JSON answers](../architecture/inference.md#constrained-gemma-4-json-answers)) and the Qwen-family JSON-answer models ([constrained Qwen JSON answers](../architecture/inference.md#constrained-qwen-json-answers)), over the rendered media prompt, with the same end checks. Before, such a request was served prompt-only. A request a family's policy declines stays prompt-only, never a refusal, and so does one on a cluster pair or an engine that runs no token constraint; GLM-5.3-Flash keeps its own media handling. `DARKBLOOM_GEMMA_JSON_ANSWERS` and `DARKBLOOM_JSON_ANSWER_GRAMMAR` still apply. Read once per process. Forwarded by LaunchAgent. |
| `DARKBLOOM_GEMMA_PROMPT_CONTRACT_V2` | `off`, `0`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/GemmaPromptContract.swift` (`GemmaPromptContract.enabled`) | The provider registers `gemma_prompt_contract: 2` and renders [Gemma 4 prompt contract 2](../architecture/inference.md#gemma-4-prompt-contracts) for a coordinator request that asks for it; off stops advertising it and renders contract 1 (0.10.12's) everywhere. Requests that do not ask render contract 1 either way. Read once at launch. Forwarded by LaunchAgent. |
| `DARKBLOOM_PROVIDER_PRESSURE_PROTOCOL` (primary), `DARKBLOOM_PROVIDER_PRESSURE_SIGNALS` (alias) | `1`, `true`, `on`, `yes` enable; `0`, `false`, `no`, `off` disable (trimmed, case-insensitive); unset or any other value defers to `[provider] pressure_signals` | unset (off: the `pressure-signals` beta defaults to `false`) | `provider-swift/Sources/ProviderCore/ProviderLoop+PressureSignals.swift` (`ProviderPressureSignals.isEnabled`); `provider-swift/Sources/ProviderCore/Config/BetaFeatures.swift` | Explicit process override for the config-backed `pressure-signals` beta. Both names are on `LaunchAgent.passthroughEnvKeys` so an installed service can be forced on or rolled back for one process. When enabled the provider emits `pressure_protocol: 1` and the optional `pressure` object on `register` and `heartbeat`, sheds new coordinator work early under pressure (`retry_after_ms`) without cancelling active requests, and may attach `drain_reason`/`drain_deadline_ms` to `provider_drain`. Enable durably with `darkbloom beta enable pressure-signals` (writes `[provider] pressure_signals = true`) or edit `provider.toml`, then restart. Exact rollback: set `[provider] pressure_signals = false` or remove the key (`darkbloom beta disable pressure-signals`), restart; `DARKBLOOM_PROVIDER_PRESSURE_PROTOCOL=0` (or `DARKBLOOM_PROVIDER_PRESSURE_SIGNALS=0`) also disables one process. Off restores parent wire bytes and admission behavior. See [beta features](../provider/beta-features.md) and [protocol messages](protocol-messages.md#pressure-and-drain-signals) |
| `DARKBLOOM_PROVIDER_OOM_CONTAINMENT` | `1`, `true`, `on`, `yes` enable; `0`, `false`, `no`, `off` disable (trimmed, case-insensitive); unset or any other value defers to `[provider] oom_containment` | unset (on via `[provider] oom_containment = true`) | `provider-swift/Sources/ProviderCore/Diagnostics/OOMContainment.swift` (`OOMContainment.isEnabled`), `ProviderLoop+OOMContainment.swift`, `Diagnostics/MemoryPressureMonitor.swift`, `ProviderLoop+MemoryProtection.swift`, `Service/LaunchAgent.swift` | Default-on provider OOM detection/containment: samples kernel memory pressure plus OS headroom, reclaims reclaimable buffers on warning, refuses new coordinator admissions under critical pressure (`503 draining`, `shed_reason: memory`, `retry_after_ms`), cancels active requests once after sustained critical pressure, recovers with hysteresis, and keeps a bounded `oom_containment_journal.json` for crash-loop admission backoff and launch attribution. Exact rollback: set `[provider] oom_containment = false` (`darkbloom beta disable oom-containment`) or `DARKBLOOM_PROVIDER_OOM_CONTAINMENT=0`, restart; off restores the parent `startMemoryProtection` path byte for byte. Forwarded to the LaunchAgent. |
| `DARKBLOOM_OOM_CONTAINMENT_HEARTBEAT` | `0` disables | on | `provider-swift/Sources/ProviderCore/Diagnostics/OOMContainment.swift` (`OOMContainment.reportsRefusalInHeartbeat`), `ProviderLoop+OOMContainment.swift` (`reportMemoryRefusalsInHeartbeat`) | While OOM containment refuses new coordinator admissions, heartbeats say `draining`, so the coordinator routes elsewhere until admission is back. `0` keeps `serving` or `idle` there. A Mac in a pair always keeps them. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA_SYSTEM_PARTS_RENDER` | `off`, `0`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/Gemma4SystemPartsRender.swift` (`Gemma4SystemPartsRender.enabled`) | A Gemma 4 text request the coordinator neither planned for its prompt cache nor counted exactly (and every local API request) renders its system message, and list-shaped user content, as the template's text parts, the prompt vLLM renders ([Gemma 4 system message parts](../architecture/inference.md#gemma-4-system-message-parts)); off restores the string render. Read once at launch. Forwarded by LaunchAgent. |
| `DARKBLOOM_CBV2_MTP` | negative disables | unset (beta flag decides) | `provider-swift/Sources/ProviderCore/SpecDec/SpecDecArtifactFunnel.swift`; `provider-swift/Sources/ProviderCore/Config/BetaFeatures.swift` | Kill switch for MTP speculation; beats the `provider.toml` beta flag. See [`../provider/beta-features.md`](../provider/beta-features.md). |
| `DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS` | integer | policy default | `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift` | Tighten-only cap on rectangular MTP verification tokens. |
| `DARKBLOOM_GEMMA_MTP_TWO_DRAFTS` | boolean | on | `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift` (`gemmaTwoDraftsEnabled`, `gemmaTwoDrafts(chipName:m5UltraLoneRow:)`) | On when unset, empty or `1`/`true`/`yes`/`on` (trimmed, any case): `gemma-4-26b-qat-4bit` drafts two tokens a round at fixed depth on M5 Ultra, M3 Ultra and M5 Max while one row decodes (table `[2, 0]`, envelope 3; two or more rows decode without drafts); other chips keep the lone-row policy. Any other value (e.g. `0`) restores the lone-row policy everywhere. Read once from the process environment; the LaunchAgent forwards non-empty values. |
| `DARKBLOOM_GEMMA_MTP_M5_ULTRA_LONE_ROW` | boolean | on | `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift` (`gemmaM5UltraLoneRowEnabled`) | On when unset, empty or `1`/`true`/`yes`/`on` (trimmed, any case): on M5 Ultra, `gemma-4-26b-qat-4bit` drafts two tokens a round only while one row decodes (table `[2, 0]`, envelope 3). Any other value (e.g. `0`) restores M5 Ultra's earlier table, one or two decode rows drafting two (`[2, 2, 0]`, envelope 6); other chips are unchanged. Applies only while `DARKBLOOM_GEMMA_MTP_TWO_DRAFTS` is on. Read once from the process environment; the LaunchAgent forwards non-empty values. |
| `DARKBLOOM_GEMMA_MTP_GROUP_DRAFTS` | `1` | off | `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift` (`gemmaGroupDraftsEnabled`, `gemmaTwoDrafts(chipName:m5UltraLoneRow:)`) | Exactly `1`, on M5 Ultra: `gemma-4-26b-qat-4bit` also drafts while several requests write, at a fixed depth by decode rows: two tokens a round for two rows, one for three or four, none for five or more (table `[2, 2, 1, 1, 0]`, envelope 8). It turns on what such rounds need (`Gemma4GroupRounds`): `DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS`, `DARKBLOOM_GEMMA4_MTP_COLUMNS_AS_ROWS`, `DARKBLOOM_GEMMA4_MTP_WIDE_WINDOWS` and `DARKBLOOM_GEMMA4_MTP_DRAFTS_AHEAD`; one of these at `0` takes that part out (without wide windows four rows, without drafts ahead also three draft nothing). A request that writes alone keeps the request probe (`DARKBLOOM_GEMMA4_REQUEST_PROBE`; with it off, two tokens every round) as without the switch (`CBv2MTPConfig.probedDraftTokensByDecodeRows`), and a request that joins takes its first step together with the others in this engine (`CBv2EngineLoopConfig.mtpMixedCarryRounds` false), so its answer stays that of a group without drafts. Applies only while `DARKBLOOM_GEMMA_MTP_TWO_DRAFTS` is on. Read once from the process environment |
| `DARKBLOOM_GEMMA_MTP_JSON_DRAFTS` | `1`, `2` | off | `provider-swift/Sources/ProviderCore/Config/SDKFeatureDefaults.swift` (`gemmaJSONDrafts`, `applyMTPDefaults`) | `1`: `gemma-4-26b-qat-4bit` drafts its JSON answers (`response_format`) while two or more requests write, at the chip's draft depths for that many rows (none unless `DARKBLOOM_GEMMA_MTP_GROUP_DRAFTS=1`); until then a JSON answer decodes without drafts and keeps the requests beside it from drafting. `2`: also a JSON answer that writes alone, only together with `DARKBLOOM_GEMMA4_MTP_EXACT_JSON=1`, which verifies its drafts with the bits of plain steps; without it `2` counts as off and the load line says so. Every position's mask is built along the drafts and drawn in the verify step (`DARKBLOOM_GEMMA4_MTP_GRAMMAR_STEP_MASKS=0` samples them after it, one host read a position). Only constraints with a pure preview take part, so a tool call's row stays without drafts. A set `DARKBLOOM_CBV2_MTP_GRAMMAR` wins. Read once from the process environment; the LaunchAgent forwards non-empty values. |
| `DARKBLOOM_GEMMA_MTP_MAX_PROMPT_TOKENS` | `0`/`off`/`false`/`no`, or a positive integer (trimmed, any case) | 16384 on M5 Ultra | `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift` (`gemmaDraftPromptLimit`, `maxDraftPromptTokens(modelID:chipName:)`) | Under the two-draft policy on M5 Ultra, a `gemma-4-26b-qat-4bit` decode step whose speculation-eligible rows all have prompts over the limit runs without drafts, as ordinary chained decode (`CBv2MTPConfig.maxDraftPromptTokens`): a long-prompt row decoding alone has the MTP-off engine's tokens, and a row under the limit beside it keeps the chip's table, so a long-prompt row never stops another row from drafting. Unset, empty or not a positive integer: 16384, the build default (`gemmaPromptLimitOnByDefault`; when a build turns it off, unset means no limit). `0` (or `off`, `false`, `no`): no limit, every prompt drafts as before, the same engine behaviour as without the limit. A positive integer sets the limit. Other chips never get a limit. Applies only while `DARKBLOOM_GEMMA_MTP_TWO_DRAFTS` is on. Read once from the process environment; the LaunchAgent forwards non-empty values. |
| `DARKBLOOM_GEMMA_MTP_LONE_ROW` | boolean | on (applies where the two-draft policy is off or the chip has none) | `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift` (`gemmaLoneRowEnabled`) | On when unset, empty or `1`/`true`/`yes`/`on` (trimmed, any case): `gemma-4-26b-qat-4bit` speculates only while one row decodes (envelope 2). Any other value (e.g. `0`) restores the chip's envelope (8 on M3–M5, 4 on M1/M2). Read once from the process environment; the LaunchAgent forwards non-empty values. |
| `DARKBLOOM_GEMMA_LAYER_SUBMIT` | `0`, `false`, `no`, `off` disable (trimmed, any case); any other non-empty value enables; unset or empty follows the default | **on on an M5 Ultra** (provider default since 0.10.22, `SDKFeatureDefaults.m5UltraOnly`); off on other chips; `0` is the kill switch | `provider-swift/Sources/ProviderCore/Inference/MTP/GemmaLayerSubmission.swift` (`GemmaLayerSubmission.decide`); applied in `EngineV2SlotFactory.makeProductionBundle` / `EngineV2Factory.assembleProductionBuild` | Early layer submission for the `gemma-4-26b-qat-4bit` engine on M5 Ultra by default, M5 Max and Pro by opt-in: on, that engine's loop configuration gets `layerSubmissionStride` 1, the stride `DARKBLOOM_CBV2_LAYER_SUBMIT=1` sets process-wide. Other models in the same process (e.g. Inkling 2, Qwen) and other chips keep the SDK default, and nothing is written to the process environment. Decode-only: prompt steps follow the SDK's `DARKBLOOM_CBV2_LAYER_SUBMIT_PREFILL` default. An operator's `DARKBLOOM_CBV2_LAYER_SUBMIT` (any value) wins: the provider then sets no stride. Each engine logs one startup line naming its stride (`engine_v2: <model> layer submission stride ...`). Serving and `darkbloom benchmark` build the engine the same way. Tokens are unaffected. Read when an engine is built; the LaunchAgent forwards non-empty values. |
| `DARKBLOOM_GEMMA_NATIVE_ROWS_BEFORE_ASSISTANT` | boolean | on | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVQuantizationPolicy.swift` (`gemmaNativeRowsBeforeAssistantEnabled`, `gemmaAssistantAccessExpected`) | On when unset, empty or `1`/`true`/`yes`/`on` (trimmed, any case): a `gemma-4-26b-qat-4bit` slot whose MTP assistant is configured but not attached yet keeps the assistant's two access layers native in its prefix-cache checkpoints, as an attached slot does. Any other value (e.g. `0`) restores the earlier rule, native only with the assistant attached, and leaves MTP on. Read once from the process environment; the LaunchAgent forwards non-empty values. |
| `DARKBLOOM_TTFT_QWEN_MTP_CHAINED` | `0`, `false`, `no`, `off` disable | on | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` (`CBv2MTPConfig.envOrdinaryDecodeHistory`) | While no Qwen inline-MTP row can speculate (more decode rows than its speculative batch of one), steps in which every MTP-eligible row is decoding run as ordinary chainable decode with no policy top-two; finalize feeds the assistant history and carry. Off restores hidden-returning seed steps. Not forwarded to LaunchAgents. |
| `DARKBLOOM_TTFT_QWEN_MTP_CARRY` | `0`, `false`, `no`, `off` disable | on | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` (`CBv2MTPConfig.envPrefillCarry`) | The final prompt row's hidden seeds the first Qwen MTP carry, so a round can follow the first token. Off restores the post-first-token seed step. Not forwarded to LaunchAgents. |
| `DARKBLOOM_NEMOTRON35_MTP_CAPTURE_VERIFY` | exact `0` disables | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/NemotronH35MTP.swift` (`requiredVerificationMode`) | Captured rectangular verification with every-prefix recurrent state; `0` uses serial target verification. Not forwarded to LaunchAgents. |
| `DARKBLOOM_NEMOTRON35_MTP_BATCHED_M1` | exact `0` disables | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/NemotronH35MTPExactRows.swift` (`NemotronMTPExecution`) | Batch-axis projection dispatch that retains matrix M=1. No change to target precision; not forwarded to LaunchAgents. |
| `DARKBLOOM_NEMOTRON35_MTP_KV_ONLY_HISTORY` | exact `0` disables | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/NemotronH35MTP.swift` (`NemotronH35MTPAssistant`) | Trusted-history replay may compute only the embedded assistant's K/V. Prefix save/restore uses the separate typed history codec. Not forwarded to LaunchAgents. |
| `DARKBLOOM_NEMOTRON35_MTP_MAX_DRAFT_TOKENS` | integer `1`…`7` | `7` | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/NemotronH35MTP.swift` (`NemotronH35MTPAssistant`) | Upper proposal limit for adaptive depth; invalid selected limits fall back to seven. This is not a fixed proposal count. Not forwarded to LaunchAgents. |
| `DARKBLOOM_NEMOTRON_SUPER_MTP` | exact `1` enables (surrounding spaces ignored) | off | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalMTP.swift` (`Setting.resolve`) | Greedy text speculation for the Super qualification hook with the checkpoint's embedded head. The managed `nvidia-nemotron-3.5-super` slot sets or clears it from `backend.mtp_mode` (below) and ignores this value. Adds the head's LOAD supplement; image requests on the speculating owner run target-only. `DARKBLOOM_CBV2_MTP` still disables it. Not forwarded to LaunchAgents. |
| `DARKBLOOM_NEMOTRON_SUPER_MTP_DEPTH` | integer `1`…`3`, `auto`, or a comma list of up to eight depths `0`…`3` with at least one above `0` | `1` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalMTP.swift` (`Setting.resolve`) | Fixed Super draft depth; above one is the deep-draft opt-in. A list fixes the depth by the requests decoding in the step (entry N for N requests, the last for more; rectangular only). An entry of `0` decodes that many requests target-only. The managed slot defaults it to `3,2,2,2,1` (`3,2,1,1,0` on an M5) and keeps an explicit value. Any other value fails the opt-in load. Ignored unless `DARKBLOOM_NEMOTRON_SUPER_MTP` is `1`. |
| `DARKBLOOM_NEMOTRON_SUPER_MTP_VERIFICATION` | `rectangular` or `serial` (surrounding spaces ignored) | `rectangular` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalMTP.swift` (`Setting.resolve`) | Super target verification: `rectangular` runs one exact captured target window per round, `serial` one ordinary target step per draft. Any other value fails the opt-in load. Ignored unless `DARKBLOOM_NEMOTRON_SUPER_MTP` is `1`. |
| `DARKBLOOM_NEMOTRON_SUPER_KV_BACKEND` | `paged` (surrounding spaces ignored) | `paged` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalKVBackend.swift` (`resolve`) | Super attention KV storage, paged only: the eight attention layers' BF16 KV in the segmented native paged backend, charged by the engine's process-memory owner, with every request's decode-row workspace reserved for the owner's lifetime. `contiguous` is no longer supported and fails the load, as does any other value, before its LOAD claim and installation; so does `DARKBLOOM_CBV2_PAGED_KV` disabling paged KV. A paged construction failure fails the load, never falls back. Not forwarded to LaunchAgents. |
| `DARKBLOOM_NEMOTRON_SUPER_MAX_CONCURRENT` | integer `1`…`64`; `1`…`8` with `DARKBLOOM_NEMOTRON_SUPER_MTP=1` (surrounding spaces ignored) | `1` | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalAdmission.swift` (`concurrentRequests`); `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalMTP.swift` (`validate`) | Requests the Super qualification hook's owner serves at once (the managed slot sets it from its slot policy, below); above one, text decode runs as one row-exact batched step, and with speculation one rectangular verify window covers every decoding request. Any other value, or a value above one with `DARKBLOOM_NEMOTRON_SUPER_MTP_VERIFICATION=serial`, fails the load. The KV grant must hold every request's fixed bytes. Not forwarded to LaunchAgents. |
| `DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_IMAGES` | an off word (`off`, `false`, `0`, `none`, `no`, `disabled`; any case, surrounding whitespace ignored) turns it off; unset or any other value leaves it on | on (an off word restores 0.10.12's single-media admission) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalBridgeBuilder.swift` (`make`, `concurrentImagesKey`, `concurrentImagesEnabled`) | Permits two image requests only when the constructed owner serves at least three requests. Vision preparation is serial; image decode may overlap. Each full media reservation stays charged through native settlement. A video takes one of the same two rows unless `DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_VIDEO` is off; an off word here keeps every media request alone. Does not increase the owner width or memory grant. Forwarded by the LaunchAgent. |
| `DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_VIDEO` | an off word (`off`, `false`, `0`, `none`, `no`, `disabled`; any case, surrounding whitespace ignored) turns it off; unset or any other value leaves it on | on (an off word keeps a video exclusive with other media, as in 0.10.16) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalAdmission.swift` (`concurrentVideoKey`, `concurrentVideoEnabled`); `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/NemotronSuperLocalImageBinding.swift` (`sharesMediaRows`) | A request whose only media is one video takes one of the owner's two media rows (`DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_IMAGES`), beside an image or another video: its frames decode and its tower runs on the serial preparation lane, then it decodes beside the other row. Each full video charge is reserved before its frames decode and held through native settlement. Does not increase the owner width or memory grant. Forwarded by the LaunchAgent. |
| `DARKBLOOM_NEMOTRON_SUPER_FIRST_CONTENT_REFUSAL` | an off word (`off`, `false`, `0`, `none`, `no`, `disabled`; any case, surrounding whitespace ignored) turns it off; unset or any other value leaves it on | on (an off word starts every request, as 0.10.14 did) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalAdmission.swift` (`firstContentRefusalKey`, `firstContentRefusalEnabled`); `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperFirstContentPace.swift` | A Super owner refuses at once, as `deadline_unreachable`, a coordinator request whose first content its own measured pace cannot deliver before the forwarded `first_content_budget_ms`; a request without that budget (local, own-machine) is never refused. Read at owner construction. Forwarded by the LaunchAgent. |
| `DARKBLOOM_NEMOTRON_SUPER_VIDEO_PRUNING` | number in [0, 1) (surrounding spaces ignored) | `0.5` (`NemotronSuperVideoPreprocessing.defaultPruningRate`) | `provider-swift/Sources/ProviderCore/Inference/Vision/NemotronSuperVideoFeatures.swift` (`validatedPruningRate`) | EVS pruning rate `q` of Super video requests, in the managed slot and the qualification hook: a video of `T` tubelets of `N` visual rows keeps `max(N, int(T * N * (1 - q)))` rows; `0` keeps every row. Any other value fails the load before its LOAD claim and installation. A value below `0.5` keeps more rows, so a video's prompt has more tokens than the coordinator estimates for it, since that estimate assumes `0.5`. Not forwarded to LaunchAgents. |
| `DARKBLOOM_MTP_VERIFICATION_MODE` | `rectangular`, `serial`, `serial_target`, `automatic` | `automatic` | `provider-swift/Sources/ProviderBenchmark/MTPProductionSession.swift` | MTP verification strategy (benchmark session). |
| `DARKBLOOM_MTP_ACCEPTANCE` | `exact`, `typical`, `typical:<delta>` (finite positive delta) | `exact` | `provider-swift/Sources/ProviderBenchmark/MTPProductionSession.swift`; `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAcceptancePolicy.swift` (`benchmarkOverride`) | MTP draft acceptance rule (benchmark session only). An unrecognized value uses `exact`. Serving reads no environment variable for this rule; it reads `[backend] mtp_acceptance` and `mtp_acceptance_by_model` in [`provider.toml`](../provider/cli-reference.md#providertoml-keys-read-by-the-cli). |
| `DARKBLOOM_CONSTRAINT_SPANS` | trimmed, case-insensitive `1`, `true`, `on`, `yes`; other values disable | On for `EigenLabs/Qwen3.8-27B-4bit-mtp`, served Inkling 2 Mini identities with `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR`, Gemma 4 with `DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR`, and models covered by `ToolArgumentGrammar`; `0` disables spans, `1` enables them for eligible builds | `provider-swift/Sources/ProviderCore/Config/SDKFeatureDefaults.swift` (`SDKFeatureDefaults`), `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` (`CBv2MTPConfig.envFreeSpanSpeculation`) | Opts eligible constrained rows into MTP while the provider proves that the grammar state stays unchanged. Existing sampler, model and ownership eligibility still apply. Does not enable MTP or admit new strict-tool requests. Read at engine construction. Applies to admitted Qwen strict-auto reasoning/content and JSON reasoning, Inkling 2 `auto` tool-grammar thoughts and answers, and eligible Gemma spans. Forwarded by the LaunchAgent. Native completion-tracked engines remain ineligible. |
| `DARKBLOOM_CONSTRAINT_SPAN_BUDGET` | `0`, `false`, `no`, `off` disable (case-insensitive); other values and unset enable | on | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` (`CBv2MTPConfig.envFreeSpanBudget`); forwarded by `LaunchAgentForwardingRegistry` | A drafted span ends where the output budget changes its mask, at the same token as without drafts: a Qwen thought that must leave room for its JSON answer ends at its limit whatever the draft depth. Off restores the overrun by up to the draft length. This repairs answers and is not a speed setting: `DARKBLOOM_FASTER_0113=0` leaves it on, and only `0` here takes it back. Read once per process. |
| `DARKBLOOM_STRICT_TOOL_GRAMMAR` | unset: the default builds; `on`, `1`, `true`, `yes`: every Qwen 3.5-family build (`qwen3_5`, `qwen3_5_moe`); an off word (`off`, `0`, `false`, `no`, `none`, `disabled`) disables; otherwise a comma list of `model_type`s or model-id parts (trimmed, case-insensitive) that replaces the default builds | on for `qwen3_5_moe` (Qwen 3.6, Qwen 3.5 35B) and `qwen3.8-27b` (Qwen 3.8 27B); Qwen 3.5 9B only when set | `provider-swift/Sources/ProviderCore/Inference/Tools/QwenStrictToolGrammar.swift` (`setting`) | Qwen 3.5-family `auto` requests that declare a `strict` function sample every call's function, parameters and values under the declared schemas on one Mac; a request whose schemas fall outside the grammar, or a cluster pair, is served unconstrained. With `DARKBLOOM_CONSTRAINT_SPANS` off, constrained decoding retains its existing drafting restriction. `DARKBLOOM_CONSTRAINT_SPANS`, where it is on, only relaxes eligible free spans. See [strict tool-call grammar](../architecture/inference.md#strict-tool-call-grammar). Forwarded to the LaunchAgent. |
| `DARKBLOOM_MTP_PENALTY_ROWS` | `0`, `false`, `no`, `off` (any case) disable; anything else, or unset, enables | on for the catalog `Qwen3.5-9B`, `qwen3.5-35b-a3b`, `qwen3.6-35b-a3b-vl-mtp-mxfp8` (since 0.10.16), `gemma-4-26b-qat-4bit` and `thinkingmachines/Inkling-2-Mini` (0.10.18) (`SDKFeatureDefaults.penaltyRowBuilds`, which sets `CBv2MTPConfig.penaltySpeculation`); every other build keeps penalty rows target-only | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` (`CBv2MTPConfig.envPenaltySpeculation`, `effectivePenaltySpeculation`); `EngineLoopV2+MTPPlanning.swift` (`mtpPenaltiesEligible`); `provider-swift/Sources/ProviderCore/Config/SDKFeatureDefaults.swift` (`applyMTPDefaults`) | Lets rows with a presence or frequency penalty draft on those builds (their card default is presence 1.5, so ~0 % of their rows drafted before). Each verify position is penalized with the row's confirmed output counts plus the drafts before it, with the ordinary sampler's ops and order, and such rows always accept exactly, so a committed token is the draw sequential sampling makes from the same logits. Repetition penalty rows follow `DARKBLOOM_MTP_REPETITION_PENALTY_ROWS`; logprobs, `logit_bias`, constraints and reasoning budgets keep their exclusions (`stop` strings: `DARKBLOOM_MTP_STOP_STRING_ROWS`). `0` keeps penalty rows target-only, as before these builds opted in. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_MTP_REPETITION_PENALTY_ROWS` | `0`, `false`, `no`, `off` (any case) disable; anything else, or unset, enables | on for the catalog `Qwen3.5-9B`, `qwen3.5-35b-a3b`, `qwen3.6-35b-a3b-vl-mtp-mxfp8`, `gemma-4-26b-qat-4bit` and `thinkingmachines/Inkling-2-Mini` (0.10.18) (`SDKFeatureDefaults.repetitionPenaltyRowBuilds`, which sets `CBv2MTPConfig.repetitionPenaltySpeculation`); every other build keeps repetition-penalty rows target-only | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` (`CBv2MTPConfig.envRepetitionPenaltySpeculation`, `effectiveRepetitionPenaltySpeculation`); `EngineLoopV2+MTPPlanning.swift` (`mtpRepetitionPenaltyEligible`); `DefaultSamplerV2.swift` (`applyWindowRepetition`); `provider-swift/Sources/ProviderCore/Config/SDKFeatureDefaults.swift` (`applyMTPDefaults`) | Lets rows with `repetition_penalty` other than 1 draft on those builds. Each verify position is penalized as ordinary decode would after sampling the drafts before it: every token among the last `repetitionContextSize` tokens of prompt, confirmed output and those drafts has a positive logit divided by the penalty and a negative one multiplied, before any presence/frequency penalty, with the ordinary sampler's ops. Such rows always accept exactly, so the committed tokens are the MTP-off engine's. A row that also has a presence or frequency penalty needs `DARKBLOOM_MTP_PENALTY_ROWS` as well. A kill switch only: `0` keeps such rows target-only, as before; it cannot widen the builds. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_MTP_STOP_STRING_ROWS` | `0`, `false`, `no`, `off` (any case) disable; anything else, or unset, enables | on for the catalog `gemma-4-26b-qat-4bit` and `thinkingmachines/Inkling-2-Mini` (0.10.18) (`SDKFeatureDefaults.stopStringRowBuilds`, which sets `CBv2MTPConfig.stopStringSpeculation`), and for Qwen4-35B-A3B by model type (`qwen4_moe`, `qwen4_moe_text`; 0.10.23) unless `DARKBLOOM_QWEN4_MTP_STOP_STRINGS` is `0`; every other build keeps `stop`-string rows target-only | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` (`CBv2MTPConfig.envStopStringSpeculation`, `effectiveStopStringSpeculation`); `EngineLoopV2+MTPPlanning.swift` (`mtpHistoryEligible`); `EngineLoopV2+MTPFinalize.swift`; `provider-swift/Sources/ProviderCore/Config/SDKFeatureDefaults.swift` (`applyMTPDefaults`) | Lets rows with `stop` strings draft on those builds. The round's finalize confirms committed tokens one at a time through the row's detokenizer and ends the row at the first match, as ordinary decode does; tokens past the match are rolled back, so given the committed tokens, stop matching, scope, truncation and the finish reason follow ordinary decode. A kill switch only: `0` keeps such rows target-only, as before; it cannot widen the builds. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_QWEN4_MTP_STOP_STRINGS` | `0`, `false`, `no`, `off` (trimmed, any case) disable | on | `provider-swift/Sources/ProviderCore/Config/SDKFeatureDefaults.swift` (`qwen4StopStringMTPModelTypes`, `applyMTPDefaults`), `Qwen4KillSwitches.swift` | Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) only: rows with `stop` strings draft under MTP, and the round's finalize confirms committed tokens one at a time through the row's detokenizer, ending the row at the first match as ordinary decode does, so the output is the same. `0` keeps Qwen4's stop-string rows target-only; Gemma 4 QAT and Inkling 2 are unaffected. `DARKBLOOM_MTP_STOP_STRING_ROWS=0` still turns it off for every model. Read when an engine is built; the LaunchAgent forwards it. |
| `DARKBLOOM_MTP_LOGPROB_ROWS` | `0`, `false`, `no`, `off` (any case) disable; anything else, or unset, enables | on for Inkling 2 Mini (`thinkingmachines/Inkling-2-Mini`; `SDKFeatureDefaults.logprobRowBuilds`, which sets `CBv2MTPConfig.logprobSpeculation`), taken only under exact MTP acceptance; every other build keeps logprob rows target-only | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` (`CBv2MTPConfig.envLogprobSpeculation`, `effectiveLogprobSpeculation`); `EngineLoopV2+MTPPlanning.swift` (`mtpLogprobRowEligible`); `EngineLoopV2+MTPTargetVerification.swift` (`mtpWindowLogprobs`); `EngineLoopV2+MTPFinalize.swift`; `provider-swift/Sources/ProviderCore/Config/SDKFeatureDefaults.swift` (`applyMTPDefaults`) | Lets rows that request `logprobs` / `top_logprobs` draft on that build. The SDK honours it only on a `.rectangularExact` target with exact acceptance, where each verify position's logits equal a one-token decode step's; each committed token's logprob and top logprobs are gathered from those logits as ordinary decode gathers them, so tokens and logprob values equal the same request without speculation, bit for bit. Rows with a token constraint stay target-only. The load log reports the result as the engine runs it (`MTP logprob rows: on (verification rectangular_exact, acceptance exact)`); `off` there means the build's acceptance or verification does not qualify. A kill switch only: `0` keeps such rows target-only, as before; it cannot widen the builds. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_MTP_LOGIT_BIAS_ROWS` | `0`, `false`, `no`, `off` (any case) disable; anything else, or unset, enables | on for Inkling 2 Mini (`thinkingmachines/Inkling-2-Mini`; `SDKFeatureDefaults.logitBiasRowBuilds`, which sets `CBv2MTPConfig.logitBiasSpeculation`); every other build keeps `logit_bias` rows target-only | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` (`CBv2MTPConfig.envLogitBiasSpeculation`, `effectiveLogitBiasSpeculation`); `EngineLoopV2+MTPPlanning.swift` (`mtpLogitBiasEligible`); `DefaultSamplerV2.swift` (`verifyWindow`); `provider-swift/Sources/ProviderCore/Config/SDKFeatureDefaults.swift` (`applyMTPDefaults`) | Lets rows with a `logit_bias` draft on that build. Every verify position adds the row's bias before its other transforms, as ordinary decode's first stage does, so the committed tokens are the MTP-off engine's. Such rows accept exactly. Rows with a token constraint or a non-finite bias stay target-only. A kill switch only: `0` keeps such rows target-only, as before; it cannot widen the builds. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_CBV2_MTP_BATCH_DEPTH` | `0`, `false`, `no`, `off` (any case) disable; anything else, or unset, enables | on | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/CBv2MTPRoundDriver.swift` (`envBatchDepth`); `CBv2MTPDepthController.swift` (`selectBatchDepthByCost`, `relaxTowardPrior`) | For drafters that commit each row's own accepted prefix under the marginal depth policy, a round of several drafting rows takes the depth with the most committed tokens per round cost over all its rows, counting rows that cannot draft as one token each, instead of the smallest of the rows' own depths. Each target-only decode step also moves a row's acceptance estimate 1/64 of the way back to the prior, so a row that chose depth zero is offered drafts again. Two drafters qualify (`CBv2MTPRoundDriver.batchDepthApplies`): Inkling 2 Mini's DSpark drafter, and Nemotron Super's MTP assistant under rectangular verification (the default `DARKBLOOM_NEMOTRON_SUPER_MTP_VERIFICATION`) with `DARKBLOOM_NEMOTRON_SUPER_MTP_DEPTH=auto` (`NemotronSuperMTPAssistant.commitsAcceptedPrefixPerRow`). Nemotron Super's MTP is off unless `DARKBLOOM_NEMOTRON_SUPER_MTP=1`, and the provider's default Super depth is the fixed `3,2,2,2,1` (the Nemotron Super build-defaults row below), so Super's default cadence is unchanged. Fixed depths (a number or a comma list in `DARKBLOOM_NEMOTRON_SUPER_MTP_DEPTH`, or serial verification) and drafters that commit a common width (Qwen3.5's inline assistant, Gemma 4's assistant) keep their old cadence. Only the draft depth changes: under exact acceptance, the default, every token is verified exactly and output is unchanged; under an operator-set typical acceptance, a different depth can change which drafts are kept, within typical acceptance's contract. `0` restores the smallest-of-rows depth and fixed estimates. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_CBV2_LAYER_SUBMIT` | a positive integer N (trimmed); unset, `0` or anything else is off | off | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2LayerSubmission.swift` (`CBv2LayerSubmission.configuredStride`; per engine `CBv2EngineLoopConfig.layerSubmissionStride`, nil reads this key) | Process-wide: every CBv2 engine whose loop configuration sets no stride submits each unchained decode step's graph (MTP rounds, decode-only mixed steps) every N attention layers while the host builds the rest, so the GPU starts the first layers earlier. Kernels, their inputs and the order of paged slab accesses are unchanged, so tokens are unaffected. Native-tracked engines, step-owned paged attention, native paged bindings and attention capture keep whole-graph submission. The provider sets a stride itself only for Gemma 4 26B QAT on M5 Ultra, Max or Pro under `DARKBLOOM_GEMMA_LAYER_SUBMIT`, and never when this key is set. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_CBV2_STRIDED_SEGMENT_WRITE` | exact `1` enables; `0` or unset disables | off | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedKVBackend+Segmented.swift` | M5 Ultra Qwen4 A3B only. Read unpacked K/V views at their original strides during segmented writes. Restart to change. Forwarded by the LaunchAgent. |
| `DARKBLOOM_CBV2_LAYER_SUBMIT_PREFILL` | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable; unset or anything else is off | off | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2LayerSubmission.swift` (`CBv2LayerSubmission.configuredIncludesPrefill`; per engine `CBv2EngineLoopConfig.layerSubmissionIncludesPrefill`, nil reads this key) | With layer submission on, steps that carry prompt work also submit early; off keeps it to decode work. The provider never sets the per-engine value. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_QWEN_MTP_MAX_BATCH` | an integer 1 to 8 (trimmed); unset, empty or any other value keeps one row | unset (one row) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35MTP.swift` (`Qwen35InlineMTPAssistant.speculativeBatchLimit`, `maximumSpeculativeBatch`) | Qwen 3.5-family decode rows that may speculate together in one MTP round under plain rectangular verification. Each row drafts on its own history, one captured `[B, 1 + k]` verification scores every row, and each row commits its own accepted prefix. Unset, a Mac with two or more Qwen rows decodes them without drafts, as before. Read at model load. Forwarded by the LaunchAgent. |
| `DARKBLOOM_QWEN_MTP_ROW_WIDTHS` | `0`, `false`, `no`, `off` (any case) disable | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35MTP.swift` (`rowWidths`, `commitsAcceptedPrefixPerRow`) | With cohorts on, off makes a cohort commit one common width (the shortest accepted prefix plus its correction). No effect while `DARKBLOOM_QWEN_MTP_MAX_BATCH` is unset. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_QWEN_MTP_COHORT_DRAFTS` | `0`, `false`, `no`, `off` (any case) disable | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35MTP.swift` (`cohortDrafts`, `draftRowsStep`) | With cohorts on, off drafts a cohort's rows one by one instead of as shared launches. No effect while `DARKBLOOM_QWEN_MTP_MAX_BATCH` is unset. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_QWEN_MTP_VERIFY_SORT_MIN` | an integer ≥ 1 (trimmed); `0` keeps the target's threshold; any other value keeps 256 | 256 (cohorts only) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35MTP.swift` (`verifySortMinimum`); `libs/mlx-swift-lm/Libraries/MLXLMCommon/SwitchLayers.swift` (`SwitchGLUSortScope`) | Expert assignments from which a cohort's verify window sorts rows by expert. One speculating row (the default) always keeps the target's own threshold. Read once per process. Forwarded by the LaunchAgent. |
| `DARKBLOOM_QWEN_MTP_BATCHED_ATTENTION` | `1`, `true`, `yes`, `on` opt in; unset or `0`, `false`, `no`, `off` keeps the per-column path | off | `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift` (`inferencePassthroughEnvKeys`); SDK read (paired SDK change) | The provider sets no default and forwards the operator's exact value to installed services. The paired SDK opt-in makes the Qwen 3.5-family paged rectangular verify read each row's window with one multi-query pass; it stays default-off pending Qwen 3.5 hardware parity qualification, and unset or an off value keeps the per-column decode dispatches. Qwen4, Gemma and other families are unaffected. |
| `DARKBLOOM_CBV2_MTP_GRAMMAR` | case-insensitive `1`, `true`, `on`, `yes`; other values disable | **on for `EigenLabs/Qwen3.8-27B-4bit-mtp` where constraint spans are on** (measured together) **and for GLM-5.3-Flash** (`glm-5.3-flash` and `EigenLabs/GLM-5.3-Flash-MLX-NVFP4-mtp`; native, no spans: `nativeGrammarMTPBuilds`) (provider default since 0.10.13, `SDKFeatureDefaults`); **and for Qwen4-35B-A3B by model type** (`qwen4_moe`, `qwen4_moe_text`: `qwen4GrammarMTPModelTypes`) where constraint spans are on, unless `DARKBLOOM_QWEN4_MTP_GRAMMAR` is `0`; off for every other build (Gemma 4, Super); `0` restores target-only constrained rows (any value also re-keys the SSD checkpoint namespace), `1` turns it on for every MTP engine | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` (`CBv2MTPConfig.envConstrainedSpeculation`) | Lets constrained rows draft with MTP and verifies each committed position with the ordinary sampler under the row's grammar (accept up to the first violation; the correction and bonus tokens are sampled under the mask). A row inside a free span (`DARKBLOOM_CONSTRAINT_SPANS`) keeps the pure free-span preview instead. Native completion-tracked engines stay target-only, except GLM-5.3-Flash's page bank, whose issued contract qualifies it (`CBv2NativeExecutionContract.supportsConstrainedMTPVerification`): each committed position is sampled under the native work protocol. For Qwen4-35B-A3B either this switch or `DARKBLOOM_QWEN4_MTP_GRAMMAR` at `0` keeps constrained rows target-only; a `1` here never overrides that switch's `0`. Read when an engine is built. Forwarded by the LaunchAgent. |
| `DARKBLOOM_QWEN4_MTP_GRAMMAR` | `0`, `false`, `no` or `off` (trimmed, case-insensitive) turn it off; any other value, and unset, leave it on | on for Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) where constraint spans are on | `provider-swift/Sources/ProviderCore/Config/SDKFeatureDefaults.swift` (`applyMTPDefaults`, `qwen4GrammarMTPModelTypes`); `provider-swift/Sources/ProviderCore/Config/Qwen4KillSwitches.swift` | Qwen4-35B-A3B's grammar-aware MTP: its constrained rows (held tool-call frames, constrained answers) draft, and every verified position is sampled by the row's own constrained sampler, as `DARKBLOOM_CBV2_MTP_GRAMMAR` does for its listed builds. The default follows the model type, as the argument grammar's constraint spans do (Flash-Next's `qwen4_exp` is not covered). It is on only while neither this switch nor the shared `DARKBLOOM_CBV2_MTP_GRAMMAR` is `0`: either at `0` turns it off, and a `1` on the shared switch never overrides this one's `0`. `0` keeps those rows target-only, so a cohort holding one decodes plain, as before. Unset and `1` are the same (on for these types) and reach no other model. Read by the provider when it builds an engine, not by the SDK. The LaunchAgent forwards it at its off words only (`Qwen4KillSwitches`), and it keeps a reviewed serving profile. |
| `DARKBLOOM_STRICT_TOOL_GRAMMAR_ALL_TOOLS` | `on`, `1`, `true`, `yes` enable (trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/Inference/Tools/QwenStrictToolGrammar.swift` (`allTools`) | Also constrains the calls of requests that declare no `strict` function. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GLM_REFERENCE_TOOL_HISTORY` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/GLM5NextPromptPolicy.swift` (`referenceToolHistoryEnabled`) | GLM-5.3-Flash serves history tool-call arguments and tool schemas in shapes vLLM and the OpenAI API accept: a repeated argument key keeps its last value, a number that no JSON value holds exactly is read as a JSON value holds it, and GLM tool-call markers in argument keys and strings are text. Off refuses them as `invalid tool arguments`, `invalid tool schema` and `native delimiter in history`. Requests accepted before render identically. Read once per process; forwarded to the LaunchAgent. See [GLM-5.3-Flash](../architecture/inference.md). |
| `DARKBLOOM_QWEN_CALL_END_GUARD` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/QwenCallEndGuard.swift` (`enabled`) | Qwen 3.5-family text requests with a `required` or named `tool_choice` admit no stop token while a call frame is open, on one Mac that runs token constraints; everything else is sampled as without it. See [no end of turn inside a Qwen call frame](../architecture/inference.md#no-end-of-turn-inside-a-qwen-call-frame). Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA_ORPHAN_CALL_GUARD` | `on` (or `1`, `true`, `yes`), `strict` (trimmed, case-insensitive); unset enables it; 0 disables it | on | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaOrphanCallGuard.swift` (`mode`), `GemmaGuardedAutoConstraint.swift` | On one Mac running token constraints, Gemma 4 text `auto` requests with tools and no presence or frequency penalty refuse a tool-call close without an open call. `strict` also refuses the tool response marker except immediately after a call closes. With the schema guard and auto grammar enabled, the orphan guard protects free text and the grammar enforces frame boundaries and arguments after the opener, including parallel calls. If the grammar declines or either of those switches is off, eligible rows keep the orphan guard alone. Disabling the orphan guard leaves the auto grammar independently available. Forwarded to the LaunchAgent. |
| `DARKBLOOM_QWEN_CLOSE_OPEN_CALLS` | `0`, `off`, `false`, `no` (trimmed, case-insensitive) refuse | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolOutputLeniency.swift` (`QwenOpenCallClosurePolicy`) | A Qwen 3.5–3.8 call frame that the output ends inside, once its function is named and from a string value or between parameters, is closed when generation ends on its own (not at the token limit) and is checked like any other call. Off refuses it as `unterminated`. Text that ends inside a tag stays `unterminated`. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GPTOSS_TOOL_CALL_RECOVERY` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/GPTOSSToolCallRecovery.swift` (`enabled`) | GPT-OSS `auto` requests with tools: an answer after the loop guard ended the analysis that is a single JSON object exactly one declared tool admits, or a complete declared call frame ending an analysis that never closed, is returned as that call. Anything else is returned as before. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_LOCAL_ALLOW_TOOL_SCHEMA_METADATA` | exactly `1` enables (trimmed) | off | `provider-swift/Sources/ProviderCore/Inference/Tools/LocalToolSchemaMetadata.swift` (`current`) | Testing switch: the local API (`darkbloom start --local`) accepts tool schemas carrying the ingress repair's render marker (`x-darkbloom-original-boolean-schema`), as the coordinator forwards them, instead of refusing them. Logs a warning when on. The coordinator path is unchanged. Read once per process. |
| `DARKBLOOM_MEDIA_ON_EVERY_ROLE` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` (`everyRoleEnabled`) | Images and videos in system, assistant and tool messages are kept and placed by the model's chat template on one Mac and on GLM tensor-parallel pairs; media the template refuses or leaves without a placeholder is a 400 `media_role_not_rendered`. Off restores the family's previous media handling. Inkling and Diffusion Gemma still keep tool-result media on their native paths. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_PREFILL_DEADLINE_MODE` | exactly `off` disables; any other value enforces | `enforce` | `provider-swift/Sources/ProviderCore/Inference/Engine/PrefillDeadlineMode.swift` (`PrefillDeadlineMode.resolve`) | Prefill-deadline admission on the provider. Read only when `[backend] prefill_deadline_mode` is absent from `provider.toml`; that key takes precedence. |
| `DARKBLOOM_TTFT_ADMISSION_FIXES` | `0`, `false`, `off`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift` (`DeadlineAdmissionFixes`) | Deadline-admission estimator corrections: per-batch decode charging, anchored isolated-prefill rate, newest-observation freshness, a probe that re-measures stale isolated-prefill evidence after three refusals it explains. Off restores the previous estimators and turns that probe off too. Forwarded to the launchd provider job. |
| `DARKBLOOM_TTFT_NATIVE_PREFILL_EVIDENCE` | `0`, `false`, `off`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift` (`NativePrefillEvidence`) | GLM-5.3-Flash and native MiMo V2.6 only ([deadlines](../architecture/inference.md#deadlines)): a cold prompt of at most 4,096 tokens may raise the prefill estimate but never lower it, and the smallest prompt-size bucket (up to 1,024 tokens) no longer tightens a prompt. An idle Mac at nominal posture with no calibration cell or longer prompt in the last 120 s is priced at no less than its calibration cell, so once calibrated it takes no short-prompt recovery; a busy Mac or another posture keeps one eighth of the cell as its floor. A slower isolated short sample stays out of the published isolated and observed prefill rates. Off (or `DARKBLOOM_TTFT_ADMISSION_FIXES=0`) restores the previous estimator. Other native block engines, Diffusion Gemma included, are unchanged; ordinary non-native engines follow `DARKBLOOM_TTFT_SHORT_PREFILL_FILTER`. Forwarded to the launchd provider job. |
| `DARKBLOOM_TTFT_SHORT_PREFILL_FILTER` | `0`, `false`, `off`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift` (`ShortColdPrefillFilter`) | Ordinary (non-native-block) CBv2 engines without a reviewed deadline profile ([deadlines](../architecture/inference.md#deadlines)): a slower cold prefill sample shorter than the 512-token calibration cell (`< 512` tokens, isolated or contended) stays in its prompt-size workload bucket only and never lowers an initialized published `isolated_prefill` / `observed_prefill_tps` rate or refreshes the aggregate's 120 s clock, and the smallest (`<= 1,024` token) workload bucket no longer tightens deadline admission. Prompts of 512 tokens or more move the estimate either way. Off (or `DARKBLOOM_TTFT_ADMISSION_FIXES=0`) restores the previous estimator. Forwarded to the launchd provider job. |
| `DARKBLOOM_DECODE_RATE_IDLE_MAX_AGE_SECONDS` | a positive whole number of seconds; `0`, `false`, `off`, `no` disable (trimmed, case-insensitive); other values keep the default | `1800` | `provider-swift/Sources/ProviderCore/Inference/Performance/DecodeRateIdleAge.swift` (`DecodeRateIdleAge`) | How long an idle slot keeps publishing its decode EWMA as `observed_decode_tps`. Once nothing has run or waited on the slot since a decode sample older than this, the heartbeat omits the rate and the coordinator prices the Mac from its profile or the fleet, as after a reload; the next decode sample is published as measured. Off publishes the last rate however old, as 0.10.17 did. Not applied while the connected coordinator advertises `trust_status.coordinator_features` `decode_rate_age_decay`. Forwarded to the LaunchAgent. |
| `DARKBLOOM_TTFT_REFUSAL_PROBE` | `0`, `false`, `off`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift` (`DeadlineRefusalProbe`) | The refusal streak's idle probe alone ([deadlines](../architecture/inference.md#deadlines)): off, refusals neither count nor start a probe, and the estimator corrections stay on. Forwarded to the launchd provider job. |
| `DARKBLOOM_QWEN35_9B_PRESENCE_PENALTY` | trimmed, case-insensitive `0`, `false`, `no`, `off` drop the default; any other value keeps it | on: the model card's 1.5 | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2SamplingDefaults.swift` (`qwen35NineBKeepsCardPenalty`) | The catalog `Qwen3.5-9B`'s `presence_penalty` for a request that omits one (0.10.13; 0.10.12 had none, and its answers with `max_tokens` ≥ 8,192 ran to the limit about three times as often: 5.5 % against 1.7 %). `0` restores 0.10.12's no-penalty default. A request's own value, the coordinator's registry default included, always wins: while the registry sets `presence_penalty` for `Qwen3.5-9B`, routed requests carry it and `0` affects only local requests, so rolling routed traffic back also needs the registry value removed or set to `0`. `darkbloom start` passes it to the launchd job. |
| `DARKBLOOM_TTFT_SHAPE_WARMUP` | trimmed, case-insensitive `0`, `false`, `no`, `off` disable; `always` skips the probe | unset: probe-gated warmup | `provider-swift/Sources/ProviderCore/Inference/Performance/ModelCalibrationPolicy.swift` (`shapeWarmupMode`) | Excluded load-time [shape warmup](../architecture/inference.md#model-startup-calibration) for ordinary `EngineV2` slots: a 128-token shader-cache probe runs twice and only a cold cache runs the shape cells, within 20 seconds per engine. Trains no rate or counter. Forwarded to the LaunchAgent. |
| `DARKBLOOM_CALIBRATION_FAST_RETRY` | trimmed, case-insensitive `0`, `false`, `no`, `off` disable | on | `provider-swift/Sources/ProviderCore/Inference/Performance/ModelCalibrationPolicy.swift` (`fastRetry`) | An ordinary engine's first [calibration bootstrap](../architecture/inference.md#model-startup-calibration) that a request preempts retries on the next capacity tick that finds the Mac idle for at least 0.5 seconds, so [deadline admission](../architecture/inference.md#deadlines) gets its prefill rate soon after a burst; off restores the 30-second interruption backoff. Evidence probes and native MiMo always keep that backoff. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_CONTENDED_PREFILL_ADMISSION` | trimmed, case-insensitive `0`, `false`, `no`, `off` disable | on | `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift` (`ContendedPrefillAdmission`) | Before an ordinary engine has an isolated prefill rate (its [calibration bootstrap](../architecture/inference.md#model-startup-calibration) has not finished, and no request has prefilled alone), [deadline admission](../architecture/inference.md#deadlines) prices a request that arrives while the Mac is busy at the slot's fresh contended prefill rate (at most 120 s old). A request that cannot make its deadline is then refused at once as `deadline_unreachable` instead of queueing unprojected. An idle Mac still admits unprojected. Off restores the unprojected admission. Read once per bridge; the LaunchAgent forwards it. |
| `DARKBLOOM_TTFT_RATE_FLOOR` | trimmed, case-insensitive `0`, `false`, `no`, `off` disable; any other value is logged (without its text) and keeps the default | on | `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/DeadlineRateFloor.swift` (`DeadlineRateFloor`) | Since 0.10.25: the contended rate above only ever lifts, to the same prompt size's fresh contended rate, to one eighth of this Mac's own saved isolated reference (`prefill_reference.json`, owner-only, in the provider's folder), or else to one eighth of a shipped per-chip reference ([deadlines](../architecture/inference.md#deadlines)). Off restores 0.10.24's admission exactly and reads or writes no file. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_INKLING2_DEPTH_WARMUP` | trimmed, case-insensitive `0`, `false`, `no`, `off` disable | on | `provider-swift/Sources/ProviderCore/Inference/Performance/Inkling2DepthWarmup.swift` (`enabled`) | Inkling 2 Mini only: after its shape warm-up, every draft depth 0 to 7 runs once per load on a private engine with its own scratch paged pool (the `Inkling 2 depth warmup` log line reports cells and time); off skips it and keeps the shape cells. `DARKBLOOM_TTFT_SHAPE_WARMUP=0` skips both. See the [Inkling 2 Mini reference](inkling2-mini-support.md#prompt-contract). Read when a load warms. |
| `DARKBLOOM_INKLING2_KERNEL_LIST` | exactly `0` turns it off; unset or `1` keeps the default. Only these two values are forwarded | on | `provider-swift/Sources/ProviderCore/Inference/Models/KernelWarmup.swift` (`inkling2Key`, `preparedInsteadOfPracticeTexts`); forwarded by `LaunchAgentForwardingRegistry` | Inkling 2 Mini on an M5 Ultra: its load compiles its kernels from a list inside the executable, and they stay ready for the first answers, for 10 minutes or until another model loads. Of the practice texts before serving, only the first chunk with its short answer still runs. An M3 Ultra has a list too, recorded without the layer step it starts with now: it is used only with `DARKBLOOM_INKLING2_MIXDOWN_OUTS=0`, and the practice texts run either way. The lists were recorded and checked without saved prompts. `0`, or `DARKBLOOM_KERNEL_WARMUP=0`, keeps the texts. Read at each load. |
| `DARKBLOOM_INKLING2_MTP_CB_OPS` | a whole number of operations; `0` or less keeps MLX's default command buffers; unset or not a whole number is the default | `80` on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2CBv2.swift` (`commandBufferOperations`, `speculativeCommandBufferLimits`) | Inkling 2 Mini only: an MTP round whose rows each carry at most 8 tokens commits a Metal command buffer every N operations with no input bound, as its plain decode steps do (`DARKBLOOM_INKLING2_DECODE_CB_OPS`), instead of MLX's defaults, which commit every 40–50 operations or 40–50 MB of distinct inputs (at almost every layer for this model). Partitioning does not change results; only speed can move. `0` restores 0.10.19's behaviour. Read once per process by the SDK. Forwarded by the LaunchAgent. |
| `DARKBLOOM_PREFIX_CHECKPOINT_STRIDE` | trimmed, case-insensitive `all` or `last`, or a whole number n; `1`, `0`, a negative number, empty or any other value is `all` | `all` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/CBv2PrefixCheckpointStride.swift` (`parse`); `EngineLoopV2+HistoricalCheckpoint.swift` (`prepareHistoricalCheckpoints`) | Which prompt-chunk boundaries below a prompt's end take a complete prefix checkpoint during prefill: `all` (every chunk boundary, unchanged), `last` (only the deepest, the one a follow-up turn of the same conversation restores) or every n-th boundary as well. Every setting also keeps the fork target, the deepest boundary at or below `prefixCheckpointTargetTokens`, so prompts that share that prefix still restore it. The recurrent and the contiguous / native paged capture paths apply it; the attention-only historical path is unchanged. Read once per process by the SDK. Forwarded by the LaunchAgent. |
| `DARKBLOOM_PREFIX_CHECKPOINT_GENERATED` | trimmed, case-insensitive `1`, `true`, `yes` or `on` enable; unset, empty or any other value disables | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`terminalGeneratedCheckpoint`); `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+CheckpointIdentity.swift` (`completeCheckpointIdentity`); `SSDHybridCheckpointStore+Write.swift` (`prepareWriteJob`), `SSDHybridCheckpointStore+Maintenance.swift` (`extendReadyReceipt`), `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCacheEvidenceSequencer.swift` (`handleReady`); paired SDK #619 `CBv2TerminalGeneratedCheckpoint` (`enabled`), `EngineLoopV2+HybridPrefix.swift` (`hybridPublicationIntent`) | Opt-in terminal generated-token complete checkpoints. At a 256-token-aligned decode range end past the prompt the SDK stages a terminal checkpoint beside the prompt-retained checkpoints, and on a natural `stop`/`length` publishes the request's full confirmed token vector including the last sampled token, so the terminal position is below `tokens.count` and its 256-token block is in the chain hash. The provider writes the file, extends the registered ready-receipt hash/tag chain only when the donation's chain is longer and starts with the registered prompt hashes, and advertises only prompt-bounded anchors in `prefix_cache_ready_v2` until the coordinator can verify generated-prefix anchors; a later turn that re-renders the reply verbatim and extends the prefix restores the terminal file provider-locally. With the switch off neither side runs the new path and prompt checkpoints and receipts are unchanged. The switch is part of the complete-checkpoint numerics identity: an on value changes `numericsFingerprint`, so a switch-off process cannot restore terminal checkpoints written while it was on; unset or an off value adds nothing, leaving the parent identity byte-identical. MTP decode steps stay excluded until assistant checkpoint continuity is qualified; Qwen4 decode-vs-prefill parity and verbatim-render adoption are also unqualified, so do not enable it in serving yet. Read once per process by the SDK and at store build / sequencer construction by the provider. Forwarded by the LaunchAgent at every non-empty value |
| `DARKBLOOM_CBV2_TOPK_FIRST` | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable; any other set value disables | **on** (provider default since 0.10.20, `SDKFeatureDefaults`, process-wide); `0` restores the full sort | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/LogitsPipelineV2.swift` (`topKFirstEnabled`, `applyTopKFirst`) | A sampled row whose `top_k` is at most 1,024 takes its `top_k` largest logits and sorts only those for top-k, top-p and min-p, instead of sorting the whole vocabulary (262,144 logits for Gemma 4, about 201K for Inkling 2 Mini) at every sampled position, in plain decode and at each MTP verify position. Top-p and min-p are read against the whole row's mass, so the kept tokens are the full sort's; a token exactly on the top-p or min-p edge, or an exact tie at the k-th logit, can fall the other way. Greedy rows, rows without such a `top_k` and rows beside them keep their own filter. Measured on M5 Ultra: Gemma 4 sampled decode +1.7 % with identical greedy and seeded output; Inkling 2 Mini +1-2 %. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_CBV2_FINISHING_PROMPT_LANE` | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable; any other set value disables | **on** (provider default since 0.10.20, `SDKFeatureDefaults`, process-wide); `0` restores serialized admission | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2Contracts.swift` (`CBv2SchedulerConfig.finishingPromptsPassPartialCap`); `SchedulerV2.swift` (`plan`); `FirstTokenDeadlineAdmissionV2.swift` | While `DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS` prompts are mid-prefill (`1` by default), a waiting text prompt whose whole remainder fits the step's chunk is admitted beside them instead of waiting for all of their chunks, so a short request that arrives during a long prompt's prefill gets its first token in the next step. A waiter that would stay mid-prompt still waits, and the long prompt's first token comes later by the short prompts' share of each step. Media requests and engines on a fixed prefill chunk grid keep serialized admission; the first-token deadline projection follows the same rule. Measured on Gemma 4 (M5 Ultra): a ~1.6K-token prompt sent 2 s into a ~35K-token prefill got its first token at 0.80 s instead of 4.26 s, and the long prompt's came 1.6 % later. Greedy output can differ at near-ties when the two prompts share a step (2 of 17 greedy outputs in that bench), the same class as today's variation with arrival timing. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_CBV2_FINISHING_PROMPT_LANE_ON_GRID` | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable; any other set value disables | off | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2Contracts.swift` (`finishingPromptsClaimUnderFixedGrid`), `SchedulerV2.swift` (`admitFixedGridFinishingClaim`) | The finishing lane's counterpart under a fixed prefill chunk grid (Qwen4-35B-A3B), where the lane above does not apply. A waiting text prompt at the head of the queue whose whole remainder fits one grid cell, behind a prompt that is mid-prefill, takes the next step's cell, finishes its prompt there and gets its first token, instead of waiting for the long prompt's whole remainder. The long prompt's next cell waits one step; each long prompt is passed at most twice, one claim at a time. The short prompt is computed alone in its own cell and every prompt keeps the grid cuts it has without the claim, so it is designed to leave tokens unchanged (SDK test `CBv2FixedGridFinishingClaimTests.testTheClaimLeavesEveryPromptsCutsAsWithoutIt`). Read once per process by the SDK; forwarded to the launchd provider job. Setting it drops that Mac's reviewed serving profile (any `DARKBLOOM_CBV2_` override does). |
| `DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS` | case-insensitive `1`, `true`, `yes`, `on` enable (not trimmed); any other set value disables | **on** on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSparkDrafter.swift` (`rowBlocksFromEnvironment`) | Inkling 2 Mini only: a DSpark drafting round of several rows runs each row's draft block over its own context instead of padding every row's context to the longest. Drafts can differ across bf16 near-ties; under exact acceptance tokens cannot. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_BOUNDED_ROWS` | case-insensitive `1`, `true`, `yes`, `on` enable (not trimmed); any other set value disables | off on every chip | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSparkDrafter.swift` (`boundedRowsFromEnvironment`), `Inkling2DSparkStatePrice.swift`; limits set in `EngineV2SlotFactory.swift` | Inkling 2 Mini only: the DSpark drafter writes its queued feature rows into its context K/V once 64 wait, and admission charges a request what that state holds at most: 22,784 bytes per token plus a fixed part (about 0.3 GB with 2,048-token prompt chunks and 8 requests) instead of 122,880 bytes per token. Requests of under about 3,140 tokens (prompt and limit) are charged more. Rounds of several requests run as with `DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS`. No effect with `DARKBLOOM_INKLING2_DSPARK_CONTIGUOUS_KV`. Only drafts can differ, never tokens. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_PREP_ANY_LENGTH` | `1`, `true`, `yes`, `on` enable; anything else disables | **on** on every chip but an M3 Ultra (provider default since 0.11.3, `SDKFeatureDefaults.m5UltraOnly` and `inklingOnOtherChips`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2ProjectionFusion.swift` (`anyLengthEnabled`) | The kernel that prepares a prompt's attention projections has the number of rows compiled in, so the first prompt of each new length waited for its own compile, about 130 ms on an M5 Ultra. `1` reads it from the input's shape for steps of more than 8 rows, and one program serves every length. Outputs have the same bits; decode steps keep their kernels. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_MIXDOWN_OUTS` | `4`, `8`, `16` or `32`; any other value is as unset | **`32`** on every chip but an M5 (provider default since 0.11.3, `SDKFeatureDefaults.inklingLayerOutputsKey`); unset on an M5, which takes 8 or 16 by the size of the step | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2KernelsLayer.swift` (`mixDownOutputsOverride`) | Inkling 2 Mini only: how many outputs of its joined layer step one threadgroup computes. With 8 or 16 the step stores matrix products in threadgroup memory and reads them behind a SIMD-group barrier, an order Metal's rules do not promise; with `32` it adds up inside one SIMD group. A repair, so `DARKBLOOM_FASTER_0113=0` leaves it on; `0` takes it back. An M3 Ultra uses its kernel list (`DARKBLOOM_INKLING2_KERNEL_LIST`) only without it. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_SDPA_DIRECT` | `1`, `true`, `yes`, `on` enable; anything else disables | **on** on every chip but an M5 (provider default since 0.11.3, `SDKFeatureDefaults.inklingBeforeM5`); off on an M5 | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSpark.swift` (`sdpaDirectKVEnabled`) | Inkling 2 Mini only: the small drafter's attention loads its matrices from the cache itself instead of copying them into threadgroup memory first. Only drafts could differ, never tokens: every draft is verified exactly. A repair, so `DARKBLOOM_FASTER_0113=0` leaves it on; it does nothing without `DARKBLOOM_INKLING2_DSPARK_FUSED_KERNELS`. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_CERTIFIED_BAN` | `1`, `true`, `yes`, `on` enable; anything else disables | **on** on an M3 Ultra and an M5 Max (provider default since 0.11.3, `SDKFeatureDefaults.m3UltraOnly` and `inklingOnOtherChips`); off on other chips | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2BytesCertified.swift` (`certifiedBanEnabled`) | A greedy request with thinking off bans the thought opener by a logit bias, and its draft checks then read the full output head. `1` keeps the small certified head there: the banned token only matters if it had won, and then the exact logits of all other tokens decide in the same round. It acts only with a fixed draft count (`DARKBLOOM_INKLING_MTP_FIXED_DRAFT`). Tokens are unchanged. Any other bias keeps the full head. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_CERTIFIED_HEAD` | `0`, `false`, `no`, `off` disable; `1`, `true`, `yes`, `on` enable | on; **`0`** where the GPU has no 64-bit atomic maximum, an M1 (provider default since 0.11.3, `SDKFeatureDefaults.withoutAtomicMaximum64`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2BytesCertified.swift` (`parseCertifiedEnabled`) | Inkling 2 Mini only: a small output head finds each greedy token and proves it equal to the full output layer's. `0` runs the full layer, as before 0.11.0; tokens are unchanged. Apple's compiler refuses to build the head's GPU programs for an M1, so `1` is not for such a Mac. `DARKBLOOM_FASTER_0113=0` does not change it. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_ADAPTIVE_DEPTH` | `1`, `true`, `yes`, `on` enable; `0`, `false`, `no`, `off` disable | **on** on an M5 Ultra, an M5 Max and an M3 Ultra (provider default since 0.11.3, `SDKFeatureDefaults.inklingFixedCount`); off on other chips | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/CBv2MTPDepthController.swift` (`CBv2MTPFastAdaptiveConfig`) | Inkling 2 Mini only: with a fixed draft count, each request drafts fewer when its drafts are turned down. No other model's drafter follows it (`followsInklingAdaptiveDepth`). Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_BITS` | one of the listed numbers; any other value is the default | `6` on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSpark.swift` | Inkling 2 Mini only: bits of the drafter's block (`4`, `5`, `6`, `8`, `16`). Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_ATTN_BITS` | one of the listed numbers; any other value is the default | `8` on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSpark.swift` | Inkling 2 Mini only: bits of the drafter's attention (`4`, `6`, `8`, `16`). Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_BASE_BITS` | one of the listed numbers; any other value is the default | `6` on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSpark.swift` | Inkling 2 Mini only: bits of the drafter's base head while `DARKBLOOM_INKLING2_DSPARK_APPROX_BASE` is on (`4`, `6`, `8`, `16`). Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_FOLD_BITS` | one of the listed numbers; any other value is the default | `4` on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSpark.swift` | Inkling 2 Mini only: bits of the drafter's folded head (`2`, `4`, `8`, `16`). Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_APPROX_BASE` | `1`, `true`, `yes`, `on` enable; any other value disables | **on** on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSpark.swift` | Inkling 2 Mini only: the drafter's base head in fewer bits. Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_CTX_Q8` | `1`, `true`, `yes`, `on` enable; any other value disables | **on** on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSpark.swift` | Inkling 2 Mini only: the drafter's context projection in 8 bits. Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_FUSED_KERNELS` | `1`, `true`, `yes`, `on` enable; any other value disables | **on** on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSpark.swift` | Inkling 2 Mini only: the drafter's layers in fused kernels. Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_LAST_TRIM` | `1`, `true`, `yes`, `on` enable; any other value disables | **on** on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSpark.swift` | Inkling 2 Mini only: the drafter's last layer computes only the rows it needs. Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_SHORTLIST` | `1`, `true`, `yes`, `on` enable; any other value disables | **on** on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSparkShortlist.swift` | Inkling 2 Mini only: the drafter scores a short list of words first. Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_DSPARK_EARLY_CTX` | `1`, `true`, `yes`, `on` enable; any other value disables | **on** on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2DSparkDrafter.swift` (`earlyContextSubmitEnabled`) | Inkling 2 Mini only: the drafter's context goes to the GPU before its block is built. Answers do not change; every draft is verified exactly. Read once per process by the SDK. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_LAYER_SUBMIT` | `1`, `true`, `yes`, `on` (trimmed, any case) enable; anything else disables | **on** on every chip (provider default since 0.11.3, `SDKFeatureDefaults.inklingDrafterSettings`) | `provider-swift/Sources/ProviderCore/Inference/MTP/InklingLayerSubmission.swift` | Inkling 2 only: its engine submits each decode step every attention layer (stride 1) while the host builds the rest. No other engine of the process gets it; a set `DARKBLOOM_CBV2_LAYER_SUBMIT` wins. Answers do not change. Read when the model loads. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING2_LOSSLESS_CODEC` | `1`, `true`, `yes`, `on` enable; anything else disables | off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2Kernels.swift` (`losslessCodecEnabled`) | Inkling 2 Mini only: packs weights without loss, checked bit for bit while they are built. The next six only act with it; `0` turns all of them off. |
| `DARKBLOOM_INKLING2_PACKED_TILES_ONLY` | `1`, `true`, `yes`, `on` enable; anything else disables | off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2BytesProjection.swift` (`tilesOnlyRequested`) | Keeps the attention weights packed as tiles only (972 MB beside the weights), built while the model loads and counted in its memory. |
| `DARKBLOOM_INKLING2_PREFILL_UNEMBED` | `0`, `false`, `no`, `off` disable | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2BytesProjection.swift` (`prefillUnembedRequested`) | `0` leaves the output layer unpacked (692 MB less). |
| `DARKBLOOM_INKLING2_EXPERT_WTILE_UP` | `0`, `false`, `no`, `off` disable | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2NVFP4Scales5.swift` (`tileUpEnabled`) | `0` leaves the experts' up weights as they are. |
| `DARKBLOOM_INKLING2_EXPERT_WTILE_DOWN` | `0`, `false`, `no`, `off` disable | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2NVFP4Scales5.swift` (`downEnabled`) | `0` leaves the experts' down weights as they are. |
| `DARKBLOOM_INKLING2_DEC_BITREV` | `0`, `1` or `2`; `false`, `no`, `off` are `0` | `1` | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2NVFP4Scales5.swift` (`bitrevMode`) | How the experts' packed weights are turned for decoding; `0` leaves them as they are. |
| `DARKBLOOM_INKLING2_MX_PLANE` | `0`, `false`, `no`, `off` disable | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Inkling2/Inkling2NVFP4Scales5.swift` (`Inkling2MXPlane`) | `0` leaves MXFP8 experts' weights as they are. |
| `DARKBLOOM_INKLING_MTP_MAX_DRAFT` | a whole number, clamped to 1 to 7 (surrounding whitespace ignored); other values keep the default and log a warning | `7` | `provider-swift/Sources/ProviderCore/Inference/MTP/Inkling2MTPProfilePolicy.swift` (`maxDraftTokens`) | Inkling 2 Mini only: the most drafts one DSpark round may propose. The adaptive depth policy still picks each round's depth at or below it, down to plain decode, and the verify envelope follows the cap (8 rows × (cap + 1)). Every draft is verified exactly, so tokens are unchanged; only how much a round tries changes. The load warm-up still runs depths 0 to 7. Read when the model loads. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_MTP_FIXED_DRAFT` | a whole number 1 to 7, at most `DARKBLOOM_INKLING_MTP_MAX_DRAFT`; blank or `0` is off; other values are ignored with a warning | `7` on an M5 Ultra, an M5 Max and an M3 Ultra (provider default since 0.11.3, `SDKFeatureDefaults.inklingFixedCount`); on other chips off, and measured time picks the count | `provider-swift/Sources/ProviderCore/Inference/MTP/Inkling2MTPProfilePolicy.swift` (`fixedDraftTokens`); `EngineV2SlotFactory.swift` | Inkling 2 only: every MTP round proposes this many drafts instead of the depth the adaptive policy picks. Tokens are unaffected (every draft is verified exactly). Read when the slot is built; the LaunchAgent forwards it. |
| `DARKBLOOM_INKLING_MTP_COUPLED` | `1`, `true`, `yes`, `on` enable; `0`, `false`, `no`, `off` disable (trimmed, case-insensitive); other values keep the default | off | `provider-swift/Sources/ProviderCore/Inference/MTP/Inkling2MTPProfilePolicy.swift` (`coupledProposals`) | Inkling 2 Mini's served identities only (`Inkling2ModelIdentity.servedModelIDs`): coupled drafting (SDK `CBv2MTPConfig.coupledProposals`). A sampled row under exact acceptance proposes the keyed race its verify draw runs at each output index, instead of the draft's argmax. Output is unchanged, because exact acceptance emits only the target's own draws; only acceptance, and so speed, can move. Greedy rows, rows in a grammar and typical acceptance are unaffected. The `engine_v2: … MTP coupled drafting on` log line reports it. Read when the model loads. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA4_MTP_COUPLED` | `1`, `true`, `yes`, `on` enable; `0`, `false`, `no`, `off` disable (trimmed, case-insensitive); other values keep the default | off (`Gemma4MTPCoupledPolicy.coupledByDefault`) | `provider-swift/Sources/ProviderCore/Inference/MTP/Gemma4MTPCoupledPolicy.swift` (`coupledProposals`) | Gemma 4's MTP drafter only (`Gemma4CBv2MTPDrafter`, which adopts the SDK's `CBv2MTPCoupledStepDrafter`): coupled drafting (SDK `CBv2MTPConfig.coupledProposals`). A sampled row under exact acceptance proposes the keyed race its verify draw runs at each output index, instead of the draft's argmax. Output is unchanged, because exact acceptance emits only the target's own draws; only acceptance, and so speed, can move. Greedy rows, rows in a grammar and typical acceptance are unaffected. The `engine_v2: … MTP coupled drafting on` log line reports it. Read when the model loads. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/InklingToolHeartbeatHold.swift` (`InklingToolHeartbeatHold.enabled`) | An Inkling 2 request that declares tools (with `tool_choice` other than `none`) holds the empty answer delta it sends when it starts withholding its reasoning until its first call or answer byte, so a call refused before anything left can still be sent to another Mac. The hold ends 2 s before the request's first-content deadline, or 8 s after the stream starts when it has none; the delta then goes out as before. Off sends it at once, as in 0.10.19. Forwarded to the launchd job. |
| `DARKBLOOM_INKLING_AUTO_CALL_CHECK` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingAutoCallCheck.swift` (`InklingAutoCallCheck.enabled`) | An Inkling 2 `tool_choice` `auto` call is checked like a `strict` one until the response starts: a call to a function the request did not declare, or with arguments the declared schema refuses, is refused as model noncompliance (422 `tool_noncompliance`) while nothing has left, so Darkbloom can retry the request on another Mac. Once the response has started, calls leave as generated, as before. With `DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD` on (the default), the empty delta of a withheld thought does not start it. Off returns every `auto` call as generated, as in 0.10.19. Forwarded to the launchd job. |
| `DARKBLOOM_INKLING_VALIDATE_EVERY_AUTO_CALL` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingAutoCallCheck.swift` (`InklingAutoCallCheck.everyCallEnabled`), `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintValidation.swift` (`evaluateJSONSchema`, `InklingReferenceWork`) | Requires `DARKBLOOM_INKLING_AUTO_CALL_CHECK` on. Checks every complete Inkling 2 `tool_choice` `auto` call even after reasoning or an earlier call has left, using captured original tool declarations when present (falling back to rendered declarations), and asserts string `format` and non-literal `pattern`; a violation after output starts ends the stream with an error, and the optional `auto` tool grammar and pre-output retry can use those captured declarations. Unlike ordinary tri-state validation (depth limit 32, fail-open when undecided), this check enforces a 12-level structural nesting depth limit (`depth > 12`; plain local `$ref` alias chains without asserting siblings do not consume structural depth, up to 32 hops) and a 20,000-node evaluation budget per call (`QwenStrictToolSchema.maximumInlinedNodes`): exceeding either bound or hitting an unresolved `$ref` fails closed and refuses the call as a schema violation whenever the verdict remains undecided (unless another decisively passing `anyOf` branch settles the union). Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_INKLING_TOOL_REASONING_HOLD` | `1`, `true`, `yes`, `on` enable (trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/Inference/Streaming/InklingToolReasoningHold.swift` (`InklingToolReasoningHold.enabled`) | An Inkling 2 `tool_choice` `auto` request that declares tools and shows its reasoning holds its thought until its first call or answer byte, so the thought does not start the response and a call that `DARKBLOOM_INKLING_AUTO_CALL_CHECK` refuses leaves nothing sent; Darkbloom can then retry the request on another Mac. The held thought then leaves in one piece, just before the call or answer. The hold ends 4 s before the request's first-content deadline, or 8 s after the stream starts, whichever is sooner; the thought then streams on as before. Coordinator requests only; requests with logprobs, with reasoning withheld, forced or no tool choice are unchanged. Off by default (measured: about +3 s median / +8 s p95 to the first visible chunk, no breaking call refused); unset or any other value streams the thought at once, as in 0.10.20. Forwarded to the launchd job. |
| `DARKBLOOM_LAB_REASONING_HOLD_LOCAL` | exactly `1` enables; anything else, or unset, is off | off | `provider-swift/Sources/ProviderCore/Inference/Streaming/InklingToolReasoningHold.swift` (`InklingToolReasoningHold.labLocal`) | Dev-channel builds only; prod and staging builds never honour it. A measurement seam: a local, loopback request holds its visible Inkling 2 thought as a coordinator request does (`DARKBLOOM_INKLING_TOOL_REASONING_HOLD`, which is off by default and must be set on too), so the hold can be measured on a local server. Nothing else changes. Not forwarded to the launchd job. |
| `DARKBLOOM_INKLING_AUTO_CALL_RETRY` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingAutoCallRetry.swift` (`InklingAutoCallRetry.enabled`); applied in `MultiModelBatchSchedulerEngine.streamChatCompletion` | An Inkling 2 `tool_choice` `auto` request whose call is refused before any of its response left (422 `tool_noncompliance`: a frame that does not parse, an undeclared function, arguments its schema refuses; see `DARKBLOOM_INKLING_AUTO_CALL_CHECK`) is served once more on the same Mac instead of being sent to another: the same prompt, as `tool_choice` `required` over its declared tools, so the sampler frames the call (`DARKBLOOM_INKLING_FORCED_TOOLS`). The response and its usage are the retry's alone (prompt, completion and cached tokens, calls); the refused attempt's row is released first and its tokens are not billed, as on a retry on another Mac. Only the withheld-thought heartbeat (an empty delta) can have left before. A retry that cannot start (no forced framing for the schemas, the refused row still holding its slot after 5 s, the first-content deadline, a full Mac) leaves the first refusal, so the coordinator fails over as before; a retry is never retried. Only for requests with declared tools and no `logprobs`, media or JSON `response_format`, on one Mac's engine. A retry is recorded as the `tool_constraint_retry` operation. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA_AUTO_CALL_RETRY` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive); unset and other values enable | on | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaAutoCallRetry.swift` (`GemmaAutoCallRetry.enabled`); applied in `MultiModelBatchSchedulerEngine.streamChatCompletion` | A Gemma 4 (`gemma4`, `gemma4_text`) `tool_choice` `auto` request whose call is refused before any of its response left (422 `tool_noncompliance`; see `DARKBLOOM_GEMMA_AUTO_CALL_CHECK`) is served once more on the same Mac instead of being sent to another: the same prompt, as `tool_choice` `required` over its declared tools, so Gemma's tool grammar holds the call to a declared function and its schema. The response and its usage are the retry's alone, as for `DARKBLOOM_INKLING_AUTO_CALL_RETRY`, whose machinery it shares. A retry that cannot start (no compiled form of the schemas, the refused row still holding its slot after 5 s, the first-content deadline, a full Mac) leaves the first refusal, so the coordinator fails over as before; a retry is never retried. Only with the auto-call check on, for requests with declared tools and no `logprobs`, media or JSON `response_format`, on one Mac's engine. On default Gemma 4 settings it starts only with `DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT` on. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA_GRAMMAR_TEXT` | on unless `0`, `off`, `false`, `no` (trimmed, case-insensitive) since 0.11.0 (TC), so the default-on `auto` call grammar can write multi-line strings | on | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaGrammarText.swift` (`GemmaGrammarText.enabled`); applied in `GemmaByteNFABuilder.utf8StringContent` | The text a Gemma 4 call grammar may write in a free string argument. Off (as in 0.10.25), printable ASCII except `<` and other valid UTF-8 only: a grammar-held call cannot write a line break, a tab or `<`, though the caller's schema allows them. That grammar holds every forced Gemma 4 call (`tool_choice` `required` or a named function) from its first token, the same-Mac grammar retry (`DARKBLOOM_GEMMA_AUTO_CALL_RETRY`) and the opt-in `auto` call grammar (`DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR`), and this one switch sets all three. On, a free string may also hold tab, line feed and carriage return, and `<` wherever it does not spell one of the parser's six structural markers (the string quote, the older escape quote, the two tool-call tags and the two older function-call tags) or any Gemma 4 added token's spelling (the thought channel, turns, end of text and the rest) or the older end-of-turn tag, so a string can never close early, open call structure or spell framing from its text. No special token other than the closing quote can be written inside a string. Such text (a structural marker or an added token's spelling, as in the JSON answer path) stays unwritable on the grammar path. The other control bytes (0x00-0x08, 0x0B, 0x0C, 0x0E-0x1F) and DEL stay refused: a value holding one stays unwritable under the grammar, and a retry then keeps today's path. The grammar only narrows what the model writes; nothing is filled in. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA_FORMAT_RESAMPLE` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaFormatResample.swift` (`GemmaFormatResample.enabled`); applied in `MultiModelBatchSchedulerEngine.streamChatCompletion` | A Gemma 4 (`gemma4`, `gemma4_text`) `tool_choice` `auto` request whose call is refused before any of its response left for its `format` or `pattern` checks alone (`DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS`) is served once more on the same Mac, as sent: the same prompt, tools and tool choice and the caller's sampling settings, so the model draws again; no grammar holds a format, so `DARKBLOOM_GEMMA_AUTO_CALL_RETRY` cannot serve it. The new call is checked again and its thought held again; a second refusal ends the response with that refusal, so the coordinator tries another Mac as before, and a resample is never retried. Nothing of the refused attempt leaves, its output is never logged, and the response and its usage are the resample's alone. Skipped when a fresh draw would repeat the refused one: temperature 0 or `top_k` 1 after the model's defaults, or a `seed`. It starts only within 4 seconds of the first attempt's start, so with the Gemma hold's 5-second cap the exchange ends within 9 seconds, and only while its held thought still has 2 seconds before the hold would release for the first-content deadline. Only a schema refusal its checks found for `format` or `pattern` alone, each check deciding afresh. Only when the declared tools have no compiled form, without `logprobs`, media or a JSON `response_format`, on one Mac's engine. Each resample emits a count event (`tool_call_resample`) that, in this release, is dropped on the Mac: client telemetry is disabled, so nothing is counted or sent. On default Gemma 4 settings it starts only with `DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT` on. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaRetryBesideLoopExit.swift` (`GemmaRetryBesideLoopExit.enabled`); applied in `MultiModelBatchSchedulerEngine.streamChatCompletion` | A Gemma 4 (`gemma4`, `gemma4_text`) same-Mac retry of a refused `auto` call (`DARKBLOOM_GEMMA_AUTO_CALL_RETRY`, `DARKBLOOM_GEMMA_FORMAT_RESAMPLE`, `DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY`) starts only for a request that cannot take the loop exit (the loop guard's continuation after a repeating thought, `DARKBLOOM_LOOP_EXIT_THINKING`). On default settings every Gemma 4 `auto` tool request can take it, so without this switch none of those retries starts and a refused call goes to another Mac. With this switch on, up to three retries can run beside the loop exit: the grammar retry (on by default) and, each with its own switch on, the format resample and the chosen-tool retry; this switch alone starts no retry whose own switch is off. A refused Gemma 4 `auto` call is then retried on this Mac only when the loop exit has not fired for that request; once the exit fired, the call comes from its continuation, and a refusal of it goes to another Mac, as without the switch. The first attempt is served exactly as without the switch. With it on, a same-Mac resample runs without the loop exit: a loop in its thought ends as `length`, so a response never joins the exit's continuation and a retry. Each retry keeps its own switch and conditions. Nothing is logged or counted beyond what each retry already logs. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaChosenToolRetry.swift` (`GemmaChosenToolRetry.enabled`); applied in `MultiModelBatchSchedulerEngine.streamChatCompletion` | A Gemma 4 (`gemma4`, `gemma4_text`) `tool_choice` `auto` request whose one call, to a declared function, is refused before any of its response left for a schema miss other than `format` or `pattern` alone (an undeclared key, a value of another type, a missing required key) is served once more on the same Mac when its declared tools as a whole have no compiled form (so `DARKBLOOM_GEMMA_AUTO_CALL_RETRY` cannot serve it): the same prompt, rendered exactly as before with no added instruction, with the sampler's grammar built from that function's schema alone, so the call can name only it and write only arguments its schema takes. Where the grammar cannot hold that schema as written, it holds its widened schema (as for forced calls), and the call leaves whole and is checked against the schema as sent before anything has left (see `DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS`). The whole response is generated again; the call is checked again, a second refusal ends the response with that refusal, and a retry is never retried. Nothing of the refused attempt leaves; the response and its usage are the retry's alone. The retry calls the chosen function although the request asked for `auto`. It starts within the bounds of `DARKBLOOM_GEMMA_FORMAT_RESAMPLE` (4 seconds after the first attempt; 2 seconds of hold before the first-content deadline release). Without `logprobs`, media or a JSON `response_format`, on one Mac's engine. Each retry emits a count event (`tool_call_chosen_retry`, never the function's name) that, in this release, is dropped on the Mac: client telemetry is disabled, so nothing is counted or sent. On default Gemma 4 settings it starts only with `DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT` on. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA_AUTO_CALL_CHECK` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaAutoCallCheck.swift` (`GemmaAutoCallCheck.enabled`) | A Gemma 4 (`gemma4`, `gemma4_text`) `tool_choice` `auto` call is checked like a `strict` one until the response starts: a call with arguments the declared schema refuses (a missing `required` argument, an undeclared one, a value of another type) is refused as model noncompliance (422 `tool_noncompliance`) while nothing has left, so Darkbloom can retry the request on another Mac. So that a call can still be refused, the request's `auto` calls leave whole when generation ends instead of streaming while they are written ([streamed auto tool calls](../architecture/inference.md#streamed-auto-tool-calls)). Once the response has started (an answer or reasoning left), calls leave as generated, as before. Off streams every `auto` call and returns it as generated, as in 0.10.19. Forwarded to the launchd job. |
| `DARKBLOOM_TOOL_CALL_SCHEMA_GUARD` | on unless `0`, `off`, `false`, `no` (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolCallSchemaGuard.swift` (`ToolCallSchemaGuard`); applied in `MultiModelBatchSchedulerEngine` (complete calls), `NativeToolStreamRouter.publishWhole`, `ToolChoicePromptPolicy.Prepared.returnsAutoCallsAsGenerated`, `ToolStreamPreparation` | Since 0.11.0 (TC): no tool call of any model leaves with arguments OpenRouter's tool-call validator (`@cfworker/json-schema`, Draft 7, against the request's own `parameters`) would count as a schema mismatch. Every call is checked against the declaration as received, formats (however long the value) and patterns asserted, whether or not the response started and whether or not the function is `strict`. A failing call is repaired where that keeps its meaning (an undeclared key under `additionalProperties: false` or a `null` for an optional key left out, a string spelling exactly the declared literal read as it, a unique case-insensitive enum match, a lone value wrapped where only an array is declared, a repeated key read as a JSON parser reads it, a `null` where only OpenAPI `nullable` admitted it on a string read as the empty string); otherwise it is refused (422 `tool_noncompliance`, same-Mac retry or coordinator failover) while nothing of the response has left, and dropped after (the response finishes with the calls that passed). `auto` calls (except covered Qwen4 calls under `DARKBLOOM_QWEN4_STREAM_TOOL_CALLS`), prompt-forced Qwen 3.5 calls and GLM-5.3-Flash's calls (no sampler grammar holds them) leave whole once checked, never as unchecked fragments (`ToolCallExposure`, `Reason.checkedWhole`). The call grammars under it (Gemma 4's, `auto` and forced; the Qwen strict grammar of Qwen 3.5/4 and Nemotron) also spell what the check asserts, so invalid arguments cannot be sampled: every `format` OpenRouter's validator knows but `regex`, as an automaton within its reading (`ToolStringFormat`; `email` and `hostname` leave their length limits to the check), (a `uri` starts with a common scheme, so a bare host is steered to `https://…` instead of held in a scheme), and an integer's `minimum`, `maximum` and exclusive bounds exactly. A value spelled this way takes only a shortest way to its end after 256 bytes (Qwen). Counted per model, cause and action on `/metrics` (`darkbloom_tool_call_schema_failures_total`) and as `tool_call_schema_guard` telemetry. `0` restores calls as generated after the response started, `strict` calls as generated, and streamed `auto` fragments. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_TOOL_ARGS_DRAFT7_NULLABLE` | unset: `gemma4,gemma4_text,qwen4_moe,qwen4_moe_text,qwen4_exp,qwen4_exp_text`; an on word or `all`: every model type; an off word or `none`: none; otherwise a comma-separated list of `model_type`s | Gemma 4 and Qwen4 | `ToolCallSchemaGuard.readsDraft7Nullable`; `ToolConstraintSchemaCompiler.draft7Nullable`; `ToolConstraintValidation.draft7Nullable` | The model types whose tool-call checks and call grammars (Gemma 4's, Qwen4's strict argument grammar) read `nullable` as Draft 7 does: `{"type":"string","nullable":true}` admits no `null` (OpenRouter's validator refuses it); a `type` list with `"null"`, an `anyOf` with `{"type":"null"}` and an enum holding `null` still admit it. List a type only where the coordinator forwards the caller's own declarations (`EIGENINFERENCE_FORWARD_ORIGINAL_TOOL_SCHEMAS`, which lists Gemma 4 and Qwen4 by default): its repair folds `["X","null"]` into `nullable`. Response formats keep reading `nullable`. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA_TOOL_SCHEMA_REFUSAL` | on unless `0`, `off`, `false`, `no` (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/Gemma4UnsupportedToolSchema.swift`; applied in `ProviderPromptContractPipeline` | A Gemma 4 (`gemma4`, `gemma4_text`) text prompt that fails to render because of a declared tool's `parameters` is refused as an unsupported tool schema: 422 `tool_schema_unsupported` on the local API, and refusal reason `invalid_tool_schema` beside the `template_render` failure sent to the coordinator. This happens to a schema past the repair's work bound (100,000 nodes a request) that also has a shape the template cannot print. The failed prompt is rendered once more without the schemas to establish the cause; any other failure keeps its error. `0` reports every case as a template failure. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA_HELD_START_AT_LIMIT_TEXT` | on unless `0`, `off`, `false`, `no` (trimmed, case-insensitive) | on | SDK `Libraries/MLXLMCommon/Tool/ToolParserFixes.swift` (`GemmaHeldStartAtLimit`); applied in `ToolCallProcessor.finishGemmaFrameAtLimit` | A Gemma 4 answer the token limit cut right after a held proper prefix of a start tag (`<|`, `<|tool_c`, `<start_`) keeps that prefix as text and counts no cut or failed call (Gemma 4 writes `<|tool_call>` as one special token, so the prefix opened no frame). `0` restores settling it as a call the limit cut (its text dropped). SDK-read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR` | unset or `1`, `on`, `true`, `yes` enable; other values disable | on | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaAutoToolConstraint.swift`, `GemmaGuardedAutoConstraint.swift` (`MultiModelBatchSchedulerEngine.gemmaAutoConstraint`) | For Gemma 4 text `auto` requests, the sampler constrains the name and arguments after the tool-call opener. Under the schema guard it compiles the received declarations with Draft 7 null semantics, widening where necessary. The guard checks remaining assertions such as patterns. Media, logprobs, client stops, JSON response formats, unverified tokenizers and unsupported engines decline the grammar. The grammar never closes a call early for the budget. With orphan protection active, thought and answer spans retain the marker restrictions above; loop detection and exit-thinking continuations keep both policies. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_TOOL_CONSTRAINT_MASKS` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintMasks.swift` (`ToolConstraintMasks`); applied in `GemmaToolCallTokenConstraint`, `GemmaNoToolTokenConstraint` and `Qwen4NativeToolConstraint` (`maskCacheKey`, `allowsChainedDecode`) | The forced and no-tool call grammars: Gemma 4 `tool_choice` `required` or a named function, Gemma 4 `none` with tools declared, and a Qwen4 forced call on its native framing. Off (as in 0.10.25), each such row rebuilds its mask from the whole vocabulary every step, and the batch it decodes in loses pipelined (chained) decode. On, a row reuses the sampler's mask for a grammar state it has already masked (the SDK's per-row mask cache: bounded, kept only for the same request, freed with it), and the batch keeps chained decode. The allowed tokens are unchanged: equal keys give equal sets, and looking a set up creates no grammar state (the forced grammar prepares a state when a token is confirmed into it). With the switch on, a forced call may do bounded extra preparation near the end of its token budget: at most one per state visited, all inside that one request and freed with it. Output is unchanged. A forced row wrapped by its stop sequences is served as before (a known gap). A measurement arm. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA_FORCED_CALL_SCAN` | `0` disables | on | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaToolCallTokenConstraint.swift` (`GemmaForcedCallScan`, `scannedEnvelopeUnlocked`) | A Gemma 4 tool call held to its declaration works out its allowed tokens from one pass over the vocabulary per grammar state, sharing byte transitions. `0` walks every token by itself in forced calls (`tool_choice` `required` or a named function) and for some states of automatic ones; the first `<` in a forced call's text field can then hold one engine step past the 30-second watchdog, which ends every request of the model. The allowed tokens are the same either way. Forwarded to the LaunchAgent. |
| `DARKBLOOM_TOOL_INTEGER_RANGES` | `0`, `off`, `false` or `no` disables | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolIntegerRanges.swift` (`ToolStringFormatAutomaton.integers`) | The grammar of a tool call spells a declared integer range (`minimum`, `maximum`) with an automaton whose construction shares the suffixes any digit may follow. An off word restores the construction that doubles per digit: the first request with a range open on one side, such as `minimum: 0`, then waits about 6 seconds, and other requests with tools wait with it. The admitted integers are the same either way. Forwarded to the LaunchAgent. |
| `DARKBLOOM_QWEN4_AUTO_CALL_CHECK` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/Qwen4AutoCallCheck.swift` (`Qwen4AutoCallCheck.enabled`) | A Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) `tool_choice` `auto` call is checked like a `strict` one until the response starts: a call whose arguments the declared schema refuses (including an assertion the sampler's grammar cannot spell, such as `pattern`, `format` or `minimum`) is refused as model noncompliance (422 `tool_noncompliance`) while nothing has left, so it can be served once more on this Mac (`DARKBLOOM_QWEN4_AUTO_CALL_RETRY`) or by Darkbloom on another Mac. Qwen4's calls leave whole when generation ends, unless they stream while they are generated (`DARKBLOOM_QWEN4_STREAM_TOOL_CALLS`), so the check moves no byte of a held call. Once the response has started (reasoning or an answer left), calls leave as generated, as before. Off returns every Qwen4 `auto` call as generated, as in 0.10.24. A reviewed Qwen4 kill switch: the launchd job carries only its off word. |
| `DARKBLOOM_QWEN4_AUTO_CALL_RETRY` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive); unset and other values enable | on | `provider-swift/Sources/ProviderCore/Inference/Tools/Qwen4AutoCallRetry.swift` (`Qwen4AutoCallRetry.enabled`) | A Qwen4-35B-A3B `tool_choice` `auto` request whose call is refused before any of its response left (see `DARKBLOOM_QWEN4_AUTO_CALL_CHECK`) is served once more on the same Mac: the same prompt, as `tool_choice` `required` over its declared tools, so Qwen4's forced-call constraint frames the call. That constraint cannot spell `pattern`, `format` or `minimum` either, so a retry of such a call can fail again. The response and its usage are the retry's alone, as for `DARKBLOOM_GEMMA_AUTO_CALL_RETRY`, whose machinery it shares. A retry that cannot start (no compiled form of the schemas, the refused row still holding its slot, the first-content deadline) leaves the first refusal, so the coordinator fails over as before; a retry is never retried. Only with the auto-call check on, for requests with declared tools and no `logprobs`, media or JSON `response_format`, on one Mac's engine. Read once per process. A reviewed Qwen4 kill switch: the launchd job carries only its off word. |
| `DARKBLOOM_QWEN4_STREAM_TOOL_CALLS` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/Qwen4StreamedCallCoverage.swift` (`Qwen4StreamedCallCoverage`), `Qwen4StreamedCalls.swift`, `QwenStrictToolReplay.swift` | Since 0.11.2: a Qwen4 `tool_choice` `auto` call leaves while it is generated, name first and then argument fragments, when its tool is covered. Covered means that every call the sampler's call grammar can write for it satisfies the caller's declaration as OpenRouter's validator reads it: objects with declared properties, strings, string `enum`s, booleans, numbers, integers (whole-number bounds on a top-level parameter only) and arrays of these with at most 16 `minItems`/`maxItems`. Any other keyword, type or shape (`pattern`, lengths, `format`, bounds elsewhere, unions, `$ref`, `const`, `nullable`, open nested objects) holds that tool's calls until each is complete and checked. Every call is held for a client that does not stream, a request with stop strings, media, an output limit under 4,096 tokens, or no original declarations, and with `DARKBLOOM_TOOL_CALL_SCHEMA_GUARD` or `DARKBLOOM_TTFT_STREAM_TOOL_CALLS` off. A call streams only while the grammar, read again over the generated text, holds the very frame the parser opened. Its end leaves only after the whole call passes the schema guard and equals the call a held response would send; one that does not, or that a cancel or an engine failure stops, is never closed and the response ends in an error. A call the token limit cuts is left open and the response finishes `length`. Counted on `/metrics` (`darkbloom_qwen4_tool_calls_total`, by outcome and reason) and as `qwen4_tool_call_*` telemetry, never with content. Off holds every call, as in 0.11.0. Read once per process. A reviewed Qwen4 kill switch: the launchd job carries only its off word. |
| `DARKBLOOM_COORDINATOR_TOOL_NULL_COMPAT` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/ChatTemplateFixes.swift` (`CoordinatorToolNulls`) | Match the coordinator's v9/v10 shared prompt rendering by omitting literal JSON nulls from tool schemas and historical call arguments. Off restores local null rendering on that path. Caller validation, local requests and native templates are unchanged. Read once per process and forwarded to launchd. |
| `DARKBLOOM_TOOL_ARGUMENT_NULLS` | `1`, `true`, `yes`, `on` enable for every model (trimmed, case-insensitive); any other value disables for every model; unset or blank: on for Qwen 3.6 (`qwen3.6-35b-a3b`, `qwen3.6-35b-a3b-vl-mtp-mxfp8`), Qwen 3.5 35B (`qwen3.5-35b-a3b`) and Qwen 3.5 9B (`Qwen3.5-9B`; the id is matched lowercase), off for every other model | Qwen 3.6, Qwen 3.5 35B, Qwen 3.5 9B: on; other models: off | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolArgumentSchemas.swift` (`ToolArgumentNulls.isOn(forModel:)`, `ToolArgumentSchemas.parserSpecs`) | The tool declarations a text call parser reads arguments with write a JSON `null` inside a schema (`enum: [null]`, `const: null`) as null. Off, the SDK's reader takes such a value as a string, so a parameter that admits only null keeps a model's `null` as the text `"null"` and the call breaks the caller's schema (seen on Qwen 3.6's XML calls). A parameter whose schema lists the string `"null"` as an `enum` or `const` value keeps its declaration as written, so a call's `null` there stays that string; when that listing is reached through a `$ref`, the whole tool keeps its declarations as written. A null admitted by type (`type: ["string", "null"]`, `nullable: true`) reads `null` as null either way. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_TOOL_ARGUMENT_FORMATS` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/CfworkerFormat.swift` (`CfworkerFormat`), `ToolConstraintValidation.swift` (`checksFormats`, `formatAssertionSatisfied`) | The tool-call check (`DARKBLOOM_GEMMA_AUTO_CALL_CHECK`, `strict` calls, forced calls' withheld checks, the declaration tally) also asserts a string argument's JSON Schema `format` exactly as OpenRouter's tool-call validator does: `@cfworker/json-schema`'s `format.ts`, ported line for line, in linear time. That covers `date`, `time`, `date-time`, `duration`, `uri`, `uri-reference`, `uri-template`, `url`, `email`, `hostname`, `ipv4`, `ipv6`, `uuid`, `json-pointer`, `json-pointer-uri-fragment` and `relative-json-pointer`. For example, `time` needs a zone, an offset needs its colon, and `url` refuses private IPv4 hosts. The port matched format.ts on 707,000 seeded inputs. `regex`, any other format, and a value over 4 KiB stay unasserted. A call whose argument OpenRouter would count as a schema mismatch for its format is refused while nothing has left, so Darkbloom can retry it on another Mac. No grammar holds values to a format, so this is a post-check only. Off (the default), `format` is never asserted. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_TOOL_PATTERN_REGEX` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/JSPatternRegex.swift` (`JSPatternRegex`), `ToolConstraintValidation.swift` (`patternAssertionSatisfied`) | The tool-call and answer schema check decides a non-literal `pattern` (and `patternProperties`/`propertyNames` patterns) as OpenRouter's validator does, `new RegExp(pattern, "u").test(value)`, with a backtracking-free JavaScript `u`-mode subset ([strict calls](../architecture/inference.md#strict-calls-after-the-response-started)); lookaround, backreferences, named groups, `\p{...}` and syntax errors stay undecided. Opt-in until QUAL measures it (it turns calls that miss a pattern from served into refused), as `DARKBLOOM_TOOL_ARGUMENT_FORMATS` is. Off: only literal patterns are decided, as before. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_QWEN4_TOOL_ARGUMENT_CHECKS` | `0`, `off`, `false` or `no` (trimmed, any case) turn it off | on | `provider-swift/Sources/ProviderCore/Inference/Tools/Qwen4ToolArgumentChecks.swift`: a Qwen4-35B-A3B request's tool-call checks assert a string's `format` and a non-literal `pattern` as OpenRouter's validator does; off keeps Qwen4 on `DARKBLOOM_TOOL_ARGUMENT_FORMATS` / `DARKBLOOM_TOOL_PATTERN_REGEX`. A reviewed Qwen4 kill switch; the plist carries `0` only. |
| `DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS` | `0`, `off`, `false` or `no` (trimmed, any case) turn it off | on | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaToolArgumentChecks.swift`: a Gemma 4 (`gemma4`, `gemma4_text`) request's tool-call checks assert a string's `format` and a non-literal `pattern` as OpenRouter's validator does, wherever a call is checked (`strict`, forced outside the compiled subset, cut at the limit, or an `auto` call before the response starts, `DARKBLOOM_GEMMA_AUTO_CALL_CHECK`); off keeps Gemma 4 on `DARKBLOOM_TOOL_ARGUMENT_FORMATS` / `DARKBLOOM_TOOL_PATTERN_REGEX`, as in 0.10.25. Gemma's tool grammar holds neither, so such a refusal is not retried on the same Mac (`DARKBLOOM_GEMMA_AUTO_CALL_RETRY`): the coordinator tries another Mac. A forced call (`tool_choice` `required` or named) whose schema the tool grammar could not hold as sent (served uncompiled or widened, `ForcedToolWiden`) is held whole while nothing has left, instead of streaming, and checked against the schema as sent even when it is not `strict`, so a `format`, `pattern` or bound the grammar dropped is refused with the same reason before the response starts and the coordinator tries another Mac; its first byte waits for the whole call. The LaunchAgent forwards it. |
| `DARKBLOOM_TOOL_SCHEMA_TYPELESS_NULL` | exactly `1` enables; any other value and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/TypelessNullToolSchemas.swift` (`TypelessNullToolSchemas.kind`), `ToolConstraintSchema.swift` (`compileSchema`) | A tool parameter that declares no `type` but lists `null` among its `enum` or `const` values compiles, for any `tool_choice` but `auto`, as the type those values share, as the provider's ingress repair (`ToolSchemaNormalization.ensureParameterTypes`) would type it: `{"enum":["a",null]}` as a nullable string, `{"enum":[null]}` and `{"const":null}` as null. Off (the default), such a parameter reads as a string and a forced tool choice that declares it is refused where the repair has not run first (the local API, MiMo's original declarations, a body the repair skips for its size). A declared `type`, structure keywords, no null, values of several types (numbers are `number`, so an enum of numbers stays refused) and `auto` requests are unchanged. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_TOOL_SCHEMA_TRISTATE` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintValidation.swift` (`ToolConstraintValidation.schemaTriState`, `jsonSchemaVerdict`) | The tool-call and answer schema check ([strict calls](../architecture/inference.md#strict-calls-after-the-response-started), widened forced calls, GLM-5.3-Flash and broad `json_schema` answers) inlines local `$ref`s, then reads each assertion as pass, fail or undecided; only a decisive fail refuses. Undecided assertions are a non-literal `pattern`, an unasserted `format`, an uninlined `$ref`, and unevaluated keywords. Undecided stays undecided under `not`, `oneOf`, `anyOf`, `if`, `contains` and `patternProperties`. Off restores the earlier verdicts, where an undecided assertion read as satisfied and so `not`/`oneOf`/`if` refused valid values. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_NATIVE_BLOCK_STOP_SCOPE` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/ReasoningStopScope.swift` (`NativeBlockStopScope`); `EngineV2Bridge+StopSequence.swift` (`engineStopScope`) | Diffusion Gemma's (the native block engine's) client `stop` strings skip its thought and `<|tool_call>` frames, as the scheduler's other requests' do; needs an SDK whose `CBv2NativeBlockTextDecoder` takes a stop scope (TESTAUDIT d2c38fe9). Off: stops match the whole output, as before. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_SUPER_STOP_SCOPE` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/ReasoningStopScope.swift` (`SuperStopScope`, `ReasoningStopScope.nemotronSuper`); `NemotronSuperLocalBinding`, `NemotronSuperLocalImageBinding` | Nemotron Super's client `stop` strings skip its reasoning and, when it declares tools, its `<tool_call>` frames, as every scheduler request's do ([stop](../architecture/inference.md)). Off: stops match the whole output, and a stop inside an open frame fails the request as a malformed call. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_REASONING_TOKENS_FROM_IDS` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/ReasoningSpanTokens.swift` (`ReasoningTokensFromIDs`, `ReasoningSpanCounter`); `ProviderLoop+InferenceHandler.swift` | On the coordinator relay, a Qwen4-35B-A3B response's (`qwen4_moe`, `qwen4_moe_text`) `completion_tokens_details.reasoning_tokens` is its thought's generated token ids as the bridge counted them, not a re-tokenization of the reasoning text, which counts short for a non-canonical sampled split. Other families (Flash-Next `qwen4_exp` included, as in build 21), and the local API, re-tokenize. Off: Qwen4 re-tokenizes too. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Engine/ContextRefusalAsPair.swift` (`ContextRefusalAsPair`); `ProviderLoop+ErrorMapping.swift` (`sanitizedInferenceFailure`) | On the coordinator relay, a prompt whose exact count fills one Mac's window (`promptExceedsContext`) is sent as a cluster pair sends the same bound: failure code `capacity`, error reason `request_exceeds_context`, so the coordinator answers its 429 `oversized_request` ([context window](../architecture/inference.md)). The local API keeps its 400 `context_length_exceeded`; an invalid output reservation stays a client error. Off: `invalid_request` / `client_error`, as before. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_FINAL_MEDIA_REFUSALS` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Vision/FinalMediaRefusals.swift` (`FinalMediaRefusals`); `MediaFailure.swift` (`disposition(of:)`) | Media that every provider refuses the same way is the request's 400 `invalid_media`: a Qwen4 or Prism 9B image above 200:1, GLM's aggregate patch limit, Inkling 2's image limit, a video for a build without video input, an AVFoundation error that blames the media ([media refusals](../architecture/inference.md)). Off: the retryable `media_preparation_refused`, as in 0.11.2. It does not change what the library does: how it sizes Gemma 4's very thin images, reads a dropped video frame again, and refuses a clip of which no frame can be read because the decoder fails. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_SEED_ANY_INTEGER` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/RequestFieldCompatibility.swift` (`SeedAnyInteger`); `InboundChatNormalization.normalize`, `InboundChatExtensions` | A negative integer `seed` that fits `Int64` is read as its two's-complement bit pattern, so the request is served and the same seed gives the same output ([request validation](../architecture/inference.md#request-validation)). A seed outside `Int64` and `UInt64`, or one that is not an integer, is still a 400. Off: a negative seed is a 400, as before. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_MAX_COMPLETION_TOKENS` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/RequestFieldCompatibility.swift` (`MaxCompletionTokens`); `AliasedChatRequest` | `max_completion_tokens` is the output limit on the coordinator relay and both local APIs: alone it is the limit, and with `max_tokens` the smaller one is; `usage` and a `length` finish follow it ([request validation](../architecture/inference.md#request-validation)). Off: the coordinator relay reads only `max_tokens` (blind bodies excepted) and the local chat API reads `max_completion_tokens` only without `max_tokens`, as before. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_LOGPROB_RAW_BYTES` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Translation.swift` (`LogprobRawBytes`, `EngineV2Translation.sseTokenLogprobs`) | A logprob entry's `bytes` (and each `top_logprobs` alternative's) are the token's own byte-level BPE bytes when they decode to the token's text, so a token that cuts a multi-byte character reports its own bytes, not U+FFFD's ([logprob bytes](../architecture/inference.md)). `token` is unchanged. Other vocabularies keep the text's bytes. Off: the decoded text's bytes for every token. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_LOGPROB_BYTE_FALLBACK` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Translation.swift` (`LogprobRawBytes.byteFallbackEnabled`, `EngineV2Translation.pieceBytes`) | With `DARKBLOOM_LOGPROB_RAW_BYTES` on, a SentencePiece byte-fallback token (`<0xNN>`, Gemma's spelling of a byte its vocabulary has no piece for) reports that byte as its `bytes`, not U+FFFD's ([logprob bytes](../architecture/inference.md)). Off: such tokens report the decoded text's bytes. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_LOGPROB_FINITE_CLAMP` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/LogprobFiniteClamp.swift` (`LogprobFiniteClamp`), `EngineV2Bridge+Translation.swift` (`EngineV2Translation.sseTokenLogprobs`), `EngineV2Logprobs.swift` (`jsonObject`) | A logprob that is not a finite number (-inf, +inf or NaN, in an entry or a `top_logprobs` alternative) is written as -9999.0, OpenAI's value for a token outside the distribution, so every logprobs response stays valid JSON. Raw logprobs come from the unconstrained distribution, so a constraint never produces such a value; this guards against a model's non-finite logits. Each clamped value is counted, with a provider log line at 1, 10, 100, ... Off: values pass unchanged. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_LOGPROBS_RETURNED_THOUGHT_FILTER` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/InklingWithheldReasoningLogprobsFilter.swift` (`ReturnedThoughtLogprobs`, `WithheldReasoningLogprobs.forRequest`), `WithheldReasoningLogprobsFilter.swift` | A Qwen4-35B-A3B request (`qwen4_moe`, `qwen4_moe_text`) with `logprobs` that returns its reasoning drops the tokens of its `<think>` span from `logprobs.content`, as a request that withholds its reasoning already does, so the entries are the answer's tokens only and join to `content`. Before, those entries reached the client on the first content chunk. Other models are unchanged. Off: a returned thought's entries return as before. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_FLINT_SURROGATE_PAIRS` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/FlintJSONContentAutomaton.swift` (`FlintJSONSurrogatePairs`, `FlintJSONGrammar.pairsSurrogates`) | Flint's JSON string grammar (constrained `json_schema`/`json_object` answers and Flint-held tool arguments) admits a `\uXXXX` escape exactly as `JSONDecoder` reads one: a high surrogate only with its low surrogate right after, never a lone surrogate. Off admits any four hex digits, so a lone surrogate escape could make the answer check's decoder refuse the grammar's own output (a 422). Read once per process; each grammar keeps the setting it was built with. Forwarded to the launchd job. |
| `DARKBLOOM_GEMMA_TOOL_REASONING_HOLD` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive); unset and other values enable | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/InklingToolReasoningHold.swift` (`InklingToolReasoningHold.gemmaEnabled`, `Mode.gemmaThoughtText`) | A Gemma 4 (`gemma4`, `gemma4_text`) `tool_choice` `auto` request that declares tools holds its thought (`<|channel>` … `<channel|>`, which reaches the engine's stream as answer text) until the first byte past it, so the thought does not start the response and a call that `DARKBLOOM_GEMMA_AUTO_CALL_CHECK` refuses leaves nothing sent; this Mac serves it once more (`DARKBLOOM_GEMMA_AUTO_CALL_RETRY`) where Gemma's tool grammar can hold the schema, and otherwise Darkbloom retries the request on another Mac. The held thought then leaves in one piece, just before the call or answer. The hold ends 4 s before the request's first-content deadline, or 5 s after the stream starts (`InklingToolReasoningHold.gemmaFallbackHold`; Inkling 2's waits up to 8 s), whichever is sooner, so a refusal at its end and the same-Mac retry still send a first byte within OpenRouter's no-byte cut; the thought then streams on as before. A response that opens no thought is not held. Coordinator requests only; requests with logprobs, forced or no tool choice, or the auto-call check off are unchanged. The cost: a held thought moves its response's first byte to the end of the thought. On by default; off streams the thought at once, as in 0.10.25, and a call after the thought then leaves unchecked. A dev-channel build with `DARKBLOOM_LAB_REASONING_HOLD_LOCAL=1` holds local requests too, for measurement. Forwarded to the launchd job. |
| `DARKBLOOM_TOOL_REASONING_HOLD_QWEN4` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Streaming/InklingToolReasoningHold.swift` (`InklingToolReasoningHold.qwen4Enabled`, `appliesToQwen4`) | A Qwen4-35B-A3B `tool_choice` `auto` request that declares tools and shows its reasoning holds its visible thought until the first byte past it, so the thought does not start the response and a call that `DARKBLOOM_QWEN4_AUTO_CALL_CHECK` refuses leaves nothing sent; this Mac can then serve it once more (`DARKBLOOM_QWEN4_AUTO_CALL_RETRY`) or Darkbloom on another Mac. The hold ends as `DARKBLOOM_INKLING_TOOL_REASONING_HOLD`'s does: 4 s before the request's first-content deadline, or 8 s after the stream starts, whichever is sooner. Coordinator requests only; requests with logprobs, forced or no tool choice, or the auto-call check off are unchanged. The cost: a held thought moves its response's first byte to the end of the thought. Off (the default) streams the thought at once. An opt-in, not a kill switch: forwarded to the launchd job at any value. |
| `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolSchemaNormalization.swift` (`ensureParameterTypes`, `hasSafeNumberLiterals`) | Unset uses structural equality (`sameJSON`); exact `1` uses intrinsic rewrite tracking. Both preserve caller bytes only for unchanged tools and safe numeric literals across the entire request. Unsafe numbers or repairs use legacy re-encoding. Read once per process and forwarded by LaunchAgent. |
| `DARKBLOOM_GEMMA4_PREFILL_CHUNK_EVAL` | integer layers | projected from `provider.toml` (`18`) | `provider-swift/Sources/ProviderCore/Config/GemmaOptimizationEnvironment.swift` | Gemma-4 prefill chunk-eval layers; the provider sets it for the engine, `scripts/install.sh` sets `18` for the smoke test. |
| `DARKBLOOM_TTFT_GDN_BLOCKED` | `0`, `false`, `no`, `off` keep the stock kernel; `packed` or `rows` force that kernel; unset or any other value probes. Case-insensitive; surrounding whitespace is ignored | probe | `libs/mlx-swift-lm/Libraries/MLXLMCommon/GatedDelta.swift` (`GatedDeltaPrefill.mode`, `GatedDeltaPrefill.kernel`) | Selects the Gated DeltaNet prompt-window kernel of `qwen3_5`, `qwen3_5_moe` and `prism_hadamard_qwen35` models ([mechanism](../architecture/inference.md#context)). The default probe keeps a four-row kernel only where it reproduces `gated_delta_step` bit for bit on the GPU; it does not compare speed, so `0` is the rollback where a kept kernel is slower. Forced kernels skip that check and are for A/B measurement only. Decode, MTP verification and masked updates always use the stock kernel. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_ENGINE_V2_VLM_PARITY_CHECK` | `0` skips | on | `provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VLMTextExtraction.swift` | VLM text-extraction parity check. |
| `DARKBLOOM_TTFT_STREAM_TOOL_CALLS` | exact `0` disables | on | `provider-swift/Sources/ProviderCore/Inference/ToolStreamPreparation.swift` (`streamsToolCallsByDefault`) | Chat streams send `tool_choice` `auto` calls in the Gemma, Qwen 3.5, Harmony and framed-JSON formats as OpenAI `tool_calls` fragments while they are generated; each call is still validated when its frame closes. Forced Gemma 4, Qwen 3.5–3.8 and GPT-OSS calls to a client that streams stream too (`DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS`), and so do GLM-5.3-Flash calls, `auto` and forced (`DARKBLOOM_TTFT_STREAM_GLM_TOOL_CALLS`), and MiMo V2.6, Nemotron 3.5 and Bonsai 2 calls, `auto` and forced (`DARKBLOOM_TTFT_STREAM_NATIVE_TOOL_CALLS`); other required/named calls and other formats are unchanged. `0` restores complete calls at the engine terminal, forced, GLM and native-family calls included. See [streamed auto tool calls](../architecture/inference.md#streamed-auto-tool-calls). Forwarded to the LaunchAgent. |
| `DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/ToolStreamPreparation.swift` (`streamsForcedToolCalls`, `ForcedCalls`) | Forced (`required` or named `tool_choice`) Gemma 4, Qwen 3.5–3.8, GPT-OSS, MiMo V2.6, Nemotron 3.5 and Bonsai 2 calls stream to a client that streams, like `auto` calls: the name, then argument fragments, each call checked in full when its frame closes and refused if it fails after it started. Off keeps every family's on the complete-call path, forced GLM-5.3-Flash, MiMo V2.6, Nemotron 3.5 and Bonsai 2 calls included (their `auto` calls keep `DARKBLOOM_TTFT_STREAM_GLM_TOOL_CALLS` and `DARKBLOOM_TTFT_STREAM_NATIVE_TOOL_CALLS`), released at the engine terminal (0.10.15), where a long forced answer has no first content until generation ends. Needs `DARKBLOOM_TTFT_STREAM_TOOL_CALLS` on. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_TTFT_STREAM_FORCED_QWEN_TOOL_CALLS` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/ToolStreamPreparation.swift` (`ForcedCalls.qwen`) | Forced Qwen 3.5–3.8 calls (`qwen3_5`, `qwen3_5_moe`: Qwen 3.5 9B and 35B, Qwen 3.6, Qwen 3.8) stream to a client that streams. They are prompt-forced with no sampler grammar, so one whose name, schema or cardinality fails when its frame closes is refused in-band after its name left. Off keeps them on the complete-call path (refused before any content). Needs `DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS` on. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_TTFT_STREAM_FORCED_GPTOSS_TOOL_CALLS` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/ToolStreamPreparation.swift` (`ForcedCalls.gptOSS`) | Forced GPT-OSS calls stream to a client that streams, after the analysis messages (shown as reasoning, as before). The sampler frames the call and its schema (`DARKBLOOM_GPTOSS_FORCED_TOOLS`). Off keeps them on the complete-call path. Needs `DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS` on. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_TTFT_STREAM_GLM_TOOL_CALLS` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/ToolStreamPreparation.swift` (`streamsGLMToolCalls`) | GLM-5.3-Flash tool calls (`auto`, `required` and named) stream to a client that streams: the name once the frame is unambiguous, string arguments as generated, each call checked in full when its frame closes and refused if it fails after it started (`GLM5ToolCallStream`). A `<tool_call>` never exposed that does not parse is the complete-call path's parse failure: forced, a 422 (`native_output`) before anything leaves; `auto`, text (unless `DARKBLOOM_GLM_TOOL_TEXT_FALLBACK=0`). The parser's 1 MiB bound applies per frame when streamed, per tool suffix when not. Off keeps the whole tool suffix until generation ends (0.10.15), where a long tool answer has no first content before then. Needs `DARKBLOOM_TTFT_STREAM_TOOL_CALLS` on, and for forced calls `DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS`. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_TTFT_STREAM_NATIVE_TOOL_CALLS` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/ToolStreamPreparation.swift` (`streamsNativeToolCalls`) | MiMo V2.6, Nemotron 3.5 (Lightning, and Super through `NemotronSuperLocalOutput`) and Bonsai 2 `auto` and forced (`required` or named) tool calls stream to a client that streams: the name, then argument fragments, each call checked in full when its frame closes and refused if it fails after it started. Off keeps them on the complete-call path, released at the engine terminal (0.10.15), where a long tool answer has no first content until generation ends. Clients that do not stream are unchanged either way. `DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS` off withholds their forced calls too. Needs `DARKBLOOM_TTFT_STREAM_TOOL_CALLS` on. Read once per process. See [streamed auto tool calls](../architecture/inference.md#streamed-auto-tool-calls). Forwarded to the LaunchAgent. |
| `DARKBLOOM_GLM_TOOL_TEXT_FALLBACK` | exact `0` disables | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/GLM5ToolSuffix.swift` (`returnsUnparsedOutputAsTextByDefault`) | GLM-5.3-Flash `auto` tool output whose tool suffix does not parse as one call batch (a `<tool_call>` mentioned or drafted in the thought, or mentioned in the answer) is returned as text, with each frame among those that end the response that parses on its own as a call and each one that does not as text (`GLM5ToolSuffix`). Output whose released text would hold a think marker from inside a tool frame, and a suffix over the parser's 1 MiB bound, still fail (500); required/named calls still fail closed (422). At a cut that ends as `length` (`DARKBLOOM_LENGTH_FINISH_AT_LIMIT`) such a suffix is not split, the frames that end it are dropped, and one whose kept text would expose a think marker from inside a frame is dropped whole instead of failing ([cut answers](../architecture/inference.md#answers-cut-at-the-token-limit)). `0` restores the 500 for any such response, also to a client that streams GLM calls (`DARKBLOOM_TTFT_STREAM_GLM_TOOL_CALLS`), where it applies to a frame never exposed. See [GLM5Next implementation boundary](../architecture/inference.md#glm5next-implementation-boundary). Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_UNDECLARED_CALL_TEXT` | exact `0` disables | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/Inkling2OutputChannels.swift` (`undeclaredCallsAreTextByDefault`) | Inkling 2 Mini `auto` requests that declare no tools: the prompt has no `tool_declare`, so no call can be valid, and a call frame the model writes anyway (for example because the conversation describes a tool in text) is answer text: the client gets the frame's JSON body as content, with no `tool_calls`, and client stop strings apply to it (`Inkling2PromptContract.stopStringScope`). A header-only message (a message header with no content kind) is answer text too, instead of being dropped. Requests that declare tools, and `required`, named or `none` tool choices, are unchanged. `0` restores the refusal: 422 for a frame that parses, 422 `tool_noncompliance` / `native_output` for one that does not, and the empty answer for a header-only message. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_FORCED_TOOLS` | `off`, `false`, `0`, `none`, `no`, `disabled` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingForcedToolConstraint.swift` (`InklingForcedToolCalls.enabled`) | Inkling 2 `tool_choice` `required` or a named function: after an optional thought the sampler admits only a call message of a declared function with a JSON body of its schema, then another call (parallel calls allowed) or the end of sampling; no answer text. Off restores 0.10.18: the call is forced by the prompt alone and a text answer is refused after generation. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive); other values and unset enable | on | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingAutoToolConstraint.swift` (`InklingAutoToolGrammar.enabled`) | Inkling 2 `tool_choice` `auto` with declared tools: the sampler holds every call message to a declared function's name and a JSON body `{"name": NAME, "args": ...}` of its compiled schema, so a call cannot use an undeclared name, fail to parse or break its schema; thoughts and answers stay free (they only cannot spell a message token as text), and the model still chooses whether to call. An answer may still open with a declared name and `<\|content_invoke_tool_json\|>`. One thought before any call or answer; after a call, another call or an answer only with parallel calls allowed, else the end of the output; a call opens only with room for its header and 128 tokens of arguments. A request it declines is served as before, never refused: a schema outside the compiled subset, an unrecognized prompt boundary or vocabulary, media, `logprobs`, a JSON `response_format`, a Mac with `DARKBLOOM_INKLING_THOUGHT_BUDGET`, a cluster pair or a native-tracked engine. The loop guard stays on a constrained row (without the thought exit). While on, constraint spans (`DARKBLOOM_CONSTRAINT_SPANS`) default on for the served Inkling 2 Mini identities, so the row's thoughts and answers draft; inside a call it decodes beside the rows that draft. `DARKBLOOM_CONSTRAINT_SPANS=0` still turns spans off. `0` restores the earlier behaviour (calls sampled freely, then checked before the response starts). Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_REPEAT_CALL_GUARD` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive); unset and other values enable | on (since 0.10.23) | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingRepeatCallGuard.swift` (`InklingRepeatCallGuard`), `NativeToolStreamRouter.routeInkling` | Inkling 2: a call identical to the call just before it in the same response ends the response there: it is never exposed, validated or returned, and nothing after it is. Identical means the same name and the same arguments as parsed JSON: object keys unordered at every depth, arrays in order, strings exact, numbers as parsed values (`1` and `1.0` match; `true` does not match `1`). Answer text between the two does not separate them; a different call does, so A, B, A keeps all three. Generation stops at once and the response finishes normally with the calls before it (`tool_calls`), never as a cancel, an error or `length`; usage counts every token generated up to the stop, the repeated call's included. A tool that is random or not idempotent by design, called twice in a row with the same arguments, loses the second call. Each such stop logs one fixed notice line, naming nothing of the call and no count. On by default since 0.10.23: without it, a model that repeats a call can run on to its token limit. It acts on Inkling 2 calls only; other models are unchanged. Off: identical calls leave as generated, as in 0.10.22. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_SAME_TOOL_GROUNDING` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingSameToolGuard.swift` (`InklingSameToolGuard`), `NativeToolStreamRouter.routeInkling` | Inkling 2: from the 4th call in a row to one function, the first call none of whose string argument values occurs in the conversation ends the response there, as the repeat-call guard's stop does: the call is never exposed, validated or returned, generation stops, and the response finishes normally with the calls before it (`tool_calls`). The conversation is every message's text, earlier tool results included; it and each value compare in lower case with whitespace runs as one space. A call whose arguments hold only numbers, booleans or nulls is never stopped. A value the conversation spells otherwise (`New York` for "NYC") is not grounded, so a fan-out over the model's own choices or spellings can end at its 4th call. Answer text between calls does not break the run; a call to another function does. Each such stop logs one fixed notice line, `(ungrounded)`, naming nothing of the call and no count. Read once per process. Not forwarded by the LaunchAgent: set it on the provider process. |
| `DARKBLOOM_INKLING_SAME_TOOL_CAP` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingSameToolGuard.swift` (`InklingSameToolGuard`), `NativeToolStreamRouter.routeInkling` | Inkling 2: the 11th call in a row to one function ends the response there, as the repeat-call guard's stop does; the response finishes normally with its first 10 calls (`tool_calls`). Checked before `DARKBLOOM_INKLING_SAME_TOOL_GROUNDING`. Answer text between calls does not break the run; a call to another function does. Each such stop logs one fixed notice line, `(cap)`, naming nothing of the call and no count. Read once per process. Not forwarded by the LaunchAgent: set it on the provider process. |
| `DARKBLOOM_INKLING_AUTO_TOOL_FREE_ARGUMENTS` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingAutoToolConstraint.swift` (`InklingAutoToolFreeArguments`) | With the Inkling 2 `auto` tool grammar on (`DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR`): a declared function whose schema is outside the compiled subset (`format`, `pattern`, string lengths, numeric bounds, `oneOf` and the like) no longer declines the whole request. Its calls keep the declared name in the same `{"name": NAME, "args": ...}` body as every call, with `args` any JSON object (any keys and values), so each such call parses; its arguments are checked as without the grammar (before the response starts, and returned as generated after). The other functions keep their schema grammar. Each such request logs one fixed notice line, naming nothing of the request. Off: one such function declines the whole request, every name included, as before. Read once per process. Not forwarded by the LaunchAgent: set it on the provider process. |
| `DARKBLOOM_INKLING_AUTO_TOOL_WIDEN` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingAutoToolConstraint.swift` (`InklingAutoToolWiden`), `ResponseSchemaRewrite.swift` | With the Inkling 2 `auto` tool grammar on (`DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR`): a declared function whose schema is outside the compiled subset is held to that schema widened into the subset, exactly where the rewrite can (references inlined, nullable unions), else without the value assertions the subset cannot spell (`pattern`, `format`, string lengths, numeric bounds, `uniqueItems` and the like), so its name, structure, types, enums and required keys are still held. A dropped assertion is left to the model and checked as without the grammar, against the declaration as sent. A function no rewrite widens (a wider `anyOf`, an allow-all value) keeps only its name with `DARKBLOOM_INKLING_AUTO_TOOL_FREE_ARGUMENTS`, else declines the whole request. Each widened request logs one fixed notice line, naming nothing of the request. Off: such a function is not widened. Read once per process. Not forwarded by the LaunchAgent: set it on the provider process. |
| `DARKBLOOM_INKLING_AUTO_TOOL_BOUNDS` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/InklingAutoToolConstraint.swift` (`InklingAutoToolBounds`) | With the Inkling 2 `auto` tool grammar on (`DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR`), for a function the compiled subset cannot hold as written: each `integer` schema with a finite lower AND upper bound (`minimum` / `exclusiveMinimum` and `maximum` / `exclusiveMaximum`, numeric or draft-4 boolean exclusives; fractional bounds round inward), wherever schemas sit (`properties`, `items`, `anyOf`, `$defs`, …, never inside `enum`, `const`, `default` or `examples`), is held to its range in the grammar as the range's integers (at most 1024), so a value out of range cannot be written and every value in range can. A function that also needs widening (`DARKBLOOM_INKLING_AUTO_TOOL_WIDEN`) is widened with its ranges still held. Only the declaration the grammar is compiled from changes; the prompt shows the tool as declared and no argument is ever rewritten. Left as declared: a wider range, a one-sided bound, a bound on a `number`, an `integer` with `multipleOf`, `enum` or `const`, and a function that already lists an `enum` of more than 128 values; the widen path may still drop those bounds, and such a call is checked against the declaration only until the response starts (`DARKBLOOM_INKLING_AUTO_CALL_CHECK`). If the held ranges take the whole tool list past the grammar's size limit, the list is served as with this switch off. Each such request logs one fixed notice line, naming nothing of the request. Off: such a function is widened or freed as before. Read once per process. Not forwarded by the LaunchAgent: set it on the provider process. |
| `DARKBLOOM_INKLING_THINKING_OFF_ANSWER_PREFILL` | `0`, `false`, `no`, `off` never answer at once (trimmed, case-insensitive); unset, `1`, `true`, `yes`, `on` or any other value answer at once for every eligible request | unset (on: every eligible request answers at once) | `provider-swift/Sources/ProviderCore/Inference/Prompting/Inkling2AnswerPrefill.swift` (`localOverride`, `applies`); applied in `MultiModelBatchSchedulerEngine.prepareCompletion` (text path) | On by default; an off word turns it off on this Mac, whatever the coordinator's per-request [`answer_prefill`](protocol-messages.md#inference_request) hint says. An eligible request (Inkling 2 Mini, thinking off, no tools in its prompt: none declared, or `tool_choice` `none`; no images, no `logprobs`) that answers at once has its rendered prompt end with `<\|message_model\|><\|content_text\|>`, and its output is read from inside that answer message (`Inkling2OutputChannels`, `startsInAnswer`), so the reply streams as content from its first token instead of after a withheld thought; client stops apply everywhere but a thought and control-token spellings, and its profile carries `answer_prefill_applied`. Unset, this applies to every eligible request, the local API and requests without the hint included. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_THINKING_OFF_TOOLS_ANSWER_PREFILL` | `1`, `true`, `yes`, `on` enable it (trimmed, case-insensitive) | unset (off) | `Inkling2AnswerPrefill.swift` (`toolsEnvironmentKey`, `kind`) | Thinking-off Inkling 2 requests with tools and auto choice normally use the catalog message boundary so the model can open a call, thought or answer. Enabling this switch opens a text answer before generation and can shorten time to first visible output. In a local M5 Max Debug replay, median first visible output with this switch off/on was 2.76/0.53 s for eight call requests and 4.54/0.52 s for six direct answers. The global answer-prefill switch must also be on. The profile reports `answer_prefill_tools_applied`. Read once per process and forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL` | `0`, `false`, `no`, `off` turn it off (trimmed, case-insensitive); unset or any other value leaves it on | **on** (since 0.10.20) | `Inkling2AnswerPrefill.swift` (`forcedCallEnvironmentKey`, `forcedCallOverride`, `kind`); `InklingForcedToolConstraint.swift` (`emptyThoughtSuffix`) | On by default since 0.10.20 (`0` turns it off): on an M5 Ultra, 50 thinking-off forced calls got their first token in 613 ms instead of 1,107 ms (−45 %), all 50 valid, 50 correct against 48. On, a thinking-off Inkling 2 Mini request with a forced call (`tool_choice` `required` or a named function) calls at once: its prompt ends with an empty, closed thought (`<\|message_model\|><\|content_thinking\|><\|end_message\|>`), and the forced-call sampler starts with the thought over, so the first message is the call. `DARKBLOOM_INKLING_THINKING_OFF_ANSWER_PREFILL` off turns it off whatever this switch says. The profile reports `answer_prefill_forced_call_applied`. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL` | `0`, `false`, `no`, `off` turn it off (trimmed, case-insensitive); unset or any other value leaves it on | **on** (since 0.10.20) | `Inkling2AnswerPrefill.swift` (`declinedReasoningEnvironmentKey`); `Inkling2PromptContract.swift` (`withholdsReasoning`, `declinesReasoning`) | On, an Inkling 2 Mini request that declined its reasoning (`reasoning.exclude` true or `include_reasoning` false) is served as thinking off, whatever it asked for thinking: any thought is withheld, and it answers at once as a thinking-off request does (a forced call only with `DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL` on too, the default). On an M5 Ultra, 50 such requests got their first content in 88 ms instead of 383 ms (−77 %), all 50 valid and correct either way. Off (`0`), such a request is served as it asked. The profile reports `reasoning_declined` either way. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_THOUGHT_BUDGET` | a positive whole number of tokens (surrounding whitespace ignored); any other set value, `0` and `off` included, is ignored with a startup warning | off (unset) | `provider-swift/Sources/ProviderCore/Inference/Streaming/InklingThoughtBudget.swift` (`macBudget`, `resolve`); applied in `MultiModelBatchSchedulerEngine` (text path) | Inkling 2 only: the most tokens a row may think. At the budget the provider ends the thought through the loop guard's exit (`LoopExitThinkingContinuation`) and the model writes its answer, capped at 8,192 tokens. The budget covers the row's first thought and is counted per delta, so a row stops at the budget or at most one delta later. A request's `reasoning.max_tokens` may only lower it. Never with `logprobs`, for a pair's request, or for constrained, forced-tool or JSON outputs; it does not use the engine's per-request reasoning budget, so drafting stays on. A loop in the thought still takes the exit only where `DARKBLOOM_LOOP_EXIT_THINKING` lists the family. A budget stop is recorded as the `engine_v2_thought_budget` operation. `darkbloom start` logs `DARKBLOOM_INKLING_THOUGHT_BUDGET=<N>` when the key is set to a number, or a warning that its value is ignored (never the value itself); unset, it logs nothing. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_MAX_TOKENS_CAP` | a positive whole number of tokens, C (surrounding whitespace ignored); any other set value, `0` and `off` included, is ignored with a startup warning | off (unset) | `provider-swift/Sources/ProviderCore/Inference/Engine/Scheduler/InklingMaxTokensCap.swift` (`macCap`, `clamped`, `apply`); applied in `MultiModelBatchSchedulerEngine` (text and media paths) | Inkling 2 only: a request that asks for more than C tokens, or names no `max_tokens`, asks the engine for C. On a segmented KV pool a row reserves its prompt plus `max_tokens`, so with the cap a long request reserves its prompt plus C, and more fit beside the rows already running. A reply that would run past C ends there with `finish_reason` `length`. With the thought budget B, set C to at least B + 8,192 plus a margin, so a row the budget stopped is never cut. Other models and a pair's requests are untouched. A request the cap applied to records `max_tokens_cap` on its profile. `darkbloom start` logs `DARKBLOOM_INKLING_MAX_TOKENS_CAP=<N>` when the key is set to a number, or a warning that its value is ignored (never the value itself); unset, it logs nothing. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/GrammarOnlyToolParsing.swift` (`GrammarOnlyToolParsing.isEnabled`, SDK-read once per process) | The GLM-5.3-Flash, Gemma 4 and MiMo V2.6 tool parsers return a call that keeps their frame grammar but breaks the caller's schema (a missing `required` argument, an undeclared one, a value without a declared type, of a union or of another type) as generated, for the client to check, as every other family's parser already did; an `auto` GLM suffix that does not parse is split call by call (`GLM5ToolSuffix`; a refused frame holding a `"` still owns the rest). Off restores 0.10.13: those parsers refuse such a call (GLM: the trailing run as text, taken whole or not at all; Gemma: the frame as text; MiMo: a 500). `strict` functions and required or named `tool_choice` keep their schema check either way. Forwarded to the LaunchAgent. |
| `DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolOutputLeniency.swift` (`TokenLimitCutPolicy.cutFramesEndAtLength`) | A token-limit cut inside an unfinished call frame finishes `length` even after whole calls, and a withheld frame the cut left is dropped, not shown as text; off restores `tool_calls` and the text. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_LENGTH_FINISH_AT_LIMIT` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolOutputLeniency.swift` (`TokenLimitCutPolicy`) | An answer the engine cut at the token limit ends as a normal `length` completion as generated: a streamed call stays open with its fragments, unclosed; a withheld JSON answer leaves unchecked (GLM's normalized when it holds a whole value); withheld calls are checked one by one and those that fail are dropped (for `auto`, only the last, possibly cut, call is held to the declarations without `strict`). Off restores the `tool_noncompliance` refusal. Read once per process. See [cut answers](../architecture/inference.md#answers-cut-at-the-token-limit). Forwarded to the LaunchAgent. |
| `DARKBLOOM_LENGTH_FINISH_WITH_CALLS` | `1`, `on`, `true`, `yes` turn it on for every request; `0`, `off`, `false`, `no` turn it off for every request (trimmed, case-insensitive); unset or other values keep the default | on for an Inkling 2 request, and for a Gemma 4 (`gemma4`, `gemma4_text`) one with `DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS` on, with declared tools and `tool_choice` `auto`, whether or not the `auto` tool grammar (off by default) holds its calls; off otherwise | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolOutputLeniency.swift` (`LengthFinishWithCallsPolicy`) | A response the engine ended at the token limit (finish `length`) after calls that were complete finishes `length` instead of `tool_calls`: on Chat streams, collected Chat and Responses (status `incomplete`, reason `max_output_tokens`). Beyond `DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS` (a cut inside an unfinished frame), this covers what the cut rule returns as `tool_calls` (a cut after a call's `</function>`, a partial start tag after whole calls), calls that all closed at the limit, text after them, and a later frame `parallel_tool_calls: false` drops. The calls leave and are checked as before. A response the limit did not end is unchanged, byte for byte; a matched stop sequence still finishes `stop`. Off: such a response finishes `tool_calls`, as in 0.10.22. Not `DARKBLOOM_LENGTH_FINISH_AT_LIMIT`, which keeps a cut answer from becoming a refusal. Read once per process. See [cut answers](../architecture/inference.md#answers-cut-at-the-token-limit). Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); other values and unset disable | off | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolOutputLeniency.swift` (`LengthFinishWithCallsPolicy.gemmaEnabled`) | Adds Gemma 4 (`gemma4`, `gemma4_text`) `auto` requests with declared tools to the default of `DARKBLOOM_LENGTH_FINISH_WITH_CALLS`: a response the token limit ended after calls that were complete finishes `length` instead of `tool_calls`; the calls still leave, each checked. Off (the default), such a Gemma 4 response finishes `tool_calls`, as before. Gemma 4 only: Inkling 2 keeps its default either way, and an on or off word in `DARKBLOOM_LENGTH_FINISH_WITH_CALLS` still sets every model. Read once per process. Forwarded to the launchd job. |
| `DARKBLOOM_STRICT_CALLS_AS_GENERATED` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolOutputLeniency.swift` (`StrictToolCallPolicy`) | A `strict` `auto` call that fails its check returns as generated once a streaming client's response has started; before that, and for a client that does not stream, it is refused. Off restores the refusal and withholds text-only strict Qwen 3.6 automatic call fragments until validation. Read once per process. See [strict calls after the start](../architecture/inference.md#strict-calls-after-the-response-started). Forwarded to the LaunchAgent. |
| `DARKBLOOM_REFUSE_FAILED_STREAMED_CALLS` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolOutputLeniency.swift` (`FailedStreamedCallPolicy`) | A streamed tool call whose frame fails after its fragments started to leave (it does not parse, parses differently from what already left, or is still open when generation stops before the token limit) is refused with its `tool_check` (`malformed`, `diverged`, `unterminated`), never closed as a finished call with the arguments already sent. Off restores closing it for `auto` without `strict` (and `strict` once the response started). A call the token limit cut still ends `length`. Read once per process. See [streamed auto tool calls](../architecture/inference.md#streamed-auto-tool-calls). Forwarded to the LaunchAgent. |
| `DARKBLOOM_TTFT_THINK_CONTENT_SEED` | exact `0` disables | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/ReasoningPromptProbe.swift` (`seedsPlainTailContentByDefault`) | Qwen3-VL (`qwen3_vl_moe`, `plainTailContentModelTypes`) requests on the `qwen3` reasoning parser whose prompt tail has no think marker start in content state, so the answer streams instead of waiting for a tag or the end of generation. Other model types, including close-only Qwen reasoners, keep undecided parsing. `0` restores undecided parsing. Forwarded to the LaunchAgent. |
| `DARKBLOOM_JSON_ANSWER_GRAMMAR` | `qwen`, `0`, `off`, `false`, `no`, `none` (trimmed, case-insensitive) narrow; any other value or unset admits every family | every admitted family | `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift` (`JSONAnswerPolicy.Families`) | Which families sample a tool-free JSON `response_format` answer under the grammar ([constrained Qwen JSON answers](../architecture/inference.md#constrained-qwen-json-answers)): Qwen 3.5/3.6/3.8, Qwen4-35B-A3B on a single Mac (`DARKBLOOM_QWEN4_JSON_ANSWERS`), and for answer-first prompts on a single Mac Bonsai 2 27B and Nemotron 3.5 Lightning. The narrowing values keep it to the Qwen 3.5, 3.6 and 3.8 types, as before Bonsai, Lightning and Qwen4 were admitted; the others then keep prompt-only steering. Read once per process. Forwarded to the LaunchAgent. GLM-5.3-Flash has its own switch (`DARKBLOOM_GLM_JSON_ANSWERS`). |
| `DARKBLOOM_GLM_JSON_ANSWERS` | `0`, `off`, `false`, `no` (trimmed, case-insensitive) disable; anything else or unset is on | on | `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift` (`glmEnvironmentKey`) | On: a GLM-5.3-Flash text request with a JSON `response_format`, no tools and no `tool_choice` is sampled under the JSON answer grammar (`JSONAnswerProfile.glm5Next`) wherever its engine runs token constraints; off keeps the prompt-steered, withheld and checked answer. Forwarded to the launchd provider job. |
| `DARKBLOOM_JSON_RESPONSE_PROPERTY_NAMES` | `1`, `on`, `true`, `yes` (trimmed, case-insensitive) enable; set `0` to disable | on | `ToolConstraintSchemaCompiler.PropertyNames` | JSON response keys may contain 1–256 UTF-8 bytes. Rollback: identifier-only keys; tool schemas keep their own identifier rule. |
| `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE` | `off`, `0`, `false`, `no` (trimmed, case-insensitive) disable; unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Tools/QwenJSONSchemaRewrite.swift` (`QwenJSONSchemaRewrite.enabled`) | Qwen JSON answers constrain a `json_schema` outside the subset: rewritten exactly (Pydantic, OpenAI strict, zod), else without its value assertions (`minimum`, `pattern`, `format`, …; never refused for those values), else, for an object root, as a JSON object ([constrained Qwen JSON answers](../architecture/inference.md#constrained-qwen-json-answers)). The off words restore today's prompt-only decline for them. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE_VALIDATE_WIDENED` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); unset or any other value disables | off | `provider-swift/Sources/ProviderCore/Inference/Tools/QwenJSONSchemaRewrite.swift` (`QwenJSONSchemaRewrite.validatesWidened`); `provider-swift/Sources/ProviderCore/Inference/Prompting/JSONAnswerFormat.swift` (`JSONAnswerFormat.validate`) | When on, a Qwen JSON answer whose grammar was widened from the caller's `json_schema` is checked after generation against the caller's original schema with the shared tri-state validator (`ToolConstraintValidation`): decisively evaluable assertions such as `minimum`, `enum`, required object members and types are enforced, while assertions it leaves undecided pass. `format` is asserted only when `DARKBLOOM_TOOL_ARGUMENT_FORMATS` is on, and a non-literal `pattern` only when `DARKBLOOM_TOOL_PATTERN_REGEX` is on (both default off). Truncated or non-JSON content is refused with a typed error instead of leaving unchecked; off keeps widened answers best effort, never refused. Structure and types the grammar enforced stay enforced either way. GPT-OSS final answers are not affected. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_QWEN_JSON_WHITESPACE_CAP` | `off`, `0`, `false`, `no` (trimmed, case-insensitive) disable; unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift` (`JSONAnswerPolicy.qwenWhitespaceCap`) | Constrained Qwen JSON answers allow at most 64 bytes of JSON whitespace in a row outside strings, and a value that delimits itself takes its terminator only, as Gemma's do, so a model reaching for a refused code fence cannot fill `max_tokens` with blank lines ([constrained Qwen JSON answers](../architecture/inference.md#constrained-qwen-json-answers)). The off words restore unbounded whitespace. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_QWEN_JSON_TOOL_FREE_CHOICES` | `off`, `0`, `false`, `no` (trimmed, case-insensitive) disable; unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift` (`JSONAnswerPolicy.qwenToolFreeChoices`) | A Qwen JSON `response_format` request whose prompt renders no tool is grammar-constrained although it names a `tool_choice`: `auto` or `none` with no tools declared, or `none` (its tools are removed before rendering). The off words keep those requests prompt-only, as before. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_QWEN_JSON_ANSWER_RESERVE` | `off`, `0`, `false`, `no` (trimmed, case-insensitive) disable; unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift` (`JSONAnswerPolicy.qwenAnswerReserve`) | A constrained Qwen JSON answer whose prompt opens a thought keeps half of `max_tokens`, 64 to 256 tokens, for the answer: with only that much left, the thought must end (`</think>`; with `max_tokens` of 65 or less, at its first token), as GPT-OSS's JSON answers do ([constrained Qwen JSON answers](../architecture/inference.md#constrained-qwen-json-answers)). The off words let the thought run to the budget. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_BONSAI9B_JSON_ANSWERS` | `off`, `0`, `false`, `no` (trimmed, case-insensitive) disable; unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift` (`JSONAnswerPolicy.bonsai9BEnabled`) | The Bonsai 2 9B's JSON `response_format` answers are grammar-constrained under Bonsai's contract, on a single Mac and for answer-first prompts; its JSON rows decode without drafting, and a decode step holding one does not speculate ([constrained Qwen JSON answers](../architecture/inference.md#constrained-qwen-json-answers)). The off words keep them prompt-only. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_QWEN4_JSON_ANSWERS` | unset (or any other value) = Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`); `1`, `on`, `true`, `yes` = Flash-Next (`qwen4_exp`, `qwen4_exp_text`) too; `0`, `off`, `false`, `no`, `none`, `disabled` = neither (trimmed, case-insensitive) | Qwen4-35B-A3B | `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift` (`JSONAnswerPolicy.qwen4Admits`, `profile`); `provider-swift/Sources/ProviderCore/Inference/JSONAnswerConstraint.swift` (`JSONAnswerBoundary.startsAtValue`) | Qwen4 JSON `response_format` answers (`json_object`, `json_schema`) are grammar-constrained under Qwen 3.5's contract, on a single Mac whose engine runs token constraints, text and media requests alike ([constrained Qwen JSON answers](../architecture/inference.md#constrained-qwen-json-answers)). They behave as Qwen 3.5's: the thought and its answer reserve, the whitespace cap, tool-free choices, and `format` / `pattern` checked after generation, never in the grammar. With the whitespace cap on, the answer starts at its value, so the plain response and the stream return the same JSON text. Before, these answers were prompt-only: a stream could return the model's code fence or an answer that breaks its schema. Off: prompt-only, as before. Other families are unaffected, and `DARKBLOOM_JSON_ANSWER_GRAMMAR=qwen` also turns Qwen4 off. Read once per process. Forwarded to the LaunchAgent. |
| `DARKBLOOM_GEMMA_COMPAT_SCHEMA_READING` | exact `1` enables; any other value and unset disable | off | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/Parsers/GemmaFunctionParser.swift` (`GemmaFunctionParser.compatSchemaReading`) | When the strict Gemma parser refuses a call (a string whose markers the model left out, for example), the compatibility reader reads each unquoted scalar by its property's schema, as the strict parser does: a typed field gets its value, and a string-only field keeps the exact text (`1.10`, `5551234`, `02134`). Off, the compatibility reader keeps each unquoted value's text, typed fields included, as before. Types change only from the text the model wrote. Read once per process by the SDK; forwarded to the launchd job. Inert on the SDK version this release pins; takes effect once the SDK change that reads it merges and the provider's pin moves. Off by default. |
| `DARKBLOOM_GEMMA_QUOTED_LITERALS` | exact `1` enables; any other value and unset disable | off | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/Parsers/GemmaFunctionParser.swift` (`GemmaFunctionParser.quotedLiterals`) | A marker-quoted `true`, `false` or `null` in a Gemma tool call becomes that literal only where its property's declared `type` (one type, or a list of types without `string`) includes `boolean` or `null`; a field whose types include `string`, an `anyOf` / `oneOf` / `allOf` / `not` / `if` / `$ref`, or no `type` keeps the text. Off, quoted values stay strings unless they are numbers (`DARKBLOOM_GEMMA_SCHEMA_COERCION`). Read once per process by the SDK; forwarded to the launchd job. Inert on the SDK version this release pins; takes effect once the SDK change that reads it merges and the provider's pin moves. Off by default. |
| `DARKBLOOM_GEMMA_SCHEMA_COERCION` | exact `1` enables; any other non-empty value is off | **on** (provider default since 0.10.13, `SDKFeatureDefaults`, process-wide); `0` restores 0.10.12's strings | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/Parsers/GemmaFunctionParser.swift` (`GemmaFunctionParser`) | Gemma quoted numeric tool arguments: a marker-quoted number for an integer/number parameter is typed by the tool's schema at frame close ([parser behavior](../architecture/inference.md#gemma-quoted-numeric-tool-arguments)). Read once per process; set it before starting the provider (reinstall for the service), `0` and a restart roll back. Forwarded by the LaunchAgent. |
| `DARKBLOOM_GEMMA_AUTO_TOOL_FRAME_AT_LIMIT` | `1`, `true`, `yes`, `on` enable (trimmed, case-insensitive); unset or any other value disables | off | `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaAutoCallCheck.swift` (`GemmaAutoCallCheck.frameAtLimitEnabled`); `provider-swift/Sources/ProviderCore/Inference/Streaming/NativeToolStreamRouter.swift` (`settlesGemmaFrameAtLimit`) | Settles a Gemma 4 `auto` call frame that is open when the output limit cuts the stream instead of dropping it as unparsed (`finishGemmaFrameAtLimit`). Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_GPTOSS_FINAL_EXIT` | `0`, `off`, `false` disable (trimmed, case-insensitive); unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/GenerationLoopExitThinking.swift` (`GenerationLoopExitThinkingPolicy.finalExit`) | GPT-OSS requests without tools enter the final channel when analysis ends; off keeps the exit to requests that declare tools. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_LATER_SYSTEM_AS_USER` | `1`, `true`, `yes`, `on` enable (trimmed, case-insensitive); unset or any other value disables | off | `provider-swift/Sources/ProviderCore/Inference/Prompting/Inkling2PromptContract.swift` (`Inkling2PromptContract.laterSystemTurnsAsUser`) | Inkling 2 renders each system turn after the first other turn in place as a user turn, content unchanged; leading system messages, tool turns and order are untouched. Read once at launch; forwarded to the LaunchAgent. |
| `DARKBLOOM_LOOP_GUARD` | `0`, `off` disable; `1`, `on` or unset keeps the default list; any other value is a comma-separated `model_type` list | on for the default model types | `provider-swift/Sources/ProviderCore/Inference/Streaming/GenerationLoopGuardPolicy.swift` (`GenerationLoopGuardPolicy`) | Turns a repeating thought loop into an end of turn for eligible model types, except constrained and JSON answers. A list replaces the default model types. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_NEMOTRON_SUPER_TOOL_GRAMMAR` | off word (`off`, `0`, `false`, `no`, `none`, `disabled`, trimmed, any case) disables; unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Tools/NemotronSuperToolGrammar.swift` (`NemotronSuperToolGrammar.enabled`) | Nemotron Super `auto` tool calls follow the grammar of the caller's declarations; an off word returns unconstrained calls. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_NEMOTRON_TOOL_GRAMMAR` | off word disables; unset or on word enables | on | `provider-swift/Sources/ProviderCore/Inference/Tools/QwenStrictToolGrammar.swift` (`QwenStrictToolGrammar.nemotronEnvironmentKey`) | Nemotron 3.5 Lightning `auto` calls follow their declared grammars for every tool; an off word restores unconstrained calls. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_QWEN36_STRICT_NULLABLE_CHOICE` | `1`, `true`, `yes`, `on` enable (trimmed, case-insensitive); unset or any other value disables | off | `provider-swift/Sources/ProviderCore/Inference/Tools/QwenStrictToolGrammar.swift` (`QwenStrictToolGrammar.nullableChoiceEnvironmentKey`) | Opts the qualified Qwen 3.6 build into parser-verified strict string/null alternatives. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_SUB_FLOOR_REFUSAL` | `0`, `off`, `false`, `no` disable (trimmed, case-insensitive); unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+MemoryConcurrency.swift` (`EngineV2Bridge.subFloorRefusalEnabled`) | An EngineV2 slot whose KV grant is below `UnifiedMemoryCap.minimumLoadKVBytes` advertises width 0 and refuses new requests; off keeps its width and serves, as 0.10.19 did. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_UNAUTHORIZED_RECOVERY` | `legacy` or an off word (`0`, `off`, `false`, `no`) selects legacy; unset or any other value selects standard | standard | `provider-swift/Sources/ProviderCore/Coordinator/UnauthorizedConnectionRecovery.swift` (`UnauthorizedConnectionRecovery.timing`) | Timing for re-registering a connection the coordinator keeps refusing to route: standard waits 11 minutes plus 0..<10 minutes jitter then at least an hour; legacy waits 15 minutes plus 0..<15 minutes then 30 minutes doubling to 4 hours. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_FOLD_SYSTEM` | `0`, `false`, `off`, `no` disable (trimmed, case-insensitive); unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/Inkling2PromptContract.swift` (`Inkling2PromptContract.foldsSystemMessages`) | Inkling 2 folds its text-only system turns into one leading system message, in order, joined with a blank line; a system turn that holds anything but text leaves the messages unchanged. Off renders later system turns in place, as the template does. `DARKBLOOM_INKLING_LATER_SYSTEM_AS_USER` on takes precedence. Read once at launch; forwarded to the LaunchAgent. |
| `DARKBLOOM_INKLING_THINKING_OFF_SKIPS_THOUGHT` | `1`, `true`, `yes`, `on` enable; `0`, `false`, `no`, `off` disable (trimmed, case-insensitive); unset or any other value keeps the default | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/Inkling2ThinkingOffPolicy.swift` (`Inkling2ThinkingOffPolicy.skipsThought`) | An Inkling 2 request with thinking off also bans the thought opener `<|content_thinking|>` through its logit bias, so the reply starts with its answer or call; the caller's seed and other biases are kept. Off leaves the thought to be withheld as before. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_CANCELLED_ROW_ADMISSION_WAIT` | `0`, `off`, `false` disable (trimmed, case-insensitive); unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+ServiceAllowance.swift` (`CancelledRowAdmissionWait`) | A request refused for capacity while a cancelled row, or a finished one that is not saving a checkpoint, still holds its place waits, at most `bound = .seconds(2)`, for that row's release, then asks once more after the same ownership and deadline checks; it admits nothing before the release. Off refuses at once, as before. Read once per process; forwarded to the LaunchAgent. |
| `DARKBLOOM_MTP_MUSE_GLIMMER_DEPTH` | `fixed`, `adaptive` (trimmed, case-insensitive); any other value keeps `fixed` with a warning | `fixed` | `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift` (`museGlimmerDraftDepth`) | Exact Muse Glimmer drafts its cap every round (`fixed`) or lets the engine's controller pick a depth up to the cap (`adaptive`). The policy is part of the complete-checkpoint identity. Read when a slot is built; forwarded to the LaunchAgent. |
| `DARKBLOOM_MTP_MUSE_GLIMMER_ROWS` | `wide`, `2`, `1` (trimmed); any other value keeps `wide` with a warning | `wide` | `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift` (`museGlimmerSpeculativeRows`, `applyMuseGlimmerSpeculativeRows`) | How many decoding requests one exact Muse Glimmer round may hold: up to four (`wide`), two (`2`) or one (`1`), with the fixed depth by planned decode rows. The batch is part of the complete-checkpoint identity. Read when a slot is built; forwarded to the LaunchAgent. |
| `DARKBLOOM_MUSE_GLIMMER_REFERENCE_TOOL_CALLS` | `0`, `off`, `false` disable (trimmed, case-insensitive); debug builds only | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/MuseGlimmerToolCallReading.swift` (`MuseGlimmerToolCallReading`) | Muse Glimmer's tool channels are read as its reference servers read them, then held to the request's own rules: `auto` without `strict` returns each complete invoke as generated, and a `strict` tool or a forced choice refuses one off its declarations as the model's noncompliance (422). Off restores the SDK's strict parser. A release build is always on. Forwarded to the LaunchAgent. |
| `DARKBLOOM_MUSE_GLIMMER_REFERENCE_PROMPT` | `0`, `off`, `false` disable (trimmed, case-insensitive); debug builds only | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/MuseGlimmerReferencePrompt.swift` (`MuseGlimmerReferencePrompt`) | Muse Glimmer's prompt renders as its reference servers render it: the caller's tool declarations, system messages merged when the body has a `developer` message, and the service's added instructions appended to the leading system message or the last user turn. Off renders the earlier prompt. A release build is always on. Forwarded to the LaunchAgent. |
| `DARKBLOOM_CLUSTER_SESSION_DIGESTS` | `0` disables (exact); any other value and unset enable | on | `provider-swift/Sources/ProviderCore/Coordinator/NativePairMemberControl.swift` (`makeSessionStatus`) | A pair member's `cluster_session` report carries `data_plane_transcript_sha256` and `helper_code_directory_sha256` when valid ([verified cluster session fields](protocol-messages.md#verified-cluster-session-fields)); `0` omits both and keeps the base report. Forwarded to the LaunchAgent. |

### LaunchAgent forwarding registry

[`LaunchAgentForwardingRegistry`](../../provider-swift/Sources/ProviderCore/Service/LaunchAgentForwardingRegistry.swift)
is the single catalog of every environment variable a LaunchAgent forwards from
the installing shell into an installed job: the provider service (and the
cluster service, which shares its environment), and the crash-recovery watchdog
(`WatchdogAgent.passthroughEnvKeys`). Each registry entry names its destination
and value contract: verbatim non-empty values (including every off word),
explicit empty preserved (`DARKBLOOM_GEMMA4_NAX_ROW_MAP`), reviewed exact values
(`DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE`: `0`, `2048`, `4096`, `8192`;
`DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION` and
`MLX_GATHER_QMM_EXPERT_SLICES`: exact `1`), Qwen4 restore-only kill switches
(`Qwen4KillSwitches`), parser-accepted Qwen4 network policy values
(`DARKBLOOM_QWEN4_CHIP_TIERS`, `DARKBLOOM_QWEN4_TIER_CONCURRENCY`), canonical
memory availability, Qwen4 n-gram residency (the projected
`DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` switch; its separate
`DARKBLOOM_QWEN4_PLE_RESIDENCY` override is forwarded unchanged as a regular
non-empty value; a release build forwards neither), and the single-Mac mixed-prefill entry
(`DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL=gemma-4-26b-qat-4bit=1024`).
`LaunchAgentForwardingRegistryTests` pins each rule in foreground and installed
plists, every off word and reviewed value, and requires every forwarded key to
be named in this reference or the [CLI reference](../provider/cli-reference.md).
`darkbloom restart` reuses the saved plist; `darkbloom stop` then `darkbloom
start` with the intended environment regenerates it.

### SDK feature defaults

Some switches are read by the SDK itself (`libs/mlx-swift-lm`), which keeps each of them off unless set. The provider decides their defaults (`SDKFeatureDefaults`): a switch the environment (the shell, or the LaunchAgent plist, which forwards each key) sets to a non-empty value is the operator's on every model, so `<KEY>=0` is the kill switch and restores the 0.10.12 behaviour and `1` turns it on everywhere. A switch left unset or empty follows the release's default, which is on only where it was measured in its ON state:

- **Per build:** `DARKBLOOM_CONSTRAINT_SPANS` and `DARKBLOOM_CBV2_MTP_GRAMMAR` are passed to each engine's MTP configuration by the slot factory, on for the exact model ids in `constraintSpansBuilds` / `grammarMTPBuilds` (never another quantization, a fine-tune or a local path) and off for every other build; constraint spans are also on for every model type `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR` holds (`ToolArgumentGrammar.covers`, `qwen4_moe` among them), so a held tool request's reasoning and text draft; grammar MTP's default applies only where constraint spans are on (they were measured together), except on the native builds in `nativeGrammarMTPBuilds` (GLM-5.3-Flash), which have no constraint spans. Grammar MTP is also on, by model type, for Qwen4-35B-A3B (`qwen4GrammarMTPModelTypes`: `qwen4_moe`, `qwen4_moe_text`) where constraint spans are on, unless `DARKBLOOM_QWEN4_MTP_GRAMMAR` (or the shared switch) is `0`. `DARKBLOOM_NATIVE_REASONING_BUDGET` admits `reasoning.max_tokens` for the families in `reasoningBudgetFamilies` (`NativeReasoningBudget.isEnabled(for:)`). Penalty-row MTP is on for the exact ids in `penaltyRowBuilds` (the catalog Qwen 3.5/3.6 builds and `gemma-4-26b-qat-4bit`); `DARKBLOOM_MTP_PENALTY_ROWS` is a kill switch only (`0` keeps penalty rows target-only as in 0.10.15; `1` cannot widen the builds). Repetition-penalty-row MTP is on for the exact ids in `repetitionPenaltyRowBuilds` (the same builds); `DARKBLOOM_MTP_REPETITION_PENALTY_ROWS` is likewise a kill switch only. Stop-string-row MTP is on for the exact ids in `stopStringRowBuilds` (`gemma-4-26b-qat-4bit`); `DARKBLOOM_MTP_STOP_STRING_ROWS` is likewise a kill switch only. Logprob-row MTP is on for the exact ids in `logprobRowBuilds` (Inkling 2 Mini) and needs exact acceptance; `DARKBLOOM_MTP_LOGPROB_ROWS` is likewise a kill switch only. The load log names the per-build switches an engine turned on.
- **Process-wide:** switches the SDK reads with no per-model hook (`onByDefault`; with a budget family listed, also `DARKBLOOM_NATIVE_REASONING_BUDGET`, so every engine accepts budget rows) are set by every `darkbloom` process at its entry, before any command or early branch. The process records them in `DARKBLOOM_SDK_DEFAULTS_INJECTED`, which its children inherit, so a `darkbloom` child (the desktop app's workers, a cluster service's parts) does not take them for the operator's; the marker is trusted only for the keys this mechanism injects. A default the provider injected is never written into a service plist, so an installed service follows the running release's defaults, and it does not keep a reviewed deadline profile from applying (profiles are pinned to the provider version). A shell started from a `darkbloom` child inherits the marker: a `KEY=1` exported there still counts as the release's.
- **Shipping profile:** a start that serves Qwen4-35B-A3B on an M5 Ultra or M5 Max also sets the [shipping profile](#qwen4-35b-a3b-shipping-profile) at the same point, over chip defaults for the same keys, recorded in the same marker.

`darkbloom start` prints `SDK feature defaults on: …` (the switches and the builds or families they cover); `darkbloom benchmark` prints it on stderr. Each MTP engine also logs the switches turned on for its slot, `engine_v2: <model> SDK feature defaults on: <switches> (model type <type>)`, to the serve log (stderr) as well as the unified log; a default a model type turns on names no build, so only this line shows it. Which switches are on by default in this release: the Default column of each row. Source: `provider-swift/Sources/ProviderCore/Config/SDKFeatureDefaults.swift` (`SDKFeatureDefaults`).

### Qwen4-35B-A3B shipping profile

On an M5 Ultra (`Apple M5 Ultra`, `applegpu_g17d`), a `darkbloom` process that serves exactly one model, Qwen4-35B-A3B, applies this profile when it starts, beside the [SDK feature defaults](#sdk-feature-defaults) (`SDKFeatureDefaults.apply`, `launchShippingProfile`, `qwen4A3BUltraSettings`). It is the measured three-prompt overlap policy: three partial prefills on the 2,048-token grid in 6,208-token steps, with its kernel, MTP and scheduling settings, the wide sparse selector with key-major three-row scores and deferred recurrent commits. The 2,048 grid comes only from this profile; the code default is 4,096 on every chip. A process that may serve other models reads fewer prompt tokens a step (`DARKBLOOM_QWEN4_SHARED_STEP_TOKENS`).

The process decides from its own arguments, config, environment and GPU, for the models its start actually serves (`SDKFeatureDefaults.shippingProfile`, `servedModels`), so a launchd relaunch, `darkbloom restart` and an update apply the running release's profile, and a service plist never carries it:

| Start | Profile |
|---|---|
| The service's network process (`start --foreground … --model <id>`, `--local-endpoint` too), launched by launchd, whose config (`--config`/`-c`, else the default path) names `[backend] enabled_models` | Applied when that list holds exactly the model: launchd's process serves it over the `--model`s baked into its job (`LaunchAgent.usesPinnedModelSelection`), and `darkbloom switch` saves a selection there |
| Any other `start --foreground` (Only me's `--local` job too) and `start --local --here` (`--solo` too) | Applied for its only `--model`; naming none, when `[backend] enabled_models` holds exactly that model (`--all` and an empty list serve every model: none) |
| A serving start that may serve the model beside others: several models that include it, every model (`--all`, or an empty list), or a network start whose config records Autopilot consent (`[backend.model_autopilot]`, `ModelAutopilotSettings.hasConsent`) | The [shared form](#shared-form-beside-other-models): the settings that reach the A3B alone |
| `start` that installs the service | Applied in that process for its only `--model`, recorded as built in and therefore never written into the plist; the service decides its own |
| A start that picks its models later (the picker), several models without the A3B, `--model=<id>`, another model, a serving start whose config is unreadable or named as `--config=<path>`, a cluster member (`--cluster-member`) or session (`--distributed`), any other command | None |
| The A3B and Flash-Next, whether this Mac [offers](#flash-next) or refuses it (`FlashNextLoadRefusal`) | The shared form |
| An M5 Max, also where the A3B is the only model | The [shared form](#shared-form-beside-other-models) of `m5MaxSettings`; none with `DARKBLOOM_QWEN4_M5_MAX_PROFILE=0` |
| Any other GPU, `DARKBLOOM_QWEN4_KERNEL_PROFILE` set, or `DARKBLOOM_QWEN4_SHIPPING_PROFILE=0` | None |

#### Shared form beside other models

A process that may serve other models, and every one on an M5 Max, gives the A3B the profile without changing them (`SDKFeatureDefaults.sharedShippingProfile`, `shippingScope`):

| Settings | In a shared process |
|---|---|
| Read on Qwen4 model paths only (`DARKBLOOM_QWEN4_*`, `MLXFAST_QWEN4_*`, `DARKBLOOM_CBV2_SHARED_INDEX_RAMP`, `DARKBLOOM_CBV2_TOPK_ROWS`, `DARKBLOOM_CBV2_FILTERED_DRAW`), less the rows below | Set when the process starts. Another family's slot is built without them (`slotEnvironment`), so its saved prefix cache stays valid |
| `DARKBLOOM_CBV2_STEP_TOKENS`, `DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS`, `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL`, `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE`, `DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS` | Given to the A3B's slot, never set in the process. One decode-only step follows each 4,096 prompt tokens, where the A3B served alone has two after each chunk (`DARKBLOOM_QWEN4_SHARED_HOLD_SPAN`, `sharedShippingValues`). `DARKBLOOM_CBV2_STEP_TOKENS` is `4096` and `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` `4096` here, `6208` and `2048` where the A3B is served alone: one 4,096-token prompt chunk a step (`DARKBLOOM_QWEN4_SHARED_STEP_TOKENS`) |
| `DARKBLOOM_CBV2_MTP_ACCOUNTING`, `DARKBLOOM_MTP_DEFER_RECURRENT_COMMIT` | Set on the A3B's engine (`CBv2MTPConfig.countsPlainEmissions`, `defersRecurrentCommits`) |
| `DARKBLOOM_QWEN4_WIRED_RESIDENCY` | Not one of the profile's settings, but on for the A3B's slot on an M5 Ultra with 256 GB or more unless set otherwise: it holds the memory the wired limit holds for the A3B served alone |
| `MLX_ENABLE_TF32`, `DARKBLOOM_QWEN4_WIRED_LIMIT` | Left at their defaults: they reach every model |
| `DARKBLOOM_CBV2_MTP_COLD_REFRESH`, `DARKBLOOM_CBV2_MTP_FIXED_DEPTH_GATE` | Left at their defaults: they change nothing for the A3B at the profile's fixed draft depth |
| `DARKBLOOM_QWEN4_PREFILL_SHORT_RANGE_AHEAD`, `DARKBLOOM_QWEN4_PROMPT_PAIR`, `DARKBLOOM_QWEN4_PROMPT_PAIR_BESIDE`, `DARKBLOOM_QWEN4_PROMPT_PAIR_IMAGES` | Left at their defaults: they speed up prompts over 2,048 tokens where the A3B is served alone, and gain nothing with the 4,096-token chunk here |

Such a process refuses no model, and Autopilot may place any. So a start takes no profile where a Qwen4 model the settings are not proven for could load: where Flash-Next loads and is not listed in `shippingProfileCompanions` (it is listed), or where the models it serves include a Qwen4 checkpoint under another name, or one whose type cannot be read (`servesOtherQwen4`). Another checkpoint of the A3B's own architecture that is added while such a process runs loads under the settings read on Qwen4 paths. `darkbloom start` prints `Shipping profile (Qwen4-35B-A3B beside other models, Apple M5 Ultra): …`, and the A3B's load logs the settings given to its slot and engine. `DARKBLOOM_QWEN4_SHIPPING_PROFILE=0` turns the shared form off too, and an operator's value for any key wins.

#### Served alone

Where the A3B is the only model on an M5 Ultra, the profile's settings are process-wide: MLX reads `MLX_ENABLE_TF32` once for every model, the SDK reads several MTP keys once for every MTP engine, and the provider reads the step budget and partial-prefill cap for every slot. So a process that applied the profile loads only the model it was decided for (another ID of the same Qwen4-35B-A3B build included) and refuses every other load before any eviction, weight hash or reservation, as a transient 503 (`SDKFeatureDefaults.shippingProfileRefusal`, `ProviderLoop.ensureModelLoaded`). The reason names the profile, the model it serves and the process-wide keys it set (`processWideShippingKeys`), never their values; the serve log records it and `darkbloom status` shows it as the last model load error. Where a refusal is reported by code, the code is `model_load_refused_profile` (`ShippingProfileLoadRefusal.code`). When the model set changes:

| Change while the profile is applied | Result |
|---|---|
| `darkbloom switch` to any selection with another model | Failed before any hash, drain or coordinator message; the old selection keeps serving and the saved selection is unchanged |
| An Autopilot operation whose target is another model, a load or a replace | With consent the snapshot says `plannable: false` (`unplannable_reason` `shipping_profile`), so the coordinator plans none. One that arrives is refused before it takes residency: `model_autopilot_status` `failed`, `error` `model_load_refused_profile`, no `started`, no victim unloaded (the A3B included). An operation for the A3B runs ([Autopilot](../architecture/model-autopilot.md#failure-modes)) |
| A coordinator `load_model` for another model | `load_model_status` `failed`, `error` `model_load_refused_profile`, before `started` |
| A coordinator-routed request for another model | The load refused as a transient 503, the `inference_error` of any load refusal: `failure_code` `capacity`, `error_reason` `model_load` |
| A local request for another model | HTTP 503, `code` `model_load_refused_profile`, the reason as its message ([direct mode](../provider/direct-mode.md#refused-request-shapes)) |
| A desired build or a verified prefetch of another model | Never fetched or staged as a desired build, never advertised, and the A3B is not dropped for it: it keeps serving |
| A selected model waiting in the recovery that is another model | Leaves the recovery; nothing is evicted for it |
| A scheduled window's new selection naming another model | Its loads refused; resident models keep serving |
| A new `darkbloom start` naming the models (it drains, saves the selection and relaunches the service) | The new process decides the profile for them |
| A process started without the profile (another model, several, or the switch at `0`) switched to the A3B alone | Serves it without the profile until its next start, which applies the whole profile; no setting is applied in between |

Only me serves exactly the models its start selected, and `darkbloom switch` refuses it, so its set never changes in-process.

The profile fills only keys the operator left unset or empty; any other operator value, a rollback included, wins over the profile and over a chip default for the same key. In a serving start the environment scrub runs first (`ServingProcessEnvironment.scrubAtLaunch`): it keeps an operator value only where the LaunchAgent would forward it (for a key only the profile uses, its rollback; `MLX_ENABLE_TF32` at exactly `0` or `1`), so a value it removes leaves the key to the profile. Profile values beat chip defaults. They are recorded as built in, like the SDK feature defaults (`DARKBLOOM_SDK_DEFAULTS_INJECTED`), so a service plist, `darkbloom switch-matrix --environment` and reviewed-profile checks never take them for the operator's, and a child `darkbloom` decides them again from its own start. A profile key that marker names is the release's at any value (`SDKFeatureDefaults.inherited`, `shippingProfileKeys`), because an operator value is never marked: a process an in-place update re-execs with an older release's environment drops that release's values and applies its own, and a key a later release drops from every profile stays listed in `retiredShippingKeys` so its marked value is cleared too. `darkbloom start` prints each built-in setting as `KEY=value` in its `SDK feature defaults on:` line, then `Shipping profile (Qwen4-35B-A3B, Apple M5 Ultra): N built-in settings; M left to operator values (KEY, …)`.

On an M5 Max (`Apple M5 Max`, `applegpu_g17s`) the same starts apply `SDKFeatureDefaults.m5MaxSettings`, always in the [shared form](#shared-form-beside-other-models), so the Mac refuses no model for them. They are the M5 Ultra's values without the prompt settings (`m5MaxLeftOutKeys`: chunk size, step budget, prompts read side by side, writing turns, arrival order), without `DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS` (not measured there) and without the ones a shared process leaves at their defaults. `DARKBLOOM_QWEN4_M5_MAX_PROFILE=0` applies none; the LaunchAgent forwards `0` and `1`.

`DARKBLOOM_QWEN4_SHARED_HOLD_SPAN` sets how many tokens of one prompt the A3B reads between the steps its writing requests get to themselves, in a process that may serve other models on an M5 Ultra: exactly `4096` or `2048`; unset or any other value is `4096` (`SDKFeatureDefaults.sharedHoldSpanDefault`, `CBv2SchedulerConfig.decodeHoldSpanTokens`). With the default prompt chunk of 4,096 tokens (`DARKBLOOM_QWEN4_SHARED_STEP_TOKENS=4096`) both values hold a step after every chunk. They differ where that switch selects 2,048-token chunks (`2112`, `6208`): there `4096` leaves out the step between the two halves of a prompt of up to 4,096 tokens. `2048` holds a step after every chunk; served alone, the A3B holds two there. Only the A3B's slot sees it (`slotEnvironment`), so other models keep their own schedule, saved prefix cache and reviewed profile. The LaunchAgent forwards both values.

`DARKBLOOM_QWEN4_SHARED_STEP_TOKENS` sets the A3B's step budget, and with it its prompt chunk (`sharedStepChunks`), in a process that may serve other models on an M5 Ultra: exactly `2112`, `4096`, `4160` or `6208`; unset or any other value is `4096` (`SDKFeatureDefaults.sharedStepTokensDefault`). At `4096` a step reads one 4,096-token chunk and nothing beside it, as in 0.11.0, so a prompt of up to 4,096 tokens is read in one step also while another model is busy, and the short rest of a longer one never waits for another prompt's chunk. `4160` reads the same chunk and leaves 64 tokens beside it for requests already writing or the short rest of another prompt. `2112` reads one 2,048-token chunk a step, `6208` up to three side by side, as where the A3B is served alone. Qwen4-35B-A3B's answers depend on where a prompt is cut: with 2,048-token chunks they equal those of the model served alone, with 4,096-token chunks those 0.11.0 gives beside other models. It is read at start and hidden from every model's slot, so other models keep their own budget and saved prompts. An operator's `DARKBLOOM_CBV2_STEP_TOKENS` or `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` still wins; the first reaches every model in the process. The LaunchAgent forwards the four values.

`DARKBLOOM_FASTER_0113=0` turns off the speed settings 0.11.3 makes and 0.11.2 did not, on every chip and for every model (`SDKFeatureDefaults.fasterIn0113`). Each of them takes its rollback; an operator's own value for one of them wins, and the settings 0.11.2 made stay. Repairs, as `DARKBLOOM_CONSTRAINT_SPAN_BUDGET`, `DARKBLOOM_INKLING2_MIXDOWN_OUTS` and `DARKBLOOM_INKLING2_DSPARK_SDPA_DIRECT`, are not part of it and stay on, and so does what 0.11.3 changed without a setting. The kernel lists 0.11.3 adds for Gemma 4 and Inkling 2 (`DARKBLOOM_KERNEL_WARMUP`, `DARKBLOOM_INKLING2_KERNEL_LIST`) and their early kernel test (`DARKBLOOM_EARLY_ENGINE_PREPARATION`) are not part of it either: they change no answer and have these switches of their own. Unset or `1` changes nothing. The start names what it turned off. Read once, at process start; the LaunchAgent forwards `0` and `1`.

`0` turns a setting of the profile off, also where the table's rollback is another value: a start takes `0` for `DARKBLOOM_QWEN4_QSA_ROWS_WIDE_BN` as `32`, and writes that into the service plist (`LaunchAgentForwardingRegistry.zeroStandsFor`). A setting whose rollback is its profile value only pins what the SDK does anyway: it has no off, and a `0` for it is left out. A start names every setting it left out because the service does not take its value, with the values it does take.

`DARKBLOOM_QWEN4_SHIPPING_PROFILE` switches the whole profile: unset or `1` applies it, exactly `0` applies none (every key then follows its code or SDK default). Other spellings are not read. The LaunchAgent forwards `0` and `1` to the installed service.

A key set in the shell that runs `darkbloom start` reaches the installed service through its own forwarding rule:

| Operator value | Installed service |
|---|---|
| A rollback below that differs from the profile value | The rollback, which always reaches the service (`LaunchAgentForwardingRegistry.shippingProfileRules` for keys nothing else forwards) |
| Any other value | What the key's own forwarding rule keeps |

A profile value is not operator input: a Qwen4 kill switch forwards only its restoring value (`Qwen4KillSwitches.passthrough`) and a key only the profile uses forwards only its rollback, so a profile value that turns a path on never persists in a service the profile does not cover. Each rollback reproduces the key's unset behaviour given the rest of the profile (`DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE=4096` is the code default grid on every chip), and one equal to the value marks a key the profile pins at a value that behaves as unset. Two exceptions: no value reproduces unset `DARKBLOOM_QWEN4_EXACT_SHARED_GATE`, because the SDK's readers disagree (some take unset as on, others as off); its rollback `0` turns every reader off, and `DARKBLOOM_QWEN4_SHIPPING_PROFILE=0` leaves it unset with the rest of the profile. `DARKBLOOM_QWEN4_MTP_RESCORE_K=0` pins the SDK's Qwen4-35B-A3B default (no exact rescoring) against a later default change, and its rollback `8` restores the overlap measurement's rescoring. The profile leaves `DARKBLOOM_QWEN4_MTP_LIST_IDS` to the SDK, whose default sizes each request's draft list up to 4,096 ids, so long-prompt drafts stay on the list instead of scoring the whole drafter head. `DARKBLOOM_QWEN4_QSA_WIDE_BN=8` gives the decode wide scorer eight-key subtiles (the same score bits); `32` is the parent kernel, which unset selects because the profile never sets `DARKBLOOM_QWEN4_PLAIN_LONGCTX_STACK`. The n-gram table keeps the SDK's per-type residency, so `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD`, `DARKBLOOM_QWEN4_PLE_RESIDENCY` and the `provider.toml` residency map still decide it. Both prefix caches keep their defaults: the measurement turned them off only to repeat runs. With three partial prefills the first-token deadline forecast is bypassed (`EngineV2Factory.prefillDeadlineProjectionSupported`). The copy head keeps the SDK default, which does not wait; `DARKBLOOM_QWEN4_MTP_COPY_HEAD_WAIT=1` waits, as the measurement arm did. Prompt replay comes from the SDK default; the profile never sets `DARKBLOOM_QWEN4_MTP_SKIP_PROMPT_REPLAY`, because any value of it turns off three-row drafts. Key-major three-row scores (`DARKBLOOM_QWEN4_QSA_B3_K_FIRST=1`, `Qwen4ExpWideSelect.keyMajorRequested`) engage only with `DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE` at exactly `1` and neither `DARKBLOOM_QWEN4_PLAIN_LONGCTX_STACK` nor `DARKBLOOM_QWEN4_QSA_BLOCK_BITMAP` set; neither the profile nor a chip default sets those two, and one-row decode is unchanged. The serve log confirms the load with `[qwen4-k-first-b3-v2] wide=1 load=passed banks=10`. An explicit `DARKBLOOM_QWEN4_KERNEL_PROFILE` skips the whole profile, K-first included.

| Key | Profile value | Rollback |
|---|---|---|
| `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL` | `1` | `0` |
| `DARKBLOOM_CBV2_FILTERED_DRAW` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS` | `3` | `1` |
| `DARKBLOOM_CBV2_MTP_ACCOUNTING` | `1` | `0` |
| `DARKBLOOM_CBV2_MTP_COLD_REFRESH` | `1` | `0` |
| `DARKBLOOM_CBV2_MTP_FIXED_DEPTH_GATE` | `0` | `0` |
| `DARKBLOOM_CBV2_SHARED_INDEX_RAMP` | `1` | `0` |
| `DARKBLOOM_CBV2_STEP_TOKENS` | `6208` | `2048` |
| `DARKBLOOM_CBV2_TOPK_ROWS` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_MTP_DEFER_RECURRENT_COMMIT` | `1` | `0` |
| `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` | `2048` | `4096` |
| `DARKBLOOM_QWEN4_ATTENTION_PLACES` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_CACHE_ATTENTION` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_CACHE_ATTENTION_ALONE` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_COHORT_MIXER_ROWS` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_COHORT_ONE_WINDOW` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_COHORT_WINDOW_ROWS` | `9` (not on an M5 Max) | `4` |
| `DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS` | `2` (`1` in the [shared form](#shared-form-beside-other-models)) | `1` |
| `DARKBLOOM_QWEN4_DENSE_WINDOW_1K` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_DRAFT_LIST_FUSED` | `1` | `0` |
| `DARKBLOOM_QWEN4_DRAFT_RESCORE_FAST` | `1` | `0` |
| `DARKBLOOM_QWEN4_DRAFT_RESCORE_FUSED` | `1` | `0` |
| `DARKBLOOM_QWEN4_DRAFT_RESCORE_PANEL` | `1` | `0` |
| `DARKBLOOM_QWEN4_DRAFT_RESCORE_TILES` | `0` | `0` |
| `DARKBLOOM_QWEN4_EXACT_SHARED_GATE` | `1` | `0` |
| `DARKBLOOM_QWEN4_FINAL_HC_ROWS` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_FUSED_OUTPUT_SUMS` | `1` | `0` |
| `DARKBLOOM_QWEN4_GDN_MULTIROW_DEFERRED` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_GDN_W23_VEC` | `1` | `0` |
| `DARKBLOOM_QWEN4_HC_DOWN_16K` | `1` | `0` |
| `DARKBLOOM_QWEN4_HC_FOLD_OPT` | `1` | `0` |
| `DARKBLOOM_QWEN4_HC_PAIR_FIXED` | `1` | `0` |
| `DARKBLOOM_QWEN4_HC_PREFILL_NAX` | `1` | `0` |
| `DARKBLOOM_QWEN4_HC_PREFILL_NAX_RACE` | `1` | `0` |
| `DARKBLOOM_QWEN4_HOST_INDEX_INTEGERS` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_IMAGE_PIPELINE` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_INDEX_QUERY_NARROW_SG1` | `1` | `0` |
| `DARKBLOOM_QWEN4_JOINT_INDEX` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_JOINT_KV` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MAGIC_PROMPT_EXPERT` | `1` | `0` |
| `DARKBLOOM_QWEN4_MIXED_LONG_ROWS` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MOE_DOWN_SB` | `1` | `0` |
| `DARKBLOOM_QWEN4_MOE_FRONT_WORDS_COMPACT` | `1` | `0` |
| `DARKBLOOM_QWEN4_MOE_ROUTE_ONCE` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_BY_DRAFTER` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MTP_COHORT_DRAFT_LISTS` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MTP_COHORT_SECOND_DRAFT` | `0.65,0` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MTP_COHORT_SMALL_PLAN_CAP` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_COPY_PACK` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_COPY_REALIGN_CONTIGUOUS` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_COPY_REALIGN_LONG_MIN` | `28` | `28` |
| `DARKBLOOM_QWEN4_MTP_COPY_STEP` | `5` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MTP_COPY_STEP_ALONE` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MTP_COPY_STEP_MATCH` | `4` (not on an M5 Max) | `6` |
| `DARKBLOOM_QWEN4_MTP_DENSE_HISTORY` | `16384` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MTP_DEPTH_POLICY` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_DRAFTS_SUBMITTED_ONCE` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MTP_DRAFT_PICK` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_FIXED_DEPTH` | `3` | `0` |
| `DARKBLOOM_QWEN4_MTP_FUSE_EMBED_NORMS` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_FUSE_FC_LOWGPR` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_FUSE_FINAL_HC_RESIDUAL` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MTP_GRAMMAR_STEP_MASKS` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MTP_HISTORY_IN_TURN` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_MTP_NEXT_STATE` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_PAIR_DEDUP_HEAVY_FIRST` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_PAIR_FILL` | `2` | `0` |
| `DARKBLOOM_QWEN4_MTP_PAIR_FILL_AFTER` | `1` | `0` |
| `DARKBLOOM_QWEN4_MTP_PAIR_LEAD` | `21` | `19` |
| `DARKBLOOM_QWEN4_MTP_PAIR_LEAD_BESIDE` | `18` | `19` |
| `DARKBLOOM_QWEN4_MTP_PAIR_LEAD_LATE` | `1` | `1` |
| `DARKBLOOM_QWEN4_MTP_PAIR_LEAD_WEAVE_EVERY` | `3` | `2` |
| `DARKBLOOM_QWEN4_MTP_RESCORE_K` | `0` | `8` |
| `DARKBLOOM_QWEN4_MTP_ROUTE_ONCE` | `1` | `0` |
| `DARKBLOOM_QWEN4_PACKED_HEAD_COMPACT` | `1` | `0` |
| `DARKBLOOM_QWEN4_PACKED_HEAD_GROUPS` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_PACKED_HEAD_R1` | `1` | `0` |
| `DARKBLOOM_QWEN4_PAIR_QSA_8X3X2` | `1` | `0` |
| `DARKBLOOM_QWEN4_PAIR_QSA_SUMS` | `1` | `0` |
| `DARKBLOOM_QWEN4_PFMOE_AHEAD` | `1` | `0` |
| `DARKBLOOM_QWEN4_PFMOE_AHEAD_DOWN` | `1ec` | `1ec` |
| `DARKBLOOM_QWEN4_PFMOE_AHEAD_UP` | `3ec` | `3ec` |
| `DARKBLOOM_QWEN4_PFMOE_AHEAD_V2` | `1` | `0` |
| `DARKBLOOM_QWEN4_PFMOE_REGFAST_VEC` | `1` | `0` |
| `DARKBLOOM_QWEN4_PFMOE_REG_FAST_WIDE` | `1` | `0` |
| `DARKBLOOM_QWEN4_PFMOE_SPLIT_EARLY` | `1` | `0` |
| `DARKBLOOM_QWEN4_PFMOE_WIDE_EARLY` | `1` | `0` |
| `DARKBLOOM_QWEN4_PLANE_HEAD_COHORT` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_PLANE_HEAD_FP16` | `1` | `0` |
| `DARKBLOOM_QWEN4_PLANE_HEAD_PAIR8` | `1` | `0` |
| `DARKBLOOM_QWEN4_PLANE_V3_F16` | `1` | `0` |
| `DARKBLOOM_QWEN4_PREFILL_SHORT_RANGE_AHEAD` | `1` | `0` |
| `DARKBLOOM_QWEN4_PROMPT_PAIR` | `1` | `0` |
| `DARKBLOOM_QWEN4_PROMPT_PAIR_BESIDE` | `640` | `0` |
| `DARKBLOOM_QWEN4_PROMPT_PAIR_IMAGES` | `1` | `0` |
| `DARKBLOOM_QWEN4_PROMPT_ROOM_MS` | `200` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_PROMPT_TAIL_1ROW_COALESCED` | `1` | `0` |
| `DARKBLOOM_QWEN4_PROMPT_TAIL_1ROW_ROLL2` | `1` | `0` |
| `DARKBLOOM_QWEN4_QSA_B3_K_FIRST` | `1` | `0` |
| `DARKBLOOM_QWEN4_QSA_PAIR8_SDPA` | `1` | `0` |
| `DARKBLOOM_QWEN4_QSA_POOLED_KEY_KERNEL` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_QSA_QK_FAST` | `1` | `0` |
| `DARKBLOOM_QWEN4_QSA_ROWS_WIDE_BN` | `8` (not on an M5 Max) | `32` |
| `DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT_W4` | `race` | `0` |
| `DARKBLOOM_QWEN4_QSA_WIDE_BN` | `8` | `32` |
| `DARKBLOOM_QWEN4_RECURRENT_SPEC_CACHE` | `1` | `0` |
| `DARKBLOOM_QWEN4_RESCORE_CONF` | `stock` | `stock` |
| `DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK` | `1` | `1` |
| `DARKBLOOM_QWEN4_SELECTED_KV_VIEWS` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_SELECT_TILES` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_SHORT_ATTENTION_CODE` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_SINGLE_DEDUP_FRONT` | `1` | `0` |
| `DARKBLOOM_QWEN4_SINGLE_TAIL_TGP` | `1` | `0` |
| `DARKBLOOM_QWEN4_SMALL_MIXER_2` | `1` | `0` |
| `DARKBLOOM_QWEN4_SMALL_MIXER_3` | `1` | `0` |
| `DARKBLOOM_QWEN4_SPACING_IN_TEXT` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_SPARSE_BATCH_OPT` | `pipe` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE` | `1` | `0` |
| `DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH` | `1` | `0` |
| `DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_VERIFY_FIRST_MIXER_SUBMIT` | `1` | `0` |
| `DARKBLOOM_QWEN4_VERIFY_TILE8_W23_OUT` | `1` | `0` |
| `DARKBLOOM_QWEN4_VISION_ROTATED_QKV` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_WAVE6_KERNEL_PINS` | `1` | `0` |
| `DARKBLOOM_QWEN4_WAVE6_PREFOLD_HEAD_SKIP` | `1` | `0` |
| `DARKBLOOM_QWEN4_WEIGHT_WARM_FOUR_ONLY` | `1` (not on an M5 Max) | `0` |
| `DARKBLOOM_QWEN4_WIRED_LIMIT` | `1` | `0` |
| `MLXFAST_QWEN4_HC_PAIRS` | `1` | `1` |
| `MLXFAST_QWEN4_HC_SHORT_HOST` | `1` | `1` |
| `MLXFAST_QWEN4_HC_WINDOW` | `1` | `1` |
| `MLXFAST_QWEN4_ROUTER_MT` | `1` | `1` |
| `MLX_ENABLE_TF32` | `0` | `1` |

### Qwen 3.6 MTP and demanded checkpoints

All five switches default to **off**. `1`, `true`, `yes` or `on` enables each
switch (trimmed, case-insensitive). Before enabling any by default, qualify
MTP parity and throughput or checkpoint numerical parity and prefill cost on
M5 hardware, as applicable.

`SDKFeatureDefaults` applies the three MTP switches only to
`qwen3.6-35b-a3b-vl-mtp-mxfp8`. A nonempty slot value takes precedence over
the process value. `DARKBLOOM_CBV2_MTP=0` disables all drafting.

| Environment variable | Default | Effect | Global override |
|---|---|---|---|
| `DARKBLOOM_QWEN36_MTP_STOP_STRINGS` | off | Allows drafting on rows with stop strings. | `DARKBLOOM_MTP_STOP_STRING_ROWS=0` |
| `DARKBLOOM_QWEN36_MTP_CONSTRAINT_SPANS` | off | Allows drafting in unconstrained spans of a constrained row. | `DARKBLOOM_CONSTRAINT_SPANS=0` |
| `DARKBLOOM_QWEN36_MTP_GRAMMAR` | off | Allows grammar-aware drafting when constraint spans are enabled. | `DARKBLOOM_CBV2_MTP_GRAMMAR=0` |
| `DARKBLOOM_QWEN36_DEMANDED_SHORT_CHECKPOINT` | off | Captures a 256-token-aligned interior checkpoint for a solo 1,025–2,047-token prompt with repeat demand. | `DARKBLOOM_PREFIX_CACHE=0` |
| `DARKBLOOM_QWEN36_DEMANDED_LATEST_CHECKPOINT` | off | Captures the deepest eligible 256-token boundary at least 64 tokens before the end of a solo prompt with repeat demand. | `DARKBLOOM_PREFIX_CACHE=0` |

The checkpoint switches apply by model type (`Qwen35MoEModel`). Both slot
and process values enter `PrefixCachePolicy`'s checkpoint fingerprint;
changing or removing either setting cold-misses the prior namespace.
`EngineV2Factory` requires recurrent state and a paged SSD checkpoint store
with a minimum of at least 1,024 tokens aligned to 256 tokens. Qualify each
`DARKBLOOM_QWEN36_DEMANDED_*` switch with an isolated
`DARKBLOOM_PREFIX_CACHE_TEST_ROOT` and `DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL=1`
in a debug or test-enabled build.

### Native reasoning budgets

| Variable | Values | Default | Source | Effect |
|---|---|---|---|---|
| `DARKBLOOM_NATIVE_REASONING_BUDGET` | `1`, `true`, `yes`, `on` (case-insensitive) enable for every family; every other non-empty value disables | **on for Nemotron 3.5 Super and MiMo V2.6** (provider default since 0.10.13, `SDKFeatureDefaults`); `0` restores 0.10.12 for every family | `provider-swift/Sources/ProviderCore/Inference/Prompting/NativeReasoningBudget.swift` (`isEnabled(for:)`); SDK `CBv2ReasoningBudget.enabled` | Enables validated `reasoning.max_tokens` on supported local Super/MiMo routes. Set before engine construction; forwarded to the daemon. |

The request budget is a positive JSON integer no greater than 2,147,483,647;
an explicit thinking-off setting conflicts with it. The total output ceiling
remains separate. See [native reasoning token budgets](../architecture/inference.md#native-reasoning-token-budgets)
for supported routes, exact token accounting and refusal behavior.

### Managed Nemotron Super slot

The managed `nvidia-nemotron-3.5-super` slot reads provider configuration, not
the qualification hook's keys, for speculation and width
(`NemotronSuperServingPolicy.loadPlan` in
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperServingPolicy.swift`).

| Control | Default | Effect |
|---|---|---|
| `backend.mtp_mode` | `auto` | `auto` and `on` install exact rectangular speculation with the embedded head, depth 3 for one decoding request, 2 for two to four and 1 for more (on an M5: 2 for two, 1 for three or four and target-only for more); `off`, or `DARKBLOOM_CBV2_MTP` negative, serves the plain owner |
| `backend.engine_v2_max_concurrent`, `engine_v2_max_concurrent_by_model` | absent: 8 requests | An explicit value bounds the owner's width (at most 8 with speculation, 64 plain) |
| `DARKBLOOM_NEMOTRON_SUPER_MTP_DEPTH`, `_MTP_VERIFICATION`, `_PREFILL_CHUNK`, `_KV_BACKEND`, `_VIDEO_PRUNING` | depth `3,2,2,2,1` (`3,2,1,1,0` on an M5); the [builder defaults](../architecture/inference.md#context) otherwise | Kept when set in the provider process |
| `DARKBLOOM_NEMOTRON_SUPER_DECODE_STEPS_BETWEEN_CHUNKS` | `4` (`NemotronSuperLocalPrefill.defaultDecodeStepsBetweenChunks`); `0`…`64`, any other value fails the load | Decode-only steps after each prompt chunk while requests decode; `0` is the rollback. Forwarded to the launchd provider job |
| `DARKBLOOM_PREFIX_CACHE_MEMORY` | off; durable SSD by default | `1` opts into the replacing bank when the grant permits it. Global disable or `DARKBLOOM_CBV2_HYBRID_PREFIX_CACHE=0` keeps it off. |
| `backend.engine_v2_kv_checkpoint_quantization_by_model."nvidia-nemotron-3.5-super"`, `DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION` | absent: `native` (`NemotronSuperLocalPrefixCache.checkpointPrecision`) | Complete SSD checkpoints store native rows, so a restore continues a cold prefill bit for bit. The global `engine_v2_kv_checkpoint_quantization` does not apply to Super; Super's own entry or the switch selects a profile such as `balanced` ([layouts and sizes](ssd-kv-cache.md#complete-checkpoint-payload)) |

### Native MiMo V2.6 candidate

These controls affect the dedicated [native MiMo path](../architecture/inference.md#native-mimo-v26-candidate).
They do not add a catalog entry, bypass the advertised-model allowlist, grant
media/audio capabilities or qualify a performance route. Except for the
`DARKBLOOM_MIMO_PERSISTENT_WIRED_RESIDENCY` and
`DARKBLOOM_MIMO_COMPLETE_PREFIX` controls, the three short-forward
decode-kernel rollbacks and the three exact-verification rollbacks, none of
the `DARKBLOOM_MIMO_*` names below is a LaunchAgent passthrough entry; install process-scoped settings before first use
and restart for latched kernel flags.

| Control | Accepted enabling value | Default | Read in / effect |
|---|---|---|---|
| `backend.mtp_mode` for `mimo_v2` | `auto` or `on`, subject to genuine native head inspection and existing kill switch | `auto` requests embedded MTP by default; `off` disables it | `provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift` (`MTPMode.enablesMTP`); `MiMoV26ServingLoad.hasEmbeddedMTP` derives intent from the validated native inventory; actual native assembly proves activation. No external assistant download. The default verification is exact rectangular (`EngineV2SlotFactory.nativeMiMoVerificationMode`): scalar-dense rows, row-exact affine projections and serialized attention reproduce serial decode while scoring all draft columns in one forward; a tracked engine that cannot arm the scalar-dense scratch never drafts. Under the serial-target rollback the adaptive controller keeps plans target-only (`nativeMiMoMTPConfig`, `allowsAdaptiveSerialRounds: false`), because each serial draft column costs one ordinary target forward. Media rows stay target-only |
| `DARKBLOOM_GLM_RECTANGULAR_VERIFY` | unset enables; rollback: trimmed, case-insensitive `0`, `false`, `no`, `off` | on (rectangular adaptive MTP verification, depth up to 3; greedy output is not token-identical to target-only decode); rollback selects the serial-target single-proposal profile | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextProtectedExecution.swift` (`GLM5NextProtectedModel.verification`); does not itself enable MTP. Forwarded to the launchd provider job |
| `DARKBLOOM_MIMO_RECTANGULAR_VERIFY` | unset enables; rollback: trimmed, case-insensitive `0`, `false`, `no`, `off` | on (exact rectangular verification when MTP is enabled); rollback selects serial target | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2SlotFactory+Native.swift` (`nativeMiMoVerificationMode`); does not itself enable MTP; the provider never selects the bulk rectangular trunk. Forwarded to the launchd provider job |
| `DARKBLOOM_MIMO_RECTANGULAR_SCALAR_DENSE` | unset enables; same rollback values | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/MiMo/MiMoV26RectangularDense.swift` (`enabled(environment:)`); separately charged scalar-shape rows only in genuine admitted rectangular verification. Its rollback also selects serial target in the provider. Forwarded to the launchd provider job |
| `DARKBLOOM_MIMO_ROW_EXACT_PROJECTION` | unset enables; same rollback values | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/MiMo/MiMoV26RowExactProjection.swift`; scalar-dense affine 8-bit projections stream each weight tile once for up to seven rows with one-row `qmv_fast` arithmetic; rollback keeps one matmul per row (same output, slower). Forwarded to the launchd provider job |
| `DARKBLOOM_MIMO_NATIVE_PAGED_TARGET` | exact `1` with an explicit paged backend | off | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2SlotFactory+Native.swift`; separately issued asymmetric target-only or explicit serial-MTP paging, including authenticated complete-prefix composition; rectangular verification and managed media remain refused in this profile |
| `DARKBLOOM_MIMO_PERSISTENT_WIRED_RESIDENCY` | rollback: trimmed, case-insensitive `0`, `false`, `no`, `off` | on (standing residency for the native weight payload, bounded by the safe ceiling) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/MiMo/MiMoV26WiredResidency.swift` (`isEnabled`, `Bounds`, `Policy`); shared-manager, owned-lifetime acceleration only, never load admission or physical-page coverage proof. Without it a 256 GiB M3 Ultra measured ~0.4 tok/s decode versus ~38 tok/s. Forwarded to the launchd provider job so the rollback reaches installed providers |
| `DARKBLOOM_MIMO_COMPLETE_PREFIX` | unset or trimmed-empty uses the model default; exact `1` enables this gate; any other nonempty value disables; unlisted IDs also require affirmative `DARKBLOOM_PREFIX_CACHE`; global cache disable wins | on only for the [exact MiMo identities](../architecture/prefix-cache.md#mimo-complete-state) | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Activation.swift` (`isMiMoCompletePrefixEnabled`); `EngineV2SlotFactory.nativeMiMoPrefixRefusal` gates text-only COMPLETE checkpoints with exact store/process/loaded-owner binding. Forwarded to the launchd provider job. Media requests remain uncached; native paging still needs its separate explicit opt-in |

NAX attention, admitted block grouping and the three short-forward decode
kernels below default on; the other kernel controls remain off. A requested flag is not effective
dispatch: module ownership, actual device/stream, native dtype, shape,
quantization, mask and admission checks still apply. Unsupported cases retain
the existing implementation; required execution failures are not silently
converted into successful fallback.

| Variable | Values / type | Reader / scoped candidate |
|---|---|---|
| `DARKBLOOM_MIMO_FUSED_DECODE_NORMS` | unset enables; rollback: trimmed, case-insensitive `0`, `false`, `no`, `off` | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/MiMo/MiMoV26Text.swift` (`fusedDecodeNormsEnabled`); native residual/norm tail, also row-local inside the scalar-dense verifier. Forwarded to the launchd provider job |
| `DARKBLOOM_MIMO_DECODE_ROUTER_GEMV` | unset enables; same rollback values | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/MiMo/MiMoV26DecodeRouter.swift` (`enabledByEnvironment`); eligible short-forward router. Forwarded to the launchd provider job |
| `DARKBLOOM_MIMO_DECODE_EXPERTS` | unset enables; same rollback values | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26DecodeExperts.swift` (`requested`); distinct-expert short-forward reuse. Forwarded to the launchd provider job |
| `DARKBLOOM_MIMO_FP32_WEIGHTED_REDUCE` | trimmed, case-insensitive `1`, `true`, `on` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26FP32WeightedReduction.swift` (`isEnabled`); native FP32 weighted combine |
| `DARKBLOOM_MIMO_V26_DECODE_ROWS` | exact `1` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26DecodeRows.swift` (`requested`); eligible singleton full-attention verification rows |

| NAX variable | Values / type | Reader / scoped candidate |
|---|---|---|
| `DARKBLOOM_MIMO_V26_NAX_GATHER` | trimmed, case-insensitive `1`, `true`, `yes`, `on` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26NAXGatherQMM.swift` (`requested`); sorted native MXFP4 projection |
| `DARKBLOOM_MIMO_V26_NAX_GATE_UP` | same affirmative values | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26NAXGateUp.swift` (`requested`); dual-input projection without resident weight concatenation |
| `DARKBLOOM_MIMO_V26_NAX_SWIGLU` | exact `1` | `MiMoV26NAXGateUp.activationRequested`; epilogue preserves the original native rounding stages |
| `DARKBLOOM_MIMO_V26_NAX_ROW_MAP` | exact `1` | `MiMoV26NAXGateUp.rowMapRequested`; requires the eligible SwiGLU path, reuses sorted route/inverse without repeated input-row materialization |
| `DARKBLOOM_MIMO_V26_NAX_ATTENTION` | unset enables; trimmed, case-insensitive `1`, `true`, `yes`, `on`, `auto` enable; `0` disables | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26NAXAttention.swift` (`requested`); three score passes preserve native Q/score/probability rounding and existing q128 visibility |
| `DARKBLOOM_MIMO_BLOCK_BATCH_PREFILL` | unset enables; same affirmative values; `0` disables | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26BlockBatchAttention.swift` (`requested`); separately admitted grouping of existing exact query blocks; also requires the NAX attention path |
| `DARKBLOOM_MIMO_V26_SPLITKEY_QK` | exact `1` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26SplitKeyAttention.swift` (`requested`); isolated helper, not wired to managed attention |

The ordered key-range helper
`libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26NAXAttentionKeyRanges.swift`
requires the genuine native process owner, bound policy, actual per-step work
and extra allocation reservation. Source presence or requested flags do not
prove a benchmark took that path. The native factory requests an eligible
default solo-text stripe of 4096, or 8192 only with matching oversized gather.
Actual loaded geometry, NAX hardware and authenticated scratch installation
decide whether it is accepted. Explicit stripe overrides remain authoritative;
MTP is repriced for the selected width without reducing other charges or reserves.
Controls are process-latched: a contradictory injected factory setting throws
`MiMoV26PrefillPolicy.ProcessControlMismatch` before slot assembly. Restart with
the desired process controls for actual rollback. See the
[SDK fast-prefill policy](https://github.com/Layr-Labs/mlx-swift-lm/blob/3fd4944c3b3ee5cb45c5cbfac8805876332d3a29/docs/mimo-v26/FAST-PREFILL-POLICY.md)
for eligibility, fallback and still-required qualification. Port-specific eligibility and licenses are in the
[SDK port map](https://github.com/Layr-Labs/mlx-swift-lm/blob/3fd4944c3b3ee5cb45c5cbfac8805876332d3a29/docs/mimo-v26/implementation-references.md).

### Native Qwen4 n-gram residency

Where a native Qwen4 model keeps its n-gram (PLE) table. The SDK decides at
each load from one process switch; the provider projects the per-model
setting into it before it scans models, so the memory each model is quoted
(`Qwen4ExpMmapFootprint`, `Qwen4ExpLoadFootprint`) is the memory it loads into
([Qwen4-35B-A3B quotes](qwen4-35b-a3b-support.md#n-gram-table-residency-and-memory)).
A release build pins the table in RAM and keeps no operator SSD setting: a
serving start removes both residency variables at launch
(`ServingProcessEnvironment.allowsQwen4SSDOffload`), network serving pins
memory (`Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing`), and its
LaunchAgents forward neither variable (`LaunchAgentForwardingRegistry.providerEnvironment`).
Flash-Next (`qwen4_exp`), SSD-backed by default, is then quoted with its table
resident and offered to the network only where that quote fits
(`Qwen4NetworkPolicy.flashNextWithheldReason`).
The settings below describe a build that allows SSD offload (a debug build).

| Control | Values | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` | `1`, `true`, `yes`, `on` = SSD rows; `0`, `false`, `no`, `off` = resident; anything else = unset | unset: `qwen4_moe*` resident, `qwen4_exp*` SSD | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4Exp.swift` (`Qwen4ExpPLEResidency.useMmap(forModelType:)`) | A set value applies to every Qwen4 model in the process and wins over `provider.toml`. Forwarded by a debug build's LaunchAgent (`LaunchAgent.inferencePassthroughEnvKeys`). |
| `DARKBLOOM_QWEN4_PLE_RESIDENCY` | `memory` or `resident`; `ssd` or `mmap`; anything else = unset | unset | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4ExpPLEResidencyMode.swift` (`Qwen4ExpPLEResidency.resolvedMode(forModelType:)`) | Wins over `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` and over `provider.toml` for every Qwen4 model in the process. Forwarded by a debug build's LaunchAgent. |
| `[backend] qwen4_ngram_residency_by_model` | TOML table: qualified native Qwen4 model ID (`Qwen4ModelIdentity.build(for:)`) to `memory` or `ssd` | `{}` | `provider-swift/Sources/ProviderCore/Config/Qwen4NgramResidency.swift` (`projection`, `apply`); `provider-swift/Sources/darkbloom/Darkbloom.swift` (`loadRuntimeSnapshot`) | Sets the switch to the one value that gives each listed build its residency and every other build its default (`qwen4-35b-a3b = "ssd"` sets `1`). A map no single value honours, an unknown ID or an unknown value is logged and leaves the defaults. A projected value is marked (`DARKBLOOM_QWEN4_NGRAM_RESIDENCY_INJECTED`) and never written into the service plist; the service projects its own `provider.toml`. |

### Native Qwen4 kill switches in the service

The SDK reads each native Qwen4 kill switch once per process; unset, the fast
path runs, and the listed value restores the earlier path (`1` for the three
whose new behaviour removed a rule; exactly `1` or `16` for the two the SDK
compares to one value, and exact `2`, `4` or `5` for
`DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS`). An installed service
sees only what its plist carries, so `LaunchAgent.passthroughEnvironment`
forwards these reviewed switches at a restoring value or one of the bounded
storage overrides below
(`provider-swift/Sources/ProviderCore/Config/Qwen4KillSwitches.swift`,
`Qwen4KillSwitches.all`). The [installed sweep recipes](#qwen4-experimental-launch-restrictions)
list exceptions. Outside those overrides, values that turn a path on, the diagnostics
(`DARKBLOOM_QWEN4_MTP_ROUND_LOG`, which writes token IDs, and the profilers),
the experimental opt-ins (`DARKBLOOM_QWEN4_QMV_MULTI_TOKEN`,
`DARKBLOOM_QWEN4_GDN_DEFER_Y`), tuning
knobs and test-only keys are never forwarded; set them in a foreground process.
The [Qwen4-35B-A3B shipping profile](#qwen4-35b-a3b-shipping-profile) sets
its values in the serving process at start, never in the plist; an operator's
copy of a profile value for one of these switches is forwarded only where it
restores.
The list follows the SDK's kill-switch page
(`libs/mlx-swift-lm/docs/qwen4-kill-switches.md`, last synced with
integration `2ea7c1f7`). Four of its opt-ins (`DARKBLOOM_QWEN4_HC_RPT8`,
`DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE`, `DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH`,
`DARKBLOOM_QWEN4_CPU_PRERAMP`) retain independent off values even when a recipe is selected.

Any other `DARKBLOOM_QWEN4_*` or `DARKBLOOM_CBV2_*` key drops reviewed serving
profiles (`ServingPerformanceProfiles.runtimeOverridesAreAbsent`). A listed
kernel, fusion or depth-policy switch at its restoring value (or the default
`1` of an on-by-default switch) keeps them; a switch marked "changes capacity"
(how many rows batch or speculate, or how wide a prompt step is) still drops
them.

| Switch | Restoring value | Notes |
|---|---|---|
| `DARKBLOOM_QWEN4_CHECKPOINT_GRID` | `0`, `false`, `no`, `off` | Disable authenticated grid manifests on company-invariant A3B/M5. Ordinary fixed-grid scheduling still applies. |
| `DARKBLOOM_QWEN4_CHECKPOINT_DUAL_TIER` | `0`, `false`, `no`, `off` | Durable-only when both banks exist. Does not enable a paged RAM bank. |
| `DARKBLOOM_QWEN4_MTP_RESTORE_HOST` | `0`, `false`, `no`, `off` | Restore empty host history at adoption. |
| `DARKBLOOM_QWEN4_MTP_SHORT_PRIME` | `0`, `false`, `no`, `off` | Restore 4,096 pairs instead of 512 on A3B/M5. Explicit prime count wins. |
| `DARKBLOOM_QWEN4_MTP_TAIL_V2` | `0`, `false`, `no`, `off` | Use full v1 history and disable live trimming. |
| `DARKBLOOM_QWEN4_MTP_TRIM_BACKLOG` | `0`, `false`, `no`, `off` | Keep the cold backlog until v2 capture or replay. These six off words are trimmed and case-insensitive. |
| `DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB` | Exact `0`; override `1`–`512` | Canonical decimal. Zero restores min(2 GiB, initial grant/8). For A3B/M5 512 MiB pools the target (default 512 MiB) can raise this to at most grant/4 and 2 GiB. The retention master switch still wins. |
| `DARKBLOOM_CBV2_AUX_VM_PAGES` | Exact `0` or `1` | Copied zeros or opt into aligned auxiliary VM pages. Defaults on for qualified A3B/M5 geometry. |
| `DARKBLOOM_CBV2_LEAF_FIRST` | Exact `0` or `1` | LRU or opt into leaf-first eviction. Defaults on for A3B/M5. |
| `DARKBLOOM_CBV2_MANIFEST_BOUNDS` | Exact `0` or `1` | Exact encoding or opt into bounds with exact fallback. Defaults on for qualified A3B/M5 geometry. |
| `DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX` | Exact `0` or `1` | Off by default. Keep idle indexed segments committed within the shared retention budget. Load pressure asks engines to release once and resamples; a re-adopted page earns no credit. |
| `DARKBLOOM_QWEN4_BATCHED_QSA` | `0` | changes capacity: drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_MULTIROW` | `0`, `false`, `no` or `off` | Disables exact multirow and limits A3B MTP warm-ups to solo shapes. Changes capacity: drops reviewed serving profiles. |
| `DARKBLOOM_QWEN4_COMPANY_INVARIANT_PREFILL` | `0`, `false`, `no` or `off` | changes capacity: drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB` | Exactly `64` | Restores 64 MiB paged KV segments. `PagedKVBackend.segmented` defaults to 512 MiB only for unquantized A3B on M5 with nominal context ≥32,768 and an admitted pool grant ≥512 MiB; otherwise 64 MiB. The service forwards only `64`. Changing allocation granularity drops reviewed serving profiles. |
| `DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS` | Exactly `0` or `2`; `1` with the fair-share recipe | Whole chunks or two layers per turn retain reviewed profiles. One layer requires explicit fair share in the service. `Qwen4ExpTextConfiguration.cbv2Capabilities` applies slicing only to eligible A3B prefill. Unset is off. |
| `DARKBLOOM_QWEN4_MULTIROW_BANK` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_DENSE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_LAYER_ASYNC` | `0` | - |
| `DARKBLOOM_QWEN4_ROUTER_WIDE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QMV_INTERLEAVE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_ROW_BATCH` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_CBV2_PAGED_SHARED_ROW_TRANSFERS` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_GDN_STEP` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_MOE_FOLDS` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_QSA_FOLDS` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_QMV_GROUPED` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_INDEX_ROW_BATCH` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_ROUTER_GEMV` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_MOE_ROUTER_LAUNCH` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_MOE_ROWS_ADJACENT` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_QMV_MULTI_TOKEN` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HEAD_MULTIROW` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_ROW_STATES` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_STATES_IN_PLACE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_CBV2_PAGED_ROWS_SDPA` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MTP_COHORTS` | `0`, `false`, `no` or `off` | changes capacity: drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_MTP_ROW_WIDTHS` | `0`, `false`, `no` or `off` | Commits a common width and skips cohort prefolds; solo prefolds remain available. Changes capacity: drops reviewed serving profiles. |
| `DARKBLOOM_QWEN4_MTP_COHORT_DRAFTS` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MTP_ORDINARY_HISTORY` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MTP_IMAGE_REQUESTS` | `0`, `false`, `no` or `off` | on for an M5 Ultra, off for every other chip; a serving provider removes every other value when it starts, so it can't be turned on elsewhere |
| `DARKBLOOM_QWEN4_MULTIROW_POSITIONS` | `0`, `false`, `no` or `off` | on for an M5 Ultra, off for every other chip; rows with their own positions (requests with images) then share the multirow path of text rows. Without it a request with images drafts only while no other request runs |
| `DARKBLOOM_QWEN4_MTP_IMAGE_ALONE` | `1`, `true`, `yes` or `on` | keeps a request with images from drafting while another request runs |
| `DARKBLOOM_QWEN4_MTP_CB_OPS` | `0` | - |
| `DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_CAP` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MTP_GRAMMAR` | `0`, `false`, `no` or `off` | read by the provider (`SDKFeatureDefaults`), not the SDK: Qwen4-35B-A3B's constrained rows decode target-only; unset and `1` are both on for A3B and reach no other model |
| `DARKBLOOM_QWEN4_TOOL_ARGUMENT_CHECKS` | `0`, `false`, `no` or `off` | read by the provider (`Qwen4ToolArgumentChecks`), not the SDK: Qwen4-35B-A3B's tool-call checks assert `format` and a non-literal `pattern`; `0` keeps the two global switches |
| `DARKBLOOM_QWEN4_MTP_GRAMMAR_ALONE` | `1`, or `0`, `false`, `no` or `off` | read by SDK integrations with MTP's grammar cohort rule (ca7ba4f3): under grammar-aware MTP a grammar-verified row drafts only while it is the one decode row, or one of two; `0` lets it draft in a larger cohort too. The [shipping profile](#qwen4-35b-a3b-shipping-profile) lifts the rule on an M5 Ultra with `DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS=1`; there `DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS=0` restores it, and so does `1` here, which wins over it |
| `DARKBLOOM_CBV2_MTP_COLD_REFRESH` | `0`, `false`, `no` or `off` | every drafter's cold-outlier cost refresh |
| `DARKBLOOM_QWEN4_MTP_CHAINED_BASELINE` | `0`, `false`, `no` or `off` | changes capacity: drops reviewed serving profiles |
| `DARKBLOOM_CBV2_MTP_CHAINED_PROBE` | `0`, `false`, `no` or `off` | changes capacity: drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_MTP_D3_BUMP` | `1`, `true`, `yes` or `on` | restores a rule the new path removed, for every target |
| `DARKBLOOM_QWEN4_MTP_COPY_ROUNDS_AS_SAMPLES` | `1`, `true`, `yes` or `on` | restores a rule the new path removed, for every target |
| `DARKBLOOM_QWEN4_MTP_CONTEXT_COPY` | `0` | per-model MTP default: `0` gives every Qwen4 target the earlier path |
| `DARKBLOOM_QWEN4_MTP_COST_REFRESH` | `0` | per-model MTP default: `0` gives every Qwen4 target the earlier path |
| `DARKBLOOM_QWEN4_MTP_PRIME_TOKENS` | `0` | per-model MTP default: `0` gives every Qwen4 target the earlier path |
| `DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB` | `0`, `false`, `no` or `off` | per-model MTP default: `0` gives every Qwen4 target the earlier path |
| `DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_ALL` | `0` | per-model MTP default: `0` gives every Qwen4 target the earlier path |
| `DARKBLOOM_QWEN4_MTP_PREFOLD` | `0`, `false`, `no` or `off` | per-model MTP default: `0` gives every Qwen4 target the earlier path |
| `DARKBLOOM_QWEN4_DECODE_CB_OPS` | `0` | - |
| `DARKBLOOM_QWEN4_ROW_OWNED_ROUTER` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_FUSED_ROUTER` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_ROUTER_GEMV` | `0` | - |
| `DARKBLOOM_QWEN4_MOE_DECODE_FOLDS` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MOE_FOLD_FRONT` | `0` | - |
| `DARKBLOOM_QWEN4_MOE_FOLD_COMBINE` | `0` | - |
| `DARKBLOOM_QWEN4_MOE_FOLD_TAIL` | `0` | - |
| `DARKBLOOM_QWEN4_MOE_FOLD_ROUTED` | `0` | - |
| `DARKBLOOM_QWEN4_MOE_FOLD_ROUTER` | `0` | - |
| `DARKBLOOM_QWEN4_MOE_FRONT_SPLIT` | `0` | - |
| `DARKBLOOM_QWEN4_MOE_TAIL_PARALLEL` | `0` | - |
| `DARKBLOOM_QWEN4_SHARED_SWIGLU` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_COMPILED_MOE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_COMPILED_GDN` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_FUSED_CONV` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_FUSED_QK` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_FUSED_NORM` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_FUSED_GATES` | `0` | - |
| `DARKBLOOM_QWEN4_GDN_FUSED_STEP` | `0` | - |
| `DARKBLOOM_QWEN4_GDN_FUSED_VERIFY` | `0` | - |
| `DARKBLOOM_QWEN4_RMSNORM_KERNEL` | `0` | - |
| `DARKBLOOM_QWEN4_QSA_QK_KERNEL` | `0` | - |
| `DARKBLOOM_QWEN4_INDEX_QUERY_KERNEL` | `0` | - |
| `DARKBLOOM_QWEN4_QSA_PROJECTION_FOLD` | `0` | - |
| `DARKBLOOM_QWEN4_VERIFY_CAUSAL_SDPA` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QMV_KSPLIT` | `0` | - |
| `DARKBLOOM_QWEN4_QMV_TOKEN_MINOR` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QMV_TOKEN_GROUPED` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HC_FUSED` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HC_TWO_LAUNCH` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HC_TOKEN_GROUPED` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HC_FUSE_RESIDUAL` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HC_WIDE_SPLIT` | `0` | - |
| `DARKBLOOM_QWEN4_HC_SPLIT` | `16` | `32` (every call at 32) is an opt-in and is not forwarded |
| `DARKBLOOM_QWEN4_EXACT_SHARED_GATE` | `0` | - |
| `DARKBLOOM_QWEN4_QMV_MULTI_GROUPED` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QMV_SPLIT_WINDOW` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MOE_TAIL_LANE_COMBINE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MOE_FRONT_EARLY_RANKS` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN_GDN_FROZEN_TREE_WALK` | `1`, `true`, `yes` or `on` | restores a rule the new path removed, for every target |
| `DARKBLOOM_QWEN4_HC_PREFILL` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HC_PREFILL_NAX` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_LAST_LAYER_HISTORY_TAIL` | `0`, `false`, `no` or `off` | A3B prefill on M5 with drafting on; off runs the last layer for every prompt row, not only those the drafter keeps (same tokens and drafts) |
| `DARKBLOOM_QWEN4_HC_PREFILL_DOWN_WIDE` | `0`, `false`, `no` or `off` | A3B prefill on an M5 Ultra; off runs the mixer's down projection and injection as two launches at 449 to 480 and 513 to 2,048 rows (same tokens) |
| `DARKBLOOM_QWEN4_SHARED_GATE_UP_WIDE` | `0`, `false`, `no` or `off` | A3B prefill on an M5 Ultra; off runs the shared expert's gate, up and SwiGLU separately at 513 to 1,024 rows (same tokens) |
| `DARKBLOOM_QWEN4_GDN_WIDE_GATED_NORM` | `0`, `false`, `no` or `off` | A3B prefill on an M5 Ultra; off runs the GDN's output norm and its gate as two launches at 481 to 2,048 rows (same tokens) |
| `DARKBLOOM_QWEN4_QSA_NAX` | `0`, `false`, `no` or `off` | A3B prefill on M5; off restores Steel QSA (decode/verify unchanged) |
| `DARKBLOOM_QWEN4_QSA_INDEXER_NAX` | `0`, `false`, `no` or `off` | A3B prefill on M5; off restores the 8x8 MMA indexer (decode/verify unchanged) |
| `DARKBLOOM_QWEN4_GDN_PIPELINED` | `0`, `false`, `no` or `off` | A3B prefill on M5; off restores the Kahan recurrence (decode/verify unchanged) |
| `DARKBLOOM_QWEN4_QSA_PREFILL_STRIDED_KV` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR` | `0` | - |
| `DARKBLOOM_QWEN4_GDN_PACKED` | `0`, `false`, `no` or `off` | read by the SDK prefill lane, not yet integrated |
| `DARKBLOOM_QWEN4_A3B_PREFILL_TILES` | `1` | inverted polarity: exactly `1` brings back A3B's expert tiles |
| `DARKBLOOM_QWEN4_MOE_PREFILL` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_PREFILL_FOLD` | `0`, `false`, `no` or `off` | inert: not in the SDK (dropped before its merge) |
| `DARKBLOOM_QWEN4_QSA_ONE_WARP` | `0`, `false`, `no` or `off` | inert: not in the SDK (dropped before its merge) |
| `DARKBLOOM_QWEN4_QSA_KEY_MAJOR` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL_PREFILL` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR_GROW` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_WIDE_PREFILL` | `0`, `false`, `no` or `off` | changes capacity: drops reviewed serving profiles; read by the SDK prefill lane, not yet integrated |
| `DARKBLOOM_QWEN4_PLE_GPU_GATHER` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PLE_MADVISE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_RESPONSES_TEXT_FORMAT` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MULTIROW_QMV_SPLIT_WINDOW` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_PAGED_SELECTED` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PAGED_SELECTED_GATHER_BOUND` | `0` | on unless exactly `1` (or an on word for the selected-page read): `0` restores |
| `DARKBLOOM_QWEN4_QSA_PARALLEL_SCORES` | `0` | on unless exactly `1` (or an on word for the selected-page read): `0` restores |
| `DARKBLOOM_QWEN4_QSA_PARALLEL_FULL_KV` | `0` | on unless exactly `1` (or an on word for the selected-page read): `0` restores |
| `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS` | `2`, `4` or `5` | SDK default `5` on every chip: A3B can draft through four decode rows; Flash-Next still speculates on one row. `2` restores solo-only MTP and `4` stops drafting at four rows. A child strips a marked `2` inherited from 0.10.26. Every explicit cap, including `5`, drops reviewed serving profiles; leave unset to follow the reviewed default. |
| `DARKBLOOM_QWEN4_AFFINE_QMM` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_AFFINE_INJECT_PAD` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_AFFINE_QMV` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GATHER_QMM` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_BF16_HIDDEN` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_FUSE_ELEMENTWISE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_BLOCKED` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_STACKED_VERIFY` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HC_COMPILE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HC_HYBRID` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_NATIVE_QSA` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_INDEXER` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_TOPK` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_STEEL` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_INDEX_CAPACITY` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_VERIFY_GATHER` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PLE_DEFERRED` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PLE_GATHER` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_WEIGHTED_UNSORT` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_EXACT_HEAD` | `0` | - |
| `DARKBLOOM_QWEN4_LAYER_ASYNC` | `0` | on unless exactly `1`: `0` restores |
| `DARKBLOOM_QWEN4_GDN_VEC_STATE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MTP_EARLY_DRAFTS` | `0` | - |
| `DARKBLOOM_QWEN4_HC_RPT8` | `0`, `false`, `no` or `off` | opt-in today (off); forwarded at its off value only |
| `DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE` | `0`, `false`, `no` or `off` | Explicit `1` requires K-first or the long top-k recipe. |
| `DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH` | `0` | Explicit `1` requires a qualifying cohort recipe. |
| `DARKBLOOM_QWEN4_CPU_PRERAMP` | `0` | opt-in today (off); forwarded at its off value only |
| `DARKBLOOM_QWEN4_QSA_DECODE_SELECTOR` | `0`, `false`, `no` or `off` | Restores native selection and disables selector V2. |
| `DARKBLOOM_QWEN4_QSA_SELECTOR_V2` | `0`, `false`, `no` or `off` | Restores the narrow selector. M5 Max requests V2 alongside the M5 Ultra SDK default; requires SDK eligibility and the decode selector. |
| `DARKBLOOM_QWEN4_QSA_FUSED_GATHER` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_DECODE_CORE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_DECODE_QK` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QMV_TILE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HEAD_TILE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_TILE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_COMPACT_VERIFY` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MOE_WINDOW_ROWS_ADJACENT` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_RMSNORM_SG` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PLE_ID_KERNEL` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GREEDY_PICK` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MTP_HISTORY_COMPACT` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MIXED_DENSE_ROWS` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HC_ACT_ONCE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GATHER_CAPACITY` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR_KEEP` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MOE_NAX_GATEUP` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MOE_NAX_ROWMAP` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MOE_NAX_SWIGLU` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MOE_NAX_DOWN` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_INDEXER_STAGED` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_TOPK_COMPACT` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_PREFILL_MODULE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_GDN_PREFILL_PREWORK` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MTP_GRAMMAR_PAIR` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MTP_STEP_COMPACT` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MTP_STEP_HISTORY_STORAGE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_SAMPLER_FUSED` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_TOPK_FIRST_DRAW` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR_RELEASE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_HC_FOLD` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QMV_NARROW_TILE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_SPARSE_ROWS_BATCH` | `0`, `false`, `no` or `off` | M5 Max requests sparse row batching; requires the SDK architecture check and per-kind self-check. |
| `DARKBLOOM_QWEN4_SPARSE_ROWS_SELECT_BATCH` | `0`, `false`, `no` or `off` | Returns to per-row selection; M5 Max requests batched selection by default. |
| `DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH` | `0`, `false`, `no` or `off` | Keeps sparse batching decode-only. The provider enables multi-column verification on M5 Max only, subject to SDK sparse eligibility. |
| `DARKBLOOM_QWEN4_DENSE_DECODE_READ` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_DENSE_ROWS_READ` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_ASYNC_INDEXER_RELEASE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PREFILL_LAYER_SUBMIT` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_IDLE_WAKE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_IDLE_WAKE_LONG_BACKOFF` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_IDLE_WAKE_COALESCE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_QSA_SCORE_TILE` | `0`, `false`, `no` or `off` | Removes the A3B score tile budget cap. Leave enabled to restore only the earlier capped grid. |
| `DARKBLOOM_QWEN4_QSA_SCORE_BALANCE` | `0`, `false`, `no` or `off` | A3B on M5: restores the earlier capped score grid when `DARKBLOOM_QWEN4_QSA_SCORE_TILE` is enabled. |
| `DARKBLOOM_QWEN4_QSA_GATHER_V2` | `0`, `false`, `no` or `off` | A3B on eligible M5 Ultra and Max SDKs: restores scalar fused gather and page-table planning. Leave `DARKBLOOM_QWEN4_QSA_FUSED_GATHER` enabled. |
| `DARKBLOOM_QWEN4_MIRROR_BOUNDED` | `0`, `false`, `no` or `off` | A3B on eligible M5 Ultra and Max SDKs: restores geometric mirror growth. Leave `DARKBLOOM_QWEN4_PREFILL_MIRROR_GROW` enabled. |
| `DARKBLOOM_QWEN4_INDEX_CAPACITY_V2` | `0`, `false`, `no` or `off` | A3B on M5 Ultra: restores pooled index doubling, sliced rewind and the earlier assistant trim and single-row evaluation rules. |
| `DARKBLOOM_QWEN4_PREFILL_GATHER_SCRATCH` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PREFILL_GATHER_VIEWS` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_PREFILL_STATE_TIE` | `0`, `false`, `no` or `off` | - |
| `DARKBLOOM_QWEN4_MTP_STATE_SPECS` | `0`, `false`, `no` or `off` | changes capacity (admission pricing): drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_MTP_DECLARE_NATIVE` | `0`, `false`, `no` or `off` | changes capacity (admission pricing): drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_MTP_BACKLOG_MIRROR_COUPLED` | `0`, `false`, `no` or `off` | changes capacity (admission pricing): drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_QSA_DECLARE_NATIVE` | `0`, `false`, `no` or `off` | changes capacity (admission pricing): drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_QSA_DECLARE_TIGHT` | `0`, `false`, `no` or `off` | changes capacity (admission pricing): drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR_CHARGED` | `0`, `false`, `no` or `off` | changes capacity (admission pricing): drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_PREFILL_MIRROR_NEEDS_ADMISSION` | `0`, `false`, `no` or `off` | changes capacity (admission pricing): drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_MTP_BACKLOG_TIGHT` | `0`, `false`, `no` or `off` | changes capacity (admission pricing): drops reviewed serving profiles |
| `DARKBLOOM_QWEN4_SMALL_LIMIT_THINKING_OFF` | `0`, `false`, `no` or `off` | provider-side: keeps Qwen4-35B-A3B's default thinking for a small output limit (`Qwen4SmallLimitThinkingDefault`) |
| `DARKBLOOM_QWEN4_PREPARE_MTP_KERNELS` | `0`, `false`, `no` or `off` | Restores lazy compilation for A3B target and MTP head kernels (`prepareConcurrentMTPKernels`, `prepareMTPModuleKernels`). Keeps reviewed serving profiles. |

Provider-read Qwen4 defaults, forwarded by the LaunchAgent at any value
(`LaunchAgent.inferencePassthroughEnvKeys`, `KillSwitchForwardingTests`):

| Switch | Restoring value | What it restores |
|---|---|---|
| `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR` | `0`, `off`, `false`, `no`, `none` or `disabled` | Qwen4-35B-A3B's `auto` and forced call frames decode as generated, with no argument grammar, and its rows no longer take the grammar's constraint-spans MTP default; every other model was already off |
| `DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP` | `0`, `false`, `no`, `off`, `none` or `disabled` | unbounded runs of skipped whitespace in a held Qwen4-35B-A3B call frame (other families have them unless set to `1`) |
| `DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK` | `0`, `false`, `no`, `off`, `none` or `disabled` | the full simulation of every piece while a held Qwen4-35B-A3B text value's close is pending (same mask, slower); other families always have it unless set to `1` |
| `DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR` | `0`, `false`, `no`, `off`, `none` or `disabled` | a held Qwen4-35B-A3B text value closes at its first `</parameter>` (F31's grammar half off); other families already do unless set to `1` |

### Wave-4 SDK switches in the service

The switches read by the wave-4 SDK changes (mlx-swift-lm PRs #612–#618) are
forwarded by `LaunchAgent.inferencePassthroughEnvKeys` at the operator's exact
value; the provider injects no default and changes no serving profile rule.
Each is read once per process by the SDK. Default-off opt-ins need the
forwarded on value to run in an installed service; default-on paths need the
forwarded off value to roll back. Setting `DARKBLOOM_QWEN4_MOE_NAX_GATEUP_BM128`
drops reviewed serving profiles under the existing `DARKBLOOM_QWEN4_*` rule in
`ServingPerformanceProfiles.runtimeOverridesAreAbsent`.

| Variable | Values / default | Category | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_QWEN35_A3B_ROW_OWNED_ROUTER` | `1`, `true`, `on`, `yes` enable; `0` restores stock. Unset or blank enables only in decode/full benchmark profiles. | Opt-in router | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35A3BOptimization.swift` (`Qwen35A3BRowOwnedRouter.enabled`) | Eligible Qwen3.5 A3B E256/K8 BF16 normalized rows 1...16 can use the row-owned finalizer. Other routes stay stock pending parity qualification. |
| `DARKBLOOM_QWEN4_MOE_NAX_GATEUP_BM128` | `1`, `true`, `yes`, `on` opt in; unset or any other value keeps 64-row tiles | Opt-in geometry override | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Qwen4ExpNAXGateUp.swift` (`wideGateUpEnvironmentFlag`, `wideGateUpEnabled`, `gateUpOptions`); `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4ExpSparseMoePrefill.swift` | Qwen4 NAX gate/up projection uses 128-row tiles for prompt windows of at least 1,024 tokens when the base schedule is 64 rows; down projection and narrow windows keep 64 rows. Enabling changes prefill tile geometry; unset or an off word restores the parent schedule. |
| `DARKBLOOM_QWEN3VL_FUSED_SDPA_72` | `1`, `true`, `yes`, `on` turn it on; any other value pads 72 to 80 | on for Qwen4-35B-A3B on an M5 Ultra, off everywhere else | `libs/mlx-swift-lm/Libraries/MLXVLM/Models/Qwen3VL.swift` (`Qwen3VLVisionFusedSDPA.flag`, `enabled`) | The Qwen vision tower (head dim 72) dispatches the external fused SDPA kernel directly instead of zero-padding to 80. An off word such as `0` restores the padded path. The features are bit-identical either way. |
| `DARKBLOOM_QWEN35_VISION_FAST_PATH` | `1`, `true`, `yes`, `on` turn it on; any other value keeps the earlier path | on for Qwen4-35B-A3B on an M5 Ultra, off everywhere else | `libs/mlx-swift-lm/Libraries/MLXVLM/Models/Qwen35VisionFastPath.swift` (`envFlag`, `defaultOn`) | The vision tower of Qwen 3.5, 3.6, 3.8 and Qwen4-35B-A3B builds its position tables once per image on the CPU instead of in every block. M3, M4 and M5 only. The features are bit-identical either way. Unset, the GPU and the model decide, so the default is not part of a checkpoint identity; a set value is. |
| `DARKBLOOM_GLM5NEXT_ABSORBED_VALUE_BF16` | `1`, `true`, `yes`, `on` opt in; unset or any other value keeps FP32 | Opt-in kernel dtype | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/GLM5NextAbsorbedAttention.swift` (`GLM5NextAbsorbedValueGEMM.flag`, `enabled`, `applies`) | Paged GLM5Next absorbed attention runs the value GEMM in the projection input dtype when `q.dtype == projections.inputDType`; the score GEMM stays FP32. Dense FP32 checkpoints and unset/off keep the parent FP32 value GEMM. |
| `DARKBLOOM_DEEPSEEK_V4_SPARSE_GATHER_1D` | `1`, `true`, `yes`, `on` opt in; unset or any other value keeps the tiled path | Opt-in gather | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/DeepseekV4.swift` (`DeepseekV4SparsePooledGather.flag`, `enabled`) | DeepSeek-V4 sparse pooled attention flattens `pooled` and gathers with one 1-D `take`; unset or an off word restores the parent tiled-index `takeAlong` path. Off until hardware qualification. |
| `DARKBLOOM_DEEPSEEK_INDEXER_NAX` | `1`, `true`, `yes`, `on` opt in; unset or any other value keeps the FP32 reference | Opt-in kernel (non-bitwise) | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/DeepseekV4.swift` (`Indexer.naxIndexScoreKey`, `naxIndexScoreOptIn`, `naxIndexScores`) | DeepSeek-V4 prefill indexer scores dispatch the M5 tensor-unit kernel on qualifying geometry; head-sum order is tensor-core order, so top-k near ties can change. Unset or an off word keeps the exact FP32 reference path. Off pending quality/user parity. |
| `DARKBLOOM_RESIDUAL_RMS_NORM_M4` | Exact `1` enables GPU family 16; unset or any other value keeps measured families `[15, 17]` | Opt-in kernel (GPU family) | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ResidualRMSNorm.swift` (`ResidualRMSNorm.m4OptInKey`, `families`, `verifiedFamilies`) | Adds M4 (`applegpu_g16*`) to residual RMSNorm's measured byte-parity families; other chips are unchanged. `DARKBLOOM_RESIDUAL_RMS_NORM=0` remains the SDK master kill (not forwarded by the LaunchAgent). Off by default pending M4 parity. |
| `DARKBLOOM_GEMMA4_MTP_BATCHED_ATTENTION` | `1`, `true`, `yes`, `on` opt in; unset or any other value keeps per-column attention | Opt-in kernel path | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CBv2MTPDrafter.swift` (`batchedAttentionKey`, `batchedAttentionOptIn`) | Gemma4 paged full-attention MTP verify (head dim 512, GQA 8) uses one multi-query pass; sliding-window layers keep per-column attention. Unset or an off word restores the parent per-column path. The shared path is also gated by the two keys below. |
| `DARKBLOOM_NEMOTRON35_MTP_BATCHED_ATTENTION` | On when unset or any value other than `0`; exact `0` restores per-column rows | Shared default-on kill switch | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedSegmentAttention.swift` (`PagedMTPBatchedColumns.enabled`) | Gates the shared paged MTP batched-columns path for every drafter that opts in, including Gemma4 and NemotronH35. Unset keeps the shared default; exact `0` restores the per-column rows. Forwarded to installed provider and cluster services (`EngineRollbackForwarding`). |
| `DARKBLOOM_PAGED_MTP_MULTI_QUERY` | On when unset or any value other than `0`; exact `0` falls back to per-column rows | Shared default-on kill switch | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedSegmentAttention.swift` (`PagedMultiQueryAttention.enabled`) | Gates the shared one-pass multi-query kernel over batched MTP verify columns. Unset keeps the shared default; exact `0` uses `PagedMTPBatchedColumns`' per-column rows. Forwarded to installed provider and cluster services (`EngineRollbackForwarding`). |

Three additional tuning switches require **exactly `1`**. All default off pending
hardware parity; unset or `0` restores the previous schedule. The LaunchAgent
forwards explicit values without enabling the corresponding master switch:

- `DARKBLOOM_CBV2_PAGED_ROWS_SDPA_PARTITION`: split short and long rows under `DARKBLOOM_CBV2_PAGED_ROWS_SDPA`.
- `DARKBLOOM_QWEN4_QSA_DECODE_QK_DC32`: use a 32-wide score tile instead of 64 under `DARKBLOOM_QWEN4_QSA_DECODE_QK`.
- `DARKBLOOM_QWEN4_KERNEL_PROFILE`: exact Ultra A3B candidate P1, P2 or P3 and reviewed variants. `0` restores SDK reader defaults. A supplied P3, P3:blocks, P3:adaptive, P3:reuse or P3:long forwards explicit depth 1 and reserved mask 1 together only with rows 5, both prefix caches 0 and no row budget. This changes the scheduler; requalify service capacity.
- `DARKBLOOM_QWEN4_KERNEL_DISABLE`: comma-separated Qwen4 key suffixes to omit from kernel defaults. Explicit process settings still win. Regenerate the service plist and restart after changes.
- `DARKBLOOM_QWEN4_QSA_INDEXER_NAX_SKIP_MASKED`: skip fully masked tiles under `DARKBLOOM_QWEN4_QSA_INDEXER_NAX`.

The switches those PRs also read were already forwarded: `DARKBLOOM_QWEN_MTP_BATCHED_ATTENTION`,
`DARKBLOOM_CBV2_FINISHING_PROMPT_LANE_ON_GRID`, `DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS`,
`DARKBLOOM_PREFIX_CHECKPOINT_STRIDE`, `DARKBLOOM_PREFIX_CACHE_MEMORY` and
`DARKBLOOM_STREAM_FAILURE_CLASS` by the passthrough list;
`DARKBLOOM_QWEN4_LAYER_ASYNC`, `DARKBLOOM_QWEN4_PREFILL_GATHER_VIEWS`,
`DARKBLOOM_CBV2_PAGED_ROWS_SDPA`, `DARKBLOOM_QWEN4_QSA_INDEXER_NAX`,
`DARKBLOOM_QWEN4_QSA_DECODE_QK` and `DARKBLOOM_RESPONSES_TEXT_FORMAT` at their
restoring values in `Qwen4KillSwitches`; and `DARKBLOOM_QWEN4_NEAR_END_CHECKPOINT`
by the provider's own `EngineV2Factory.qwen4NearEndCheckpointKey`.
`DARKBLOOM_QWEN4_MOE_NAX_BM` remains build-time and is ignored.

SDK-read Qwen4 switches forwarded verbatim by
`LaunchAgent.inferencePassthroughEnvKeys`:

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_QWEN4_PAGED_SEGMENT_TAIL` | `0`, `false`, `no`, `off` restore power-of-two layout; unset/on enables bounded-quantum tail | on | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedKVBackend+Segmented.swift` (`segmentTailPolicy`, `segmentTailEnvironmentKey`), `PagedKVSegments.swift` (`PagedKVSegmentTailPolicy`) | Splits a fresh segment demand beyond one full 8,192-usable-page segment into full segments plus one tail padded to a multiple of 128 usable pages (the parent greedy power-of-two decomposition adds one segment per set bit). Applies only to unquantized M5 `qwen4_moe`/`qwen4_moe_text` pools that pass `modelType` to `segmented`, nominal length ≥32,768, grant ≥512 MiB and a 512 MiB segment target; `DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB=64` restores the parent layout regardless. The policy is part of provider checkpoint storage identity (`CompleteCheckpointStorageIdentity`), so checkpoints written under one layout never restore under the other. Forwarded at the operator's exact value by LaunchAgent. |
| `DARKBLOOM_CBV2_IDLE_WAKE`, `DARKBLOOM_CBV2_IDLE_WAKE_LONG_BACKOFF`, `DARKBLOOM_CBV2_IDLE_WAKE_COALESCE` | `0` disables | on | linked `mlx-swift-lm` SDK (`EngineLoopV2.swift`); forwarded by `LaunchAgentForwardingRegistry` | CBv2 idle-wake signaling, backoff and coalescing rollback switches forwarded to installed launchd services. |
| `DARKBLOOM_CBV2_WARM_FINISHING_CLAIM`, `DARKBLOOM_CBV2_FINISHING_LANE_MAX_TOKENS`, `DARKBLOOM_CBV2_PREFILL_COMPLETION_PUBLISH` | `0` disables / integer token ceiling | on | linked `mlx-swift-lm` SDK (`SchedulerV2.swift`, `EngineLoopV2.swift`); forwarded by `LaunchAgentForwardingRegistry` | CBv2 warm finishing-lane admission and prefill-completion checkpoint publication rollback switches forwarded to installed launchd services. |
| `DARKBLOOM_CBV2_HYBRID_PREFIX_DEDUP`, `DARKBLOOM_CBV2_IDLE_ALLOCATOR_CACHE_TRIM` | `0`, `false`, `no`, `off` disable | on | linked `mlx-swift-lm` SDK (`HybridPrefixCache.swift`, `EngineLoopV2.swift`); forwarded by `LaunchAgentForwardingRegistry` | Hybrid prefix publication dedup and idle allocator cache trim operate independently of the busy-step governor. |
| `DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR` | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable; unset, empty or unknown values disable | off | linked `mlx-swift-lm` SDK (`CBv2AllocatorGovernor.swift`); forwarded by `LaunchAgentForwardingRegistry` | Busy-step pressure trimming and graph root release: measured 6–8% B4 decode and 10% cold 64K TTFT cost on M5 Ultra; opt in with `DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR=1`. `DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_CACHE_HIGH_MB` (2048), `DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_RESOURCE_HIGH_PERCENT` (80) and `DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_COOLDOWN_MS` (1000) tune the governor without enabling it. |
| `DARKBLOOM_CBV2_PAGED_ALLOCATOR_V2`, `DARKBLOOM_CBV2_PAGED_SEGMENT_BINDING_CACHE` | `0`, `false`, `no`, `off` disable | on | linked `mlx-swift-lm` SDK (`PagedKVPool.swift`, `PagedKVSegments.swift`); forwarded by `LaunchAgentForwardingRegistry` | Default-on SDK paged KV allocator v2 and segment binding metadata cache rollback switches forwarded to installed launchd services. |
| `DARKBLOOM_PREFIX_CACHE_FAST_ROW_ENCODE`, `DARKBLOOM_GEMMA4_VISION_POS_GATHER`, `DARKBLOOM_CBV2_CHAIN_PAST_DEFERRED_WAITERS`, `DARKBLOOM_CBV2_MTP_MIXED_CARRY_ROUNDS` | `0`, `false`, `no`, `off` disable | on | linked `mlx-swift-lm` SDK (`CompleteCheckpointCodec.swift`, `Gemma4Vision.swift`, `EngineLoopV2.swift`, `MTPContractsV2.swift`); forwarded by `LaunchAgentForwardingRegistry` | Default-on SDK vectorized quantized checkpoint row encode, Gemma 4 vision position-embedding gather, chained decode past deferred waiters and MTP mixed-carry round retention rollback switches forwarded to installed launchd services. |
| `DARKBLOOM_GLM5NEXT_PARALLEL_LOAD_CHECKS` | exactly `0` restores 1 MiB chunks on one core; unset or `1` keeps the default. Only these two values are forwarded | on | linked `mlx-swift-lm` SDK (`GLM5NextArtifactLoader.swift`, `GLM5NextLoadChecks`); forwarded by `LaunchAgentForwardingRegistry` | GLM-5.3-Flash loading checks its weights against digests of 128 KiB chunks on up to eight cores. Every byte is checked in both modes; the rollback only loads more slowly. Read once per process. |
| `DARKBLOOM_GLM_SINGLE_READ_LOAD` | exactly `0` verifies every file first and then reads each tensor again; `keep-cache` reads once and leaves the files in the file cache for a restart; unset or `1` keeps the default. Only these three values are forwarded | on | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextManagedLoad.swift` (`ReadMode`); forwarded by `LaunchAgentForwardingRegistry` | A GLM-5.3-Flash load reads each weight file once: the read that checks the file against its manifest SHA-256 also fills the model's buffers. Nothing is built from a file until every file has matched. The rollback only loads more slowly. Read at each load. |
| `DARKBLOOM_LOCAL_VERIFIED_LOAD` | exactly `0` reads every file in full before and after the load; unset or `1` keeps the default. Only these two values are forwarded | on | `provider-swift/Sources/ProviderCore/Server/VerifiedLocalLoad.swift` (`isEnabled`); forwarded by `LaunchAgentForwardingRegistry` | A local-only server (`darkbloom start --local`) that needs a model's digest, for example for its prefix cache on disk, reads the model's files once and then checks every chunk of the weights against that read in the buffer it loads them into, as the coordinator-connected provider does. Files the load does not read that way (configuration, tokenizer, templates, mapped weights) are read again after the load, and a change refuses it. Read at each load. |
| `DARKBLOOM_FAST_WEIGHT_READ` | exactly `0` reads four files at once, around the file cache and at a lower priority, and asks macOS to read the files ahead; unset or `1` keeps the default. Only these two values are forwarded | on | `provider-swift/Sources/ProviderCore/Models/VerifiedReadMode.swift`; forwarded by `LaunchAgentForwardingRegistry` | The read that verifies a model's files before a load reads up to eight files at once, reads ahead of its hashing and runs at a higher priority unless another model is loaded. Where the Mac has the memory to spare (free memory and file cache of at least 2.5 times the model's files plus an eighth of its RAM), it leaves the files in the file cache, so the load reads them from memory instead of from disk again. Either way the files leave the file cache when the load is done. The load checks every chunk either way. The rollback only loads more slowly. Read at each load. |
| `DARKBLOOM_KNOWN_WEIGHT_FILES` | exactly `1` turns it on, any other set value off. Only `0` and `1` are forwarded | **on on an M5 Ultra** (`SDKFeatureDefaults.m5UltraOnly`, process-wide); off on other chips | `provider-swift/Sources/ProviderCore/Models/KnownWeightFiles.swift`; forwarded by `LaunchAgentForwardingRegistry` | A weight file this build knows (listed in `KnownWeightFiles.shippedLines` with its size, its SHA-256 and the sum over its 1 MiB parts) is checked by its parts on up to 16 cores, in reads of 2 MiB, instead of by one SHA-256 over the whole file on one core. If the parts fit, the load goes on with the listed SHA-256: the coordinator's accepted digest and the catalog manifest are compared as always, and every chunk is checked again in the buffer it is loaded into. Together with `DARKBLOOM_STARTUP_WEIGHTS_IN_PLACE=1` the parts are checked in the memory the weights stay in, which is read-only until the load takes them; they are not read or checked a second time. Any other file, one whose parts do not fit and one that could not be read this way is read in full, and the log says so for a file of a listed size. Listed is the one big file of Inkling 2 Mini. `DARKBLOOM_FAST_WEIGHT_READ=0` turns this off too. Downloads never use it. Read at each load. |
| `DARKBLOOM_EARLY_ENGINE_PREPARATION` | exactly `0` starts each step when the engine build reaches it; unset or `1` keeps the default. Only these two values are forwarded | on | `provider-swift/Sources/ProviderCore/Inference/Engine/EarlyEnginePreparation.swift`; forwarded by `LaunchAgentForwardingRegistry` | While a model's weights load, builds the text decoder's byte vocabulary and, for Qwen4-35B-A3B, Gemma 4 26B and Inkling 2 Mini, runs the child process that tests the paged kernels. The engine build uses the child's result only for exactly the test it asks for, and runs it again if it failed. The rollback only loads more slowly. Read at each load. |
| `DARKBLOOM_STARTUP_EARLY_READ` | exactly `1` turns it on, any other set value off. Only `0` and `1` are forwarded | **on on an M5 Ultra** (`SDKFeatureDefaults.m5UltraOnly`, process-wide); off on other chips | `provider-swift/Sources/ProviderCore/Startup/StartupWeightReading.swift`; forwarded by `LaunchAgentForwardingRegistry` | While a start loads several models and serves nobody yet, the read that verifies the next model's files begins once the weights of the model before it are in place, beside that model's self-checks. The next load takes the result instead of reading the files itself; it compares the same digest and checks every chunk again in the buffer the weights stay in, so a file changed in between is refused. The files stay in the file cache only where the Mac has the memory to spare, as for `DARKBLOOM_FAST_WEIGHT_READ`. Read once per process. |
| `DARKBLOOM_STARTUP_MANY_READERS` | exactly `1` turns it on, any other set value off. Only `0` and `1` are forwarded | **on on an M5 Ultra** (`SDKFeatureDefaults.m5UltraOnly`, process-wide); off on other chips | `provider-swift/Sources/ProviderCore/Startup/StartupWeightReading.swift`; forwarded by `LaunchAgentForwardingRegistry` | While a start serves nobody yet, MLX reads 16 arrays of a model's weights at a time instead of 4, each checked as before. Later loads read 4 at a time. Read once per process. |
| `DARKBLOOM_STARTUP_WEIGHTS_IN_PLACE` | exactly `1` turns it on, any other set value off. Only `0` and `1` are forwarded | **on on an M5 Ultra** (`SDKFeatureDefaults.m5UltraOnly`, process-wide); off on other chips | `provider-swift/Sources/ProviderCore/Startup/StartupWeightReading.swift`; forwarded by `LaunchAgentForwardingRegistry` | The first model of a start, while nobody is served, if it is a Qwen4 model, or an Inkling 2 model whose file is checked by its parts (`DARKBLOOM_KNOWN_WEIGHT_FILES=1`): the read that verifies its files keeps each tensor the load will take in the memory it hashed, and once the digest is accepted the load takes the weights over from there instead of reading the files a second time. With `DARKBLOOM_START_LIST_WITH_READ=1` and `DARKBLOOM_START_READ_ONCE=1` that read is the one for the registration: with one chosen model, or with several where `DARKBLOOM_START_MODEL_BY_MODEL=1` loads the first one right behind its read. Weights that leave the load or its draft model too little room are freed before the load asks for memory. Only on a Mac with more than 128 GB of memory and room for the files in the file cache. A file changed since the read, a header in doubt or too little memory: the load reads and checks the files as before. The log says which it was (`[startup-read]`). Read once |
| `DARKBLOOM_START_READ_ONCE` | exactly `1` turns it on, any other set value off. Only `0` and `1` are forwarded | **on on an M5 Ultra** (`SDKFeatureDefaults.m5UltraOnly`, process-wide); off on other chips | `provider-swift/Sources/ProviderCore/Startup/StartupReadOnce.swift`; forwarded by `LaunchAgentForwardingRegistry` | A start that serves Darkbloom, alone or beside its owner, reads every model its owner chose in full for the registration, and today each one it loads in full again. With this a load of that start takes the digests of the first read; every chunk is still checked against them before it is used. It reads in full itself, as without the switch, when a file changed since, when the catalog has no manifest for the model, for GLM, MiMo and Nemotron Super, for Autopilot's models, for one that isn't loaded at the start, and for every later load. Only digests are kept, in this process only, and the weights of one model with `DARKBLOOM_STARTUP_WEIGHTS_IN_PLACE=1`. One line on standard error (`[read-once]`) says what a load did. Read once per start. |
| `DARKBLOOM_START_LIST_WITH_READ` | exactly `1` turns it on, any other set value off; acts only with `DARKBLOOM_START_READ_ONCE=1`. Only `0` and `1` are forwarded | off | `provider-swift/Sources/ProviderCore/Startup/RegistrationRead.swift`; forwarded by `LaunchAgentForwardingRegistry` | A start that serves Darkbloom, alone or beside its owner, reads its chosen models for the registration behind the boot-security decision instead of before it, and compiles the kernel list of the model it loads first beside that read. The numbers and what is refused stay the same; until they are there nothing loads, no local API opens and nothing registers. Not under Autopilot consent |
| `DARKBLOOM_START_MODEL_BY_MODEL` | exactly `1` turns it on, any other set value off; acts only with `DARKBLOOM_START_READ_ONCE=1` and `DARKBLOOM_START_LIST_WITH_READ=1`. Only `0` and `1` are forwarded | **on on an M5 Ultra** (`SDKFeatureDefaults.m5UltraOnly`, process-wide); off on other chips. Does nothing while `DARKBLOOM_START_LIST_WITH_READ` is off, its default | `provider-swift/Sources/ProviderCore/Startup/StartupModelReads.swift`; forwarded by `LaunchAgentForwardingRegistry` | A start with several chosen models loads the first one as soon as it is read and reads the others beside it, one after the other. No model loads before its own numbers are there, and no local API opens, nothing registers and nothing is reported before all are read, so that API opens a little later (about a second with Qwen4 and Gemma 4 on an M5 Ultra). Not if GLM, MiMo or Nemotron Super is one of the chosen models, and not under Autopilot consent |
| `DARKBLOOM_FAST_TOKENIZER_JSON` | exactly `1` turns it on, any other set value off. Only `0` and `1` are forwarded | **on on an M5 Ultra** (`SDKFeatureDefaults.m5UltraOnly`, process-wide); off on other chips | `provider-swift/Sources/ProviderCore/Inference/Prompting/FastTokenizerJSON.swift`; forwarded by `LaunchAgentForwardingRegistry` | A connected provider reads a model's checked `tokenizer.json` with yyjson straight into the tokenizer's configuration, instead of through Foundation's JSON reader and a conversion. A file that isn't ordinary (a number with a point or beyond `Int`, a repeated name, over 64 levels, anything yyjson refuses) goes whole to the ordinary reader, with one line on stderr. `tokenizer_config.json` always goes to the ordinary reader |
| `DARKBLOOM_KERNEL_WARMUP` | exactly `0` compiles each GPU kernel when a load first uses it; unset or `1` keeps the default. Only these two values are forwarded | on | `provider-swift/Sources/ProviderCore/Inference/Models/KernelWarmup.swift`; forwarded by `LaunchAgentForwardingRegistry` | A Qwen4-35B-A3B load on an M5 Ultra or M5 Max compiles its kernels in parallel from the start of the load, from a list inside the executable. A Gemma 4 load on an M5 Ultra or M3 Ultra does the same, and its list also holds the kernels of the first requests, such as the image encoder's: without it the first image after an update stops every loaded model for 2 to 3 seconds. MLX uses a result only for a request with exactly the same source, options, function and constants, so the kernels are the same either way. The rollback only makes the first load after an update slower. Read at each load. |
| `DARKBLOOM_KERNEL_RECORDING` | path of a new file | unset | `provider-swift/Sources/ProviderBuildEnvironment/DeveloperSwitch.swift` (`kernelRecording`) | Writes every GPU kernel the process compiles to the file, to make a new list with `scripts/kernel_list.py`. A production build ignores it. Not forwarded. |
| `DARKBLOOM_QWEN4_QSA_TOPK_COMPACT_DESC` | `1`, `true`, `yes`, `on` opt in | off | linked `mlx-swift-lm` SDK (`Qwen4ExpSparseAttention.swift`); forwarded by `LaunchAgentForwardingRegistry` | Opt-in compact descending legacy top-512 selector for Qwen4 sparse attention. Unset keeps the standard selector. |
| `DARKBLOOM_CBV2_MTP_WIDTH_LEARNING`, `DARKBLOOM_CBV2_MTP_EARLY_DRAFTS`, `DARKBLOOM_MULTI_MODEL_SPECULATIVE_DRAFTS` | `1`, `true`, `yes`, `on` opt in | off | linked `mlx-swift-lm` SDK (`CBv2MTPRoundDriver.swift`, `MultiModelSpeculativeDraft.swift`); forwarded by `LaunchAgentForwardingRegistry` | Opt-in CBv2 MTP verify-width depth learning, stateless early drafts and multi-model speculative draft creation. All stay off unless explicitly enabled. |
| `DARKBLOOM_CBV2_HYBRID_RADIX_SYNTHESIS`, `DARKBLOOM_CBV2_PACKED_PREFILL_MIXED_SAMPLE`, `DARKBLOOM_CBV2_ENGINE_PROFILE` | `1`, `true`, `yes`, `on` opt in | off | linked `mlx-swift-lm` SDK (`HybridRadixSynthesis.swift`, `EngineLoopV2.swift`, `EngineProfilerV2.swift`); forwarded by `LaunchAgentForwardingRegistry` | Opt-in hybrid prefix/radix synthesis metadata, mixed-sample packed prompt prefill and zero-overhead per-engine profiler receipt emission. All stay off unless explicitly enabled. |
| `DARKBLOOM_QWEN4_KERNEL_CHOICE_TABLE` | exactly `0` times the kernels at load again; unset or `1` uses the built-in table. Only these two values are forwarded | on | linked `mlx-swift-lm` SDK (`Qwen4ExpKernelTable.swift`); forwarded by `LaunchAgentForwardingRegistry` | On an M5 Ultra and an M5 Max, a built-in table decides between Qwen4 kernels that passed their load-time bit checks, so every launch serves with the same ones. No effect on other GPUs. Read once per process. |
| `DARKBLOOM_QWEN4_CHECK_BATCH` | integer `1`–`64` | `16` | linked `mlx-swift-lm` SDK (`Qwen4ExpCheckBatch.swift`); forwarded by `LaunchAgentForwardingRegistry` | Probes per GPU wait in the load-time bit checks of the Qwen4 plane head. `1` waits after each probe. Every probe runs at any value. Read once per process. |
| `DARKBLOOM_DEEPSEEK_V4_SINK_FLAG_CACHE`, `DARKBLOOM_GLM5NEXT_DECODE_CB_OPS`, `DARKBLOOM_GLM5NEXT_MTP_CB_OPS`, `DARKBLOOM_INKLING2_MTP_MAX_DRAFT`, `DARKBLOOM_MIMO_V26_DECODE_CB_OPS`, `DARKBLOOM_MIMO_V26_MTP_CB_OPS`, `DARKBLOOM_MUSE_GLIMMER_DECODE_CB_OPS`, `DARKBLOOM_MUSE_GLIMMER_MTP_CB_OPS` | `1`/positive integer opt in | off | linked `mlx-swift-lm` SDK (family inference tuning switches); forwarded by `LaunchAgentForwardingRegistry` | Opt-in family-specific decode/MTP command-buffer op ceilings, Inkling 2 draft-depth cap and DeepSeek-V4 sink-flag caching. All stay off unless explicitly set. |

### Native Flash-Next candidate

These controls belong to the [private candidate contract](qwen4-next-support.md),
not a public catalog activation. They are read in foreground/local processes;
these model-specific controls are not forwarded by `LaunchAgent.inferencePassthroughEnvKeys`.
Installed processes still use the source defaults.

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_QWEN4_MODEL_PATH` | absolute existing native Qwen4 snapshot directory with config and weight index | unset; normal HF cache resolution | `provider-swift/Sources/ProviderCoreFoundation/Qwen4LocalModelPath.swift` (`directory`); `provider-swift/Sources/ProviderCoreFoundation/ModelScanner.swift` (`resolveLocalPath`); `provider-swift/Sources/ProviderCore/Models/ModelScanner+Discovery.swift` (`scanAllModels`) | Selects an isolated directory only for exact `DarkBloom/Qwen3.8-Flash-Next-Q4-mtp`. Scanner and load resolution agree. An invalid explicit override hides/refuses this model instead of using its old cached snapshot; other IDs are unchanged. Normal artifact hashing, admission and runtime checks remain active. No HOME or cache mutation. |
| `DARKBLOOM_QWEN4_LISTING_CONTEXT` | positive integer, lower-only | positive native context; `262_144` fallback for the qualified IDs without metadata | `provider-swift/Sources/ProviderCore/Inference/Qwen4SupportPolicy.swift` (`configuredContextTokens`, `contextLimit`) | Bounds prompt plus resolved output reservation. Unset, empty, invalid, zero and negative values retain native capacity; a positive override can only lower it. Unknown native artifacts without metadata have no invented fallback. Coordinator SLA policy and physical-memory admission remain independent. |
| `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` | see [n-gram residency](#native-qwen4-n-gram-residency) | per type: on for `qwen4_exp*` | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4Exp.swift` (`Qwen4ExpPLEResidency.mmapFlag`, `useMmap(forModelType:)`) | Immutable learned PLE weights remain SSD-backed independently of request prefix caching. Use this for Flash-Next candidate qualification in a build that allows SSD offload. Release network serving pins PLE in RAM and offers Flash-Next only where its memory-resident quote fits ([Flash-Next admission](../architecture/inference.md#native-flash-next-ownership-and-admission)). |
| `DARKBLOOM_QWEN4_QSA_PARALLEL_FULL_KV` | unset or exact `1` enables; explicit `0` disables | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4ExpParallelQSA.swift` (`fullKVEnabled`) | Existing parallel QK/ordered-PV path for eligible native full-KV widths 1–6. Larger prefill retains existing dispatch. Other explicit spellings stay disabled. Separate compact-KV experiments remain opt-in. |
| `DARKBLOOM_QWEN4_QSA_PARALLEL_VALUE_PARTITIONS` | `1`, `2`, `4`, `8`, `16`, `32` | `32` for full KV; caller fallback for compact KV | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4ExpParallelQSA.swift` (`valuePartitions`) | A valid explicit caller argument wins over the environment. Invalid explicit values retain the caller fallback. This changes scheduling, not arithmetic order, precision or MTP depth. |
| `DARKBLOOM_QWEN4_LAYER_ASYNC` | unset or exact `1` enables; explicit `0` disables | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4ExpLayerSubmission.swift` (`enabled`, `plan`) | Early singleton text layer submission on valid native paged caches at widths 1–6. Media/explicit positions, wider/batched shapes and faulted or unknown caches retain the existing scheduling. Other explicit spellings stay disabled. |

### Gemma o5 conformance

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_GEMMA_REOPENED_THOUGHTS` | exact `1` enables (any other value is off) | **on** (provider default since 0.10.13, `SDKFeatureDefaults`: unset or empty means on); `0` restores 0.10.12 | `libs/mlx-swift-lm/Libraries/MLXLMServer/Parsing/StreamingGemma4ReasoningParser.swift` (`StreamingGemma4ReasoningParser`) | Routes reopened Gemma 4 thoughts to reasoning and absorbs stray channel closes, for every model served with the `gemma4` reasoning parser. Read once per process. |

Set this variable before starting the provider. The LaunchAgent forwards the operator's value (`0` included) to the installed provider job (`LaunchAgent.inferencePassthroughEnvKeys`), so it applies to a service Mac as well as a foreground process; the watchdog does not receive it. Since 0.10.13 the provider turns it on when it is unset or empty (`SDKFeatureDefaults`). To roll back to 0.10.12's parsing on a service Mac, run `DARKBLOOM_GEMMA_REOPENED_THOUGHTS=0 darkbloom start`, which re-installs the service plist with the kill switch (`darkbloom restart` reuses the existing plist). For a foreground process, restart it with `=0`. See the [parser behavior](../architecture/inference.md#gemma-reopened-thought-channels).

### Native DiffusionGemma expert reduction

These controls affect native DiffusionGemma inference, not its weights,
denoising recipe or autoregressive MTP capability. Set overrides before starting
a foreground provider or benchmark. These variables are not forwarded by
`LaunchAgent.inferencePassthroughEnvKeys`; installed processes retain the source
default unless their own environment supplies an override.

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_DIFFUSION_EXPERT_UNSORT` | unset enables; case-insensitive `1`, `true`, `yes`, `on` enable; any other explicit value disables | on for eligible inference | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/DiffusionGemmaExpertReduction.swift` (`enabled`, `eligible`, `shaderIndexFits`, `reduce`); `libs/mlx-swift-lm/Libraries/MLXLLM/Models/DiffusionGemmaBlocks.swift` (`DiffusionGemmaExperts.callAsFunction`) | Reuses the ordered weighted-unsort kernel for sorted BF16 outputs/weights with hidden size 2816, eight selected experts, at least 64 assignments and a matching uint32 inverse permutation on the ordinary GPU device/stream. Flattened output addresses must fit the shader's uint32 range, with checked host multiplication. Avoids materializing the restored expert-output intermediate. Training, CPU/custom streams, oversized shader indices, other shapes/dtypes and explicit rollback retain the original scatter/multiply/reduce graph. No context-capacity, sampler, attention or precision change. |
| `DARKBLOOM_DIFFUSION_SOFT_EMBEDDING` | case-insensitive `1`, `true`, `yes`, `on` enable; unset or any other value disables | off; qualification candidate | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/DiffusionGemmaSoftEmbedding.swift` (`enabled`, `eligible`, `project`) | Uses the existing non-transposed affine matrix math with a 64-row GPU tile for the 256-by-262144 soft-conditioning input and 2816-wide Q8/group64 embedding. Native BF16 inference on the ordinary GPU stream only; training, traced/retained graphs, other geometry/quantization and missing resources retain original `quantizedMM`. Input-view preparation, weights and native sampler are unchanged. |
| `DARKBLOOM_DIFFUSION_COMPILED_SAMPLER` | exact `1` enables; unset or any other value disables | off; qualification candidate | `libs/mlx-swift-lm/Libraries/MLXLMCommon/DiffusionGemmaCompiledSampler.swift` (`enabled`, `eligible`, `graph`); `libs/mlx-swift-lm/Libraries/MLXLMCommon/DiffusionGemmaSampler.swift` (`stepNative`) | Compiles native entropy/acceptance and sampling-state operations for the eligible single-row, 256-position, 262144-vocabulary FP32 path. Preserves key ordering, integer draws, exact RNG/clamp constants and validation before state mutation; arbitrary callbacks, CPU/custom streams, other geometry/storage and nondefault stability/entropy/confidence policies retain the original sampler. Request arrays are explicit inputs to bounded compiled variants. Weights, diffusion recipe and context are unchanged. Account separately for first-use compilation and warmed latency. |

The following observer affects benchmarks only, not serving dispatch.

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_DIFFUSION_DESCRIPTOR_PROBE` | exact `1` enables | off | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/DiffusionBenchmarkRouteProbe.swift` (`isEnabled`, `begin`, `end`) | Emits descriptor, DiffusionGemma weighted-reduction, soft-conditioning and compiled-sampler dispatch counts from the first iteration, then requires unchanged disarmed counters. Does not select a route or alter serving. Use exclusive ownership, report first-use latency separately and exclude that iteration from warmed comparisons. |

### Bonsai performance qualification

These SDK controls default on for eligible paths of the unchanged schema-2
Ternary Bonsai 2 27B artifact. They are not a weight conversion, MTP capability
or deployment action. Source defaults apply to foreground and daemon processes.
Set any overrides before startup; these names are not in the LaunchAgent shell
environment passthrough. See `libs/mlx-swift-lm/docs/bonsai2.md` for the
artifact contract and qualification limits.

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_BONSAI_PREFILL_CARRY_ASYNC` | unset or exact `1` enables; `0` disables | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/PrismHadamardPrefillCarry.swift` (`isEnabled`, `enabled`, `withScope`, `submit`) | Earlier submission of compact recurrent carry during eligible packed text prefill; native arithmetic, deferred input fills, write-fault checks and engine retirement remain unchanged. Short/decode, media positions and captured windows retain existing scheduling. Other explicit spellings remain disabled. |
| `DARKBLOOM_BONSAI_F16_CONSTANT_CACHE` | unset or exact `1` enables; `0` disables | on | `libs/mlx-swift/Source/MLXNN/Hadamard.swift` (`float16ConstantReuseEnabled`, `permitsFloat16ConstantReuse`); `libs/mlx-swift/Source/MLX/ConstantArrayCastCache.swift` (`cachedCast`) | Reuses the native FP16-to-FP32 scale/offset conversion for eligible 2-bit/group128/block1024 packed projections. Adds approximately 1.60 GB of retained constants for the selected pack; weights and native precision do not change. Descriptor/stream changes invalidate reuse; tracing falls back. Other explicit spellings remain disabled; the generic cache rollback remains effective. |

See the [matched performance report](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reports/2026-09-18-bonsai2-lossless-performance.md)
for measured gains, tradeoffs and open gates. Neither control authorizes model
uploads, catalog changes, signing or production promotion.

### Memory and media budgets

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_MLX_CACHE_LIMIT_GB` | GiB (floor 1) | `8` | `provider-swift/Sources/ProviderCore/Inference/Memory/MLXMemoryGuard.swift` | MLX buffer-cache limit, applied by serving and the throughput sweep before model loading. |
| `DARKBLOOM_TTFT_IDLE_CACHE_SWEEP` | exact `0` disables | on | `provider-swift/Sources/ProviderCore/Inference/Memory/GlobalKVCacheBudget.swift` (`idleCacheSweepEnabled`); `provider-swift/Sources/ProviderCore/Inference/Memory/KVPoolReclaimer.swift` (`proactiveWindow`) | Gates the proactive buffer-cache sweep (cache ≥ 2 GiB) on 5 s of whole-Mac idleness, flushing without reporting device activity while request admission waits (`WholeMacServiceBudget.performIfIdle`); busy engines flush only when the pool crowds out admission headroom. `0` restores flushing between busy engines' steps. Refused engine-owned KV charges and native MiMo media reservations signal a shortfall-gated reclaim unless this and `DARKBLOOM_TTFT_SEGMENT_RETENTION` are both `0` (`busyEnginesKeepReclaimableMemory`). Forwarded to the launchd provider job. |
| `DARKBLOOM_TTFT_SEGMENT_RETENTION` | exact `0` disables | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+SegmentedBackend.swift` (`segmentRetentionEnabled`) | Paged pools keep up to `min(2 GiB, slot grant / 8)` of free KV segments, uncommitted and uncharged, and reinstall them at admission instead of allocating, filling and fencing new ones; dropped on a refused admission, on process memory pressure (any refused charge, a pressure sweep or a macOS memory-pressure event), before a load gate (provider, standalone or managed Nemotron Super) evicts a resident model or refuses and before startup preload skips a model (load admission counts them as reclaimable only until that release; segments still parked afterwards never justify an eviction), and after 30 s of engine idleness. New segments whose size is a whole number of VM pages wrap zero-fill-on-demand host pages (no stream fence). `0` restores release-time trimming and device-filled segments. Forwarded to the launchd provider job. |
| `DARKBLOOM_TTFT_SEGMENT_HOST_ZEROS` | exact `0` disables | on (with retention) | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+SegmentedBackend.swift` | With retention on, new segments whose size is a whole number of VM pages wrap zero-fill-on-demand host pages, both at admission and when a provider-staged (non-native) prefix restore grows backing for the rest of its request's length (`PagedKVPool.importCheckpoint`); other sizes and native-bound restores keep the device fill. `0` keeps segment retention but allocates new segments with the device zero fill plus stream fence on both paths. Forwarded to the launchd provider job. |
| `DARKBLOOM_FAST_BASE64_MEDIA` | exactly `0` turns it off; unset or `1` keeps the default. Only these two values are forwarded | on | `provider-swift/Sources/ProviderCore/Inference/Vision/FastImagePreparation.swift` (`FastBase64Media`); forwarded by `LaunchAgentForwardingRegistry` | A base64 image or video without whitespace is decoded from its bytes instead of character by character. The bytes, the size cap and the errors are the same, so the switch is not part of any checkpoint identity. No GPU work. Read once per process. |
| `DARKBLOOM_FAST_IMAGE_PREPARATION` | `1` turns it on, `0` off; only these two values are forwarded | on for M5 Ultra, off for every other chip | `provider-swift/Sources/ProviderCore/Inference/Vision/FastImagePreparation.swift`; forwarded by `LaunchAgentForwardingRegistry` | A `Qwen4Exp` wrapper prepares media on a GPU stream of its own, as `DARKBLOOM_TTFT_MEDIA_PREP_STREAM` does for Qwen 3.5-family wrappers; that switch turns this off as well. The embeddings are the same, so the switch is not part of any checkpoint identity. Read at each request. |
| `DARKBLOOM_IMAGE_PROMPTS_IN_TURN` | `1` turns it on, `0` off; only these two values are forwarded | on for M5 Ultra, off for every other chip | `provider-swift/Sources/ProviderCore/Inference/Vision/FastImagePreparation.swift` (`ImagePromptsInTurn`, `ImagePromptTurns`); forwarded by `LaunchAgentForwardingRegistry` | A Qwen4 request with images or video reserves its media memory and is prepared once the prompt of the one before it has been read (its first token) or that request is over, in the order they arrive and after at most one second. A prompt of more than 6,144 tokens lets the next one start as soon as it is prepared itself. The embeddings are the same, so the switch is not part of any checkpoint identity. Read at each request. |
| `DARKBLOOM_GEMMA_IMAGE_BY_IMAGE` | `1` evaluates them one at a time, `0` in one run; only these two values are forwarded | on for M5 Ultra, off for every other chip | `provider-swift/Sources/ProviderCore/Inference/Vision/FastImagePreparation.swift` (`GemmaImageByImage`); forwarded by `LaunchAgentForwardingRegistry` | A `Gemma4` wrapper evaluates the features of a request's images and video frames one after another, so text written beside it can go on between two images. The features are the same, so the switch is not part of any checkpoint identity. Read once per process. |
| `DARKBLOOM_QWEN4_IMAGE_PIPELINE` | exactly `1` turns it on; set by hand, only `0` is forwarded | on by the Qwen4-35B-A3B profile of an M5 Ultra, off for every other chip | `libs/mlx-swift-lm/Libraries/MLXVLM/Models/QwenImagePipeline.swift`; forwarded by `LaunchAgentForwardingRegistry` | The images of a `Qwen4Exp` request are read, decoded and resized side by side while its prompt is built, and the vision tower takes each one as soon as its pixels are ready, submitted behind the one before it. Images above 16 megapixels are decoded alone, as without it. The pixels and features are the same, so the switch is not part of any checkpoint identity. Read once per process. |
| `DARKBLOOM_QWEN4_VISION_ROTATED_QKV` | exactly `1` turns it on; set by hand, only `0` is forwarded | on by the Qwen4-35B-A3B profile of an M5 Ultra, off for every other chip | `libs/mlx-swift-lm/Libraries/MLXVLM/Models/QwenVisionRotatedQKV.swift`; forwarded by `LaunchAgentForwardingRegistry` | Qwen4's vision tower rotates the queries and keys of a block and lays them out for the attention, with the values, in one GPU operation. The features are bit-identical, so the switch is not part of a checkpoint identity. Needs `DARKBLOOM_QWEN35_VISION_FAST_PATH`, which is on for an M5 Ultra. Read once per process. |
| `DARKBLOOM_IMAGE_RESIZE_WARMUP` | exactly `0` turns it off; unset or `1` keeps the default. Only these two values are forwarded | on | `provider-swift/Sources/ProviderCore/Inference/Vision/ImageResizeWarmup.swift`; forwarded by `LaunchAgentForwardingRegistry` | Once per process, while a model that takes images loads, resizes 16 made-up photos in the background, so that macOS has compiled Core Image's GPU code before the first request. Without it, the first images after an update can come out slightly different, and with them the first answer. The settled pixels are the same either way, so the switch is not part of any checkpoint identity. |
| `DARKBLOOM_PROGRAM_FOLDER_REPAIR` | exactly `0` turns it off; unset or `1` keeps the default. Only these two values are forwarded | on | `provider-swift/Sources/ProviderCore/Inference/Vision/CoreImageProgramFolder.swift`; forwarded by `LaunchAgentForwardingRegistry` | Once per start, before the process first asks for the GPU: if macOS can't store compiled GPU programs in Darkbloom's own folder of the user's cache (a file or a dead link in its place, no permission), that folder is renamed to `io.darkbloom.provider.unusable` and a new one takes its place. Nothing is deleted, no link is followed, and a second one is never set aside. A healthy folder is only looked at. Where it can't be repaired, for example with a full disk, starts take longer, answers about pictures can come out slightly differently, and picture requests may go to another Mac; the log, `darkbloom doctor` and `darkbloom status` say so. The switch is not part of any checkpoint identity. |
| `DARKBLOOM_GEMMA_VISION_FAST_PATH` | `0` or `1`; only these two values are forwarded | on for an M5 Ultra, off everywhere else | `libs/mlx-swift-lm/Libraries/MLXVLM/Models/Gemma4VisionFastPath.swift`; forwarded by `LaunchAgentForwardingRegistry` | The vision tower of Gemma 4 computes its position tables once per image instead of twice in every block, and runs each normalization in three GPU operations instead of six or seven. The features are bit-identical either way, so the switch is not part of a checkpoint identity. |
| `DARKBLOOM_TTFT_MEDIA_PREP_STREAM` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VisionPrefill.swift` (`mediaPrepStreamEnabled`) | A `Qwen35` wrapper or subclass (Qwen 3.5, 3.6 and 3.8) or a `Qwen4Exp` wrapper runs an image or video request's processor and vision tower on a GPU stream of its own (`onMediaPrepStream`), instead of the process default stream the engine's steps use. The tower's command buffers are then no longer ordered behind the running rows' steps, nor theirs behind the tower's; both still share the GPU. The kernels and inputs are unchanged, so the embeddings are identical (over 84 fresh starts on M5 Ultra and M5 Max, for the same pixel input the tower-output hashes were identical with the option on and off, first use included). `Qwen4Exp` also needs `DARKBLOOM_FAST_IMAGE_PREPARATION`, which is on by default on an M5 Ultra only. Other families, including `PrismHadamardQwen35` and `Qwen3VL`, keep the default stream; Gemma 4 joins only through `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM`. The off values restore the shared stream, for Gemma 4 too. Forwarded to the launchd provider job. |
| `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM` | `1`, `on`, `true`, `yes` enable (trimmed, case-insensitive); unset, `0` or any other value disables | off | `provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VisionPrefill.swift` (`gemmaMediaPrepStreamEnabled`) | A `Gemma4` wrapper runs an image or video request's processor, SigLIP tower and projector on a GPU stream of its own (`onMediaPrepStream`), as `DARKBLOOM_TTFT_MEDIA_PREP_STREAM` does for Qwen 3.5-family wrappers, and only while that switch is on. The processor resizes in Core Image; the tower and projector use stock MLX operations and one shapeless compiled GELU (`safeGeluApproximate`), whose trace mlx-swift keys by the task's stream, and no fused kernel that declines a custom stream (`MLXProcessStreams`). The embeddings are therefore expected to be identical (`GemmaMediaPrepStreamTests`; the weight-gated `GemmaMediaPrepStreamLiveTests` checks a production checkpoint). The switch changes no numerics, so it is not part of any checkpoint identity (it sits outside the `DARKBLOOM_GEMMA4_` prefix that `PrefixCachePolicy.completeCheckpointIdentity` folds in). Off by default until its byte identity and first-token effect are measured on M5 hardware. Forwarded to the launchd provider job. |
| `DARKBLOOM_NATIVE_SEGMENT_RELEASE` | positive seconds below a day; any other value (`0`, `off`, `-1`, a day or more) disables. The launchd plist drops an empty value, which therefore means the default | `30` | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/EngineLoopV2.swift` (`nativeSegmentReleaseIdleNanosDefault`, `keepLoneRowForNativeSegmentRelease`); `.../Paged/PagedKVPool.swift` (`releaseIssuedNativeFreeSegments`) | GLM's issued native paged pool returns its whole free KV segments, and refunds their physical floor, before retrying a lone request whose step scratch was refused while the pool held free segments, and once the engine has been idle this long. That request waits up to 10 s while another request's checkpoint publication or retirement keeps the pool busy, and is retried once after a release. Without it the pool kept every segment it committed, and each complete-checkpoint restore attached more, until a lone request on an idle Mac could not reserve its fixed bytes and first step's scratch and failed `capacity_busy`. Disabling keeps that former behavior. Other pools are unchanged. Forwarded to the launchd provider job. |
| `DARKBLOOM_MLX_MEMORY_RESERVE_GB` | GiB | `provider.toml` `memory_reserve_gb` | `provider-swift/Sources/ProviderCore/Inference/Memory/MLXMemoryGuard.swift` | Overrides the whole-machine memory reserve. |
| `DARKBLOOM_CORESIDENCY_MM` | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable; unset, empty, `0`, `off` and other values keep the parent path | off | `provider-swift/Sources/ProviderCore/Inference/Memory/CoResidencyMemoryManager.swift` (`CoResidencyMemoryPolicy.isEnabled`, `CoResidencyMemoryPlanner`); `provider-swift/Sources/ProviderCore/ProviderLoop+CoResidency.swift`; `ProviderLoop+ModelLoading.swift` (`evictUntilAvailable`) | Opt-in multi-model memory arbitration at load time: attempt one reclaim of MLX cache, RAM-only prefix tier and retained KV segments before evicting, shrinking or refusing; with eviction allowed, shrink over-provisioned survivor KV grants toward their serviceability floors before evicting weights; evict by least-recent use; and refuse a load that would evict a resident within 30 s of the target itself being evicted for memory (anti-thrash). `allowEviction: false` never shrinks or evicts. Refusals keep the `InferenceError.modelLoadFailed` shape and restore any interrupted KV re-slice. Off leaves `evictUntilAvailable` byte for byte as the parent LRU path. Forwarded to the launchd provider job. |
| `DARKBLOOM_MMAP_WEIGHTS` | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable; unset, empty or any other value uses the stock loader | off | linked mlx-swift-lm SDK (`MappedWeightLoading.swift`, `MappedSafetensorsIndex.swift`); `provider-swift/Sources/ProviderCore/Inference/Memory/CoResidencyMemoryManager.swift` (`isMmapWeightsEnabled`) | Opt-in lazy safetensors mapping with parked ranges for warm reuse. Leave off for Gemma 4: the 26B QAT 4-bit model produced the correct first token followed by zeros with mapping enabled. The LaunchAgent forwards an operator value without supplying a default. |
| `DARKBLOOM_MEM_CAP_FRACTION` | fraction | `0.90` | `provider-swift/Sources/ProviderCore/Inference/Memory/UnifiedMemoryCap.swift` | Share of unified memory the engine may address. |
| `DARKBLOOM_MEMORY_AVAILABILITY` | `reclaimable` / `free-only` | `reclaimable` | `provider-swift/Sources/ProviderCore/Inference/Memory/SystemMemory.swift` | Process-start policy shared by admission, KV budgets and diagnostics; persisted into the provider launchd plist on background start. `reclaimable` counts the larger of Mach free + inactive pages and free pages plus the file-backed page cache (`external_page_count`, speculative read-ahead counted once) and volatile purgeable pages (`SystemMemory.availableBytes`), so it is never stricter than free + inactive and active page cache never blocks a load; the page-cache measure counts no anonymous or compressed memory. `free-only` counts only free pages and fails closed if sampling fails. Unknown/empty explicit values select `free-only`. See [shared-host admission](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/scheduling.md#shared-host-memory-admission). |
| `DARKBLOOM_ACTIVATION_RESERVE_GB` | GiB (raise-only) | [Resolved serving-set floor](../architecture/hardware-support.md#cap-and-reserves-unifiedmemorycap) | `provider-swift/Sources/ProviderCore/Inference/Memory/UnifiedMemoryCap.swift` (`resolvedActivationReserveBytes`) | Raises activation headroom above the effective floor; a lower value cannot reduce it. The [ordinary picker](../provider/cli-reference.md#darkbloom-start) resolves that floor from the complete selection; Autopilot enrollment retains the flat floor. |
| `DARKBLOOM_UNIFIED_MEMORY_BUDGET` | `1`, `true`, `on`, `yes` enable (trimmed, case-insensitive); unset, `0`, `off`, `false` or any other value disables | off | `provider-swift/Sources/ProviderCore/Inference/Memory/UnifiedMemoryBudget.swift` (`UnifiedMemoryBudgetSwitch.isEnabled`); `provider-swift/Sources/ProviderCore/Inference/Memory/ProcessMemoryLedger.swift` (`unifiedBudgetSnapshot`) | Default-off per-category accounting and class ceilings over the process memory ledger: weights (90% of usable), request KV (90%), host buffers including RAM prefix checkpoints, copy/IO scratch and distributed media ingress (20%), native engine aggregates (100%), with integer floor ceilings and the existing global `cap − activation reserve` bound unchanged. Growth is refused at its class ceiling or the global usable bound and recorded per class; policy shrink reports class and global debt while reductions remain available. Off, including every rollback value, runs the parent ledger path byte for byte and `unifiedMemoryBudgetSnapshot()` returns nil. Forwarded to the launchd provider job at its exact value. |
| `DARKBLOOM_GLM_MEDIA_GEOMETRY_RESERVATION` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextVisionBudget.swift` (`pricesGeometry`, `mediaReservation`) | GLM-5.3-Flash's media memory reservation prices each image from its header and each video from its container through the processor's resize plan ([GLM media](../architecture/inference.md#glm5next-implementation-boundary)): a 1280 x 720 image about 3.0 GiB, a video condensed to 8 keyframes at 720p about 4.1 GiB, with 65,536 output tokens. Off restores the processor's ceilings plus the generic decode projection (about 7.3 GiB an image, 14.5 GiB a video), which media whose geometry can't be read keep either way. Forwarded to the launchd provider job. |
| `DARKBLOOM_GLM_LONG_VIDEO_FIT` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive; read when the model loads) | on | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextVisionBudget.swift` (`fitsLongVideos`, `fittingLongVideos`) | GLM-5.3-Flash (a Mac and a pair's leader) loads its video token budget lowered to the processor's prepared-pixel cap (28,532), so the official resize shrinks the frames of a clip whose 2 FPS sample would pass the cap (720p past about 24 s, 1080p past about 11 s) instead of refusing it with 400 ([GLM media](../architecture/inference.md#glm5next-implementation-boundary)). Off keeps the artifact's 240,000-token budget and the refusal. |
| `DARKBLOOM_GLM_LONG_VIDEO_SAMPLING` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive; read when the model loads) | on | `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextVisionBudget.swift` (`samplesLongVideos`, `samplingLongVideos`) | A GLM-5.3-Flash Mac samples a clip whose 2 FPS sample passes the 512 MiB decoded-frame cap (720p past about 97 s, 1080p past about 43 s) down to the frames the cap holds (193 of 720p, 85 of 1080p), spread over the whole clip, instead of refusing it with 400 ([GLM media](../architecture/inference.md#glm5next-implementation-boundary)). Not on a pair (its rank 0 can't follow). Off keeps the full sample and the refusal. |
| `DARKBLOOM_LOCAL_MEMORY_WAIT_SECONDS` | whole seconds, `0` or more (`0` refuses at once; anything else, or unset, sets no bound); `darkbloom start` passes it to the launchd provider | none (waits as long as it takes) | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+OwnerMemoryWait.swift` (`OwnerMemoryWait.limit`) | How long a request on this Mac's local API (one Mac, a pair's leader, `cluster local`) waits for the memory requests already running hold before the busy 503; `0` refuses it at once. Darkbloom requests never wait. |
| `DARKBLOOM_LOCAL_FIRST_TOKEN_WAIT` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive); `darkbloom start` passes it to the launchd provider | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+OwnerMemoryWait.swift` (`OwnerMemoryWait.waitsForFirstToken`) | A request on a pair's local API (its leading Mac's endpoint, `cluster local`) waits for its first token with no first-token allowance, bounded by its request deadline; off restores the pair's allowance (10 s plus a share per prompt token). Darkbloom requests always keep it. |
| `DARKBLOOM_GLM_SHARED_GRANT_WAIT` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive; read when GLM-5.3-Flash loads, and at start for the busy words); `darkbloom start` passes it to the launchd provider | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+OwnerMemoryWait.swift` (`OwnerMemoryWait.waitsForSharedGrant`, `EngineV2Bridge.installGLMSoloGrant`); `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`LocalMemoryRefusal.busy`) | A local GLM-5.3-Flash request that fits GLM alone but not its share beside other loaded models waits for the share to grow (120 s unless a memory-wait bound is set), and the busy 503 reads `This Mac is at capacity. Retry when more memory is available.` Off: such a request is refused at once as larger than memory, and the busy 503 reads `This Mac is at capacity: requests already running are using the memory this request needs. Retry in a moment, when they finish.`, both as in 0.10.17. |
| `DARKBLOOM_VISION_MAX_TOWER_PATCHES` | integer (lower-only) | model default | `provider-swift/Sources/ProviderCore/Inference/Vision/VisionTowerBudget.swift` | Caps vision-tower patches per image (per frame pair of a Qwen video). |
| `DARKBLOOM_MAX_IMAGE_MEGAPIXELS`, `DARKBLOOM_MAX_REQUEST_IMAGE_MEGAPIXELS` | megapixels | `100`, `384` | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` | Per-image and per-request pixel caps. |
| `DARKBLOOM_MAX_MEDIA_MIB` | MiB | `25` | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` | Per-request media bytes. |
| `DARKBLOOM_MAX_VIDEO_SECONDS` | seconds | `600` | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` | Per-video duration cap. |
| `DARKBLOOM_MAX_IMAGES_PER_REQUEST`, `DARKBLOOM_MAX_VIDEOS_PER_REQUEST` | integers | `16` (`64` for Qwen3.5-9B, qwen3.5-35b-a3b, qwen3.6-35b-a3b-vl-mtp-mxfp8, EigenLabs/Qwen3.8-27B-4bit-mtp and thinkingmachines/Inkling-2-Mini; `24` for gemma-4-26b-qat-4bit), `8` | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` (`modelMaxImagesPerRequest`, `imageCap(forModel:)`) | Attachment count caps. A set image cap applies to every model. Past 16 images a request to one of the four Qwen builds shares an image budget of 16 x 1,048,576 px among its images (`modelImageBudget`): the processor sizes each image to at most its share (`UserInput.Processing.maxPixels`, never below 262,144 px), so the request has at most 16,384 visual tokens. Inkling 2 Mini has no image budget; the 384 MP request pixel cap bounds its visual tokens (one per 40x40 px). Above 64 images (an override) the floor lets the total grow, and the media gate reserves for it. The image cap reaches an installed service (LaunchAgent passthrough; stop and start with it exported, `restart` reuses the saved plist); the video cap does not. A set image cap is one process-wide value: above 16 it also raises MiMo, Gemma and the other single-Mac VLMs; `16` is the safe rollback. |
| `DARKBLOOM_MAX_REQUEST_VIDEO_FRAME_MEGAPIXELS` | megapixels | `384` | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` | Per-request decoded video-frame pixel cap. |
| `DARKBLOOM_QWEN4_VIDEO_BUDGET` | `0` = off; anything else = on | on | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest+VideoBudget.swift` (`baseVideoBudget`) | Qwen4-35B-A3B's clips take the Qwen video caps below; `0` keeps the checkpoint's own sampling (up to 768 frames). Forwarded to the launchd provider job. |
| `DARKBLOOM_QWEN4_IMAGE_GEOMETRY_RESERVATION` | `0`, `false`, `no`, `off` = off | on | `provider-swift/Sources/ProviderCore/Inference/Vision/Qwen4ImageReservation.swift` | A native Qwen4 image's media-gate KV reservation is its own visual tokens; off restores the flat 1,024 per image. Forwarded to the launchd provider job. |
| `DARKBLOOM_QWEN4_IMAGE_TOKENS` | an integer 256–16384 (visual tokens per image); `0`, `false`, `no`, `off` or unset = off | off | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` (`qwen4ImageMaxTokens`, `qwen4PixelTarget`); `Qwen4ImageReservation.swift` (`pixelTarget`) | An opt-in per-image cap for Qwen4-35B-A3B still images: each is sized to at most this many visual tokens (one per 32x32 px), and the media gate prices the same size. Today an image may take up to 16,384 (a 3840x2160 screenshot about 8,100). It changes what the model sees (less detail on large images). Any other value keeps the default. A request with a video part keeps today's sizes for all its media (the SDK sizes a Qwen4 clip's frames from the same pixel bound); Flash-Next (`qwen4_exp`) is never capped. Forwarded to the launchd provider job; setting it, like the other `DARKBLOOM_QWEN4_` tuning variables, drops that Mac's reviewed serving profile (`ServingPerformanceProfile.runtimeOverridesAreAbsent`). |
| `DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS` | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable; any other set value disables | **on** (provider default since 0.10.25, `SDKFeatureDefaults`, process-wide); `0` restores the broadcast form | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/EngineLoopV2+Qwen4Positions.swift` (`qwen4DecodeTextPositions`, `decodeStepPositionIds`, `CBv2PositionState.decodeTextPositionIds`); `EngineLoopV2.swift` (`qwen4DecodeTextPositionsActive`) | Qwen4-35B-A3B only: the decode steps of requests that carry positions (an image or a video anywhere in the prompt, an earlier turn's included) pass them to the model in the canonical text form `[B, 1]` instead of the same values broadcast to three planes. A decode row's planes are equal by construction (its cache offset plus its one decode delta), so the model receives the same positions and skips the plane-equality check that reads two values back to the host in every full-attention layer of every such step. Output is unchanged, logits bit for bit (SDK `Qwen4DecodeTextPositionsTests`); other models never take it. Read once per process by the SDK. Forwarded to the LaunchAgent, so an operator's `0` reaches an installed service. |
| `DARKBLOOM_QWEN4_DETOK_BATCH` | Trimmed, case-insensitive `1`, `true`, `yes`, `on` enable | off | `provider-swift/Sources/ProviderCore/Inference/Qwen4DetokBatch.swift` and `Streaming/IncrementalByteLevelDetokenizer.swift` | Batch multi-token pushes for Qwen4-35B-A3B only with a verified byte vocabulary and `DARKBLOOM_INCREMENTAL_DETOKENIZER=0`. The LaunchAgent forwards this override. Any explicit value disqualifies the reviewed profile. Clear both detokenizer overrides and restart the provider to restore the defaults. |
| `DARKBLOOM_QWEN4_NATIVE_ENCODER` | `0`, `false`, `no`, `off` = off | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/Qwen4NativeChatEncoding.swift` | `qwen4_moe` prompts come from the SDK's `Qwen4ChatEncoder`; off restores the compat template route ([Qwen4-35B-A3B](qwen4-35b-a3b-support.md#tokenizer-and-template)). Read once per process. Forwarded to the launchd provider job. |
| `DARKBLOOM_GEMMA4_NATIVE_ENCODER` | `off` (unset, `0`, `false`, `no`, or unknown), `shadow`, or `on`/`1`/`true`/`yes` (trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCoreFoundation/PromptContractIdentity.swift` (`gemma4NativeEncoderEnvironmentKey`, `gemma4NativeEncoderMode`); `provider-swift/Sources/ProviderCore/Inference/Prompting/Gemma4NativeChatEncoding.swift`; `provider-swift/Sources/ProviderCore/Inference/Prompting/LocalTokenizerLoader.swift` | Gemma 4 (`gemma4`, `gemma4_text`) only, only when the served `chat_template.jinja` matches the pinned artifact (sha256 `94899c0f…`): `shadow` serves swift-jinja unchanged and compares the native render's token array off-path on sampled prompts; `on` serves the native zero-Jinja renderer with the same token IDs as the template route, after a load-time token-array self-check, with sampled background verification against swift-jinja and per-prompt fallback to the template route for any unsupported shape or error; a disagreement disables the native route for that tokenizer. `off` runs the unchanged template route byte for byte. Any other model type or template hash stays on the template route. The prompt contract renderer stays `swift-jinja-request-date-compatible-v4` in every mode: the native render is byte-identical to the served template (same token IDs), so the environment alone never changes the contract identity. Read once per process. Forwarded to the launchd provider job. |
| `DARKBLOOM_GEMMA4_NATIVE_ENCODER_VERIFY` | integer (surrounding whitespace ignored); `0` disables sampling; anything else or unset is `256` | `256` | `provider-swift/Sources/ProviderCore/Inference/Prompting/Gemma4NativeChatEncoding.swift` (`verificationInterval`) | Sampled comparison interval for the Gemma 4 native chat encoder: the first 4 prompts, then one in N are compared against swift-jinja (synchronous for the first 4 in `on` mode, background sampled afterwards; `shadow` compares off-path and disables its comparisons on a mismatch). `0` disables all sampled comparisons, including the first 4; the load-time self-check still runs for `shadow`/`on` and a self-check or `on` verification mismatch disables the native route for that tokenizer (falling back to swift-jinja while the contract identity stays the shared template renderer). Forwarded to the launchd provider job. |
| `DARKBLOOM_GEMMA4_NATIVE_ENCODER_FAST_RENDER` | trimmed, case-insensitive `0`, `false`, `no`, `off` restore the parent native renderer; unset or any other value enables | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/Gemma4NativeChatEncoding.swift` (`fastRenderEnvironmentKey`, `fastRenderEnabled`); `provider-swift/Sources/ProviderCore/Inference/Prompting/Gemma4NativeChatFastEncoding.swift` (`Gemma4NativeChatFastEncoder`, `FastRenderer`, `FastDeclarationRenderer`) | Default-on fast native renderer when the Gemma 4 native chat encoder (`DARKBLOOM_GEMMA4_NATIVE_ENCODER=on`) is active: emits byte-for-byte identical output to the parent renderer with exact-type casts, indexed role scans and ASCII fast paths. Rollback: `DARKBLOOM_GEMMA4_NATIVE_ENCODER_FAST_RENDER=0`. Read once per process; forwarded to the launchd provider job at the operator's value. |
| `DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE` | `0`, `false`, `no`, `off` = off | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/Qwen4SegmentTokenCache.swift` | The native Qwen4 encoder reuses the token IDs of long segments (≥ 256 UTF-8 bytes) it tokenized before in the same prompt-cache scope (16 MiB of text, oldest first out); off tokenizes every segment. Read once per process. Forwarded to the launchd provider job. |
| `DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK` | `0`, `false`, `no`, `off` = off | on | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4ExpReservedTokenMask.swift` | The `qwen4_moe` heads keep the 243 reserved token slots at `-inf`. Read once per process. |
| `DARKBLOOM_RESPONSES_TEXT_FORMAT` | `0`, `false`, `no`, `off` = off | on | `libs/mlx-swift-lm/Libraries/MLXLMServer/Protocol/OpenAIResponsesProtocol.swift` (`OpenAIResponseTextOptions`) | `/v1/responses` passes `text.format` to the Chat translation as `response_format`; off ignores it, as before. Read once per process. |
| `DARKBLOOM_PROVIDER_SCALAR_MARKERS` | `0`, `false`, `no`, `off` = off | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/ProviderScalarMarkers.swift` (`ProviderScalarMarkers`) | The provider's stream splitters and filters find, hold and cut markers by Unicode scalar, so a prepend mark before `<` or a combining mark after `>` neither hides a marker nor moves across it. That covers: the native channel splitter (Qwen 3.x/4, MiMo, Flint, GLM, Nemotron); the GPT-OSS final-header filter and call recovery; the Diffusion Gemma and Nemotron Super reasoning channels; the router's held-frame checks at a cut; and the loop guard's think state. Off restores every Character search, which kept answers in the thought or emptied a GPT-OSS answer next to such a mark. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_TOOL_PARSER_FIXES` | `0`, `false`, `no`, `off` = off | on | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/ToolParserFixes.swift` (`ToolParserFixes`) | Tool-call parser fixes ([argument order](../architecture/inference.md#tool-call-argument-order)): a frame after a held start-tag prefix is found, a repeated parameter keeps its first value, `.nemotron`/`.xmlFunction` keep text before an open frame, framing line feeds are trimmed by scalar, JSON values keep a leading U+FEFF; off restores the earlier behaviour. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_TOOL_ORDER_RESTORE` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/ToolOrderRestore.swift` (`ToolOrderRestore`); `ChatTemplateControls.servingCoordinatorRequest`, `TemplateJSONOrder.apply` | Qwen4-35B-A3B's tool declarations from a coordinator request the coordinator key-sorted (and did not plan) render in a restored member order: each schema's `properties` in its `required` array's order, then the others sorted, and the conventional declaration and schema member order ([tool declaration order](../architecture/inference.md)). Off: they render sorted, as received. Bodies whose order the client set are unaffected. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_QWEN4_TRUTHFUL_LISTING` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Coordinator/Qwen4TruthfulListing.swift` (`Qwen4TruthfulListing`, `CoordinatorClient.registrationModels`) | A Mac advertises Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) to the coordinator only if it can load it now: loaded, or its quote (`estimated_memory_gb`, in the n-gram residency the slot would use) fits the heartbeat's `free_for_load_gb` (net of the activation and minimum-KV load headroom, idle resident models credited). Decided at every registration (connect and reconnect); before the first memory sample it lists as before. Each decision, with its figures, goes to stderr (`darkbloom.Qwen4TruthfulListing`), and the local server logs the same decision after its startup preload. The startup preload's own lines (a model skipped for memory, with "needs X GB, Y GB free", one loaded, one whose load failed) are also written to stderr (`darkbloom.StartupPreload`) instead of the unified log only, so a serve log says why a model didn't load. Every other model is listed as before. Off: Qwen4 is listed wherever the scanner keeps it (quote ≤ available memory), as before. Read once per process; the LaunchAgent forwards it. |
| <a id="flash-next"></a>`DARKBLOOM_FLASH_NEXT` | exactly `1` offers Flash-Next (`qwen4_exp`), exactly `0` refuses it; anything else is the default | refused | `provider-swift/Sources/ProviderCore/Models/FlashNextLoadRefusal.swift` (`FlashNextLoadRefusal.offers`, `offeredByDefault`) | Release builds only; a debug build always loads it. Refused, Flash-Next is skipped at startup and never advertised, and a load fails with `model_load_refused_unsupported`; the other selected models keep serving. Offered, it still needs an Ultra with at least 192 GB, a fitting quote with its table in memory and no SSD offload. Read once per process. Forwarded to the launchd provider job and to the watchdog, so recovery refuses the same selections. |
| `DARKBLOOM_QWEN4_EXP_SHARED_PREPARE` | exactly `1` = on; anything else is off | off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4Exp.swift` (`Qwen4ExpTextModel.preparesSharedKernels`) | Lets a Flash-Next load set the process-wide kernel choices that Qwen4-35B-A3B also uses, as before 0.11.2. Off, only Qwen4-35B-A3B sets them, so loading Flash-Next beside it changes none of its kernels. Read once per process. Forwarded to the launchd provider job. |
| `DARKBLOOM_QWEN4_CHIP_TIERS` | `ultra` narrows to M5 Ultra; any other value is rejected (logged; the default applies) | M5 Max and M5 Ultra | `provider-swift/Sources/ProviderCore/Coordinator/Qwen4NetworkPolicy.swift` (`Qwen4NetworkPolicy.tiers`, `advertisable`) | Network serving only; local use is not limited. Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) is offered to the Darkbloom network only from an M5 Max or M5 Ultra Mac with 96 GB or more, on every model list the provider sends; an unknown chip does not qualify. The switch can only narrow the tiers, never widen them. Read once per process; the LaunchAgent forwards it only at `ultra`. |
| `DARKBLOOM_QWEN4_TIER_CONCURRENCY` | an integer from 1 up to the chip's ceiling lowers it; `off` turns off only the provider's own refusal; any other value is rejected (logged; the default applies) | the chip's ceiling | `provider-swift/Sources/ProviderCore/Coordinator/Qwen4NetworkPolicy.swift` (`Qwen4NetworkPolicy.ceiling`, `EdgeCounter`) | Network serving only; local use is not limited. The provider limits how many network requests for Qwen4-35B-A3B it serves at once, per chip tier: its heartbeat never advertises more, and a request past it is refused at this Mac's coordinator edge. Requests from this Mac, and from your own devices reaching your key-protected local API (`--bind`), are local and never counted. The coordinator enforces the same limits once its own change is deployed; until then they bind unmodified providers only. The switch can only lower the ceiling; with `off`, the advertised value still never exceeds it. Read once per process; the LaunchAgent forwards it only at an accepted value. |
| `DARKBLOOM_TRUTHFUL_AUX_BUDGET` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+TruthfulAuxBudget.swift` (`TruthfulAuxBudget`, `TargetAuxiliaryCharge`); `EngineV2Bridge+Capacity.swift` | For Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`; its QSA indexer envelope; `TruthfulAuxBudget.covers`), the heartbeat's token budget (`active_token_budget_max`, `active_token_budget_used`, `kv_bytes_per_token`) prices what the engine's admission charges beside K/V: those buffers and the MTP drafter's state, charged together in the SDK projection's linear bound (a drafter without declared geometry as a partitioned envelope, 4x its bytes under Metal). The next request's block slack is held back once. An idle slot's budget never exceeds the admit/refuse boundary of one request; with one free row it is within one allocation block of it. A model without such buffers reports what it did. Off: the bridge's own per-token price, which overstated Qwen4's budget about 3.8x. The slot logs its first budget to the serve log (`token budget active_token_budget_max=…`). Read once per process; the LaunchAgent forwards it. Flash-Next (`qwen4_exp`) declares the same envelope but reports the bridge's own price, as in build 21. |
| `DARKBLOOM_INKLING_TRUTHFUL_BUDGET` | `1`, `true`, `yes`, `on` enable (trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+TruthfulAuxBudget.swift` (`TruthfulAuxBudget.coversLoneDrafter`) | Inkling 2 only, and only while `DARKBLOOM_TRUTHFUL_AUX_BUDGET` is on: the heartbeat's token budget prices the DSpark drafter's request state as the engine's admission charges it (4x its bytes under Metal while the drafter declares no geometry: 155,648 instead of 63,488 bytes per token). Reporting only; what the Mac reserves and admits is unchanged. The slot logs its first budget to the serve log. Read when the slot is built; the LaunchAgent forwards it. |
| `DARKBLOOM_EXCEEDS_NODE_REASON` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Engine/ExceedsNodeReason.swift`; `ProviderLoop+ErrorMapping.swift` (`boundedCapacityReason`) | Qwen4-35B-A3B only (`qwen4_moe`, `qwen4_moe_text`; `ExceedsNodeReason.applies`): a single Mac's capacity refusal of a request larger than the slot holds with nothing else running (the engine's could-never-fit refusal, the exceeds-idle words) reaches the coordinator as `request_exceeds_node` (`capacity`, `kv_headroom`, 503). Every other model type, and off: `request_exceeds_node_budget` (or `token_budget_exhausted`), as before. Busy refusals keep their reasons; the local API keeps its 503. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR` | unset or empty = Qwen4-35B-A3B only (`qwen4_moe`, `qwen4_moe_text`); `0`, `off`, `false`, `no`, `none`, `disabled` = off for every type, Qwen4 included; `on`, `1`, `true`, `yes` = every supported type (native Qwen4, `qwen3_5`, `qwen3_5_moe`, `nemotron_h` for Nemotron 3.5 Lightning); else a comma-separated `model_type` list | Qwen4-35B-A3B only | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolArgumentGrammar.swift` (`ToolArgumentGrammar`, `defaultModelTypes`) | Every `auto` and forced call frame of the named types is held to its declaration in the sampler (name, parameters, required, widened values); reasoning and text stay unmasked ([argument grammar](../architecture/inference.md#tool-call-argument-grammar)). Held Qwen4 rows also draft outside call frames (`DARKBLOOM_CONSTRAINT_SPANS`, `SDKFeatureDefaults`); a call frame decodes target-only. `0` restores Qwen4's calls as generated, the earlier default. Formats (`DARKBLOOM_TOOL_ARGUMENT_FORMATS`) and decided patterns (`DARKBLOOM_TOOL_PATTERN_REGEX`) stay off. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_STRICT_REQUEST_VALIDATION` | `0`, `false`, `no`, `off` = off | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/RequestValidation.swift` (`RequestValidation`) | Empty `messages`, a `temperature` outside `[0, 2]` and a `json_schema` response format whose schema is not a JSON Schema are refused with 400 before acceptance, on the coordinator relay and the local API ([request validation](../architecture/inference.md#request-validation)); off serves them as before. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_DECLINED_REASONING_WITHHOLD` | `0`, `false`, `no`, `off` = off | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/ProviderPromptContractPipeline.swift` (`declinesReasoning`) | `reasoning.exclude: true` / `include_reasoning: false` withhold the reasoning on Qwen 3.5–3.8, Qwen4, MiMo, Nemotron and Diffusion Gemma; it is still counted in `reasoning_tokens` ([declined reasoning](../architecture/inference.md#declined-reasoning-and-reasoning-token-usage)). GPT-OSS and Gemma 4 return it either way. Off restores the earlier rule: only Flint, GLM-5.3 and Inkling 2 withhold it. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_QWEN4_SMALL_LIMIT_THINKING_OFF` | `0`, `false`, `no`, `off` = off (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/Qwen4SmallLimitThinkingDefault.swift` (`Qwen4SmallLimitThinkingDefault`); `MultiModelBatchSchedulerEngine.templateAdditionalContext` | A Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) chat request whose output limit (`max_tokens`, or the smaller `max_completion_tokens`) is at most 1,024 tokens and that carries no thinking control (`enable_thinking` or its `chat_template_kwargs` alias, `reasoning_effort`, `reasoning.enabled`, `reasoning.effort`, `reasoning.max_tokens`) renders the no-thinking prompt, so the limit is not spent on reasoning before any answer. The name says what the switch does when on (thinking off for a small limit), so `0` means the model thinks as it would by default. Read once per process; a reviewed switch (`Qwen4KillSwitches`): the LaunchAgent forwards its off value, and that value or `1` keeps reviewed serving profiles. |
| `DARKBLOOM_QWEN4_LOGPROBS_THINKING_OFF` | `0`, `false`, `no`, `off` = off (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/Qwen4LogprobsThinkingDefault.swift` (`Qwen4LogprobsThinkingDefault`); `MultiModelBatchSchedulerEngine.templateAdditionalContext` | A Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) chat request with `logprobs: true` and no thinking control (`enable_thinking` or its `chat_template_kwargs` alias, `reasoning_effort`, `reasoning.enabled`, `reasoning.effort`, `reasoning.max_tokens`) renders the no-thinking prompt, so a small `max_tokens` returns answer tokens and their logprobs instead of ending in reasoning with none. Off keeps thinking on by default. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_FORCED_TOOL_WIDEN` | `0`, `false`, `no`, `off` = off | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ForcedToolWiden.swift` (`ForcedToolWiden`) | A forced call whose schema falls outside the compiled subset is served on Qwen 3.5–3.8, Qwen4, Nemotron and MiMo, and held to a widened grammar on Gemma 4, Inkling 2 and GPT-OSS ([forced tool choice](../architecture/inference.md#forced-tool-choice-outside-the-compiled-subset)); off refuses it (400 `unsupported_forced_tool_choice`). Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_STREAM_ERROR_ARCH_V2` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive); unset or any other value keeps enabled | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/ProviderStreamErrorArchitecture.swift` (`ProviderStreamErrorArchitecture`); `ProviderLoop+ErrorMapping.swift` (`sanitizedInferenceFailure`); `Service/LaunchAgentForwardingRegistry.swift` | Default-on provider stream error taxonomy, retry and cancel policy. `0` restores the parent sanitizer and request paths byte for byte. On: coordinator-facing failures pass through the taxonomy-driven sanitizer with the same closed wire fields (failure code, error reason, status, terminal cause, usage, refusal) and are classified into a low-cardinality category with retry, failover, provider-fault and cancellation flags. A lock-guarded lifecycle coordinator decides exactly-once terminal, pre-output retry budget with deterministic equal-jitter backoff and cancellation precedence; documented in [native block inference](../architecture/native-block-inference.md#provider-stream-error-architecture). Read once per process; the LaunchAgent forwards the exact value. |
| `DARKBLOOM_STREAM_FAILURE_CLASS` | `0`, `false`, `no`, `off` = off | on | `libs/mlx-swift-lm/Libraries/MLXLMServer/Runtime/StreamFailureClass.swift` (`StreamFailureClass`) | A streamed failure on the local API reports the class the collected response reports: output that breaks the request's own contract (a `response_format` answer that is not the requested JSON, a second call under `parallel_tool_calls: false`) is `invalid_request_error` / `tool_noncompliance`, not `server_error`. The coordinator relay is unaffected: it reports such failures as a 422 `tool_noncompliance`. Off restores `server_error` frames. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_LOCAL_NONCOMPLIANCE_CODE` | `0`, `false`, `no`, `off` = off | on | `provider-swift/Sources/ProviderCore/Server/LocalNoncomplianceRefusal.swift`; `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` | A local API plain request refused because the model's own output broke the request's contract (a `response_format` answer that is not the requested JSON, or a second call under `parallel_tool_calls: false`) is a 422 `invalid_request_error` with code `tool_noncompliance`, the code the stream frames and the coordinator use, and a fixed message naming the contract; it never quotes the request or the output. Off: the earlier message, "Internal inference failure.", with no code. Every family. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_COLLECTED_LOGPROBS_AS_STREAMED` | `0`, `false`, `no`, `off` = off | on | `libs/mlx-swift-lm/Libraries/MLXLMServer/Runtime/CollectedLogprobs.swift` (`CollectedLogprobs`); `provider-swift/Sources/ProviderCore/Server/CollectedLogprobsScope.swift` | Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) only (`CollectedLogprobsScope`): a collected chat completion on the local API keeps the logprob entries its stream would: none for tokens no visible content follows (the final end token, reasoning that ends the output). Flash-Next and every other model keep every captured entry, as before. Off keeps every captured entry for Qwen4-35B-A3B too. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_RESPONSES_INCOMPLETE_ITEM` | `0`, `false`, `no`, `off` = off | on | `ResponsesIncompleteItem` in the SDK (TESTAUDIT's `orconf-mf`, not yet integrated) | A `/v1/responses` response that ends `incomplete` (`length`, `content_filter`) on the local API marks the item it cut `incomplete`, streamed and collected; earlier items and whole calls stay `completed`. Off keeps every item `completed`. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_QWEN_VALUE_CLOSE` | `0`, `false`, `no`, `off` = off | on | `QwenXMLValueClose` in the SDK (TESTAUDIT's F31 parser change: `QwenXMLPayloadScanner`, `Qwen35ToolFrameScanner`, `Qwen35ArgumentStreamer`); `provider-swift/Sources/ProviderCore/Inference/QwenStrictToolConstraint.swift` (`QwenValueCloseWatch`), `provider-swift/Sources/ProviderCore/Inference/QwenCallEndGuard.swift` | A Qwen XML value (Qwen 3.5–3.8, Qwen4, Nemotron) ends at the first `</parameter>` followed by ASCII whitespace (space, tab, LF, CR; any count) and `<parameter=` or `</function>`; any other `</parameter>` is value text. The parser reads it for every family. The call grammar and the call end guard (F31's grammar half, which changes tokens) read it only where `DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR` covers the model type (unset: Qwen4-35B-A3B), and `0` here turns them off too ([strict tool grammar](../architecture/inference.md)). Off: the first `</parameter>` ends the value, as before. Read once per process by the SDK, and by the provider (`QwenValueCloseGrammar`) when it builds a constraint; the LaunchAgent forwards it. |
| `DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP` | unset (or any other value) = Qwen4-35B-A3B only (`qwen4_moe`, `qwen4_moe_text`); `1`, `on`, `true`, `yes` = every family the call grammar holds; `0`, `false`, `no`, `off`, `none`, `disabled` = off everywhere (trimmed, case-insensitive) | Qwen4-35B-A3B only | `provider-swift/Sources/ProviderCore/Inference/Tools/QwenToolWhitespaceCap.swift`; `provider-swift/Sources/ProviderCore/Inference/QwenStrictToolConstraint.swift` (`QwenStrictToolBoundary.countWhitespace`) | A held Qwen4-35B-A3B call frame (the argument grammar, `auto` and forced; with `1`, also the strict-call grammar's and Nemotron's frames) caps each run of whitespace the call parser skips at 64 bytes: between a typed value's JSON tokens, after a complete value, and in forced mode before `<tool_call>` and before `<function=`. JSON strings and text values are never capped, and the cap is per run. Whitespace never changes the arguments, so no call is refused; a model reaching for a refused byte can no longer fill `max_tokens` with blanks instead of closing the frame. Other families keep unbounded runs, as in build 21. Off: unbounded runs everywhere. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR` | unset (or any other value) = Qwen4-35B-A3B only (`qwen4_moe`, `qwen4_moe_text`); `1`, `on`, `true`, `yes` = every family; `0`, `false`, `no`, `off`, `none`, `disabled` = off everywhere (trimmed, case-insensitive) | Qwen4-35B-A3B only | `provider-swift/Sources/ProviderCore/Inference/Tools/QwenValueCloseGrammar.swift`; `provider-swift/Sources/ProviderCore/Inference/Tools/QwenStrictToolGrammar.swift` (`build`); `provider-swift/Sources/ProviderCore/Inference/QwenCallEndGuard.swift` (`constraint`) | F31's grammar half, which changes tokens: a held Qwen call frame (`QwenStrictToolConstraint`, `QwenValueCloseWatch`) and the Qwen 3.5 call end guard (`QwenCallEndGuard`) read a text value's end by `DARKBLOOM_QWEN_VALUE_CLOSE`'s rule only for a covered model type. Other families sample as in build 21: strict `auto` calls on Qwen 3.5/3.6 MoE and Qwen3.8-27B, Nemotron 3.5's held calls and the guard on Qwen 3.5-family forced calls close a value at its first `</parameter>`; their parser still reads the rule. A held frame closes where the parser does (after a `</parameter>` the old grammar admits only the framing); the Qwen 3.5 guard holds no argument bytes, so a value holding `</parameter>` can be closed by the guard's old rule while the parser reads it as still open. Not under this key: A3B's forced fallback (`Qwen4NativeToolConstraint`) tracks frame ends with the SDK's `Qwen35ToolFrameScanner`, which follows `DARKBLOOM_QWEN_VALUE_CLOSE` alone. `DARKBLOOM_QWEN_VALUE_CLOSE=0` (the SDK's own off words) turns this off too, so the two halves cannot be split by one setting. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK` | unset (or any other value) = Qwen4-35B-A3B only (`qwen4_moe`, `qwen4_moe_text`); `1`, `on`, `true`, `yes` = every family the call grammar holds; `0`, `false`, `no`, `off`, `none`, `disabled` = off everywhere (trimmed, case-insensitive) | Qwen4-35B-A3B only | `provider-swift/Sources/ProviderCore/Inference/Tools/QwenValueCloseFastMask.swift`; `provider-swift/Sources/ProviderCore/Inference/QwenStrictToolConstraint.swift` (`valueCloseFinals`); `provider-swift/Sources/ProviderCore/Inference/Tools/QwenStrictToolGrammar.swift` (`build`, by model type) | While the value-close rule (`DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR`) decides whether a text value's `</parameter>` closed it, a held Qwen call frame simulates only the pieces holding `=`, `>` or another watched marker's last byte; every other piece keeps the value going and is admitted unsimulated. The mask is the same set as the full simulation (`QwenValueCloseFastMaskTests`), at a fraction of the cost: the full simulation ran about four times per text value with the real tokenizer and took about 160 ms per text value on Qwen4-35B-A3B. Other families (Qwen 3.5-3.8, Nemotron 3.5, Flash-Next) keep the full simulation unless set to `1`, also when `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR` or `DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR` is widened to them; `0` restores it for Qwen4 too. Forwarded by the LaunchAgent |
| `DARKBLOOM_TOOL_ARGUMENT_ORDER` | `0`, `false`, `no`, `off` = off | on | `libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/ToolArgumentOrder.swift` (`ToolArgumentOrder`) | Qwen XML tool calls (Qwen 3.5–3.8, Qwen4, Nemotron) return their arguments in generation order, streamed and complete ([argument order](../architecture/inference.md#tool-call-argument-order)); off returns them key-sorted, as before. Read once per process; the LaunchAgent forwards it. |
| `DARKBLOOM_QWEN_VIDEO_MAX_FRAMES`, `DARKBLOOM_QWEN_VIDEO_MAX_TOKENS` | integers, `1`–`64` and `256`–`16384` | `32`, `4096` | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest+VideoBudget.swift` | The four Qwen builds' and Qwen4-35B-A3B's frames sampled per clip and visual tokens shared by a request's clips ([Qwen video](../architecture/inference.md#vision-constraints)). Out-of-range values are ignored; `8` and `1024` give the earlier size. Forwarded to the launchd provider job. |

### Model verification I/O

The default reusable-buffer reader and bounded parallel hashing change full-file
reading and scheduling, not the verified
bytes or model arithmetic. Each file is first read through a page-aligned
`F_NOCACHE` descriptor (`WeightHasher.hashSingleFileUncached`), so verification
does not pull a second copy of loaded weights through the file cache; the
readers selected below remain its fallbacks. Uncached reads get no read-ahead,
so a reader thread stays one 4 MiB chunk
(`WeightHasher.uncachedChunkBytes = 4 << 20`) ahead of SHA-256 in a second
page-aligned buffer (`OverlappedFileDigest`, two buffers per file being hashed),
and the disk and the hash run at the same time. `F_NOCACHE` does not evict pages
that were cached before the read (a download's own writes, an earlier read), so
that reader then drops the file's cached pages (`PageCache.drop`); a managed GLM
load does the same for its shards once loaded. Discovery remains hash-free. Fresh pre/post-load
verification and delayed identity publication retain their existing rules, except
that a managed GLM load publishes its own per-file SHA-256 verification instead of
bracketing passes ([inference](../architecture/inference.md)).

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_EXPERIMENT_HASH_STREAM_FIRST` | Unset or `1` enables; `0` and other explicit values disable | ON when unset | `provider-swift/Sources/ProviderCoreFoundation/WeightHasher.swift` (`prefersStreamReader`, `hashSingleFile`) | Try the reusable-buffer InputStream reader before FileHandle; retain full SHA and all existing fallbacks. |
| `DARKBLOOM_EXPERIMENT_HASH_WORKERS` | Integers `1`, `2`, `4`; other explicit values select `1` | `4` when unset | `provider-swift/Sources/ProviderCoreFoundation/WeightHasher.swift` (`resolvedHashWorkers`, `hashFilesWithRelativeKey`) | Bound independent file readers per invocation by file count and the selected limit, then combine every raw digest in the original sorted-key order. Any failed file prevents a successful aggregate. |

Concurrent invocations each have their own worker bound; this is not a global
thread budget. A warm resident request that does not hash gets no direct benefit.
Leave both controls unset for the optimized default on every model. For the
original reading path and serial order, explicitly set
`DARKBLOOM_EXPERIMENT_HASH_STREAM_FIRST=0` and `DARKBLOOM_EXPERIMENT_HASH_WORKERS=1`.
The existing variable names and invalid-value fallbacks remain compatible.
The controls do not enable caches, alter attestation policy or skip load checks.

### Prompt preparation and admission

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_TTFT_PROMPT_CACHE` | `0`, `false`, `off`, `no` disable | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/PromptTokenCache.swift` (`PromptTokenCachePolicy.isEnabled`) | Reuses the token IDs of rendered chat-template pieces (text between added tokens) already seen in the request's prefix-cache scope; the IDs equal the uncached path. The global `DARKBLOOM_PREFIX_CACHE` disable also turns it off. Read at tokenizer load. Forwarded by LaunchAgent. |
| `DARKBLOOM_TTFT_PROMPT_CACHE_MB` | MiB, `0`…`4096` | `32` | same file (`capacityBytes`) | Least-recently-used piece storage per loaded tokenizer; `0` keeps only the multi-core encoding of new long prompts. Read at tokenizer load. Forwarded by LaunchAgent. |
| `DARKBLOOM_TTFT_PROMPT_CACHE_TTL_SECONDS` | whole seconds, `0`…`1800`; `0` keeps pieces until evicted | `1800` | same file (`ttl`, `PromptPieceTokenStore`) | A piece unused this long is dropped: lookups no longer return it and a sweep at least once a minute removes it, also on an idle Mac; reuse restarts it. Values above 1800 or malformed keep the default. `memory_only` requests never use the cache. Read at tokenizer load. Forwarded by LaunchAgent. |
| `DARKBLOOM_TTFT_PROMPT_CACHE_VERIFY` | integer, `0` off | `256` | same file (`verificationInterval`) | Re-tokenizes each tokenizer's first 4 prompts, then one in N, on the uncached path in the background; a mismatch, or an uncached path that throws, disables reuse for that tokenizer. `darkbloom benchmark --prompt-prep` sets `0`. Read at tokenizer load. Forwarded by LaunchAgent. |
| `DARKBLOOM_CAPACITY_HEARTBEAT_MS` | decimal `150`–`2000` without padding; invalid values ignored | `150` | `provider-swift/Sources/ProviderCore/CapacityEventHeartbeats.swift` (`CapacityHeartbeatThrottle`) | Minimum steady-state interval for material event sends. Urgent availability edges (`CapacityHeartbeatMateriality.isUrgentAvailabilityEdge`: `running -> idle`, freed running/waiting slot, recovery from `reloading`/`crashed`, `loadTransitionActive` `true -> false`, or decreasing `wholeMacServiceUsed`) bypass the throttle immediately at 0 ms and cancel any pending trailing timer. LaunchAgent forwards valid overrides. Periodic liveness is independent. |
| `DARKBLOOM_GEMMA_CONSTRAINT_CACHE` | `0`, `off`, `false`, `no` disable | on | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintFactory.swift` | Two 64-entry LRUs partitioned by exact scope and schema bytes. Disabled for empty scope, cache opt-out and memory-only requests. Entries last until eviction or exit. LaunchAgent forwards this switch. |
| `DARKBLOOM_PROMPT_TOKEN_CARRY` | `0`, `false`, `off`, `no` disable | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/PromptTokenCarry.swift` (`PromptTokenCarryPolicy`); `PromptTokenCache.swift`; `ProviderPromptContractPipeline.swift` | Uses exact prompt token IDs, prompt contract ID and rendered-prompt SHA-256 sealed by the coordinator (`_darkbloom_prompt_tokens`) only when the contract matches the loaded model identity, the digest verifies the provider's own rendered prompt, every ID exists in the loaded vocabulary, and the first 4 carried requests of each tokenizer/template match local tokenization; any missing, malformed or mismatched carry falls back to local tokenization. Used only with an active prompt-token cache and a scoped default-policy request; blind requests, `memory_only`/`unscoped` requests, Qwen4 native, Gemma 4 native renderer and managed super-owner paths ignore carries. Read once per process: setting `0` requires restarting the provider job. Forwarded by LaunchAgent. |
| `DARKBLOOM_INCREMENTAL_DETOKENIZER` | `0`, `false`, `off`, `no` disable | on | `provider-swift/Sources/ProviderCore/Inference/Streaming/IncrementalByteLevelDetokenizer.swift` (`IncrementalDetokenizerPolicy`, `IncrementalDetokenization`); `Inference/Prompting/IncrementalByteLevelDecodeConfiguration.swift`; `LocalTokenizerLoader.swift` | Streams engine text deltas through the incremental byte-level detokenization core instead of `DetokenizerV2`'s per-token segment re-decode only for a loaded tokenizer with a pure `ByteLevel` decoder, a BPE vocabulary with the complete 256-byte alphabet, decode cleanup off, no held-back `<0xHH>` byte tokens, and a token-ID mapping that matches the tokenizer and its 256-byte decode self-check. Output chunks, stop-string matching, generated token IDs and flush text stay identical to the parent (`StopHoldback` plus trailing-U+FFFD holdback). When disabled, the factory skips verification unless the production Qwen4 fallback requests batching (`DARKBLOOM_QWEN4_DETOK_BATCH=1`). Failed verification uses per-token decoding. Native completion tracking bypasses verification and batching. Restart the provider after changing the setting. Forwarded by LaunchAgent. |
| `DARKBLOOM_TTFT_UNSCOPED_TEMPLATE_LOOPS` | `1`, `true`, `yes`, `on` enable (trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/Inference/Prompting/ChatTemplateLoopRewrites.swift` (`unscopedEnabled`) | Opts unscoped and cold renders into loop rewrites. The master switch below must also be enabled. Forwarded by LaunchAgent. |
| `DARKBLOOM_TTFT_TEMPLATE_LOOPS` | `0`, `false`, `off`, `no` disable | on | `provider-swift/Sources/ProviderCore/Inference/Prompting/ChatTemplateLoopRewrites.swift` (`ChatTemplateLoopRewrites.isEnabled`, `rewriteIfEnabled`), `LocalTokenizerLoader.swift` | Renders Gemma 4 and GPT-OSS chat templates through linear-time forms of their per-message history scans on scoped `PromptTokenCache` renders by default. Disabling this master also disables unscoped rewrites. `PromptTokenCache` still compares its render against the served template at load and in sampled background checks. Read at tokenizer load. Forwarded by LaunchAgent. |
| `DARKBLOOM_TTFT_COLD_LOAD_RELEASE` | `0`, `false`, `off`, `no` disable | on | `provider-swift/Sources/ProviderCore/ProviderLoop+WorkFIFO.swift` (`WorkFIFOPolicy`) | Lets later coordinator events overtake a request waiting for its model load (see [process boundaries](../architecture/components/provider.md#process-boundaries)). Read at loop start. Forwarded by LaunchAgent. |
| `DARKBLOOM_MODEL_ARTIFACT_PROTOCOL` | on unless `0`, `off`, `false`, `no` (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/Protocol/ModelArtifactProtocol.swift` (`ModelArtifactProtocol`); applied in `CoordinatorClientCodec` and `ProviderLoop.handleAttestationChallenge` | The provider registers `model_artifact_protocol: 1`, and a challenge that asks for it gets `model_artifact_hashes` under the status signature: the SHA-256 of each configuration, tokenizer and chat template file each loaded model's tokenizer was built from. A coordinator that does not ask gets the status signed as before. `0` omits the field from the registration and answers no such request. Forwarded to the launchd job. |
| `DARKBLOOM_PROVIDER_ADMISSION_CONTROL` | `0`, `off`, `false`, `no` disable (any case, surrounding spaces ignored) | on | `provider-swift/Sources/ProviderCore/ProviderAdmissionControl.swift` (`ProviderAdmissionControlPolicy`), `provider-swift/Sources/ProviderCore/ProviderLoop+AdmissionControl.swift` | Default-on provider admission/backpressure/cancellation control for coordinator requests: bounded waiting ledger (32-request / 256 MiB hard cap; 24-request / 192 MiB high and 12-request / 96 MiB low hysteresis), 15 s queue deadline with retryable 429 `queue_full` + `retry_after_ms` and immediate service-reservation release, immediate waiting cancellation release, and low-cardinality `provider_admission_*` Prometheus lines on local `/metrics`. Read at loop start. Forwarded by the LaunchAgent; rollback: `DARKBLOOM_PROVIDER_ADMISSION_CONTROL=0`. |
| `DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE` | `1`, `on`, `true`, `yes` (any case, surrounding spaces ignored) | off | `provider-swift/Sources/ProviderCore/Server/LifecycleStateWriteGate.swift` (`LifecycleStateWriteGate`), `StandaloneServer+LifecycleControl.swift` (`startLifecycleControl`) | Only me's lifecycle loop reads its mailbox every 250 ms and by default rewrites the mailbox status and the daemon state file on every pass, although at idle only the state's `writtenAt` changes: 8 atomic file writes and 4 fsyncs a second, about 60 % of an idle provider's remaining CPU (sd2: 1.7 % of a core with the Qwen4 idle wake). On, the loop still reads the mailbox every 250 ms, so `stop` and `restart` start as quickly as before, but writes the status when it changes and the state when anything other than `writtenAt` changes, each at least every 2 s. While answers run their elapsed times change, so the state is written every pass as before. Readers of the state's age allow at least 10 s (`status`' stale bar, its floor) and otherwise 90 s, so 2 s keeps every one fresh. The network provider's loop writes neither file per pass and is unaffected. Read at the loop's start. Forwarded by LaunchAgent. |
| `DARKBLOOM_PROVIDER_TELEMETRY_BATCH` | `0`, `off`, `false`, `no` disable (any case, surrounding spaces ignored) | on | `provider-swift/Sources/ProviderCore/Telemetry/ProviderTelemetryBatch.swift` (`ProviderTelemetryBatch.isEnabled`, `ProviderTelemetryBatchSink`, `ProviderTelemetryDaemonStateGate`); `TelemetryClient.swift`; `ProviderLoop+Trust.swift` (`writeDaemonState`) | Default-on batched local operational diagnostics and change-only daemon-state writes: (1) routes the closed operational diagnostic subset (`engine_health`, `oom`, panic/protocol/connectivity/etc.; never `log`/`custom`) into an aggregated, bounded NDJSON batch in owner-only `~/.darkbloom/provider-telemetry.jsonl` (30 s or 4096-event flush, at most 64 distinct bounded-label buckets, 256 KiB cap, no coordinator traffic), and (2) makes daemon-state snapshot writes change-only with a 7 s refresh. Rollback: `DARKBLOOM_PROVIDER_TELEMETRY_BATCH=0`. Forwarded by LaunchAgent. |
| `DARKBLOOM_LOCAL_HEAD_HOLD_WAKE` | `0`, `off`, `false`, `no` (any case, surrounding spaces ignored) turn it off | on | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+HeadHold.swift` (`LocalHeadHoldWake`, `holdHeadUntilAdmitted`, `wakeHeadHold`) | A streamed request on this Mac's local API sends its response head only once the engine has admitted it (`holdHeadUntilAdmitted`). Off, the hold only looks at the engine's published waiting count at 1 ms, then at intervals that double up to 250 ms, and that count flips only after the admitting step has been launched. So a request whose admitting step publishes after the 31 ms look waits for the 63 ms one (127 ms, 255 ms past that), and its first tokens go out together: measured on sd2, first content at about 49, 83, 150 or 283 ms by look. On (the default), the hold's wait also ends when the bridge records the request's first token or its end, so the head goes out with the first token. Same tokens; a request the engine ends before admitting it still gets the memory 503 before any header. Every model on the local API; coordinator requests hold no head. Read at engine construction. Forwarded by LaunchAgent. |
| `DARKBLOOM_TTFT_TRACE` | `1`, `on`, `true`, `yes` (any case, surrounding spaces ignored) | off | `provider-swift/Sources/ProviderCore/Server/LocalTTFTTrace.swift` (`LocalTTFTTrace`) | Diagnostic. Each streamed chat completion on the local API logs one `darkbloom.ttft.trace` line when its body ends, in milliseconds on the monotonic clock from its arrival at the handler: parse, prompt preparation start and end, engine submit and acceptance, the held head's release, the first token at the bridge, the first SSE frame handed to the body, the first and last writes returning, and the last token. The line also carries the engine's own request timing (`CBv2RequestTiming`): the engine queue's backlog from its enqueue call to its scheduler taking the request (`engine_enqueue_backlog_ms`, local only), then, in ms from that point, admitted (first step planning the row), first prefill launch, prompt computed, first token confirmed, its detokenization delay and the slowest step. It also has the arrival's wall clock (`arrival_wall_ms`) to match client send times. No request content. The coordinator path's profile machinery takes the stamps; nothing a request does changes. Read once per process. Forwarded by LaunchAgent. |
| `DARKBLOOM_HARDWARE_TELEMETRY` | `1`, `on`, `true`, `yes` (any case, surrounding spaces ignored) | off | `provider-swift/Sources/ProviderHardwareTelemetry/HardwareTelemetrySwitch.swift` (`HardwareTelemetrySwitch`), `ProviderCore/Server/LocalMetricsResponder.swift` | Opt-in read-only hardware gauges on the provider-local `/metrics` endpoint: whole-machine load, power, thermal and memory counters from `DarkbloomHardwareLoad` plus read-only SMC fan RPM and GPU temperatures from `DarkbloomFanCore`. Labels are limited to `chip_family`, `fan`, `sensor` and closed `mode`/`state` values; missing or non-finite readings omit their line rather than reporting zero. No coordinator heartbeat or telemetry wire field changes, and nothing writes SMC keys. With the switch off no topology read, monitor, sampler or SMC reader is constructed and the parent `/metrics` body is byte-identical. Forwarded by LaunchAgent. |
| `DARKBLOOM_TOOLSCHEMA_REF_RESOLVE_MODELS` | comma-separated `pattern[=mode]` entries (case-insensitive substrings of the requested model id; mode `inline`, the default, `typed`, or off: an off word or nothing after `=`); or an off word (`off`, `false`, `0`, `none`, `no`, `disabled`) | `gemma-4-26b,qwen3.8-27b` (both inline) | `provider-swift/Sources/ProviderCore/Server/LocalInferenceHTTP.swift` (`makeLocalInferenceApplication`); `provider-swift/Sources/ProviderCore/Inference/Tools/ToolSchemaRefResolution.swift` (`ToolSchemaRefPolicy.parse`) | Local API only (`LocalChatUploadResponder`): which models' tool schemas get their `$ref` nodes resolved before the render-safe repair, which otherwise types a reference as a string. `inline` replaces local, non-recursive references with their target within the bounds (2,048 JSON values and 24 levels per schema, 16,384 per request) and types the rest by their target; `typed` only types them, never as `string`. Pointers over 1,024 bytes or 32 tokens, targets that aren't a schema, chains past 32 hops, inlines copying more than 64 KiB of target text a schema (256 KiB a request) and requests past their work budget keep their references, typed. The first matching entry decides (an off entry excludes the models it matches); GLM-5.3 keeps raw schemas and MiMo at most `typed`. The value is read as the coordinator reads `EIGENINFERENCE_TOOLSCHEMA_REF_RESOLVE_MODELS` (its off words and ignored entries); the local default list is narrower than the coordinator's current one (no Super or MiMo rule). Unset or blank keeps the default; an off word resolves for no model; an entry with an unknown mode or no pattern is ignored (logged), and a value of only ignored entries resolves for no model. Forwarded by LaunchAgent (read at `darkbloom start`, not `restart`). |

### SSD prefix cache

The optional `[cache]` table in `provider.toml` is saved by
`darkbloom cache set` and read by `Start.run` before serving. It applies to both
attention blocks and complete checkpoints. It does not enable a model's cache
capability or alter the TTL, encryption or memory safeguards.

| Key | Type / default | Effect | Source |
|---|---|---|---|
| `cache.daily_write_gb` | Optional nonnegative finite decimal GB; absent uses environment/default below | `0` explicitly means unlimited. A positive value must represent at least one byte and fit in `Int`; saved values win over the environment after restart | `provider-swift/Sources/ProviderCore/Config/CacheSettings.swift` (`validate`), `provider-swift/Sources/ProviderCore/KVCacheSSD/CacheStorage.swift` (`dailyWriteBytes`) |
| `cache.directory` | Optional absolute existing directory | Payloads use its `darkbloom/kv3` child (a dev build: its own namespace); absent retains the built-in cache directory. No automatic migration or fallback when configured storage is unavailable | `CacheStorage.swift` (`root`), `provider-swift/Sources/ProviderCore/KVCacheSSD/CacheVolume.swift` (`inspect`) |
| `cache.volume_uuid` | Optional UUID, required with `cache.directory` | Written by the CLI and checked against opened directories; a different filesystem at the same path is refused | `CacheStorage.swift` (`validateOpenedDirectory`) |

Preparation and commands: [provider cache storage](../provider/cache-storage.md).

Internals and file format: [`ssd-kv-cache.md`](ssd-kv-cache.md).

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_PREFIX_CACHE` | affirmative opts in; non-affirmative nonempty disables | on for the exact cohorts in the [backend/default table](../architecture/prefix-cache.md#kv-layouts), including Bonsai 2, MiMo and the owned Flash-Next candidate; off otherwise | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Activation.swift` (`isEnabled`) | Unset/empty uses the model default. Explicit affirmative values permit other models subject to capability/identity gates; resident payloads require the separate memory opt-in. Source enablement does not prove cache restoration. |
| `DARKBLOOM_PREFIX_CACHE_MEMORY` | affirmative (`1`, `true`, `yes`, `on`) | off | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Activation.swift` (`isMemoryEnabled`) | Explicit opt-in for both paged resident blocks and the recurrent RAM bank; global disable wins. Forwarded by LaunchAgent. |
| `DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCacheAdvertisementCoalescer.swift` (`isEnabled`, `fromProcessEnvironment`), `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClientState.swift` (`prefixCacheHeartbeatAdvertisement`) | Per-connection coalescing of the prefix-cache capability advertisement repeated on heartbeats. Off (default) sends the full five-field advertisement on every heartbeat exactly as before. On: the first heartbeat after registration, any changed snapshot, and at least every 60 s send it in full; an unchanged snapshot omits all five `prefix_cache_*` keys on that connection. Registration always carries the full advertisement and a new connection resets the baseline; the coalescer records a send only after the transport confirms the frame was written, so a failed write leaves the next heartbeat full. Requires a coordinator that retains the connection's last snapshot when the five keys are omitted; keep off against older coordinators. Rollback: unset or set `0`. Read from the process environment at `ProviderState` creation; forwarded at its exact value by the LaunchAgent. |
| `DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/Inference/EngineV2HybridPrefixIdentity.swift` (`EngineV2MediaPrefixCacheKeys.isEnabled`, `plan`), `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+PrefixCache.swift` (`mediaPrefixCacheKeyPlan`) | Provider-side derivation only, not a shared cross-repo format: it is not interoperable with T4-MLX's landed `darkbloom-block-chain-v2-media` chain or T4-PLAT's HMAC media keys, and has no shared golden vectors; do not enable it with those media flags until the owners agree a contract. On: whole blocks strictly before `firstMediaTokenOffset` (integer floor division) hash exactly as the parent v1 `CBv2BlockHasher` with the original non-empty tenant `cacheSalt` verbatim as `scopeID`, `promptContractID` and tokens; nil/empty `cacheSalt` fails closed (`missingTenantSalt`); the block containing the first media span and later blocks keep the caller's media-bound scope; attention contract and pre-media prompt-position rows are plan metadata only, not folded into v1 block hashes; each media chunk gets a deterministic evaluated-embedding digest. `EngineV2MediaContentKey` is a provider-internal proposal (`darkbloom.media-content.v1`, raster byte count validated against width × height × frames × 3, kind ≤ 64 bytes, sampler config ≤ 4096 bytes). Off returns nil before inspecting any array, leaving parent media-bound keys byte-identical. `memory_only` requests never derive or use these keys (`PrefixCacheSubmissionPolicy.allowsMediaPrefixCacheKeys` requires the shared SSD tier). Rollback: unset or set `0`. Forwarded at its exact value by the LaunchAgent. |
| `DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`readyFullAnchors`), `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDHybridCheckpointStore+Maintenance.swift` (`publishReady`) | Opt-in expansion of ReadyV2 anchors: on announces the full currently fresh durable anchor set for the prompt chain (bounded to 16: earliest plus deepest 15, ascending, deepest as `finalAnchor`), deduped within one request; off keeps the parent behavior that announces only the boundaries the request committed/positionally supplied. Not a ReadyDedupe toggle: with the flag on, unchanged lower anchors may still be re-announced across requests. Rollback: unset or `0`. Read at store construction; forwarded at its exact value by the LaunchAgent. |
| `DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`ssdHitStageFloor`), `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2RequestUsageSignal.swift` | Opt-in: an SSD lookup hit with no engine-measured stage time carries `0.0` ms and is emitted at the sequencer's conservative `>= 1.0` ms floor so the receipt refreshes the coordinator holder. Off keeps the parent behavior (unmeasured SSD checkpoint hits are dropped). This is synthetic lower-bound evidence, not a measurement. Rollback: unset or `0`. Read at request-signal construction; forwarded at its exact value by the LaunchAgent. |
| `DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`fastCheckpointCodec`), `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDHybridCheckpointStoreFactory.swift`, `SSDLookupKeys.swift` (`streamingCheckpointPrefixDigest`), `SSDHybridCheckpointEnvelope.swift` (`fastTokenTensorBytes`) | Default-on byte-identical complete-checkpoint codec fast paths: streams the prefix-digest HMAC input in bounded token batches instead of allocating the whole-prefix message, and builds an MTP `assistantTokens` segment directly for its requested byte range instead of building the whole tensor before slicing. Output bytes, manifests, tags and restored state match the parent paths byte for byte. Rollback: `DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC=0`. Read at store construction; forwarded at its exact value by the LaunchAgent. See [SSD KV cache](ssd-kv-cache.md). |
| `DARKBLOOM_PREFIX_CACHE_PARALLEL_STAGE` | `0`, `false`, `no`, `off` disable | on | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`parallelStage`) | Complete-checkpoint restores read and authenticate chunks ahead of the copy into staged memory, and decode a balanced (coded) checkpoint's rows on several cores straight into the staged pages (SDK `CBv2NativeCheckpointRowDecoder`); the restored bytes are the same either way. Off keeps the sequential stage and the one-thread decode. Forwarded by LaunchAgent. See [parallel stage](ssd-kv-cache.md). |
| `DARKBLOOM_PREFIX_CACHE_SSD_FAST_PLANES` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive); any other set value is off | **on on M5 Ultra** (`SDKFeatureDefaults.chipScopedOnByDefault`, process-wide); off on other chips | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`fastPlanes`), `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDLosslessChunkCodec.swift` (`joinPlanes`) | A complete-checkpoint restore joins the byte planes of a compressed chunk a whole element at a time instead of byte by byte. The files, the checks and the restored bytes are the same. On, each model's store prints `[ssd-fast-planes] on for <model>` when it opens. Forwarded by LaunchAgent. |
| `DARKBLOOM_PREFIX_CACHE_STATS_INTERVAL_SECS` | seconds (`0` off) | `120` (policy default); `15` for heartbeat telemetry refresh | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy.swift`, `EngineV2Bridge+SSDPrefixCache.swift` | Cadence of the local SSD stats line and typed per-store heartbeat observation (`EngineV2Bridge+SSDPrefixCache` defaults to 15 s when unset so heartbeats reflect warm cache state promptly); `0` omits the observation. LaunchAgent forwards `0`–`86400`. Sample age still advances between ticks; see [telemetry](../architecture/telemetry.md#durable-prefix-cache-observations). |
| `DARKBLOOM_PREFIX_CACHE_DISK_GB` | GiB | Half of currently available space plus tracked existing cache bytes under the root; `20` if space cannot be measured | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy.swift` (`ssdDiskBudgetBytes`) | Box-wide on-disk budget across all models, with no fixed default ceiling. Existing cache bytes are those recorded by the last whole-root pass (published block files plus live non-stale temp files; a write not yet on disk is not counted). A valid positive override is used verbatim. The separate 20 GiB free-space write reserve still applies. |
| `DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL` | affirmative | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCacheFactory.swift` | Allows an in-memory KEK fallback and the isolated test root. Ephemeral ciphertext cannot be reused after process exit. A release build does not honor this key from its process environment (`SSDPrefixCacheFactory.sanitizedProcessEnvironment`), and its `darkbloom` refuses to start while it is set, apart from the read-only diagnostics (`PrefixCacheTestEnvironmentGate`); debug builds and builds compiled with `-Xswiftc -DDARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV` honor it, and explicit in-process `environment:` dictionaries work in every build. |
| `DARKBLOOM_PREFIX_CACHE_TEST_ROOT` | directory | unset | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCacheFactory.swift` | Isolated payload root, accepted only with `DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL`; normally forces an ephemeral key. A release build does not honor this key from its process environment (`SSDPrefixCacheFactory.sanitizedProcessEnvironment`), and its `darkbloom` refuses to start while it is set, apart from the read-only diagnostics (`PrefixCacheTestEnvironmentGate`); debug builds and builds compiled with `-Xswiftc -DDARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV` honor it, and explicit in-process `environment:` dictionaries work in every build. |
| `DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY` | exactly `1` | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCacheFactory.swift` (`forceEphemeralKey`) | Benchmark-only: use the normal persistent KEK path within an accepted test root. Fallback is still possible; the benchmark SPI defaults to requiring actual persistent mode. Not forwarded to LaunchAgents. A release build does not honor this key from its process environment (`SSDPrefixCacheFactory.sanitizedProcessEnvironment`), and its `darkbloom` refuses to start while it is set, apart from the read-only diagnostics (`PrefixCacheTestEnvironmentGate`); debug builds and builds compiled with `-Xswiftc -DDARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV` honor it, and explicit in-process `environment:` dictionaries work in every build. |
| `DARKBLOOM_DEBUG_CACHE_KEY_FILE` | absolute path; empty is unset | unset | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDDebugCacheKeyFile.swift` (`load`) | DEBUG builds only; release builds do not compile this path. Replaces the Secure Enclave/Keychain SSD cache KEK with one derived from an existing operator-created file (`(umask 077 && head -c 32 /dev/urandom > FILE)`), reported as persistent. The file must be exactly 32 bytes, a regular file owned by the current user with mode `0600` and one link; the final path component must not be a symlink. Any other file refuses with a typed `key_unavailable` cause (an affirmative `DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL` still falls back to an ephemeral key). The file is never created or rewritten. An explicit persistent test namespace keeps its own enclave key. Not forwarded to LaunchAgents. |
| `DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS` | seconds ≤ 1800 | `1800` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` | Entry time-to-live. |
| `DARKBLOOM_SSD_KV_TTL_MODE` | `sliding`, `fixed` | `sliding` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`ttlMode`) | `sliding`: each hit restarts an entry's TTL. `fixed`: a hit or reuse no longer extends it, so an entry is not reused more than the TTL after it was written; removing its file is left to later maintenance and has no fixed time. Unset or empty is `sliding`; any other value is `fixed`. Applies to the `kv3` tier and, through `DARKBLOOM_CLUSTER_PREFIX_SSD_TTL_MODE`, to a pair rank's records, each Mac from its own setting. Forwarded by LaunchAgent. See [TTL](ssd-kv-cache.md#size-and-eviction-rules). |
| `DARKBLOOM_LOCAL_CACHE_POLICY` | `default`, `memory_only` | `default` | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/RequestCachePolicy.swift` (`localServing`) | `memory_only` serves every local API request with its prefix cache off, as a coordinator request whose sealed `cache_policy` is `memory_only`; nothing it sends reaches the SSD tier. Any value but `default` is `memory_only`. Coordinator requests never read it. Forwarded by LaunchAgent. See [local cache policy](../provider/direct-mode.md#cache-policy-of-local-requests). |
| `DARKBLOOM_LOCAL_CACHE_SCOPE` | `key`, `start` | `key` | `provider-swift/Sources/ProviderCore/Server/LocalCacheScope.swift` (`scope`) | `key`: the local API's prefix-cache scope is derived from this Mac's own local API key, so with the same key it reuses, after a restart, the prefixes it saved within their TTL; a new key starts cold. `start`, and any other value, is a random scope for each start, as in 0.11.0. `--no-auth`, a key that is not one this app made, and diffusion models always use a random scope. Network serving keeps its cache key in memory, so it reuses nothing after a restart either way. Forwarded by LaunchAgent. |
| `DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY` | GB/day (`0` unlimited) | `4000`; while new checkpoints can wait in memory, and with that switched on also on Macs under 96 GB, a quarter of the cache disk's capacity, at most `240` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` | Persistent rolling-day write budget; includes serialized cache-file framing. A saved `cache.daily_write_gb` takes precedence. Forwarded to newly installed launchd jobs. See [accounting and limits](ssd-kv-cache.md#size-and-eviction-rules). |
| `DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`sharedWriteBudget`), `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDWriteRootBudget.swift` (`SSDWriteSharedBudgetRegistry`) | Shares one root-wide in-process write-budget token bucket (and novel-write reserve, using the largest requested reserve fraction) across every SSD prefix-cache store writing to the same ledger root, up to three model slots per provider. Read only while `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW` is off: while new checkpoints can wait in memory all models always share one budget, and otherwise each store keeps its own bucket. Forwarded by LaunchAgent. |
| `DARKBLOOM_PREFIX_CACHE_SSD_WRITE_ORDER` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive); unset or any other value enables | on | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`writeOrder`) | Who may write when the daily budget is scarce, while new checkpoints can wait in memory. On: prefixes this Mac has seen before and conversations may spend all of it, prefixes other prompts share only while more than a third is left, unique ends only above two thirds; and at most a quarter of a day's budget (16 GB or more) can be spent at once. Off: everything new may spend 90%, and a whole day's budget at once. The daily limit holds either way. Forwarded to the launchd provider job. |
| `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDHeldFilesPolicy.swift` (`isEnabled`), `SSDHeldFiles.swift` | New complete checkpoints wait in memory as the encrypted bytes of their file and reach the disk only if they were read, or belong to a conversation, and memory runs short ([waiting checkpoints](ssd-kv-cache.md#checkpoints-that-wait-in-memory)). Applies only while serving the network: with Only me, whose caches outlive a restart, every admitted checkpoint is written at once. Off: the same everywhere, as in 0.11.2. The file format is the same either way. Forwarded to the launchd provider job. |
| `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_MAX_MB` | whole MiB > 0 | `24576`; `49152` on Macs with 256 GB of memory or more | same file (`budgetBytes`) | Replaces the cap on those checkpoints' memory. The budget is `min(cap, fleet KV headroom * 2 / 3)`. Unset, it is 0 below 16 GiB (10 with `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_SMALL`) and on Macs with less than 96 GB of memory; an own value works from 1 GiB on every Mac. With a budget of 0 every admitted checkpoint is written at once, from 96 GB on under the limits of 0.11.2. Forwarded to the launchd provider job. |
| `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_SMALL` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive) | off | same file (`budgetBytes`) | Checkpoints may also wait where the budget comes to only 10 to 16 GiB, as beside a third model on a 96 GB Mac; the lower daily write limit then applies there too. Does nothing without `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW`. Forwarded to the launchd provider job. |
| `DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive) | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`exactBudgetAdmission`), `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDHybridCheckpointStore+Write.swift` (`exactBudgetAdmission`) | Opt-in: complete-checkpoint advisory admission reserves the serialized on-disk bytes (`SSDBlockStore.serializedByteCount`, including header, framing and authentication tags) matching the authoritative charge, instead of the parent's smaller plaintext-payload estimate. Off (default) keeps parent plaintext-byte admission; rollback: unset or `0`. Forwarded at its exact value by the LaunchAgent. |
| `DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive; SDK parser) | off | linked mlx-swift-lm SDK (`BlockHasher.swift`, `DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS`), forwarded verbatim by the provider LaunchAgent | SDK-owned opt-in media-aware per-block key chain (`darkbloom-block-chain-v2-media`); not interoperable with the provider's `DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS` proposal. Rollback: unset or `0`. Forwarded at its exact value by LaunchAgent so foreground and installed service match. |
| `DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT` | affirmative; SDK parser | off | linked mlx-swift-lm SDK (`CBv2Contracts.swift` `requireTenantSaltEnabled`), forwarded verbatim by the provider LaunchAgent | SDK-owned: when on, nil or empty tenant `cacheSalt` disables shared prefix caching in the engine. Rollback: unset or `0`. Forwarded at its exact value by LaunchAgent. |
| `DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX` | affirmative; SDK parser | off | linked mlx-swift-lm SDK (`CBv2Contracts.swift`), forwarded verbatim by the provider LaunchAgent | SDK-owned opt-in shared pre-media hybrid RAM prefix across compatible media identities within one tenant. Rollback: unset or `0`. Forwarded at its exact value by LaunchAgent. |
| `DARKBLOOM_PREFIX_RECURRENT_PROMPT_END` | affirmative; SDK parser | off | linked mlx-swift-lm SDK (`HybridPrefixCache.swift`), forwarded verbatim by the provider LaunchAgent | SDK-owned opt-in prompt-end sub-block capture in the recurrent hybrid bank. The branch's pinned SDK `6792d23b` has the known prompt-end `chunkGrid` issue while on, so leave it off on this pin. The reviewed MLX head `cd4407e1` fixes prompt-end `chunkGrid` capture; integration bumping `libs/mlx-swift-lm` to that head or newer removes the caveat once verified. Rollback: unset or `0`. Forwarded at its exact value by LaunchAgent. |
| `DARKBLOOM_PREFIX_CACHE_SSD_MIN_EFFECTIVE_TOKENS` | tokens | `1024` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` | Smallest prefix worth persisting. |
| `DARKBLOOM_PREFIX_CACHE_SSD_WINDOW_SIDECAR` | affirmative | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` | Persists the sliding-window sidecar. |
| `DARKBLOOM_PREFIX_CACHE_SSD_ELEVATED_STAGE` | exactly `1` | off | `SSDPrefixCachePolicy.completeCheckpointMaxStageBytes` | Allow 16 GiB complete checkpoints on ≥128 GiB Macs pending 400K hardware qualification. Explicit MiB overrides win. Unset or `0` restores 7 GiB on these Macs. Forwarded to launchd. |
| `DARKBLOOM_PAIR_CACHE_ADVERTISEMENT` | exactly `1` | off | `ProviderLoop.refreshClusterPairCapacity` | Advertise pair-slot cache evidence only with coordinator pair inventory validation. Unset or `0` suppresses pair claims. Forwarded to launchd. |
| `DARKBLOOM_PREFIX_CACHE_SSD_MAX_STAGE_MB`, `DARKBLOOM_PREFIX_CACHE_SSD_MAX_STAGE_MS` | MiB, ms | `1024`, `1000`; complete checkpoints on Macs with ≥ 48 GiB: `7168`, `15000` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` | Attention staging byte/time caps. Complete checkpoints apply the byte value as a payload cap and the time value as an estimated-read cap when capturing and reading (both defaults raised on large-memory Macs, with an opt-in 16 GiB byte tier at 128 GiB and above; an explicit value overrides both families); native destination plus bounded scratch is separately reserved before allocation, with no permanent RAM carve. Not forwarded to LaunchAgents, so installed daemons use the defaults. |
| `DARKBLOOM_PREFIX_CACHE_SSD_STRICT_FSYNC` | affirmative | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` | `fsync` after every write. |
| `DARKBLOOM_PREFIX_CACHE_SSD_INCREMENTAL_CHECKPOINTS` | negative (`0`, `false`, `no`, `off`) disables | on | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`incrementalCheckpoints`) | Writes eligible native recurrent complete checkpoints as [deltas](ssd-kv-cache.md#delta-complete-checkpoints) of the restored file. Forwarded to the launchd provider job. |
| `DARKBLOOM_PREFIX_CACHE_SSD_DUPLICATE_IDENTITY_CACHE` | affirmative (`1`, `true`, `yes`, `on`, trimmed, case-insensitive); unset and other values disable | off | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`duplicateIdentityCache`) | Opt-in. A repeated un-staged duplicate donation of an unchanged durable complete checkpoint reuses the metadata-only identity proof recorded by a previous full duplicate validation instead of decrypting the file again; staging reads, fresh writes and failed validations never populate it, any file identity change or delta parent-chain expiry forces revalidation, a delta is cached only with its non-nil parent chain, and removal, retirement, scan and close clear it while an epoch mismatch rejects a cached proof. Off (the default) reauthenticates every duplicate as the parent behavior. Forwarded to the launchd provider job. See [duplicate identity cache](ssd-kv-cache.md#size-and-eviction-rules). |
| `DARKBLOOM_PREFIX_CACHE_SSD_PINNED_RECOVERY_SCAN` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`pinnedRecoveryScan`) | Default-on startup SSD recovery scan and orphan-temp sweep using pinned no-follow directory descriptors and `openat` header reads instead of re-walking the cache path for every entry. Rollback: `DARKBLOOM_PREFIX_CACHE_SSD_PINNED_RECOVERY_SCAN=0` restores the parent Foundation scan. Forwarded to the launchd provider job. |
| `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive) | on | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`terminalBeforePublication`) | Default on for donors on non-native-tracked engines, seeded ones included since 0.11.2: a donor's response ends [before its complete checkpoint is durable](ssd-kv-cache.md#size-and-eviction-rules), except on Nemotron Super and on a native-tracked engine (GLM-5.3-Flash, MiMo V2.6); rows, the KV reservation and the service allowance are still held until the write settles. A seeded request then has its own engine ID and names its [random stream](../architecture/inference.md#prompt-completion-measurements-and-qualified-profiles); its output is the same either way. Rollback: `0`, `false`, `no`, or `off`. Forwarded to the launchd provider job. A request that retires at least 1 ms after its answer is [marked](telemetry-schema.md#provider-early-terminal) in the provider log with that time. |
| `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive); unset or any other value enables | **on** (since 0.10.20) | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/FollowUpCheckpointAdmission.swift` (`expectsFollowUp`) | A remote request that declares tools, or whose messages hold an assistant or tool turn, writes its fleet-novel complete checkpoints instead of settling them `skipped_novel` ([demand gate](ssd-kv-cache.md#size-and-eviction-rules)), so the conversation's next turn can restore them. They spend the novel share of the daily write budget; every other admission rule applies. A first plain chat message stays gated. Forwarded to the launchd provider job. |
| `DARKBLOOM_PREFIX_CACHE_SSD_COVERED_WRITES` | `0`, `false`, `no`, `off` disable (trimmed, case-insensitive); unset or any other value enables | on for Gemma 4 26B (`gemma-4-26b-qat-4bit`, `gemma-4-26b-8bit`); other models are unaffected | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`coveredWritesOnly`) | A prefix that other prompts repeat admits the complete checkpoints inside it, not the deeper ones of the same prompt up to 4,096 tokens; past that they are written as when off ([demand gate](ssd-kv-cache.md#size-and-eviction-rules)). Off, one common beginning of 1,024 tokens admits every checkpoint of every prompt that has it, as in 0.11.0. Conversations (`DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES`), a prefix this Mac has seen before and requests without a coordinator hint write as before. Forwarded to the launchd provider job. |

### Resident recurrent prefix cache

These overrides are read at slot construction in foreground/local and test
processes; neither is on the LaunchAgent environment allow-list. Both apply
while resident L1 is enabled (`DARKBLOOM_PREFIX_CACHE_MEMORY=1`); that switch and the global cache switch
are forwarded to the LaunchAgent. Backend/model/assistant
eligibility, measured publication limits, and the conservative reservation after
a slot shrink are described in
[`../architecture/prefix-cache.md#resident-tiers`](../architecture/prefix-cache.md#resident-tiers).
Provider cache enablement does not enable coordinator preference. The pinned
[coordinator/registry/config.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/config.go)
snapshot (`ReadConfig`) records an independent `EIGENINFERENCE_CACHE_ROUTING_MODE`
default of `off`; consult the platform's latest default branch for current policy.

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_CBV2_HYBRID_PREFIX_CACHE` | exact `0` disables | unset (eligible only after memory opt-in) | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Hybrid.swift` (`hybridConfig`) | Disables recurrent checkpoint retention without changing paged/SSD policy or MTP mode. |
| `DARKBLOOM_CBV2_HYBRID_PREFIX_BYTES` | integer bytes | `min(1 << 30, max(0, kvBytesCapacity / 8))`; the pinned Nemotron Super checkpoint uses `NemotronSuperServingPolicy.defaultPrefixBankBytes` instead | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Hybrid.swift` (`hybridConfig`), `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperServingPolicy.swift` | Reservation inside the existing slot KV grant; parsed values outside `0 < bytes < kvBytesCapacity` disable the bank, malformed values use the default. The Super default is `min(16 GiB, grant / 4, serving / 2, load / 2)` rounded down to 256 MiB, where `serving` is the grant minus every request's fixed bytes plus 2 GiB, the prefill lane bound and one image's media charge, and `load` is the memory cap minus the activation reserve, the LOAD claim's installation and head bytes (counted once), the same fixed bytes and the lane bound; below 1 GiB there is no default bank. |

`CBv2HybridPrefixCacheConfig` defaults to `maximumEntries = 32` and
`maximumCheckpointsPerRequest = 2`; the Super owner raises the entry limit to
one per 256 MiB of bank. These have no CLI environment overrides
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/HybridPrefixCacheContract.swift`).

### RAM-only prefix tier for `memory_only` requests

Requests marked `cache_policy: memory_only` reuse complete checkpoints from
page-locked RAM only. The tier holds nothing until such a request donates, and
the coordinator's marking is off by default, so `auto` costs no memory
otherwise. Mechanism and limits:
[`../architecture/prefix-cache.md#ram-only-tier-for-memory_only-requests`](../architecture/prefix-cache.md#ram-only-tier-for-memory_only-requests).

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_ZDR_PREFIX_CACHE_RAM` | `auto`; any other nonempty value turns it off (trimmed, case-insensitive) | `auto` | `provider-swift/Sources/ProviderCore/KVCacheRAM/MemoryOnlyPrefixCachePolicy.swift` (`isEnabled`) | `auto` attaches the tier to each single-Mac complete-checkpoint slot that offers it (not GLM-5.3-Flash, DiffusionGemma, native MiMo, Nemotron Super, pairs, or slots with a resolved shared resident index or bank / `DARKBLOOM_PREFIX_CACHE_MEMORY=1`), and `memoryOnlyTierAvailable` also requires a single-Mac non-distributed EngineV2 text request; off makes `memory_only` requests prefill cold. A negative `DARKBLOOM_PREFIX_CACHE` also turns it off. Read at slot construction and at each load and unload. Forwarded by LaunchAgent. |
| `DARKBLOOM_ZDR_PREFIX_CACHE_RAM_MAX_MB` | whole MiB > 0 | `8192` | same file (`capBytes`, `budgetBytes`) | Replaces the cap. The budget is `min(cap, fleet KV headroom / 4)` and is 0 (off) below 1 GiB. Forwarded by LaunchAgent. |

A lookup pins its entry until the restore finishes; TTL, least-recently-used
and refused-charge eviction skip pinned entries, and an expired pinned entry
is removed only after the restore releases its pin. A pinned entry can hold
pool bytes above a reduced budget until the next eviction, sweep or release.

### Benchmark, harness and tests

Ordinary teacher-forced scoring is selected by CLI input, with no new environment
variable; its required input and backend are documented in the
[CLI reference](../provider/cli-reference.md#teacher-forced-scores)
(`provider-swift/Sources/darkbloom/BenchmarkCommand.swift`, `teacherForcedOptionError`).

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `DARKBLOOM_ARRIVAL_TOLERANCE_MS` | ms | harness default | `provider-swift/Sources/ProviderBenchmark/ArrivalInvarianceBenchmark.swift` | Arrival-invariance tolerance. |
| `DARKBLOOM_QWEN_FCFS_LIVE` | `1` | unset | `provider-swift/Sources/ProviderBenchmark/SchedulerPrefillDecisionCLI.swift` | Enables the live Qwen FCFS harness. |
| `DARKBLOOM_QWEN_FCFS_MODEL_PATH`, `DARKBLOOM_QWEN_FCFS_MODEL_ID`, `DARKBLOOM_QWEN_FCFS_EXPECTED_MODEL_HASH`, `DARKBLOOM_QWEN_FCFS_SOURCE_SHA`, `DARKBLOOM_QWEN_FCFS_ITERATIONS`, `DARKBLOOM_QWEN_FCFS_KV_BACKEND`, `DARKBLOOM_QWEN_FCFS_OUTPUT` | strings | unset | `provider-swift/Sources/ProviderBenchmark/SchedulerPrefillDecisionCLI.swift` | Harness inputs. |
| `DARKBLOOM_QWEN_MTP_SERIAL` | affirmative | off | `provider-swift/Tests/ProviderCoreTests/Inference/Live/Fixtures/Qwen38ProductionCanarySupport.swift` (tests only) | Forces serial MTP verification in the Qwen canary. |
| `DARKBLOOM_OPENCODE_SMOKE_HOME` | temp directory | unset | `provider-swift/Tests/DarkbloomCLITests/ToolIntegration/OpenCodeSmokeSetup.swift` (tests only) | Runs the writer step of `scripts/integrations/opencode-smoke.sh`, which writes OpenCode's config into that throwaway home; the test refuses a path outside the temp folder. |

### Retired (parsed only to warn)

`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Config.swift` recognises these and logs a warning; they have no effect: `DARKBLOOM_ENGINE_V2`, `DARKBLOOM_ENGINE_V2_MODELS`, `DARKBLOOM_COMPILED_DECODE`, `DARKBLOOM_GEMMA_B1_FAST_PATH`, `DARKBLOOM_B1_GREEDY_FAST_PATH`, `DARKBLOOM_KV_GPTOSS_KERNEL`, `DARKBLOOM_ADAPTIVE_PREFILL_ALLOW_8192`, `DARKBLOOM_KV_CAPTURE_MAX_INFLIGHT`, `DARKBLOOM_PREFIX_CACHE_MIN_PERSIST_TOKENS`. Six more names appear only in comments because `mlx-swift-lm` reads them, not the provider (`DARKBLOOM_CBV2_ATTN_QUERY_BLOCK`, `DARKBLOOM_CBV2_PAGED_PTOK_TARGET`, `DARKBLOOM_CBV2_COMPILED`, `DARKBLOOM_GEMMA4_PREFILL_TAIL_ROWS`, `DARKBLOOM_GEMMA4_PREFILL_LAST_QUERY`, `DARKBLOOM_CBV2_MIXED_PREFILL_CAP`); none is on the LaunchAgent allow-list, so they only apply under `start --local --here` or a debug build's `start --foreground`.

### Non-`DARKBLOOM_` variables the provider honours

| Variable | Values / type | Default | Read in | Effect |
|---|---|---|---|---|
| `MLX_GEMMA4_FUSED_WEIGHTED_UNSORT` | flag | set by the provider | `provider-swift/Sources/ProviderCore/Config/GemmaOptimizationEnvironment.swift`; `provider-swift/Sources/darkbloom/ServeRuntimePreparer.swift` | Provider-set MLX fused-unsort switch for Gemma 4. |
| `MLX_GATHER_QMM_EXPERT_SLICES` | `1` (drain) or config-backed `0`/`trust` | `trust` | `provider-swift/Sources/ProviderCore/Config/GemmaOptimizationEnvironment.swift`; `provider-swift/Sources/ProviderCore/Inference/Engine/PackagedRuntimeSmoke.swift` | Expert-slice route mode; only an exact `1` is persisted into the LaunchAgent plist. |
| `SUDO_UID` | uid | set by `sudo` | `provider-swift/Sources/darkbloom/Fan/FanServiceManager.swift` | Resolves the invoking user when `darkbloom fan` runs under `sudo`. |
| `SUDO_USER` | user name | set by `sudo` | `provider-swift/Sources/darkbloom/Diagnostics/ReportAppAttestEvidence.swift` | Under `sudo darkbloom report`, selects the invoking user's state, config and read-only canonical token lookup instead of root's; explicit config/token overrides retain precedence. |
| `GITHUB_SHA` | commit | unset | `provider-swift/Sources/ProviderBenchmark/SchedulerPrefillDecisionCLI.swift` | Fallback source SHA in benchmark reports. |
| `XDG_CONFIG_HOME` | directory | `~/.config` | `provider-swift/Sources/darkbloom/ToolIntegration/OpenCodeConfigPlan.swift` (`configFile`) | Where the OpenCode config writer finds OpenCode's global config: `<dir>/opencode/opencode.jsonc`, else an existing `opencode.json`, as OpenCode itself does ([config writers](../architecture/tool-integrations.md)). |
| `HERMES_HOME` | directory | `~/.hermes` | `provider-swift/Sources/darkbloom/ToolIntegration/HermesConfigPlan.swift` (`configFile`) | Where the Hermes config writer finds `config.yaml`, as Hermes itself does. |
| Loader and debug variables, including `DYLD_*`, `Malloc*` and `LD_PRELOAD` | — | — | `provider-swift/Sources/ProviderCore/Security/EnvironmentScrubber.swift` | The serving process applies `scrubDangerousEnvironment` during hardening. The loader has already run by this point. |
| `CI_PRINT_TREE`, `IIO_SAVEINPUTDATA`, `CI_NO_RENDER` and the other names in `CoreImageDiagnostics.pinnedKeys` | `0` | set by the provider | `libs/darkbloom-process-hardening/Sources/DarkbloomProcessHardening/CoreImageDiagnostics.swift` | Core Image's and ImageIO's settings that write, print, capture or change what is decoded or rendered, held at `0` by `darkbloom` and the cluster worker from launch; takes precedence over a stored preference. A start where they do not read back runs only diagnostics. |
| Every other `CI_*` and `IIO_*` variable | — | — | `libs/darkbloom-process-hardening/Sources/DarkbloomProcessHardening/CoreImageDiagnostics.swift` | Removed at launch by `darkbloom` and the cluster worker. Those that cannot be held at `0` (`CI_LOG_FILE`, `CI_FILTERS_DIR`, `CI_SAVE_IMAGES` and the rest of `unpinnedKeys`) must not be stored in the `com.apple.coreimage` or `com.apple.ImageIO` preferences either: while one is, neither serves, and each request image is refused. |
| Every other variable | — | — | `provider-swift/Sources/ProviderCore/Security/ServingProcessEnvironment.swift` | After that scrub, a serving start (`darkbloom start`, the native serving qualification) keeps only the launchd and session variables, `DARKBLOOM_*` settings (a key the LaunchAgent forwards only at a value it forwards), the `MLX_*` settings listed on this page and the values it set itself; it removes the rest (loader, allocator, Objective-C, Core Image, ImageIO, Metal and other MLX variables) as it starts, before the SDK or MLX reads one, and checks again when it collects its posture. A release build also removes the settings that write request content: `DARKBLOOM_QWEN4_DUMP_DIR`, `DARKBLOOM_QWEN4_DUMP_STAGES`, `DARKBLOOM_QWEN4_MTP_ROUND_LOG`, `DARKBLOOM_DEBUG_LOCAL_ERRORS`, `DARKBLOOM_CLUSTER_BATCH_LOGIT_DIRECTORY` and `DARKBLOOM_CLUSTER_MIMO_STEP_EVIDENCE` (`requestDataKeys`); a debug build keeps them for diagnosis. `env_scrubbed` is true only when that launch scrub ran, nothing else and none of those remains, and the Core Image and ImageIO settings held. |

`scripts/install.sh` additionally reads `COORD_URL` (substituted by the coordinator when it serves `/install.sh`; required when the script is run from source), `HOME` (install root `$HOME/.darkbloom`), `TMPDIR` (enrollment-profile temp dir only) and the two code-signing requirement constants `DARKBLOOM_DESIGNATED_REQUIREMENT` and `DARKBLOOM_FAN_HELPER_REQUIREMENT`. See [`../provider/installation.md`](../provider/installation.md).

## GPT-OSS performance controls

These library controls apply to foreground processes and benchmark runs; they are not added to the provider LaunchAgent environment allow-list. Prefix reuse is independent of these changes.

| Variable | Values | Default | Reader and effect |
|---|---|---|---|
| `DARKBLOOM_GPTOSS_PREFILL_OUTPUT` | `full`, `intermediate`, `last`, `last-layer` | `last` | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/GPTOSS+PrefillOutput.swift` (`GPTOSSPrefillOutputPolicy`): skip unused intermediate vocabulary projections and project only the final hidden position. `full` restores full projections; `intermediate` preserves the final full-shape head; `last-layer` additionally narrows the last full-attention layer when its cache supports it. |
| `DARKBLOOM_GPTOSS_FUSED_GATE_UP` | `0` disables; otherwise enabled | enabled for hidden/intermediate width 2880 and 32 experts | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/GPTOSS.swift` (`useFusedGateUp`): concatenate compatible gate/up checkpoint rows. Conflicting quantization policies remain split; incremental materialization bounds the added load transient. |
| `MLX_QUANTIZED_CONSTANT_CACHE` | `0`, `false`, `no`, `off` disable | enabled | `libs/mlx-swift/Source/MLX/ConstantArrayCastCache.swift` (`ConstantArrayCastCache`): bounded reuse of unchanged BF16-to-FP32 constants; updates invalidate and transforms bypass reuse. A bf16 GPT-OSS checkpoint keeps bf16 activations, so its constants need no widening and this cache does not apply to it. |
| `MLX_GPTOSS_MXFP4_DECODE_FAST_TAIL` | `1` enables, other explicit values disable | enabled only on physical `applegpu_g16s` | `libs/mlx-swift/Source/Cmlx/mlx/mlx/backend/metal/quantized.cpp` (`gather_qmv`): width-2880 MXFP4 gathered matrix-vector path with a masked 320-element tail. Exact shape/dtype gates retain the general fallback. |
| `MLX_GPTOSS_MXFP4_PREFILL_TILE` | `m32n32k32`; other values use legacy | legacy | `libs/mlx-swift/Source/Cmlx/mlx/mlx/backend/metal/gptoss_mxfp4_policy.h` (`gptoss_mxfp4_prefill_tile`): optional 32-row tile for matching sorted expert prefill shapes. Small workstation gains do not establish a universal default. |
| `DARKBLOOM_GPTOSS_COMPILED_EXPERTS` | `1` enables | disabled | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/GPTOSS+CompiledExperts.swift` (`GPTOSSCompiledExpertsPolicy`): compile single-token B=1/2/4 expert graphs for exact 20B shapes. The global `MLX_COMPILED_DECODE=0` rollback still disables this path. Batch-dependent timing is mixed; weights remain live through weak updatable state. |

## Experimental cluster configuration (staging)

`provider-swift/Sources/ProviderCore/Config/ClusterConfiguration{,Files,Paths}.swift`
holds the staged cluster configuration value types: one canonical device
namespace per user and install (`~/.config/darkbloom/clusters`,
`~/.darkbloom/cluster-device`; DevNet's under `~/.config/darkbloom-dev` and
`~/.darkbloom-dev`, `ClusterUserPaths`), strict path/symlink rules, and closed
configuration validation. They carry saved expectations only — never a
grant, runtime approval or serving capacity. `darkbloom cluster configure`
(`provider-swift/Sources/darkbloom/ClusterCommand.swift`, `Cluster.Configure`)
validates and saves one without enabling or starting it. `darkbloom cluster`
saves this setup when you pick a model. The other Mac applies it, and the
service starts the processes. `cluster configure` and `start --cluster-member`
are developer tools. The processes that use the saved setup are
`darkbloom start --local --distributed` and `darkbloom start --cluster-member`
(`provider-swift/Sources/darkbloom/Start/StartCommand.swift`, `distributed`
and `clusterMember`); both are control-only and refuse solo serving options
when parsed. No environment variable selects one, so ordinary
solo serving is unchanged and the whole surface stays default-off.

### Persisted native batch width

| Field | Meaning and bounds | Source |
|---|---|---|
| `batchLanes` | Optional integer 2, 4 or 8, or 6 for a tensor-parallel width (a Qwen TP row, Gemma 4 or GLM in `tensor_parallel_v1`); omitted in existing setups. Registered text batch adapters in plain pipeline, and those tensor-parallel rows, accept it with serial prefill only. It is a requested width, never a capacity grant. The guided setup writes it into both Macs' setups for a Qwen TP, Gemma 4 or GLM tensor-parallel placement ([lane widths](../architecture/inference.md#tensor-parallel-lane-widths)), and a setup saved for coordinator pairing keeps it beside its approval. | `provider-swift/Sources/ProviderCore/Config/ClusterConfiguration.swift` (`validate`), `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementTensorWidth.swift` (`plan`) |
| `DARKBLOOM_CLUSTER_BATCH_LANES` | An explicit diagnostic setting retains precedence; absent settings use the persisted width, then the existing family default. Malformed explicit values fail closed to one lane. | `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledPlan.swift` (`batchLanes`) |

The normal cluster API can persist a wider setup after queued demand, conservative
memory planning and full release. No environment setting is needed for that
path. See [automatic local cluster batching](../architecture/inference.md#automatic-local-cluster-batching)
for exclusions and rollback, and [the saved width](../architecture/inference.md#qwen-tensor-parallel-saved-width)
for a Qwen TP placement's width at initial setup.

### Installed tensor-parallel synchronization

| Variable | Installed behavior | Source |
|---|---|---|
| `MLX_METAL_FAST_SYNCH` | Exact local `0` or `1`, forwarded as a typed boolean through the fixed owner child and native launch in TP mode only. Absent or malformed values use the worker default: fast synchronization for every TP model and every lane count. | `DistributedInstalledPlan.fastSynchronization`, `ClusterLocalOwnerConfiguration.launch`, and `WorkerCollectiveSynchronization.apply` |
| `MLX_EAGER_FENCE_COMMIT` | Exact local `0` or `1`, forwarded as a typed boolean through the fixed owner child and native launch in TP mode only. Absent or malformed values are not forwarded; MLX keeps its existing off default. Explicit values are reported before MLX initializes. | `DistributedInstalledPlan.eagerFenceCommit`, `ClusterLocalOwnerConfiguration.launch`, and `WorkerEagerFenceCommit.report` |

These settings are read from each Mac's own cluster service process; they are not taken
from its peer or an API request. A terminal export does not update an installed
service job. Restart jobs with the intended environment, confirm fresh native
`fast_synch=0 source=launcher` or `fast_synch=1 source=launcher` markers on both
Macs, and restore/restart the original jobs after the comparison. This does not
add general environment inheritance or change automatic placement. Native
progress, width and retirement remain independent validation requirements.

### Cluster stage KV precision

A cluster pair's stage KV is paged only, on the provider's own segmented pool
(`PagedKVBackend.segmented`), and stored at the single-Mac live precision.
Each Mac's owner resolves `DARKBLOOM_CBV2_KV_QUANTIZATION`, then
`[backend] engine_v2_kv_quantization_by_model` for the pair's public model ID,
then `engine_v2_kv_quantization` (default `native`), exactly as the single-Mac
engine does, and starts its rank with the resolved name; native passes nothing.

| Setting | Installed behavior | Source |
|---|---|---|
| `[backend] engine_v2_kv_quantization`, `engine_v2_kv_quantization_by_model` | Read once by `cluster worker-owner` from the saved provider configuration on each Mac. Both ranks bind the precision into their load agreement, so Macs that resolved different precisions refuse to load before either stage is read (the load agreement differs); there is no leader sync. A per-model `native` keeps a packed global setting off the pair. | `DistributedInstalledKVQuantization` (`installProduct`, `environment`) in `provider-swift/Sources/ProviderCore/Inference/Distributed/` |
| `DARKBLOOM_CBV2_KV_QUANTIZATION` | The provider forwards its own switch to the owner it starts (`ClusterLocalOwnerConfiguration`), where it takes precedence as on one Mac: empty selects native, a malformed value reaches the rank as `invalid`, which the rank refuses by name. | `DistributedInstalledPlan.localOwnerConfiguration` |
| `DARKBLOOM_CLUSTER_KV_BACKEND` | Removed. `paged` is still accepted; `contiguous` or any other value stops the load by name. | `ClusterStageKVBackendKind.fromEnvironment` |

A packed precision serves the Qwen 3.5 family (Bonsai included), Gemma 4 and
Nemotron 3.5 stages and every Qwen tensor-parallel row's request-owned lanes, after the
same in-process kernel preflight (`PagedKernelSmokePlan`). Those hosts then keep
no prompt prefixes (memory or SSD), as the single-Mac engine keeps no snapshot
prefixes for packed rows. A phase-split hand-off and a family without a stage KV
host (GPT-OSS, GLM) refuse a packed precision; MiMo stays native as on one Mac. The separate checkpoint
precision sets the pair's SSD prefix records (below). See
[inference](../architecture/inference.md#cluster-stage-kv-precision).

### Cluster SSD prefix record precision

The pair's encrypted SSD prompt-prefix records store attention rows at the
single-Mac checkpoint precision for the pair's public model: each Mac's owner
resolves `DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION`, then
`[backend] engine_v2_kv_checkpoint_quantization_by_model`, then
`engine_v2_kv_checkpoint_quantization` (default `balanced`), and starts its
rank with the resolved name while the prefix cache is on. Older rows of a
`balanced`, `k8v4` or `k8v8` record restore approximate; `native` restores them
byte-exact.

No setting selects the records' key: `cluster worker-owner` seals them under a
random key held only in its own memory for one pair session, never the
persistent Secure Enclave-rooted key, so the pair's records start cold after
each pair start
([SSD reference](ssd-kv-cache.md#cluster-prompt-prefix-records)).

| Setting | Installed behavior | Source |
|---|---|---|
| `[backend] engine_v2_kv_checkpoint_quantization`, `engine_v2_kv_checkpoint_quantization_by_model` | Read once by `cluster worker-owner` from the saved provider configuration on each Mac; the same values select the single-Mac checkpoint encoding. Both ranks bind the resolved precision into their load agreement, so Macs that resolved different precisions refuse to load; there is no leader sync | `DistributedInstalledKVQuantization` (`installProduct`, `recordsEnvironment`) in `provider-swift/Sources/ProviderCore/Inference/Distributed/` |
| `DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION` | The provider forwards its own switch to the owner it starts (`ClusterLocalOwnerConfiguration`), where it takes precedence as on one Mac: empty selects `balanced`, a malformed value reaches the rank as `invalid` | `DistributedInstalledPlan.localOwnerConfiguration` |
| `DARKBLOOM_CLUSTER_PREFIX_SSD_QUANTIZATION` | The rank's switch: `balanced`, `k8v4`, `k8v8`, `native` or main's aliases; absent or empty is `balanced`; any other value refuses the load by name. In an owner's own environment it is a diagnosis override of the resolved name | `QwenStagePrefixDiskEncoding.fromEnvironment` in `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Prefix/QwenStagePrefixDiskEncoding.swift` |
| `darkbloom-cluster-pair-check --prefix-ssd-quantization` | Qualification runs: gives both workers the same value | `PairConfiguration.prefixSSDQuantization` in `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterQualification/PairConfiguration.swift` |

Only families whose records are qualified encoded use the precision (Qwen
full-attention keys and values, GLM-5.3-Flash DSA latents); MiMo, Gemma 4 and
Nemotron records stay native. See
[cluster record encoding](../architecture/inference.md#cluster-ssd-prefix-record-encoding).

### Private batch qualification diagnostics

`DARKBLOOM_CLUSTER_BATCH_TRACE=1` and
`DARKBLOOM_CLUSTER_BATCH_LOGIT_DIRECTORY=<absolute-path>` are disabled unless
explicitly supplied. The runtime and worker refuse either without
`--qualification-switches yes`. The pair-check helper supplies that permission
only when its explicit diagnostic options are selected; the installed owner
does not forward them, and a release serving start removes the logit directory
from its own environment (`ServingProcessEnvironment.requestDataKeys`, with
`DARKBLOOM_CLUSTER_MIMO_STEP_EVIDENCE`, which logs each step's top token IDs
and logits). The private MiMo image candidate's worker is started with
`--qualification-switches yes`, which is its opt-in, and still refuses to
load while either the logit directory or the step evidence is set
(`MiMoResidentAdmission.refuseRequestContentSwitches`). Trace contains
aggregate scheduling counts only. The
logit directory is rank 1's private qualification output, never normal telemetry:
mode 0700, owned by the current user, exclusively locked, with newly created
0600 files and a cap of 256 native rows of at most 1 MiB each. Existing raw rows
count toward the cap across batches. Bad permissions, collisions, concurrent
writers or exhausted capacity fail the diagnostic run. See
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Batch/QwenBatchDiagnostics.swift`
(`QwenBatchRowCapture`) and the [pair helper options](../provider/cli-reference.md#native-pair-batch-diagnostics).

### Experimental cluster pairs

The coordinator side of two-Mac cluster pairs, including the settings that
turn it on (`EIGENINFERENCE_CLUSTER_PAIR_CATALOG` and
`EIGENINFERENCE_CLUSTER_PAIR_TRUSTED_TLS_PROXIES`), is implemented and
documented in `Layr-Labs/darkbloom-platform`. With the catalog unset
there, no pair is ever formed and a member registration is only acknowledged.
What this repository shares with it is the approval entry below: a provider's
saved cluster setup carries the same entry, field for field (see
[coordinator-paired member](#coordinator-paired-member)).

The approval file has schema `darkbloom_cluster_pair_catalog_v1` and an
`approvals` list of at most 64 entries. Every field is required; unknown
fields, trailing data and out-of-bounds values are errors.

| Field | Type | Rule |
|---|---|---|
| `id` | string | 1–128 bytes, unique in the file |
| `model` | string | the exact catalog model ID the pair serves |
| `generation` | integer | positive policy generation |
| `plan_sha256`, `artifact_sha256`, `native_runtime_sha256`, `metallib_sha256`, `resource_library_sha256`, `capability_sha256`, `resource_policy_sha256`, `profile_sha256` | string | 64 lowercase hex, nonzero |
| `schedule` | integer | `1` or `2` |
| `maximum_plaintext`, `maximum_transport_frame` | integer | plaintext 1 to 16 MiB; frame at least plaintext + 40 |
| `maximum_records`, `maximum_cumulative_plaintext` | integer | 1 to 1,048,576 records; 1 byte to 4 GiB |
| `allowed_chips` | list of strings | 1–16 chip names, sorted by byte, unique. Each is compared byte for byte with a member's registered `hardware.chip_name` (for example `Apple M4 Max`), so it must be that exact string; only printable ASCII is accepted |
| `not_after` | RFC 3339 instant | approval expiry; a pair is formed only while a full session fits before it. The only accepted form is `YYYY-MM-DDTHH:MM:SS`, an optional fraction of one to nine digits, then `Z` or `±HH:MM`, naming an instant after 1970 that fits in 64-bit nanoseconds |

The file is read as strictly as the provider reads the same entry in its own
setup, so an entry one side accepts is never refused, or read differently, by
the other: field names must be spelled exactly and appear once (Go's usual
case-insensitive matching is not applied), and the `not_after` and
`allowed_chips` rules above are the provider's
(`ParseNativeRuntimeCatalog` in the coordinator;
`provider-swift/Sources/ProviderCore/Config/ClusterPairApproval.swift` here).
Three entries with fixed digests are pinned in both test suites
(the coordinator's catalog golden test and the provider's
`ClusterPairApprovalTests`), so neither encoder can change alone.

Each entry's canonical bytes are what a member compares with its installed
policy, and their SHA-256 is the `policy_sha256` it registers
(`NativeRuntimeCatalog.PolicySHA256`). Changing any field therefore produces a
different policy: members that installed the old one are no longer offered a
pair.

### Cluster runtime facts

The cluster runtime facts are the digests of one app's cluster helpers and, for
each model, of the capability its own worker describes, with each model's
pair-serving grant and the parity qualifications of the models that build
declares public. A signed release registers them as `cluster_runtime` in its
`POST /v1/releases` payload when its environment's variable is on
([release lane](../operations/provider-release.md#cluster-runtime-facts)), and a
coordinator that accepts the block derives that build's cluster approvals, their
pair-serving grants and their parity qualifications from it. An operator may
still copy the digests into a cluster approval in the operator approval file.
After the Test stage, the guided setup reads the approvals the coordinator
serves (`GET /v1/cluster/approvals`) and takes the one whose digests equal this
Mac's facts ([coordinator-paired member](#coordinator-paired-member)), and each
member checks it against its own installed files with the same computation. One
type computes every value:
`provider-swift/Sources/ProviderCore/Config/ClusterRuntimeApprovalFacts.swift`
(`ClusterRuntimeApprovalFacts`). The hidden command
`darkbloom cluster runtime-facts --app <app> --model <id>=<folder>` prints them
in their canonical form; run the app's own CLI, so the declaration and the
records are that build's. With `--release-candidates <folder>` (the release
lane) it describes every model the build lists from its environment's catalog
metadata (`ClusterRuntimeApprovalFacts.release`). One artifact can be two
registered models that only the manifest tells apart (production lists
`gemma-4-26b` and `gemma-4-26b-8bit` for one artifact): a catalog model ID
whose candidates the worker describes only as another registered model is that
model's, so it is left out and named on standard error. No value is typed by
hand. Only a build-pinned entry needs these facts. A model approval names no
runtime digest, and the provider computes no facts for it
([model approvals](#model-approvals)).

| Field | Value |
|---|---|
| `schema` | `darkbloom_cluster_runtime_v2` |
| `native_runtime_sha256` | SHA-256 of the signed `Contents/Helpers/darkbloom-cluster-worker` |
| `metallib_sha256` | SHA-256 of `Contents/Helpers/mlx.metallib` |
| `resource_library_sha256` | SHA-256 of `Contents/Helpers/pagedattention.metal`, the shipped copy of the paged-attention source built into the worker; the worker refuses to start when its built-in source has another digest |
| `placement_policy_sha256` | SHA-256 of the signed `Contents/Helpers/darkbloom-cluster-plan` |
| `models` | 1 to 64 entries, sorted by `model` in byte order, unique |
| `models[].model` | the catalog model ID the manifest names (`model_id`); 1 to 128 printable ASCII bytes |
| `models[].artifact_sha256` | the capability's `artifactSHA256`, the catalog aggregate |
| `models[].capability_sha256` | SHA-256 of the exact output of `darkbloom-cluster-worker --describe-runtime` |
| `models[].profile_sha256` | the capability's `profileFingerprint` |
| `models[].resource_policy_sha256` | `DistributedInstalledNativeStart.resourcePolicySHA256` of the capability, the value a native start carries: SHA-256 of `darkbloom/installed-resource-policy/v1`, the arithmetic policy ID and digest, the state semantics and the scheduling policy joined by U+001F; when the build declares a resident assistant public for the model's runtime model and artifact (`ClusterPublicModels.tensorAssistant`), followed by `qwen27_tensor_assistant_v1`, `depth=<n>`, `--tp-mtp-inventory-sha256=<hex>`, `verification=<value>` and `evidence=<report SHA-256>` (`ClusterPublicTensorAssistant.resourcePolicyFields`). This build declares Qwen3.8-27B's (depth 3, `admitted_target_cohort_v1`) |
| `models[].pair_serving_grant` | `null`, or exactly `evidence_sha256` and `mode_families` (1 to 4 of `hand_off`, `pipeline`, `pipeline_speculative`, `tensor_parallel`, in byte order). A model the build's public declaration (`ClusterPublicModels`) names by runtime model, catalog ID and artifact: its declared families, with the evidence document's SHA-256 (the model's own document where the declaration gives one, `ClusterPublicModel.evidence`: Gemma 4 26B QAT's QAT lattice revision, [`docs/reports/2026-11-15-gemma-c-public-pair.md`](../reports/2026-11-15-gemma-c-public-pair.md)). Any other model: the families the build's bundled records grant its artifact (`ClusterPairServingGrants.grant`), with the SHA-256 of the records that grant is computed from (the artifact's passing records, without a pass that a divergence of the same shape contradicts) as canonical JSON Lines (`ClusterPairServingGrant.evidenceSHA256`: each record's `encodedLine` in bundle order, joined by `\n`, no trailing newline); `null` when they grant none |
| `models[].parity_qualifications` | `[]` unless the model is declared; then one object per declared mode family (in byte order: `pipeline`, `pipeline_speculative`, then `tensor_parallel`) and schedule (ascending), with the fields below. At most 8 |
| `…schedule` | `1` or `2`: the derived approval it qualifies |
| `…numerics_classes` | each rank's `ClusterMemberDeviceProfile.numericsClass` of the evidence placement with this block's `metallib_sha256`, for example `g17d-nax1-mlx-98bab9d7-macos27.0` (Apple M5 Ultra, NAX on, macOS 27.0); two, the members of a derived approval |
| `…mode`, `…cuts` | `pipeline`: `pipeline_v1` cut at `[num_hidden_layers / 2]` (integer division) of the model's `config.json`, read at the top level or else in `text_config` (`[22]` for GLM-5.3-Flash, `[32]` for Qwen3.8-27B, `[24]` for MiMo-V2.6-Flash, `[15]` for Gemma 4 26B QAT); without a layer count the pipeline's qualifications are left out and the command names the family on standard error. `pipeline_speculative` (MiMo-V2.6-Flash): `pipeline_mtp_v1`, cut as the pipeline is. `tensor_parallel`: `tensor_parallel_v1`, `[]` (`ClusterPublicModels.placement`) |
| `…tensor_parallel_shares` | `null`: equal shares |
| `…promotable`, `…diverged` | `true`, `false` |
| `…evidence_sha256` | SHA-256 of the evidence document, [`docs/reports/2026-10-31-public-cluster-models.md`](../reports/2026-10-31-public-cluster-models.md), or the model's own (`ClusterPublicModel.evidence`; Gemma 4 26B QAT: [`docs/reports/2026-11-15-gemma-c-public-pair.md`](../reports/2026-11-15-gemma-c-public-pair.md)); for the serial-schedule (`1`) `tensor_parallel` qualification of a model declared with a resident assistant, its report's (schedule `2` pairs decode plain: the assistant needs serial prefill) (Qwen3.8-27B: [`docs/reports/2026-11-05-qwen27-public-assistant.md`](../reports/2026-11-05-qwen27-public-assistant.md); `ClusterRuntimeApprovalFacts.parityQualifications`) |
| `…qualified_at` | `2026-11-03T00:00:00Z`, the date of the latest declaration; for that assistant qualification, the assistant's `qualifiedAt`; for a model with its own evidence document, that document's (`ClusterPublicEvidence.qualifiedAt`: `2026-11-15T20:53:00Z` for Gemma 4 26B QAT, its tensor parallel's product check) |
| `…request_envelope` | `sampling` and `tools` `true`; `max_prompt_tokens` and `max_output_tokens` are what a cluster serves in the qualification's mode (`ClusterModelFeaturePolicy.servedProfile`), at most 1,048,576. In tensor parallel, that is the worker profile's limits: 262,143 and 65,536 for Qwen3.8-27B, 262,143 and 32,768 for Gemma 4 26B, 1,048,575 and 65,536 for GLM-5.3-Flash. In a pipeline, it is the memory plan's request, 32,768 and 32,768, except Gemma 4 26B's, which serves its whole profile (262,143 and 32,768); the memory plan's request is also what every other declared model serves in every mode. The coordinator sends a public request outside the envelope to a single Mac instead of to the cluster's refusal (builds before 0.10.10 wrote 1,048,576 for both). Where the placement serves media (`ClusterModelFeaturePolicy.mediaContract`: GLM-5.3-Flash and Qwen3.8-27B in tensor parallel; a pipeline is text only), `vision` when the model's catalog entry in the release's environment lists `image` in `input_modalities`, `video` when it also lists `video` (`ClusterPublicModels.requestEnvelope`). A model given by hand has no catalog entry, so its envelope admits text only |

The public declaration names GLM-5.3-Flash (`registered_glm53_flash`,
`glm-5.3-flash`) and Qwen3.8-27B (`registered_qwen38_27b`,
`EigenLabs/Qwen3.8-27B-4bit-mtp`) on the owner's decisions of 2026-10-31, and
MiMo-V2.6-Flash (`registered_mimo_v26_flash_mopd`, `mimo-v2.6-flash-mopd`) and
Gemma 4 26B QAT (`registered_gemma4_26b_qat_4bit`, `gemma-4-26b-qat-4bit`) on
those of 2026-11-03, each in `pipeline` and `tensor_parallel` on schedules 1
and 2, and MiMo-V2.6-Flash also in `pipeline_speculative`, its default split
([evidence](../reports/2026-10-31-public-cluster-models.md)). Gemma 4 26B QAT
is declared at the catalog's build since 2026-11-14, its QAT lattice revision,
in the same two families, with its own evidence
([report](../reports/2026-11-15-gemma-c-public-pair.md)). Every other
model's clusters serve their owner only.

The declared placement names the evidence; it does not limit public traffic. A
coordinator applies a promotable parity qualification to its approval's whole
mode family: a session whose placement no record matches exactly takes the
family's promotable records, merged under the request envelope they all allow,
on any numerics classes, cuts and shares, unless a diverged record of the same
numerics-class combination withholds it
([`parityQualification`](https://github.com/Layr-Labs/darkbloom-platform/blob/df61dd6f93714b4458d0eef3125c377087c08b52/coordinator/registry/cluster_parity_qualification.go)).
Under a derived approval, public traffic for every declared model is
therefore admitted in its declared families on any Apple silicon pair,
within the envelope. No pipeline of GLM-5.3-Flash or Qwen3.8-27B ran on two
Apple M5 Ultras, and GLM-5.3-Flash has no tensor-parallel cross-cable record:
both rest on the owner's decision of 2026-10-31 and the DevNet serving results.
MiMo-V2.6-Flash's pipeline rests on its bundled records and the owner's
decision of 2026-11-03; its tensor parallel rests on that decision alone, and
serves once its code (#1706, #1707) is in the build. Gemma 4 26B QAT's pipeline
rests on that decision and its lattice revision's own pair qualification, whose
records withhold it (its one pass is contradicted at the same shape); its
tensor parallel on the owner's decision of 2026-11-15 and that revision's
tensor-parallel runs on the same pair and on a DevNet build. GLM-5.3-Flash's
runtime serves only the serial prefill schedule (`supportedPrefillSchedules`
of its registered specification), so its schedule 2 approval, grant and
qualifications are inert. The setup's public-traffic line says a
declared model is qualified for public traffic in its declared families, with
or without a bundled record of them (`ClusterPairServingGrants.publicTrafficLine`).
Every model the records or the declaration qualify needs its grant: without one
a coordinator holds each member of a pair to the model's single-Mac
requirements ([why](../architecture/inference.md#cluster-runtime-facts-of-an-installed-app)).

Every digest is 64 lowercase hex and nonzero. The canonical form is JSON with
keys sorted by byte, no whitespace and no trailing newline; `null` is written,
never omitted. The strict decoder (`init(canonical:releaseVersion:)`) refuses an
unknown, missing or repeated field, another schema (v1 included) and a model whose
derived IDs for the release version exceed 128 bytes: `release/<version>/<model>/s<1|2>`,
for a model with a grant `<approval ID>/grant`, and for each parity
qualification `<its schedule's approval ID>/q<n>`, n counting that schedule's
qualifications from 1 in block order (a declared model's `q1` is its pipeline,
`q2` tensor parallel). `scripts/provider-release-publication.py` applies the
same rules to the block, requires its canonical bytes and sends it in that form
within the registration body, but computes no digest. Why each digest is the
one a member compares:
[cluster runtime facts of an installed app](../architecture/inference.md#cluster-runtime-facts-of-an-installed-app).

### Sharded placement and the hand-off opt-in

A cluster deployment shards the model across its members: tensor parallel
(every member holds a share of every layer) or pipeline (layers split at a
cut, with compact decode framing as a variant), chosen by the planner from
each Mac's detected profile, the measured link and the model's own
configuration (`ClusterPlacementPlanner`, `ClusterShardAssessment`). The guided
setup (`darkbloom cluster`) shows the chosen deployment in one line; the optional
diagnostic `darkbloom cluster plan` prints every sharded candidate with its
predicted speed and the reason it was or was not chosen. Tensor parallel is
chosen only where the runtime executes it for the model, a reduction over the
keyed data plane has been measured, no failed qualification covers the shape,
and it is predicted at least 5 % faster than every pipeline.

The link is measured by every load over the cable. The serving leader keeps
each pair's last eight measurements from the last 30 days in owner-only
`~/.darkbloom/cluster/link-probes.json`, and every plan of the pair uses their
median, so a single fast or slow load does not change the chosen mode. A file
written by an earlier release is read as one measurement. In the setup's model
list, a model that has tensor parallel but was split otherwise shows a short
reason under its line (for example `tensor parallel: slower here`); a model
without tensor parallel shows nothing extra. When the planner's policy leaves a
mode out (Qwen3.8 27B keeps images, video and logprobs only in tensor parallel),
the reason line says that instead of "no pipeline placement fits"
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterLinkProbeHistory.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterRequestMix.swift`).

Each Mac's profile carries its model-free speed index
(`darkbloom-cluster-plan device --json --index`, about a second of GPU work),
measured only while no model is loaded or loading on that Mac: no cluster
worker runs there, and its cluster service runs neither its part nor its solo
server. Otherwise (the leader's update check every minute, an automatic batch
replacement, `darkbloom cluster plan` beside a serving model) the index the Mac
last measured stands in, from owner-only `~/.darkbloom/cluster/device-index.json`,
while the chip and OS build are the ones it was measured on
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterLocalDeviceProfile.swift`).

| Variable | Default | Effect |
|---|---|---|
| `DARKBLOOM_CLUSTER_HANDOFF_MODES` | unset (off) | `1` (or `on`) is the one explicit opt-in for the hand-off modes kept in the code: phase split, phase split + MTP, the pipeline-prefill/tensor-decode hybrid, and the per-request "alone" route. Read by the process that plans (`darkbloom cluster`, `darkbloom cluster plan`) and by each Mac's serving owner: a setup saved with a hand-off mode (for example by an earlier release, whose default was phase split + MTP) is refused at start without it, with the way back (`darkbloom cluster`, select the model again), and the alone route is taken only by a leader that has it. `0`, `off` or unset plan sharded deployments only; any other value is refused. Never offered in the onboarding. (`provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterHandOffModes.swift`) |
| `DARKBLOOM_DEV_BENCH_PLANNER_CAP_GIB` | unset | Developer bench only, debug builds only (a release build refuses to plan while it is set): caps what the planner believes each Mac can give a model, in whole GiB, so a pair of large bench Macs is planned as smaller Macs would be. The load gates never see it. (`ClusterPlannerBenchCap.swift`) |

Explicit `--prompt-tokens` and `--output-tokens` select the planning request,
not new runtime limits. Either axis exceeding the layout reference requires a
family quote matching the pinned capability; see
[placement request metadata](../provider/cli-reference.md#cluster-placement-request-metadata)
and `ClusterPlacementFlow.decide` in
`provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementFlow.swift`.

The developer plan tool takes `--hand-off-modes` for the same opt-in.

### Coordinator-paired member

To be offered a pair by the coordinator, each of the two Macs saves a setup
with an optional `nativeMember` object and runs `darkbloom start
--cluster-member`. Nothing else is needed on the provider side: the pair
selector matches the two registrations itself (see
[pair formation](cluster-control-protocol.md#pair-formation)).

**Automatic (guided setup).** The coordinator derives build-pinned cluster
approvals from a signed release that carries `cluster_runtime`
([cluster runtime facts](#cluster-runtime-facts)), or the coordinator operator
adds a cluster approval by hand to the operator approval file
([`EIGENINFERENCE_CLUSTER_PAIR_CATALOG`](#experimental-cluster-pairs)). A
build-pinned entry has the digests that `darkbloom cluster runtime-facts --app
<app> --model <id>=<config>,<manifest>` prints. A model approval has no
runtime digests ([model approvals](#model-approvals)).
The coordinator serves the loaded entries. After the Test stage of
`darkbloom cluster` passes, the control leader takes the entry for this pair and
saves it on both Macs. The cluster service then runs each Mac's part as
`darkbloom start --foreground --cluster-member`
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterService.swift`,
`memberArguments`). A pair serves its owner's requests; the coordinator decides
public serving (its public cluster routing and a parity qualification of the
pair's placement; [serving a pair](cluster-control-protocol.md#serving-a-pair)).

| Step | Rule | Source |
|---|---|---|
| Request | Before the Fetch, the control leader asks its coordinator to register the pair's model approval under the account: after the guided setup's Test stage, and at each cluster service check while the saved setup holds no approval, or holds an owner approval (id `owner/…`) within `renewWithinSeconds = 7 * 86_400` of its `not_after`, which it first deletes (`DELETE <coordinator>/v1/cluster/owner-approvals/{id}`; 204 or 404 go on, any other answer stops the renewal). The request is `POST <coordinator>/v1/cluster/owner-approvals` with the account credential (`Authorization: Bearer`, the saved `auth_token`) and the body `{"provider_version","model","artifact_sha256","schedule"}` in that order: the installed app's `CFBundleShortVersionString` (the `Contents/Info.plist` beside the setup's helpers), the setup's `publicModelID`, its `capability.artifactSHA256` and its prefill schedule (`1` or `2`). The coordinator's tests pin the same bytes (`provider-swift/Tests/ProviderCoreTests/Fixtures/coordinator-wire/owner_cluster_approval_vector.json`). Same URL rules as the Fetch. A 200 or 201 holds `{"approval":{…},"policy_sha256":"…"}`, read like an owner entry of the Fetch; the coordinator answers the live approval it already holds for the model and schedule, so asking again is safe. Every outcome is one line ("Cluster approval request: …") that stops nothing: 403 or 404 (production, staging, a build without `-dev.`), another 4xx (400, 409 when the account or the owner catalog is full), nothing sent (no credential, no version), or a failure (no answer, 5xx, an unreadable answer). The service asks again at its next check only after a failure (no answer, 5xx, an unreadable answer); any other outcome settles that need (asking for one, or renewing one approval) until the next service run or update, so a registered approval that this Mac then cannot save is not asked for, nor stopped for, every minute. A check that a running cluster command kept from saving asks again at the next check. A renewal is a new need. Not sent by a local-only cluster or for a setup with a pair approval saved by hand or an operator's approval | `provider-swift/Sources/ProviderCore/Inference/Distributed/Membership/ClusterApproval/ClusterApprovalRequest.swift` (`need`, `ensure`); `ClusterService.checkApproval` |
| Fetch | `GET <coordinator>/v1/cluster/approvals`, no query, no credential; with the account credential also `GET <coordinator>/v1/cluster/owner-approvals` (`{"approvals":[{"approval":{…},"policy_sha256":"…"}]}`: the account's own approvals, which the public list does not hold; each `approval` is read like a public entry and its `policy_sha256` must be the SHA-256 of the canonical policy bytes this Mac derives). Its entries join the public list; 401, 403 or 404 there means the account holds none and leaves the public answer as it is; any other failure of either request is the answer; HTTPS only (plain HTTP only to this Mac's loopback); no redirect; at most `maximumBytes = 512 * 1024` bytes and `maximumApprovals = 128` entries; `timeoutSeconds = 10`. The body is `darkbloom_cluster_catalog_v2` with `cluster_approvals`. Each entry has the fields of one of the two shapes (build-pinned or model approval); one list can hold both. One unknown, missing or malformed field refuses the whole answer. 404 (pair control off: production, staging) and every failure mean no approval. A read error after an HTTP answer is an answer that cannot be used, not "no answer" | `provider-swift/Sources/ProviderCore/Inference/Distributed/Membership/ClusterApproval/ClusterApprovalFetch.swift` (`ClusterApprovalFetch`) |
| Match | The entry whose `model` is the setup's `publicModelID`, whose `schedule` is its prefill schedule (`1` serial, `2` one-chunk lookahead), and that is still current. A model approval matches when its `artifact_sha256` is the saved setup's `capability.artifactSHA256`; no runtime facts are computed for it. A build-pinned entry matches when its eight digests all equal this Mac's own cluster runtime facts (computed at most once per check from the helpers beside the setup's worker and the setup's model folder). Latest `not_after` first, across both shapes. An entry for another build or another copy of the model does not match | `provider-swift/Sources/ProviderCore/Inference/Distributed/Membership/ClusterApproval/ClusterApprovalLifetime.swift` (`select`) |
| Check | On each Mac, against its own files: no saved unequal `tensorShares`, which the member's registration cannot name (refusal: "Unequal tensor-parallel shares serve local clusters only …", `unequalTensorSharesServeLocally`; a cluster served through Darkbloom is planned with equal shares, `ClusterPlacementPolicy.equalTensorShares`); every digest of a build-pinned entry (`ClusterApprovalAttachment.mismatches`), or the artifact of a model approval (refusal: "the approval's artifact_sha256 differs from this Mac's setup"); the member's own start refusals (`requireLocalRankGranted`); the roster of this Mac's pairing (S17); `validate` below | `provider-swift/Sources/ProviderCore/Inference/Distributed/Membership/ClusterApproval/ClusterApprovalAttachment.swift` (`attachment`) |
| Save | Both parts stop. The leader checks the entry, sends it to the other Mac over the cable (service command `approval`), and saves it only after the other Mac checked and saved it. A refusal on either Mac saves it on neither. Both parts then start as cluster members | `provider-swift/Sources/ProviderCore/Inference/Distributed/Membership/ClusterApproval/ClusterApprovalSync.swift` (`run`, `receive`) |
| When | After the guided setup's Test stage passed (control operation `register`, run by the control leader: `OnboardingLive.localRegister`), once at each start of the control leader's cluster service and after an update re-adopted the setups (the re-adopted setups find the same model approval again, because it names no build), and every minute while a serving pair is offered or has its approval kept aside (`ClusterService.checkApproval`). A pair serving Only me never asks (`ClusterApprovalSync.asks`) | as named |
| Lifetime | A saved approval with more than `renewWithinSeconds = 86_400` left is kept. Within that day a later matching entry replaces it. An entry that the operator replaced under the same `id` (other bytes, for example a new `not_after`) is no longer the saved approval: a matching entry replaces it, else it is withdrawn (Serve locally). An ended one is removed: each Mac saves its setup without it before its part starts, and its part then serves on the leader's local API (`ClusterService.supervise`) | `ClusterApprovalLifetime.decide` |
| Serve locally | Both Macs save their setups without the approval, the other Mac first, and the pair serves on the leader's local API, when: no request gets an HTTP answer for the absence grace (`ClusterService.soloGraceSeconds`: 600 s; `DARKBLOOM_DEBUG_CLUSTER_SOLO_GRACE_SECONDS` in a development build); the coordinator answers (a 404, or a list) without the saved approval as saved and serves no other matching entry; or either Mac's coordinator-paired parts ended `ClusterControlSoloAdmission.maximumQuickEnds = 3` times in a row right after starting (each Mac's status, `memberQuickEnds`). An end the coordinator decided is not counted: one because it was out of reach (`ClusterMemberControlError.coordinatorUnreachable`, which also starts the count again) or because it did not accept the member role in its negotiation window (`negotiationFailed`, which leaves the count as it is; a part that ran `quickEndSeconds = 120` or longer starts it again, as always) (`ClusterApprovalCheck.memberQuickEnds`). It complements a coordinator that ends each pair session before its shutdown closes the members' connections, which makes a deploy's ends cleaner; the rule still covers coordinators without that change, coordinator crashes and slow negotiation. When either Mac cannot save, both keep the approval and the next check tries again. The leader keeps the approval, the reason, the setup's worker digest and the time in its setup record (`approvalSetAside`, `runtimeBinarySHA256`, `setAt`). When an answer lists a matching entry, the pair is registered again through the Save step; after repeated failures, a later entry at once, the same entry `ClusterApprovalFallback.failingSeconds = 3_600` after it was set aside, or the same entry after an update installs another worker. A record without `setAt` (an older build's) is past that bound | `ClusterApprovalCheck.step`, `ClusterApprovalSync.serveLocally`; `ClusterService.checkApproval` |
| Both or neither | A send whose reply is lost may come after the other Mac saved: the leader gives it its setup back. Each Mac's status names its saved cluster approval (`approvalID`, `""` for none; a build without the field is unknown and never compared). On every check the leader compares it with its own; while they differ, it gives the other Mac its approval (while offered) or none, and saves its own setup without an approval it does not offer; when the other Mac refuses its approval, it saves its own setup without it too | `ClusterApprovalCheck.peerApprovalID`, `macsDiffer`, `ClusterApprovalSync.converge` |
| Changing | The leader decides under the command lock, from the setup, record and the other Mac's status as they are then. A save is first checked against the leader's own files and with every rule the save applies to the setup with the approval attached (`ClusterConfiguration.validate`, which refuses a saved `tensorAssistant` beside `nativeMember` unless it is exactly the assistant the build declares public for the artifact: "Qwen's speculative assistant serves local clusters only unless declared public …", `tensorAssistantServesLocally`), so no part stops and nothing is sent for an approval either Mac must refuse. A busy command lock waits for the next check, a minute later | `ClusterService.checkApproval`, `ClusterApprovalSync.apply`, `ClusterApprovalAttachment.attachment` |
| Refusal | A refusal names its reason in the leader's line, the service log and the status note (`approvalNote`). When the saved setup itself no longer matches the approval (`ClusterNativeMemberAttachment.validate`, for example a setup re-adopted for another build), it names each pin that differs, model, Plan, artifact, runtime, capability, profile or schedule, with the approval's and the setup's values (a digest by its first 12 hex characters). The leader keeps the refused approval beside the note (`approvalRefused`) and drops it with the note. The other Mac clears a refusal note it recorded while it led, and its refused approval, once it saves the leader's approval | `ClusterNativeMemberAttachment.differences`, `ClusterApprovalSync.Result.refused`, `ClusterApprovalSync.clearRefusalNote`; `ClusterService.checkApproval`, `OnboardingLive.localRegister` |

A coordinator that answers 404, serves no matching entry or serves only ended
entries leaves both saved setups byte for byte as they were: nothing is sent
over the cable and no part stops. `darkbloom cluster local` serves without the
object (a cluster approval is removed; a pair approval saved by hand stays, and
the local session refuses beside it, below).

**By hand.** The steps below stay available for an approval file the
coordinator operator keeps:

1. The coordinator operator adds one entry to the approval file named by
   [`EIGENINFERENCE_CLUSTER_PAIR_CATALOG`](#experimental-cluster-pairs) and
   gives both Mac operators that same entry.
2. On each Mac, add `nativeMember` to the setup JSON and save it with
   `darkbloom cluster configure --input <setup.json> --capability <file>
   --capability-sha256 <hex>`. The two setups share `clusterID`; one has
   `role` `leader` (rank 0) and the other `follower` (rank 1).
3. On each Mac, run `darkbloom start --cluster-member` with a coordinator URL
   whose scheme is `wss`, signed in to the same account. Add `--always-on` to
   install it as the always-on service instead of running it in the
   foreground ([always-on members](../provider/cluster-always-on.md)).

| `nativeMember` field | Type | Rule |
|---|---|---|
| `schema` | string | exactly `darkbloom_cluster_native_member_v1` |
| `ownerSHA256` | string | 64 lowercase hex: SHA-256 of this Mac's `peers[local].ownerExecutable` |
| `metallibPath`, `resourceLibraryPath` | string | absolute, normalized paths (a space is allowed, as in a DevNet build's `Darkbloom Dev.app`) of the installed files whose digests the approval pins; distinct from each other and from the owner and worker executables |
| `approval` | object | the coordinator's approval entry, field for field ([fields](#experimental-cluster-pairs)); unknown or missing fields are refused |

The automatic path saves `schema` `darkbloom_cluster_native_member_v2` (the
roster registration) instead: `ownerSHA256`, `metallibPath` and
`resourceLibraryPath` as above (the setup worker's `mlx.metallib` and
`pagedattention.metal`), `clusterApproval` (one `cluster_approvals` entry of
either shape, field for field), `roster` (the roster both Macs countersigned when they
paired), `memberPins` (the members' pins in rank order) and `edges` (the link
the serving leader last measured, as `rdma`; omitted when none was measured).

The object is validated when the setup is saved and again whenever it is
loaded (`provider-swift/Sources/ProviderCore/Config/ClusterNativeMemberAttachment.swift`,
`validate`): the approval's `model`, `plan_sha256`, `artifact_sha256`,
`native_runtime_sha256`, `capability_sha256`, `profile_sha256` and `schedule`
must equal the saved setup's own model, selected Plan, capability pins and
prefill schedule (`1` serial, `2` one-chunk lookahead). A cluster approval
names no plan; a model approval names no runtime, so only its `model`,
`artifact_sha256` and `schedule` are compared. The member derives the
canonical policy bytes from the entry exactly as the coordinator does
(`provider-swift/Sources/ProviderCore/Config/ClusterPairApproval.swift`,
`canonicalPolicy`, mirroring `darkbloom-platform:coordinator/registry/native_pair_approval.go`,
`canonicalNativeRuntimeApproval`) and registers their SHA-256 as
`cluster_membership.policy_sha256`. `not_after` must be a strict RFC 3339
instant (`YYYY-MM-DDTHH:MM:SS`, an optional fraction of one to nine digits,
then `Z` or `±HH:MM`); any other spelling is refused when the setup is saved.

At start (`provider-swift/Sources/ProviderCore/Inference/Distributed/Membership/ClusterMemberPreparation.swift`,
`nativeMemberInstallation`) the approval must be unexpired and list this Mac's
chip, and the owner, native executable, metallib and resource library must
hash to their pins; otherwise the command stops before registering. Under a
model approval the pins are this Mac's own (below). A member
whose setup has no `nativeMember` registers no membership and is never paired.

A setup with `nativeMember` cannot run `darkbloom start --local --distributed`
(`ClusterConfiguration.requireOrdinarySessionRoute`): that session launches
both owners itself over SSH and would contend with a coordinator-formed pair
for the same device. Save a setup without the object for a local session.

A member whose setup reaches the other Mac over the cable (`linkControl`)
serves the pair's committed starts: the leader hosts the link listener and the
pair's slot, the follower dials it. A member without `linkControl` declines the
coordinator's preparation; see [provider member
control](cluster-control-protocol.md#provider-member-control).

### Model approvals

A model approval is a `cluster_approvals` entry that names no build. A new
build of the provider needs no new entry: after an update, the re-adopted
setups find the same entry at the next check. The coordinator accepts one only
in its development deployment (DevNet); see the coordinator's documentation in
`Layr-Labs/darkbloom-platform`. Build-pinned entries keep every rule above.

| Item | Rule | Source |
|---|---|---|
| Shape | Exactly 14 fields: `id`, `model`, `generation`, `artifact_sha256`, `schedule`, `maximum_transport_frame`, `maximum_plaintext`, `maximum_records`, `maximum_cumulative_plaintext`, `allowed_numerics_classes`, `minimum_members`, `maximum_members`, `minimum_member_usable_bytes`, `not_after`. The build-pinned shape adds `placement_policy_sha256`, `native_runtime_sha256`, `metallib_sha256`, `resource_library_sha256`, `capability_sha256`, `resource_policy_sha256` and `profile_sha256`. An entry with some but not all of these seven, or with a null one, is refused | `provider-swift/Sources/ProviderCore/Config/ClusterRuntimeApproval.swift` (`ClusterRuntimeApproval`, `isEntry`, `init(from:)`) |
| Canonical bytes | Domain `darkbloom/coordinator-cluster-model-approval/v1` and a zero byte, then the cluster approval's layout without the placement digest and the six runtime digests: `id`, `model`, `generation`, `artifact_sha256`, bytes `1, 1, schedule`, frame, plaintext, records, cumulative, `not_after` (nanoseconds), member bounds, usable bytes, grant lease terms, numerics classes. Their SHA-256 is the `policy_sha256` the member registers. Two golden vectors are pinned in `ClusterModelApprovalTests` and in the coordinator's tests | `ClusterRuntimeApproval.canonicalPolicy`; `provider-swift/Sources/ProviderCore/Coordinator/NativePairMemberPolicy.swift` (`modelDomain`) |
| Plan runtime block | The member's plan for a model approval carries `runtime`: `native_runtime_sha256` (the saved setup's `capability.runtimeBinarySHA256`), `capability_sha256` (the setup's `capabilitySHA256`), `resource_policy_sha256` (`DistributedInstalledNativeStart.resourcePolicySHA256` of the capability) and `profile_sha256` (`capability.profileFingerprint`). A plan for a build-pinned entry has none. The block is part of the plan, so both members must register the same one | `DistributedInstalledNativeStart.runtimeBlock`; `provider-swift/Sources/ProviderCore/Protocol/ClusterRosterRegistration.swift` (`ClusterPlan.runtime`) |
| Metallib and resource library | Hashed once when the member builds its registration. The metallib digest also gives the device profile's numerics class. A model approval that lists numerics classes is in effect pinned to one metallib, because each class contains the first 8 hex characters of the metallib digest (`ClusterMemberDeviceProfile.numericsClass`); an empty list admits any class | `ClusterMemberPreparation.nativeMemberInstallation` |
| Start | The start's worker, capability, resource-policy and profile digests must equal the member's own block; the artifact, schedule and limits must equal the entry's. At prepare, the worker hashes to the setup's pin and the metallib and resource library to the digests taken at registration; before the committed launch, the metallib and resource library are hashed again, and the member hands its owner those digests for the worker to compare with the metallib bytes it binds and the paged-attention source built into it ([runtime metallib binding](#runtime-metallib-binding)). The owner admits the start against the same block from its own setup | `NativePairMemberPolicy.require`, `NativePairMemberInstallation` (`requireStart`, `verifyInstalledFiles`), `DistributedInstalledOwner.memberAuthorizer` |

### Guided link setup

`darkbloom cluster` (and `darkbloom cluster setup`) on a terminal runs the
onboarding: it pairs the Macs and offers a model. Run `darkbloom cluster` on
both Macs to pair them again. The line-by-line link setup described here runs
only with `--json`, `--yes`, `--temporary`, `--dry-run` or the hidden
`--link-only`
(`provider-swift/Sources/darkbloom/ClusterSetupCommand.swift`, `Cluster.Setup`);
with no terminal and none of those, `darkbloom cluster` prints one line: "Run
`darkbloom cluster` in a Terminal window on this Mac." The link setup
gets this Mac's link ready and keeps it ready. It prints one
line per step as each is observed, and the only thing it asks of the person is
approval in the macOS prompt. It runs the inspection, the change watch and the approval-gated fix
described in the next sections; its decisions and wording are one state machine
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkSetupFlow.swift`,
`ClusterLinkSetupFlow`).

| Step | What must hold | When it does not |
|---|---|---|
| RDMA | RDMA is enabled and lists its devices | Prints the guidance for `rdmaDisabled`, `rdmaUnavailable` or `probeFailed` and stops |
| Connection | An RDMA port is active | Waits for a Thunderbolt 5 connection, polling as `cluster link --watch` does, until a port comes up or the wait is interrupted |
| Address | The active port publishes the IPv4-mapped GID, and an address Darkbloom assigned to it has its keeper | If the port only lacks an address: says what it is about to do, opens the macOS prompt, then installs and verifies exactly as `cluster link --fix` does, so the address is also put back whenever macOS removes it. A port that does not have the address Darkbloom has on record for it is named as such and repaired by the same one approval; when its keeper is installed and running the flow first waits `keeperWaitSeconds` (one keeper interval and 4 seconds) for the keeper to put the address back, without a prompt, and installs the keeper afresh only if it has not. A port that is ready on an address Darkbloom added but nothing keeps is reported as ready, and the same prompt installs only the keeper; a cancelled or unavailable prompt leaves the link ready. A cancelled prompt is reported with how to run the command again. More than one such port, or any other state, prints what to do and stops |
| Done | — | Prints that this Mac's link is ready and that the other Mac needs the same command. Pairing and model steps are not part of this flow |

The wait and the prompt happen on their own only when standard output is a
terminal and `--json` is not given (`ClusterLinkSetupFlow.mayPrompt`). Otherwise
the command prints what it found and the next step, and exits non-zero unless
the link is ready; `--yes` allows the wait and the prompt there too.
`--temporary` adds the address alone, as `cluster link --fix --temporary` does.
`--dry-run` waits for nothing and opens no prompt: where the flow would ask, it
prints the exact commands an approval would run, and exits 0. `--json`
prints one object at the end: `schema` is `darkbloom_cluster_setup_v1`, with
`ready`, `state` (the link state the flow last observed; `ready` after a
verified fix) and `narration`, the lines in order. The exit status is 0 when
the link is ready or a dry run printed its plan, the fix's own status (see [Link fix and
removal](#link-fix-and-removal)) when the fix ended any other way, and 1 for
every other stop, including an interrupted wait. A link that is ready on an
address nothing keeps still exits 0 when the keeper was not installed because
no prompt was allowed, the prompt was cancelled or it could not be shown; the
lines say what to run. If the keeper's installation was approved and then
failed, the exit status is the fix's own even though the link is still ready.

### Local link readiness

`darkbloom cluster link [--json]`
(`provider-swift/Sources/darkbloom/ClusterLinkCommand.swift`, `Cluster.Link`)
reads this Mac's own RDMA and network-interface state and reports whether
JACCL could initialise on it. Without `--fix` or `--remove` it reads no
provider configuration, changes no setting, contacts no peer and runs no
collective, and it exits non-zero unless the state is `ready`.
`darkbloom cluster doctor` runs the same inspection and appends its findings as
checks; `darkbloom cluster status` does not run it.

| Item | Value | Source |
|---|---|---|
| Tools run | `/usr/bin/rdma_ctl status`, `/usr/bin/ibv_devinfo`, `/sbin/ifconfig -a`, then `/usr/bin/ibv_devinfo -v -d <device>` for each device whose port is active; `--fix` also reads `/sbin/route -n get default`. Absolute paths, no shell, null standard input, environment limited to `PATH`, `LANG` and `LC_ALL` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkToolCommand.swift` (`ClusterLinkToolCommand`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkToolProcess.swift` (`ClusterLinkToolProcess.run`) |
| Time bounds | `childTimeoutNanoseconds = 3_000_000_000` per tool, `inspectionTimeoutNanoseconds = 10_000_000_000` for all of them, `reapTimeoutNanoseconds = 1_000_000_000` to await a killed tool | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkReadinessProbe.swift` (`ClusterLinkReadinessProbe`); `ClusterLinkToolProcess` |
| Size bounds | `maximumOutputBytes = 256 * 1024` per tool, `maximumDevices = 32` | `ClusterLinkReadinessProbe` |
| Report | `schema` is `darkbloom_cluster_link_readiness_v1`; `state`, `guidance`, one `devices` entry per RDMA device, and the constant `physicalProbePerformed: false`. Device and interface names only: no IP address, MAC address, GID, host name or serial number. An unknown fact is omitted rather than written as `null`. A device carries `assignedAddress` (`present` or `missing`) and `addressKept` (whether the address keeper is loaded with the job definition Darkbloom writes; omitted when that could not be read) only when the record of [link fixes](#link-fix-and-removal) names its interface; those two readings are `/bin/launchctl print system/<label>` and `/usr/bin/plutil -convert json -o - <file>` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkReadinessReport.swift` (`ClusterLinkReadinessReport`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkName.swift` (`ClusterLinkName`) |
| Doctor checks | `localLink` for the Mac; `localLinkDevice.<device>` for each active port and for the saved setup's port; `configuredLinkDevice` when the saved setup names a device this Mac does not list. A port that is not ready fails only where serving would use it. A ready port whose address nothing keeps passes, and its detail carries the guidance below. The doctor report sets `localLinkInspectionPerformed` and keeps `physicalProbePerformed` `false` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkDiagnosticChecks.swift` (`diagnosticChecks`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/ClusterDiagnosticsReport.swift` (`ClusterDiagnosticsReport`) |

`state`, and each device's `verdict`, is one value of
`ClusterLinkReadinessState`
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkReadinessState.swift`).
Every state except `ready` carries one `guidance` sentence. For the two states
that only lack an address (`fixableByAddingAddress`) it offers
`darkbloom cluster link --fix`; for the others it names the change the operator
must make and says that Darkbloom will not make it. When the port that decides
the state has `assignedAddress: missing`, meaning the record holds an address
for it that the port does not carry now, the guidance says exactly that and
names the one command, `darkbloom cluster`
(`ClusterLinkReadinessReport.addressLostGuidance`). It does not say how the
address went missing: macOS removes one when it reconfigures the port, and an
earlier attempt that was approved elsewhere or failed part-way leaves the same
record. A `ready` state carries guidance in one case: the deciding port has
`assignedAddress: present` and `addressKept: false`, an address nothing would
put back, and the sentence names the same command
(`ClusterLinkReadinessReport.addressTemporaryGuidance`). The text summary then
prints that sentence before the scope line. The doctor's `localLink` and
`localLinkDevice.<device>` checks carry the same sentences.

| State | Meaning |
|---|---|
| `ready` | An active port publishes an IPv4-mapped GID, the condition JACCL checks before it uses a device. Local state only: it does not show that the peer is reachable |
| `rdmaDisabled` | `rdma_ctl status` printed `disabled`. RDMA is enabled in System Settings, Privacy & Security (RDMA over Thunderbolt, after a restart) on macOS 27 or later, and from macOS Recovery with `rdma_ctl enable` on macOS 26 |
| `rdmaUnavailable` | `rdma_ctl` or `ibv_devinfo` is missing or exited non-zero, as `ibv_devinfo` does when there is no RDMA device |
| `noActivePort` | No RDMA device has an active port |
| `portWithoutIPv4Address` | The active port's interface has no IPv4 address and is not a bridge member. `--fix` applies |
| `portBridgedWithoutAddress` | The active port's interface is a bridge member, such as the Thunderbolt Bridge, and has no IPv4 address of its own. `--fix` applies |
| `gidNotPublished` | No IPv4-mapped GID is listed although the interface has an IPv4 address, or the interface could not be identified |
| `probeFailed` | A tool timed out, exceeded its output bound or printed unrecognized text |

### Link fix and removal

`darkbloom cluster link --fix [--device <rdma device>] [--temporary] [--dry-run] [--json]`
gives the one active port that lacks an IPv4 address a link-local one, so that
it publishes the IPv4-mapped GID, and keeps it there.
`darkbloom cluster link --remove [--device <rdma device>] [--dry-run] [--json]`
undoes everything a fix installed and nothing else, including a keeper whose
record is gone. Nothing is changed without
a person approving the macOS authorization prompt: Darkbloom passes one fixed
command line to `/usr/bin/osascript` (`do shell script … with administrator
privileges`) and never uses `sudo` or sees a password.

An address added with `ifconfig` alone does not last. macOS removes it at a
restart, and on a Mac that shares its internet over the Thunderbolt Bridge it
was also seen removed, without sleep, restart or replug, at the moment another
network device was disconnected. A fix therefore installs an address keeper: a
root launchd job that runs every `intervalSeconds = 10` seconds and at start-up,
and adds the address back only when the port has no IPv4 address at all, so a
port that has any other address keeps just that one. It is
one file under `/Library/LaunchDaemons`; it runs `/sbin/ifconfig` and
`/usr/bin/grep` and installs no program. It leaves the bridge, its members,
Internet Sharing and every network service as they are. macOS lists it under
System Settings → General → Login Items & Extensions, where it can be switched
off; `--remove` deletes it. `--temporary` adds the address without the keeper.

The install writes nothing to launchd's own database of enabled and disabled
jobs, because a removal could not take such an entry out again. If the job was
switched off under Login Items & Extensions, macOS may refuse to start it and
the fix then ends as `commandFailed` or `appliedButNotReady`; switch it on
there and run `darkbloom cluster` again; the address itself is added before
the job is started, so the link is usable meanwhile. `--remove` works from the
record below and, for ports the record does not name, from the keepers it
finds installed: a file named as above whose content is exactly a job
definition Darkbloom writes names its port and address, so a keeper left
behind by a deleted `~/.darkbloom`, or installed from another account, is
still removed. Run `darkbloom cluster link --remove` before deleting
`~/.darkbloom`.

| Item | Value | Source |
|---|---|---|
| When `--fix` acts | Exactly one active port has verdict `portWithoutIPv4Address` or `portBridgedWithoutAddress`, or `--device` names such a port. A Mac that is already `ready` is left alone, with one exception unless `--temporary`: a ready port whose address is the recorded one and has no running keeper (`assignedAddress: present`, `addressKept: false`) gets the keeper, by the same commands. A ready port on any other address is never touched, and any other state stops before the prompt | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkRepair.swift` (`ClusterLinkFixPlan.make`) |
| Address keeper | Label `io.darkbloom.cluster-link.<interface>`, file `/Library/LaunchDaemons/io.darkbloom.cluster-link.<interface>.plist` (owner `root:wheel`, mode `644`), keys `Label`, `ProgramArguments`, `RunAtLoad` and `StartInterval`. Its program is `/bin/sh -c` with `/sbin/ifconfig <interface> \| /usr/bin/grep -qw inet \|\| /sbin/ifconfig <interface> inet <address> netmask 255.255.0.0 alias` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkAddressKeeper.swift` (`ClusterLinkAddressKeeper`) |
| Commands approved for a fix | In order, joined with `&&`: `/bin/launchctl bootout system/<label>` (errors ignored), `/bin/rm -f <file>`, `/usr/bin/plutil -create xml1 <file>`, seven `/usr/bin/plutil -insert … <file>` commands that write the four keys, `/usr/sbin/chown root:wheel <file>`, `/bin/chmod 644 <file>`, `/bin/sh -c '<the keeper's script>'`, `/bin/launchctl bootstrap system <file>`. The script is run once before the job is started, so the address is there even where launchd refuses the job. The file is built key by key from fixed values; nothing a user could have prepared is copied into place. With `--temporary` the only command is `/sbin/ifconfig <interface> inet <address> netmask 255.255.0.0 alias` | `ClusterLinkAddressKeeper` (`installCommands`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkPrivilegedRequest.swift` (`ClusterLinkPrivilegedRequest`) |
| Commands approved for a removal | For one port, only those whose target is found, in this order and joined with `;` so that each runs whatever an earlier one reported: `/bin/launchctl bootout system/<label>`, `/bin/rm -f <file>`, `/sbin/ifconfig <interface> inet <address> -alias`. The last is also included whenever the keeper is loaded, because the keeper may put the address back while the prompt is open. What is found afterwards decides the outcome, not the exit status | `ClusterLinkPrivilegedRequest` (`commands`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkFixRemnants.swift` (`ClusterLinkFixRemnants.observed`) |
| What may enter a command | A validated interface name and a generated or recorded link-local address. `--device` is matched against the listed devices and never placed in a command | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkName.swift` (`ClusterLinkName`) |
| Address | `169.254.x.y` with both octets in 1–254, derived from a SHA-256 of this Mac's hardware UUID and the interface name, so the same port gets the same address each time and two Macs almost never choose the same one. A recorded address that differs from the derived one, as after a home directory copied from another Mac, is used only while something of it is still on this Mac. Apart from a dry run it appears only in the commands handed to macOS, in the keeper's file and in the record below; never in output, JSON or logs | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkLocalAddress.swift` (`derived`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkMachineIdentity.swift` (`hardwareUUID`) |
| Verification | After the commands run, the port's device must be `ready` (up to `verificationAttempts = 10` probes one second apart), no bridge may have gained or lost a member, the default route must leave through the same interface as before, and, unless `--temporary`, the keeper must be loaded with exactly the job definition above | `ClusterLinkRepair` (`fix`, `unmetConditions`); `ClusterLinkAddressKeeper` (`isRunning`, `isDescribed`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkTopology.swift` (`ClusterLinkTopology`) |
| Read-only tools | `/sbin/route -n get default`, `/bin/launchctl print system/<label>`, `/usr/bin/plutil -convert json -o - <file>` and `/bin/ls /Library/LaunchDaemons` (a keeper's file counts as present by its name, whatever it holds), beside those of the readiness inspection | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkToolCommand.swift` (`ClusterLinkToolCommand`) |
| Record | `~/.darkbloom/cluster-device/link-alias.json`, mode `0600`, schema `darkbloom_cluster_link_alias_v1`: the interface and address of each fix not yet removed. Written before the prompt, and again after an approved one, under the file lock and with the strict cluster file policy. After a cancelled prompt or a failed command an entry this fix created is dropped once the port is seen with nothing of the fix on it, and an entry from an earlier fix stays as it was; the entry is kept when no prompt could be shown, so that what is added with the printed commands can still be removed. `--remove` acts only on what the record names, or what an installed keeper's own job definition names, and only on what it finds: the port's address, the loaded keeper and the keeper's file. An entry with none of the three left is cleared without a prompt | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkAliasRecord.swift` (`ClusterLinkAliasStore`) |
| Dry run | `--dry-run` performs every read, decides exactly as a real run would, and stops where the prompt would open: no prompt, no record change, nothing run. It prints the commands, one per line, and they are the one place besides the manual commands below where the address is shown; with `--json` they are `plannedCommands` | `ClusterLinkRepair` (`fix`, `remove`) |
| Prompt wait | `promptTimeoutNanoseconds = 300_000_000_000` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkApproval.swift` (`ClusterLinkApproval`) |
| Result | `schema` is `darkbloom_cluster_link_repair_v1`; `operation`, `outcome`, `message`, and where they apply `device`, `interface`, `state`, `unmet`, `candidates`, `durable` (whether the fix includes the keeper, or found it running) and `plannedCommands` (dry run only; `/` may appear escaped as `\/`, which is the same JSON string) | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkRepairOutcome.swift` (`ClusterLinkRepairResult`) |

`outcome` is one value of `ClusterLinkRepairOutcome`; the exit status is its
`exitCode`.

| Outcome | Exit status | Meaning |
|---|---|---|
| `dryRun` | 0 | `--dry-run`: the commands in `plannedCommands` would run after approval. Nothing was asked or changed |
| `alreadyReady` | 0 | `--fix`: the link, or the named device, is already ready and, unless `--temporary`, has no temporary address of Darkbloom's to keep. No prompt |
| `fixed` | 0 | `--fix`: approved, applied, and every verification condition holds |
| `removed` | 0 | `--remove`: nothing of the fix is left on the port |
| `alreadyAbsent` | 0 | `--remove`: nothing of the recorded fix was found. The spent record entry is cleared, except on a dry run. No prompt |
| `nothingRecorded` | 0 | `--remove`: no recorded fix and no installed keeper of Darkbloom's, or none for the named device. No prompt |
| `nothingFixable` | 1 | The state, given as `state`, is not one that adding an address cures; `probeFailed` here also covers a bridge, route, interface or keeper reading that could not be made before acting. No prompt |
| `ambiguousPorts` | 1 | More than one port qualifies; `candidates` lists them for `--device`. No prompt |
| `deviceNotListed` | 1 | `--device` names no RDMA device on this Mac. No prompt |
| `machineIdentityUnavailable` | 1 | The hardware UUID could not be read. No prompt |
| `recordUnavailable` | 1 | The record could not be read or written. No prompt |
| `approvalDeclined` | 2 | The prompt was cancelled: `osascript` reported error `-128` or `-60006` |
| `approvalUnavailable` | 3 | No prompt could be shown or answered, for example in an SSH session without a desktop: `osascript` failed in any other way or did not finish in time. The same commands, each under `sudo`, are printed on standard error |
| `commandFailed` | 4 | Approved, but one of the commands exited non-zero. After a failed keeper installation the message also names Login Items & Extensions. For a removal this is reported only when something of the fix is still found afterwards |
| `appliedButNotReady` | 4 | `--fix`: applied, but the conditions in `unmet` do not hold: `deviceNotReady`, `bridgeMembersChanged`, `defaultRouteChanged`, `stateUnreadable` or `addressKeeperNotRunning`. What was done stays until `--remove` |
| `removalNotVerified` | 4 | `--remove`: approved, but something of the fix is still found, or the port could not be read afterwards |
| `isolationRefused` | 1 | `--fix` (link setup v2): a finding in `findings` that the approval cannot cure is in the way, such as `internetSharingToPort`; the message says what the owner can do. No prompt |
| `appliedButNotIsolated` | 4 | `--fix` (link setup v2): approved, but the findings in `findings` still hold afterwards. What was done stays until `--remove` |

### GPU memory limit for a GLM pair

`darkbloom cluster gpu-limit [--undo]` raises this Mac's macOS GPU wired-memory
limits for a GLM-5.3-Flash pair rank
(`provider-swift/Sources/darkbloom/ClusterGPULimitCommand.swift`,
`GLM5NextWiredLimit.pairRankRecommendation`).

| Setting | Value on a 128 GB Mac | Value on a 256 GB Mac | Source |
|---|---|---|---|
| `iogpu.wired_limit_mb` | `114688` (memory less 16 GiB) | `245760` | `Recommendation.gpuWiredLimitMB` |
| `vm.global_user_wire_limit`, `vm.user_wire_limit` | `130567005798` (95% of memory) | `261134011596` | `Recommendation.userWireLimitBytes` |
| Persistence | `/Library/LaunchDaemons/com.layrlabs.glm53-wired-limits.plist`, root:wheel 644, reapplies them at boot | same | `GLM5NextWiredLimitRequest.commands` |

Metal then reports the raised GPU limit as its recommended working set, which
both the plan and each rank's LOAD read.

| Situation | What the command does | Source |
|---|---|---|
| The live limits are below the values | Raises them and installs the boot job, after one confirmation and the administrator prompt | `GLM5NextGPULimitFlow.plan` |
| The limits are met, the boot job is missing or differs from the one it writes | Installs the boot job, behind the same confirmation and prompt | `GLM5NextWiredLimitBootJob` |
| The limits are met and the boot job is the one it writes | Reports nothing to change; asks nothing | `GLM5NextGPULimitFlow.plan` |
| Not an Apple silicon Mac, or under 128 GB | Exits 2 with the reason; asks nothing | `GLM5NextGPULimitEligibility.refusal` |
| The Mac does not report `iogpu.wired_limit_mb` or a wire limit | Exits 2 with the setting it cannot read; asks nothing, changes nothing | `GLM5NextGPULimitFlow.run` |
| macOS reports the change as made | Reads the Mac back: after a raise, every limit at least its value and the boot job the one it writes; after `--undo`, `iogpu.wired_limit_mb` 0 and no job. Prints ✓ only when it matches; otherwise ✗, each setting that is off, the command to run again and the administrator's commands, and exits 1 | `GLM5NextGPULimitFlow.raisedMismatches`, `undoneMismatches` |

The plan's GPU memory limit advice uses the same rule
(`GLM5NextGPULimitEligibility`, `ClusterPlacementFlow.gpuLimitLines`). On
those Macs it names the command. On any other Mac whose GPU limit binds, it
names `iogpu.wired_limit_mb`, what the GPU keeps resident, what that Mac's part
of the model needs there and the most the limit can be, and no command.

**Security:**
- **Who can invoke it:** only someone at the Mac's terminal. The command
  refuses without one, prints the commands for an administrator, and asks
  once.
- **Privilege:** nothing changes without an administrator approving macOS's
  authorization prompt. Darkbloom passes one fixed command line to
  `/usr/bin/osascript` (`do shell script … with administrator privileges`,
  `GLM5NextWiredLimitApproval`) and never uses `sudo` or sees a password. No
  privileged helper is added or extended.
- **Value bounds:** every value comes from this Mac's own memory size. Only
  Apple silicon Macs (any M generation) with 128 GB or more get values, read
  from the chip's own name, so an Intel Mac or a virtual machine gets none
  (owner, 2026-11-05: "yes widen, why wouldn't we"). The GPU limit never exceeds
  memory less 16 GiB (a sixteenth from 512 GB), which macOS keeps. `GLM5NextWiredLimitRequest` refuses any other values,
  and no operator or peer text enters a command.
- **Persistence:** the boot job is built key by key with `plutil`, owned by
  root:wheel with mode 644; no prepared file is copied into place. It runs
  `/usr/sbin/sysctl -w` with the three assignments, with no shell. A raise
  boots out any loaded job first, applies the values, then writes and loads
  the job, and stops at the first step that fails. The command reads the job
  file, never more than 64 KiB, to decide whether the job is in place.
- **Shared job:** the label, path and definition, key for key, are those of
  the job the `doctor` advice installs by hand on 256 GB hosts
  ([GLM-5.3-Flash GPU wired-memory limit](../provider/troubleshooting.md#glm-53-flash-gpu-wired-memory-limit)).
  Where that job is in place and the limits are met, the command changes
  nothing; `--undo` removes it.

**Undo:** `darkbloom cluster gpu-limit --undo` removes the job and sets
`iogpu.wired_limit_mb=0` (the macOS default); the wire limits return to their
defaults at the next restart. `darkbloom stop --uninstall` leaves the job, so
run `--undo` before uninstalling. The host memory gate still admits every load
and request on live memory either way.

### Link setup v2: isolating the cluster port

Where the network around an active port can be read (always, on the command
line and in the console), `--fix` without `--temporary`, `darkbloom cluster`
and `--remove` use link setup v2 instead of the address keeper above. Design
and reasons: `handoff/DESIGN-link-setup-v2.md`. The end state for the active
port `P` on hardware port `H`: `P` is in no bridge, it has one network service
`Darkbloom Cluster Link (P)` with manual IPv4 `10.219.x.y/16` (the two octets
the link-local address above would use), no router, no DNS and link-local IPv6
only, other enabled services on `P` are switched off with their settings kept,
and the first version's keeper and alias are gone. macOS keeps that address
itself, also after a restart; no Darkbloom job runs. Internet Sharing is never
changed.

Each active port in `darkbloom cluster link --json` gains `isolation`:
`{"isolated": <bool>, "findings": [...]}`, names only. `darkbloom cluster
doctor` adds `localLinkIsolation.<device>`: `passed` when isolated, `failed` for
the port serving would use when not, `notObserved` for another active port.

| Finding | Read from | What the approval does |
|---|---|---|
| `portInBridge` | `/usr/bin/plutil -extract VirtualNetworkInterfaces.Bridge json -o - /Library/Preferences/SystemConfiguration/preferences.plist` | takes `P` out of that bridge |
| `internetSharingOverPortBridge` | `plutil -extract NAT.Enabled raw` and `NAT.SharingDevices json` of `/Library/Preferences/SystemConfiguration/com.apple.nat.plist` name `P`'s bridge | the same; sharing over the other members is left alone |
| `internetSharingToPort` | `NAT.SharingDevices` names `P` itself | blocks: turn `P` off under Internet Sharing in System Settings, or turn sharing off |
| `portInUnmanagedBridge` | `ifconfig -a` shows `P` in a bridge the preferences do not list | blocks: the same owner step |
| `defaultRouteViaPort` | `/usr/sbin/netstat -rn -f inet`: a `default` row through `P` | own service without a router |
| `dnsViaPort` | `/usr/sbin/scutil --dns`: a resolver with name servers through `P` | own service without DNS, IPv6 link-local only |
| `dhcpLeaseOnPort` | `/usr/sbin/ipconfig getpacket P` succeeds with a DHCP reply | own service with a fixed address |
| `portAddressMissing` | no `inet` on `P` | own service with a fixed address |
| `clusterServiceMissing`, `clusterServiceMisconfigured` | `/usr/sbin/networksetup -listnetworkserviceorder` and `-getinfo` (manual, recorded address, `255.255.0.0`, no router, IPv6 not `Automatic`) | the service is made, or made afresh |
| `otherServiceOnPort` | another enabled service on `P` | switched off |
| `clusterSubnetInUse` | another interface's address in `10.219/16` (`ifconfig -a`), or a route into it through another interface (`netstat -rn -f inet`). A loopback (`lo0`) host route to an address an interface carries counts on that interface, so macOS's route to `P`'s own address does not count | blocks |
| `serviceNameUnsafe` | a service or hardware port name outside letters, digits, spaces and `( ) - . _` | blocks |
| `hardwarePortUnknown` | `networksetup -listallhardwareports` lists no port for `P` | blocks |
| `stateUnreadable` | a reading failed | blocks |

| Item | Value | Source |
|---|---|---|
| Commands approved for an isolation | Under `set -e`, in order, each only when needed: `/bin/launchctl bootout system/io.darkbloom.cluster-link.P` (errors ignored), `/bin/rm -f` its plist, `/sbin/ifconfig P inet <link-local address> -alias` (errors ignored); `/usr/libexec/PlistBuddy -c 'Print :VirtualNetworkInterfaces:Bridge:B:Interfaces:i' <preferences> \| /usr/bin/grep -qx P`, `PlistBuddy -c 'Delete …:i' <preferences>`, `/sbin/ifconfig B deletem P` (errors ignored); `networksetup -removenetworkservice` of an existing service of Darkbloom's; `networksetup -createnetworkservice 'Darkbloom Cluster Link (P)' 'H'`, `-setmanual … 10.219.x.y 255.255.0.0`, `-setdnsservers … Empty`, `-setv6LinkLocal …`; `-setnetworkserviceenabled '<service>' off` for each other enabled service on `P` | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkIsolationPlan.swift` (`ClusterLinkIsolationPlan`) |
| Commands approved for a restore | Joined with `;`, each only when needed: the first version's keeper as above, `PlistBuddy -c 'Add …:i string P' <preferences>` (position clamped to the bridge's length), `networksetup -removenetworkservice 'Darkbloom Cluster Link (P)'`, `-setnetworkserviceenabled '<service>' on` for each service the isolation switched off that is still off, `/sbin/ifconfig P inet 10.219.x.y -alias` for an address left without its service, `/sbin/ifconfig B addm P`. What is found afterwards decides `removed` | `ClusterLinkIsolationPlan.swift` (`ClusterLinkIsolationRestore`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkIsolationRepair.swift` (`restoreNeeded`) |
| Verification | Up to `isolationVerificationAttempts = 15` readings one second apart: the device `ready` and no finding left | `ClusterLinkIsolationRepair.swift` (`isolate`) |
| Record | `~/.darkbloom/cluster-device/link-isolation.json`, mode `0600`, schema `darkbloom_cluster_link_isolation_v1`: per port the address, hardware port, bridge and position, and the services switched off. Written before the prompt; an entry a declined or failed first attempt created is dropped once nothing of it is found. A service named `Darkbloom Cluster Link (P)` without an entry is still removed, and nothing else is guessed | `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkIsolationRecord.swift` (`ClusterLinkIsolationStore`) |
| Result | As above, plus `isolated: true` and, for the two outcomes of v2, `findings` | `ClusterLinkRepairOutcome.swift` (`ClusterLinkRepairResult`) |

Before a rank starts, `cluster worker-owner --stdio` waits up to
`waitSeconds = 20` for the saved setup's RDMA device to be `ready`, reading the
link once a second: RDMA off or missing refuses at once, a port without its
address or GID refuses after the wait with that state, and an unreadable link
or an unlisted device lets the launch go ahead after the wait
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkLaunchReadiness.swift`,
`ClusterLinkLaunchReadiness`).

### Link watch

`darkbloom cluster link --watch [--json]` repeats the read-only inspection
every `pollIntervalSeconds = 2` seconds and prints one line per change until it
receives SIGINT or SIGTERM, then exits 0
(`provider-swift/Sources/darkbloom/ClusterLinkWatchLoop.swift`,
`ClusterLinkWatchLoop.printChanges`). With `--json` each change is one object on one
line, schema `darkbloom_cluster_link_watch_v1`
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkWatch.swift`,
`ClusterLinkWatch.events`). It never prompts and never changes anything.

| Event | When | Fields besides `event`, `state` and `fixable` |
|---|---|---|
| `started` | The first poll | `guidance` when `--fix` applies to the state |
| `portUp` | A device's port became active, or an active device appeared | `device`, `interface`, `verdict` |
| `portDown` | A device's port stopped being active, or an active device left the listing | `device`, `interface`, and `verdict` while the device is still listed |
| `stateChanged` | The link state differs from the previous poll; emitted after that poll's port events | `previousState`, and `guidance` when `--fix` applies to the new state |

### Cluster console

The setup response check uses the model's default reasoning controls. It does not send a binary thinking override; if its token budget ends during reasoning, it reports that the model is still thinking. This is a liveness check, not an answer-quality benchmark. Source: `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterSetupProbeRequest.swift` and `ClusterSetupWizardLiveOperations.prompt`.

`darkbloom cluster console [--json | --plain] [--dry-run] [--temporary] [--config <path>]`
(`provider-swift/Sources/darkbloom/ClusterConsoleCommand.swift`, `Cluster.Console`)
shows this Mac's link, saved setup, model and session on one screen and runs
the cluster commands from it (a hidden developer screen). Bare
`darkbloom cluster` and `darkbloom cluster setup` run the onboarding on any
terminal (it prints plain lines and reads keys through termios, so `TERM` does
not matter); `--wizard` opens the earlier six-step wizard on a terminal that
can draw it; `--json`, `--yes`, `--temporary`, `--dry-run` and `--link-only`
run the line-by-line [guided link setup](#guided-link-setup)
(`Cluster.Setup.entry`).

Everything shown is read when the screen opens, when `r` is pressed and after
each action. Between those, a probe is run again only where something is
being waited for (`provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleReducer.swift`,
`poll`): the link inspection every `pollIntervalSeconds = 2` seconds while the
link is not `ready`, and `cluster status` at the same interval while this Mac
leads a saved cluster or the screen started a session.

| Section | Read from | Source |
|---|---|---|
| Readiness | The link inspection, the guided setup's sentences for it, for a port Darkbloom has on record whether it carries its assigned address and whether the system job that keeps it is loaded, the worker binary's pin and whether it carries the progress guard, the device journal's state, and the checks of `cluster doctor`. One link inspection serves the link lines and the doctor | `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleLiveOperations.swift` (`ClusterConsoleOperations.live`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleLinkObservations.swift` (`ClusterConsoleLinkSetup`) |
| Pairing and trust | The saved setup's cluster, member and peer labels; the fingerprint of each key in its pinned known-hosts file, as a host key, a certificate authority or a revoked key, and how many further keys are not listed; whether that file still matches its pin; whether the identity file is owner-only. No host name, user name, address or path | `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleSavedSetup.swift` (`ClusterConsolePairing`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleHostKeys.swift` (`ClusterConsoleTrust.observe`) |
| Model | The models the cluster runtime in this build accepts a setup for, the saved model and Plan, the layers each rank owns, and the manifest's files by presence and size. Weight contents are not hashed here, and the chip and runtime requirements a start applies to the model are not evaluated here. Each rank's admission is shown from the leader's status once a session reports it, and as not observed until then | `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterRuntimeAdmittedModels.swift` (`ClusterRuntimeAdapter.admittedModels`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleInstalled.swift` (`ClusterConsoleInstalled.inspect`) |
| Session | The process the screen started, its output, and the leader's `GET /v1/cluster/status` report | `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleSessionProcess.swift` (`ClusterConsoleSessionProcess`); `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleContent.swift` (`liveSession`) |
| Not available in this build | What the screen cannot do, each with its reason | `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleWiring.swift` (`ClusterConsoleWiring.unavailable`) |

Error text an operation worded is shown as worded, less anything in it that
names this Mac, its user or a peer
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleSnapshotRedaction.swift`).

| Key | Action | Runs |
|---|---|---|
| `r` | Read everything again | The probes above |
| `f` | Fix link | `ClusterLinkRepair.fix`, as `cluster link --fix`: the address and the system job that keeps it, behind one macOS prompt. With `--temporary` the address alone; with `--dry-run` the same call's dry run, which lists the commands an approval would run and asks, records and changes nothing |
| `a`, then `y` | Approve the setup passed with `--input`, `--capability` and `--capability-sha256` | `ClusterConfigurationStore.configure`, as `cluster configure`, on a private copy of the two files, refused unless they are still the setup whose digest was on the screen (`provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleCandidateSetup.swift`, `ClusterConsoleReviewedSetup.hold`) |
| `s`, then `y` | Start the session; refused on a follower, without a saved setup, and beside a session that is already serving | `darkbloom start --local --distributed` as a child process in a session of its own, with default signal handling and none of the screen's descriptors, so closing the terminal window does not reach it (`provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleSessionProcess.swift`) |
| `x` | Stop the session this screen started | SIGINT to that child, once; nothing stronger is ever sent |
| `c`, then `y` | Recover | `ClusterDeviceRecovery.recover`, as `cluster recover` |
| `e` | Export diagnostics | `ClusterDiagnosticExport.write` into the current directory |
| `?` | Keys and the unavailable list with reasons | — |
| `q`, Ctrl-C | Close. With a session this screen started still running: asks, stops it and closes when it has ended. Then waits for an action in flight. A second `q` skips either wait and says on the restored terminal what is still finishing | — |

One action runs at a time; a result under Activity is the operation's own
summary or error text. While a session is serving, whether this screen started
it or another process did, `f`, `a` and `c` are refused with the reason: the
link, the saved setup and the journal are that session's. `f` and `a` are
refused as well while the device journal is not empty, which is what shows a
session on a follower. What stood in an action's way is checked again when its
question is answered. A session this screen started is asked to stop, with one
interrupt, on every way the screen ends, a signal, a closed terminal and an
error included; a second signal while the screen is still closing ends the
process after `forcedExitGraceMilliseconds = 2000`.

A question (`a`, `s`, `c`) is asked on one row, which fits an 80-column
window, and only in a window that shows every word of it; a narrower window
says how wide it must be. `y` answers a question only while the frame last
drawn shows it and has shown it for `questionDwellMilliseconds = 500`
(`ClusterConsoleState.drew`, `questionShownAt`), so a `y` typed or pasted
ahead of the question, or before it could be read, does nothing. Any other
key cancels. A
question about a setup is withdrawn when a later reading finds a different
setup, and any question is withdrawn when the window stops showing all of it.
Pasted text is read as one key that does nothing, and a paste whose end does
not arrive within `pasteMilliseconds = 1000` is given up on
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleKey.swift`, `ClusterConsoleKeyDecoder`).

The one thing the screen starts by itself is the guided setup's address step,
as the link setup takes it in a terminal: when a reading finds a
port that only lacks an address, or whose address nothing keeps, the fix is
started once and macOS shows its approval prompt. Where the system job is
loaded and about to put a lost address back, the link is first read
`keeperReadings` more times (the setup's `keeperWaitSeconds` at the poll
interval). The step is the screen's only while it waits for a cable or for
that job: it is taken at most once, and is spent by any other reading, by a
fix asked for with `f`, and when a session or anything else stands in its way
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleReducer.swift`,
`onboardingFix`).

With `--json` or `--plain`, or when standard input or output is not a
terminal, the command prints the same state and exits 0 without opening a
screen, waiting or asking. `--json` prints one object, schema
`darkbloom_cluster_console_v1`
(`ClusterConsoleSnapshot`): `observedAt`, `link` (the
[link report](#local-link-readiness)), `setup` (`lines`, `next`, `fixDevice`),
`diagnostics` (the doctor's report), `saved`, `candidate` and
`admittedModels`. A second screen for the same user is refused with status 1
while one is open (`provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterConsoleInstanceLock.swift`,
`ClusterConsoleInstanceLock`); the lock is an empty file in the user's
temporary directory, and opening a screen writes nothing under the home
directory.

The export is one owner-only file,
`darkbloom-cluster-diagnostics-<UTC time>.json`, schema
`darkbloom_cluster_diagnostic_export_v1`, holding the snapshot, the activity
list and the last `sessionOutputLines = 200` lines of session output. Each
text value is redacted before the document is written: network and hardware
addresses, host names, user names, serial numbers, keys, fingerprints,
credentials, long encoded values and whole paths under any home directory,
`~` or a volume are replaced by a placeholder in angle brackets such as
`<ipv4>`, `<host>` or `<home-path>`; digests of public files and schema names
are kept. Addresses are replaced before names, so a name cannot split one. A second, separately written
look then searches every value for what the first should have removed, and
the file is not written when it finds any. An existing file is never replaced
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterDiagnosticExport.swift`,
`ClusterDiagnosticExport.render`; `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterDiagnosticRedaction.swift`,
`ClusterDiagnosticRedaction`; `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterDiagnosticResidue.swift`).

### Provider configuration file mode

Every provider save replaces `provider.toml` atomically and owner-only (mode
`0600`); a file an earlier release left group- or world-readable is tightened
by the next save, and a stricter existing mode is kept
(`provider-swift/Sources/ProviderCore/Config/ProviderConfigFile.swift`,
`ProviderConfigFile.replace`). The cluster readers refuse a `provider.toml`
that group or others can access
(`provider-swift/Sources/ProviderCore/Config/ClusterConfigurationInstalledReference.swift`,
`installedReference` and `optionalInstalledReference`), so until such a file is
saved again or its mode is corrected by hand, `darkbloom cluster status` and
`darkbloom cluster doctor` report the saved setup as `invalid`.

### Provider configuration parsing

The provider parses `provider.toml` with TOMLKit, built from `libs/TOMLKit`
([vendored TOMLKit](../developer/build.md#vendored-tomlkit)), which frees a parsed
table once nothing refers to it. `ConfigManager.parseValidating` also remembers the
last 8 texts it decoded (`RememberedProviderConfigurations` in
`provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift`), so the cluster
service's read on every tick parses the file again only after it changes.

## Automatic cluster chunk policy

| Input / field | Meaning | Reader |
|---|---|---|
| Passing chunk preference | Uses matching-model/artifact passing records only when their prompt is at least their configured chunk; a preference is not proof of actual executed frame geometry or current-build speed | `ClusterPlacementRequestLimits.chunkTokens`, `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementRequestLimits.swift`; `ClusterPlacementFlow`, `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementFlow.swift` |
| No matching long-prompt measurement | Uses the smaller of the layout and worker capability chunk caps; the plan identifies the missing measurement. This fallback adds no serving grant | Same readers |
| Derived versus explicit request limits | Automatic descriptions derive limits; explicit diagnostic limits remain explicit. A changed worker identity triggers the existing replan/adoption path, retaining capability/build validation | `ClusterPairDescription.derivesRequestLimits`, `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementSetup.swift`; `ClusterService.checkForUpdate`, `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterService.swift` |

The registered GLM candidate's cap and resource qualification boundary live in
[inference](../architecture/inference.md#glm-cluster-prefill-bounds). Finite
calibration scope is listed with the
[CLI command](../provider/cli-reference.md#glm-automatic-finite-calibration-placement).
This policy adds no environment variable and does not rewrite qualification
records or enable private image/MTP profiles for public traffic.

## Automatic finite-placement inputs

| Input | Meaning | Reader |
|---|---|---|
| `glm-calibration-candidates --input` | Owner-only installed quotation template; `request.selection.cut` may be absent | `GLM5NextCalibrationPlacement.candidates` |
| `--planner-sha256` | Immutable identity of the installed plan helper | `GLM5NextCalibrationPlacement.candidates` |
| `--speed` (repeatable) | Existing keyed speed measurement; no missing rate is treated as a measurement | `ClusterSpeedEstimator.estimate` |
| `glm-calibration-run --placement` (exactly twice) | Same two rank snapshots on both Macs; 120-second maximum age | `ClusterGLMCalibrationPlacement.select` |

All other template fields, including artifact pins, environment, finite request, native/host allowances and expiry, remain unchanged and are validated by the existing quotation owner. No new environment variable, serving capability or public admitted cut is added. See [CLI usage](../provider/cli-reference.md#glm-automatic-finite-calibration-placement).

The cluster login agent derives `AssociatedBundleIdentifiers` from its actual
enclosing app's `CFBundleIdentifier` and matching `CFBundleExecutable` in
`Contents/Info.plist`; it is not a user setting. Unbundled executables do not
borrow an app identity. See
`provider-swift/Sources/ProviderCore/Service/ClusterServiceAgent.swift`
(`ClusterServiceAgent.job`) and [background cluster setup](../provider/cluster-always-on.md).

## GPT-OSS cluster batch lanes

`DARKBLOOM_CLUSTER_BATCH_LANES` selects 1...8 for the GPT-OSS plain-pipeline
owner; without a persisted automatic width or explicit override it defaults to
one. Other generation modes retain one lane, and the
recording worker rejects widths above one before model load. Both ranks bind
the effective width into LOAD agreement. Installed launch carries only the
locally resolved typed width, not arbitrary caller environment. A malformed
installed override resolves conservatively to one; a direct native worker
rejects malformed input. Source: `GPTOSSBatchSettings` in
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Batch/GPTOSSBatchSettings.swift`
and `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledPlan.swift`.
See [lane ownership and accounting](../architecture/inference.md#gpt-oss-pipeline-lane-owner).

### Native automatic batch quote

The private placement helper's `batch-scope` command requires `--model-dir`,
`--prompt-tokens`, `--output-tokens`, `--batch-lanes` and `--chunk-size`.
Its `darkbloom_cluster_placement_batch_quote_v1` response contains the registered
request scope, lanes (2, 4 or 8), original chunk, and a positive shared workspace
charge for each rank. GPT-OSS and MiMo text are the supported quote families.
The provider rejects a response for another width/chunk and binds the request
to the same model, artifact and configuration before planning. This metadata
neither grants native capacity nor admits images, speculative modes or GLM.
See `libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterPlacementBatchQuote.swift`.

The private `tensor-batch-scope` helper takes the same five arguments for every
registered Qwen TP row (9B, 27B, Qwen3.5/3.6 35B A3B), each priced by its own geometry. Its `darkbloom_cluster_placement_tensor_batch_quote_v1` response
binds the original chunk and width to the complete native LOAD allowance,
per-lane state and shared workspace. `ClusterPlacementTensorBatchQuote` rejects
other models (`ClusterRuntimeAdapter.qwenTensorParallelRuntimeModelIDs` names the rows), shortened LOAD scope
and inconsistent ledger totals. It reads
registered headers and requires the native allocator metadata bound. Saved
`batchLanes` may select 2, 4, 6 or 8 in a Qwen TP row's `tensor_parallel_v1`; omission
keeps one. The guided setup reads the quote at each of these widths
([saved width](../architecture/inference.md#qwen-tensor-parallel-saved-width)).
Gemma 4 and GLM save theirs from their lane charges instead
([lane widths](../architecture/inference.md#tensor-parallel-lane-widths)).
Source: `libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterPlacementTensorBatchQuote.swift`.

### Qwen27 saved mode compatibility

For the existing `qwen35-dense-layer-stage` / `registered_qwen38_27b` / `registered_qwen38_27b_greedy_generation_v1` tuple, new configuration saves and installed startup require `tensor_parallel_v1` to preserve the model's images, video and committed-token logprobs. Old pipeline records remain readable and immutable; rerun `darkbloom cluster` to replan them under current link and memory facts. An inadmissible TP plan produces no reduced-feature replacement. This is a provider mode restriction, not a new configuration field or evidence of native readiness. Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterModelFeaturePolicy.swift`, `provider-swift/Sources/ProviderCore/Config/ClusterConfigurationStore.swift`, and `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledPlan.swift`.

### Qwen27 TP assistant policy

Normal setup discovers the embedded assistant from the native quote on a pair that serves Only me; the saved fields below bind that decision through both workers' actual READY. The assistant's speculative decoding has no parity qualification, so a setup saved for coordinator pairing carries none; public speculative decoding for Qwen pairs needs qualification evidence of its own.

| Setting | Bound and behavior | Source |
|---|---|---|
| `[backend] mtp_mode` | Selects embedded-assistant discovery for the 9B and the 27B (`ClusterQwenTensorAssistantPolicy.runtimeModelIDs`) by how the cluster serves (`ClusterServingScope`): `auto` (default) discovers it for a pair that serves Only me (`darkbloom cluster local`) and plans a cluster served through Darkbloom with the assistant the build declares public for the artifact (`ClusterPublicModels.tensorAssistant`: its depth and verification) or, when none is declared, without one, as the re-plans after an update or a memory refusal do; `on` discovers it either way, and a cluster served through Darkbloom whose assistant is not declared is then not offered to the coordinator (its public-traffic line says so, `ClusterPairOwnerServing.tensorAssistantNotOffered`); `off` retains the ordinary fully quoted target. Automatic discovery for a pair that serves Only me selects depth `3` and admitted-cohort verification. The developer six-step wizard and `darkbloom cluster plan` discover it as for Only me. | `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementTensorAssistantSelection.swift`, `discoveryMode`, `automaticCandidate`, `automaticDepth`; `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterOnboardingLive.swift` (`OnboardingLive.localPlanModels`) |
| Saved `tensorAssistant` | Optional `qwen27_tensor_assistant_v1` object containing `depth` 1...4 and native `inventorySHA256`; omitted policy preserves legacy ordinary setup bytes. Beside `nativeMember` only as the exact policy the build declares public for the artifact (`ClusterPublicModels.tensorAssistant`; this build declares Qwen3.8-27B's: depth 3, the registered head inventory, `admitted_target_cohort_v1`): any other is refused when saved or loaded ("Qwen's speculative assistant serves local clusters only unless declared public …"), and the leader refuses a coordinator's approval for it before any part stops. | `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterQwenTensorAssistantPolicy.swift`, `ClusterQwenTensorAssistantPolicy`; `provider-swift/Sources/ProviderCore/Config/ClusterConfiguration.swift` (`tensorAssistantServesLocally`) |
| Saved `tensorAssistant.verification` | `singleton_ready_set_v1` is the omitted legacy value; `admitted_target_cohort_v1` verifies eligible rows together up to the completely priced capacity. Unknown/null values are refused. | `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterQwenTensorAssistantPolicy.swift`, `Verification` |
| Native worker `--mtp-depth`, `--tp-mtp-inventory-sha256`, `--tp-mtp-verification` | Installed launch arguments derived from saved policy, bilaterally bound at LOAD. Normal setup does not ask the user to choose them. | `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledGenerationSelection.swift`; `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterWorker/Startup/WorkerConfiguration.swift` |
| `DARKBLOOM_QWEN_MTP_SERIAL`, `DARKBLOOM_QWEN_MTP_DOUBLE_FORWARD`, `DARKBLOOM_QWEN_MTP_SHORTLIST` | True serial/double-forward overrides and any shortlist setting other than `0` conflict with this TP policy and are refused; complete vocabulary scores and captured target settlement remain authoritative. | `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelMTPPolicy.swift`, `require` |

### Qwen27 TP capacity replacement

For authenticated Qwen3.8 27B tensor-parallel setups, effective `batchLanes` one uses the same request-owned native cache and execution contract as larger capacities. Capacity-only replacement preserves the ordered `tensorShares` (omitted means equal shares), and retains the existing `tensorAssistant` policy. Complete native LOAD quotations apply at every capacity. Sources: `ClusterPlacementTensorBatchQuote`, `QwenTensorParallelBatchSettings` and `ClusterAutomaticSetupHandoff`.

## Cluster stopped intent and retirement

The existing saved `leadership.serving = false` intent remains set when local
retirement or a peer stop acknowledgement fails; no new configuration field is
introduced. The login service is retained on a failed leader stop, and a retry
still runs the stop path even though serving intent is already false. Local
retirement is bounded at 300 seconds, with 330 seconds allowed for a forwarded
stop. See [planned cluster stop ordering](../architecture/inference.md#planned-cluster-stop-ordering).
Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterOnboardingLive.swift`
(`OnboardingLive.localStop`, `stop`) and
`provider-swift/Sources/darkbloom/ClusterServiceCommand.swift` (`Cluster.Stop`).

The wizard’s optional local stopDrain token is saved with stopped intent and retained after a local timeout. Leases preserve the peer’s prior intent until the local supervisor retires its owned part and outstanding lease. The token is not a wire or user-facing configuration field; older records decode without it. A new serve is refused while it remains, and a model change retries the shared stop first.

Every write of the wizard's record (`~/.darkbloom/cluster-setup/wizard.json`) takes the `wizard.json.lock` flock. When another writer holds that lock, the write waits up to 2 seconds for it (`ClusterSetupStore.recordLockWaitSeconds`). After 2 seconds the write fails with "Configuration or native device lease is currently held". The cluster service writes the record while it holds its own service lock, so it tries once and writes again on its next supervision cycle. Source: `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterSetupWizardStore.swift` (`ClusterSetupStore.updateRecord`).


## Qwen forced-call thinking

| Variable | Values | Default | Reader | Scope |
|---|---|---|---|---|
| `DARKBLOOM_QWEN_FORCED_TOOL_THINKING` | `1`, `on`, `true`, `yes` enable, ignoring case and surrounding whitespace; other values disable | off (existing behavior) | `Qwen35TemplateFix.preservesForcedThinking` | [Qwen forced-call thinking](../architecture/inference.md#qwen-forced-call-thinking); forwarded by `LaunchAgent` |


## GPT-OSS commentary content

| Variable | Values | Default | Reader | Scope |
|---|---|---|---|---|
| `DARKBLOOM_GPTOSS_COMMENTARY_CONTENT` | an off word (`off`, `false`, `0`, `none`, `no`, `disabled`; any case, surrounding whitespace ignored) turns it off; unset or any other value leaves it on | on (an off word restores 0.10.12: the preamble is dropped) | `HarmonyFinalHeaderFilter.commentaryEnabled` | [GPT-OSS commentary content](../architecture/inference.md#gpt-oss-commentary-content); forwarded by `LaunchAgent` |


## GPT-OSS auto tool-call grammar

| Variable | Values | Default | Reader | Scope |
|---|---|---|---|---|
| `DARKBLOOM_HARMONY_AUTO_TOOL_GRAMMAR` | an off word (`off`, `false`, `0`, `none`, `no`, `disabled`; any case, surrounding whitespace ignored) turns it off; unset or any other value leaves it on | on (an off word restores the previous behavior: no grammar, the local API's default `$ref` list without `gpt-oss`, and every GPT-OSS `auto` call, an undeclared one included, returned as generated) | `GPTOSSAutoToolGrammar.enabled` | [GPT-OSS auto tool-call grammar](../architecture/inference.md#gpt-oss-auto-tool-call-grammar): GPT-OSS `auto` calls to a declared function follow that function's schema in the sampler; a call that names any other function is released to free sampling under the name the model wrote, never turned into a call to a declared function; reasoning and answers stay free. While on, every undeclared call (released, or where the grammar did not run) is refused (`undeclared_name`, 422), and the local API inlines every GPT-OSS build's `$ref`s for every tool choice, including requests the grammar declines. Not prefixed `DARKBLOOM_GPTOSS_`, so setting it leaves the SSD prefix cache's identity unchanged; like every non-operational `DARKBLOOM_*` key, setting it disqualifies deadline qualification. Forwarded by `LaunchAgent` |
| `DARKBLOOM_HARMONY_AUTO_TOOL_WIDEN` | an off word (`off`, `false`, `0`, `none`, `no`, `disabled`; any case, surrounding whitespace ignored) turns it off; unset or any other value leaves it on | on (an off word keeps free arguments for every function whose schema is outside the compiled subset as written, as before this change) | `GPTOSSAutoToolGrammar.widens` | [GPT-OSS auto tool-call grammar](../architecture/inference.md#gpt-oss-auto-tool-call-grammar): while the grammar is on, a function whose schema is outside the subset as written is compiled through `ResponseSchemaRewrite` (exactly, else without its value assertions; every node must state its type) after the render type ingress normalization writes beside a nullable `anyOf` is dropped (where the other branch states its own `type`, `enum` or `const`), so Pydantic `Optional[...]` fields, a root `$schema` and `minimum`/`format`-style limits are held to their structure, types, enums and required keys; a limit the grammar cannot spell is left to the model. Not prefixed `DARKBLOOM_GPTOSS_`, so setting it leaves the SSD prefix cache's identity unchanged; like every non-operational `DARKBLOOM_*` key, setting it disqualifies deadline qualification. Forwarded by `LaunchAgent` |
| `DARKBLOOM_HARMONY_JSON_ANSWERS` | an off word (`off`, `false`, `0`, `none`, `no`, `disabled`; any case, surrounding whitespace ignored) turns it off; unset or any other value leaves it on | on (an off word restores prompt-only GPT-OSS JSON answers, as before this change) | `GPTOSSJSONAnswers.enabled` | [GPT-OSS JSON answers](../architecture/inference.md#gpt-oss-json-answers): a tool-free GPT-OSS request with a JSON `response_format` reasons freely in its analysis channel, then its final message is one JSON value of the format in the sampler (compiled as a Qwen answer's: exactly, else rewritten, else without value assertions, else as a JSON object; `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE` does not apply), ending with `<|return|>`; never refused after generation. With a small `max_tokens` the reasoning ends early to keep half the output, 64 to 256 tokens, for the answer. Not prefixed `DARKBLOOM_GPTOSS_`, so setting it leaves the SSD prefix cache's identity unchanged; like every non-operational `DARKBLOOM_*` key, setting it disqualifies deadline qualification. Forwarded by `LaunchAgent` |

## Qwen stray thinking-close markers

| Variable | Values | Default | Reader | Scope |
|---|---|---|---|---|
| `DARKBLOOM_QWEN_ABSORB_STRAY_THINK_CLOSE` | an off word (`off`, `false`, `0`, `none`, `no`, `disabled`; any case, surrounding whitespace ignored) turns it off; unset or any other value leaves it on | on (an off word restores 0.10.12: the close stays literal) | `QwenStrayThinkClose.enabled` | [Qwen stray thinking-close markers](../architecture/inference.md#qwen-stray-thinking-close-markers); forwarded by `LaunchAgent` |


## Provider switch forwarding activation matrix

`darkbloom switch-matrix` prints a read-only activation matrix for every
provider switch the LaunchAgent can carry: each LaunchAgent allowlist key, every
`Qwen4KillSwitches` and `Gemma4KillSwitches` catalog entry, and the special
forwarding paths (Qwen4 network policy values, worker qualification, Gemma drain
refinement, canonical memory availability and the single-Mac mixed-prefill
entry). Each row records the foreground value, the value
`LaunchAgent.passthroughEnvironment` returns, the value the single-Mac
`LaunchAgent.makeServicePlist` writes, whether a reviewed serving profile
survives for non-Qwen4 model types and for Qwen4-35B-A3B model types
(`keepsReviewedProfileForQwen4ModelTypes`, with
`profileModelTypeDependentValues` for values such as the reviewed
`DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` widths) and whether
`LaunchAgent.passthroughEnvironment` suppresses `SDKFeatureDefaults` injected
values (`suppressedWhenInjected`; the single-Mac mixed-prefill entry checks
injection separately in `makeServicePlist`). `--environment` excludes release
defaults injected by `SDKFeatureDefaults.apply()` and Qwen4 residency projected
from `provider.toml`.

The forwarding rules (`verbatimNonEmpty`, `verbatimIncludingEmpty`,
`restoringOnly`, `selectedValues`, `canonicalized`, `servicePlistOnly` and
`neverForwarded`), the CLI flags and their exit status (validation errors exit
64), and the meaning of foreground versus installed service activation are
documented in the
[provider switch forwarding activation matrix](provider-switch-activation-matrix.md).
The matrix is code-backed (`ProviderSwitchActivationMatrix`) and never reads,
rewrites or reloads an installed plist or running service; stop and start with
the intended environment to regenerate a service plist.

## Additional Qwen4 controls

These options describe builds that include the corresponding SDK changes.
The tables give parser defaults. They do not imply that an installed service
forwards a key or that a kernel passed its shape, hardware or load checks.
An on word means `1`, `true`, `yes` or `on` unless a row specifies other values.
Diagnostic shortcuts can change output and must be excluded from parity checks.

The release threshold for `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS` is `5`.
The additional Ultra depth recipe requires an explicit `5` paired with
`DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH=1`. The SDK default alone does not
supply that explicit pair. The additional Ultra recipes use the exact
`qwen4_moe` or `qwen4_moe_text` model type. They do not replace the release
M5 Max rules for selector V2 and batched sparse verification. The wide path
requires stage B and V2. The overlay requires both members of its pair.

For plain long-context selection, check the effective selector and its
fallback. A refresh stride of two reuses selections and requires separate
quality checks. Where supported, `force` skips the timing comparison only.
It cannot override eligibility or a failed numerical check. Load-time probes
are distinct from serving dispatch.
### Scheduling and verification

| Switch | Default | Input and scope |
|---|---|---|
| `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL` | off | Qwen4-35B-A3B only (a prompt grid that does not depend on other requests). Trimmed, case-insensitive `1`, `true`, `yes` or `on` enable it at 16,384 tokens; an integer `1024`…`131072` enables it at that size; anything else, including `0`, leaves it off. While a prompt with more than that many uncached tokens left competes with others, the longer ones are read one after another instead of side by side, in the order they reach the engine: prompts sent within a fraction of a second can swap places, because each is tokenized first. Shorter prompts are read before them if the memory they need is free (`DARKBLOOM_CBV2_ARRIVAL_ORDER_LEDGER_ROOM`). Prompts are cut where they always are. That model's first-token forecast is bypassed; other models keep theirs. Read from the slot's environment when the model loads (`EngineV2Factory.arrivalOrderShortPromptTokens`, `CBv2ArrivalOrder.swift`) |
| `DARKBLOOM_CBV2_PREFILL_HOLD_WAITERS` | off | trimmed non-negative decimal integer 0...64, or trimmed case-insensitive `on`/`true`/`yes` for 0. unset, `off`, negative, >64 or malformed leaves it off |
| `DARKBLOOM_CBV2_MTP_ACCOUNTING` | off | case-insensitive `1`, `true`, `yes`, `on` enable. unset or anything else is off. Counts plain-loop emissions beside MTP rounds and adds `mtp_tokens_emitted_total` and `mtp_tokens_plain_emitted_total` to local `/metrics` (`ProviderMTPStatusSnapshot.plainEmittedTokens`) |
| `DARKBLOOM_CBV2_MULTI_DECODE_HOLD_CAP` | off | trimmed non-negative decimal integer 0...1,000,000. unset, negative, >1,000,000 or malformed leaves it off |
| `DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET` | off | trimmed positive decimal integer (surrounding whitespace ignored). unset, 0, negative, non-numeric or empty leaves it off |
| `DARKBLOOM_QWEN4_MTP_DEPTH_POLICY` | off | An on word caps one-row drafts at two and two- to four-row drafts at one each. Five or more rows decode directly. |
| `DARKBLOOM_QWEN4_MTP_PREWARM_ENVELOPE` | off | An on word requests additional warm-up shapes on M5 Ultra (`applegpu_g17d`). |
| `DARKBLOOM_CBV2_DECODE_PRIORITY` | off | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable. any other set value disables |
| `DARKBLOOM_CBV2_PREFILL_DECODE_MAX_ROWS` | off | trimmed integer 1...8. unset, 0, negative, out of range or malformed leaves it off |
| `DARKBLOOM_CBV2_PREFILL_DECODE_BUDGET` | off | trimmed integer 1...1,000,000 work units. unset, 0, negative or malformed leaves it off |
| `DARKBLOOM_CBV2_DECODE_FIXED_COST` | 41 | trimmed integer 1...10,000. absent or malformed keeps 41 |
| `DARKBLOOM_CBV2_DECODE_ROW_COST` | 16 | trimmed integer 1...10,000. absent or malformed keeps 16 |
| `DARKBLOOM_CBV2_PREFILL_TOKEN_COST` | 1 | trimmed integer 1...10,000. absent or malformed keeps 1 |
| `DARKBLOOM_QWEN4_PREFILL_SLICE_LAYERS` | off | trimmed positive integer `n` (clamped to 1024). unset, 0, negative or malformed leaves it off |
| `DARKBLOOM_QWEN4_PREFILL_SLICE_PENDING_ROWS` | 1 | trimmed positive integer `n` (clamped to 8). absent or malformed keeps 1 |
| `DARKBLOOM_QWEN4_MTP_COHORT_SMALL_PLAN_CAP` | off | An on word caps eligible one- and two-row plans at two and one drafts respectively. |
### Attention diagnostics

| Switch | Default | Input and scope |
|---|---|---|
| `DARKBLOOM_QWEN4_QSA_DIAG_SKIP_SELECTOR` | off | Debug builds only. Release builds ignore this setting. on word enables. unset/off disables |
| `DARKBLOOM_QWEN4_QSA_DIAG_SKIP_SCORE` | off | Debug builds only. Release builds ignore this setting. on word enables. unset/off disables |
| `DARKBLOOM_QWEN4_QSA_DIAG_SKIP_TOPK` | off | Debug builds only. Release builds ignore this setting. on word enables. unset/off disables |
| `DARKBLOOM_QWEN4_QSA_DIAG_SKIP_ATTEND` | off | Debug builds only. Release builds ignore this setting. on word enables. unset/off disables |
| `DARKBLOOM_QWEN4_QSA_DIAG_GATHER_PIN` | off | Debug builds only. Release builds ignore this setting. on word enables. unset/off disables |
| `DARKBLOOM_QWEN4_QSA_DIAG_TOPK_PARTS` | off | Debug builds only. Release builds ignore this setting. positive decimal integer caps the two-stage top-k partition count. unset/malformed keeps the default |
| `DARKBLOOM_QWEN4_QSA_DIAG_TOPK_SINGLE` | off | Debug builds only. Release builds ignore this setting. on word enables. unset/off disables |
### Attention, projections and prefill

| Switch | Default | Input and scope |
|---|---|---|
| `DARKBLOOM_QWEN4_QSA_HEADPACK_SCORE` | off | Ultra only. `32` or `64` selects the headpack variant. Only `32` pairs with pooled overlay. |
| `DARKBLOOM_QWEN4_QSA_WIDE_BN` | `32` | trimmed integer `8`, `16` or `32`. unset or any other value keeps the default |
| `DARKBLOOM_QWEN4_QSA_WIDE_GROUPS` | `2` | trimmed integer `1`, `2` or `4`. unset or any other value keeps the default |
| `DARKBLOOM_QWEN4_QSA_PACKED_SCORE` | off | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable. unset/other disables |
| `DARKBLOOM_QWEN4_QSA_POOLED_OVERLAY` | off | `1` with headpack `32` for eligible single-row plain compact decode on Ultra. |
| `DARKBLOOM_QWEN4_QSA_GQA8_DEPAD` | off | `1` for matching GQA8 geometry on M5 Ultra (`applegpu_g17d`). |
| `DARKBLOOM_QWEN4_DECODE_MOE_SB20` | off | `1` on M5 Ultra for two to four single-window decode rows. Excludes multirow verify. |
| `DARKBLOOM_QWEN4_PLAIN_SINGLE_CB` | off | An on word requests one command buffer for eligible plain decode. |
| `DARKBLOOM_QWEN4_QSA_POOLED_INPLACE` | off | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable. unset/off keeps the stock copy path |
| `DARKBLOOM_QWEN4_QSA_SELECT_REFRESH` | `1` (every step) | trimmed integer. only the exact value `2` enables stride-2 reuse. unset, `1` or any other value keeps the parent refresh-every-step exact selection |
| `DARKBLOOM_QWEN4_QSA_TOPK_PARTITIONS` | `auto` | trimmed integer `1`...`32`. unset or anything else keeps the auto count |
| `DARKBLOOM_QWEN4_PLAIN_LONGCTX_STACK` | off | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable. unset or anything else disables |
| `DARKBLOOM_QWEN4_GDN_HALF_OUT_V2` | off | `0`, `false`, `no` or `off` disable. `race`/on word enables the race. `force` skips it |
| `DARKBLOOM_QWEN4_GDN_HALF_OUT_JOIN` | off | on word (`1`, `true`, `on`, `yes`, `race`, `auto`, `force`) enables. unset/off-like disables |
| `DARKBLOOM_QWEN4_GDN_PREFILL_FGATES` | off | `0`, `false`, `no` or `off` disable. `race`/on word races pair2 inline-gates. `pair2`/`force` forces after the bit check |
| `DARKBLOOM_QWEN4_GDN_PREFILL_SLIDE_V2` | off | `0`, `false`, `no` or `off` disable. `race`/on word enables the race. `force` skips it |
| `DARKBLOOM_QWEN4_PREFILL_DENSE_TALL` | off | `0`, `false`, `no` or `off` disable. `race`/on word enables the race. `force` skips it |
| `DARKBLOOM_QWEN4_PREFILL_DENSE_V2` | off | `0`, `false`, `no` or `off` disable. `race`/on word enables the race. `force` skips it |
| `DARKBLOOM_QWEN4_PREFILL_DENSE_GDN_IN_TILES` | off | `0`, `false`, `no` or `off` disable. `race`/on word races both checked tiles. `128x32` or `256x32` forces that checked tile |
| `DARKBLOOM_QWEN4_QSA_MASKED_SOFTMAX` | on | `0`, `false`, `no` or `off` disable. an explicit on word (`1`, `true`, `on`, `yes`, `race`, `auto`, `force`) runs the base load check. unset keeps the base path dormant |
| `DARKBLOOM_QWEN4_QSA_FUSED_GATED` | off | `0`, `false`, `no` or `off` disable. `race`/on word enables the race. `force` skips it |
| `DARKBLOOM_QWEN4_MOE_COMBINE_VEC8` | off | `0`, `false`, `no` or `off` disable. `race`/on word enables the race. `force` skips it |
| `DARKBLOOM_QWEN4_PFMOE_AHEAD` | off | on word (`1`, `true`, `on`, `yes`) enables. unset/off-like disables |
| `DARKBLOOM_QWEN4_PFMOE_PANELS` | off | on word requires `DARKBLOOM_QWEN4_PFMOE_AHEAD`. unset/off-like disables |
| `DARKBLOOM_QWEN4_QSA_POOLED_BANK_KEEP` | off | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable. unset, `0`/off words or other values keep the original paths |
| `DARKBLOOM_QWEN4_QSA_POOLED_BANK_TIGHT` | off | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable. unset, `0`/off words or other values keep the original growth |
| `DARKBLOOM_QWEN4_QSA_POOLED_APPEND_EVAL` | off | trimmed, case-insensitive `1`, `true`, `yes`, `on` enable. unset or other values keep the lazy append |
| `DARKBLOOM_QWEN4_PFMOE_REG_FAST_WIDE` | off | on word (`1`, `true`, `on`, `yes`, `force`, `auto`, `race`) with `DARKBLOOM_QWEN4_PFMOE` not off enables. absent/off/unknown disables |
| `DARKBLOOM_QWEN4_HEAD_TILE_ROWS6` | off | trimmed, case-insensitive `1`, `true`, `yes` or `on` = on. unset or any other value = off |
| `DARKBLOOM_QWEN4_MULTIROW_MOE_FRONT_BAND` | off | trimmed, case-insensitive `1`, `true`, `yes` or `on` = on (band 4), or a plain decimal in `2`, `4`, `8`, `16`, `32`, `64` = that band. unset or any other value = off |
| `DARKBLOOM_QWEN4_QSA_GATE_FUSED` | off | trimmed `1`, `true`, `yes`, `on` or `force` (lowercased). unset, empty, `0`, `false`, `no`, `off` or anything else leaves it off |
| `DARKBLOOM_QWEN4_SPARSE_BATCH_OPT` | off | `0`, `false`, `no`, `off`, empty or unset = off. `1`, `true`, `yes`, `on` or `all` = every W15 part. a comma or `+` list of `pipe`, `wide`, `parts`, `gather`, `verify` = those W15 parts. `b3parts16` or `b3parts8` (outside `all`. both together = off) = the B=3 decode partition screening override. any unknown token = off |
| `DARKBLOOM_QWEN4_LAYER_SUBMIT_BATCH` | off | trimmed, case-insensitive `1`, `true`, `yes`, `on` = two layers per submit. plain integer `2`–`8` = that many layers per submit. unset, `0`, malformed or out-of-range = off |

The allocator governor remains off unless explicitly enabled. Its pressure
thresholds and cooldown do not enable it. For the optional prefill selectors,
a qualifying shape and a successful numerical check are both required.
`QSA_MASKED_SOFTMAX` retains its existing default. Its additional load check
requires an explicit opt-in.

### Qwen4 three-row scheduling and execution

`provider-swift/Sources/ProviderCore/Service/LaunchAgentForwardingRegistry.swift`
(`providerEnvironment`) forwards nonempty operator values unchanged. Each
reader below requires the exact value shown. Remove unused overrides and
regenerate the service plist before restarting: even an explicit `0` can
exclude a competing path that requires the key to be absent.

| Switch | Default | Input and scope | Reader |
|---|---|---|---|
| `DARKBLOOM_QWEN4_ALIGN_THREE_PROMPTS` | off | `1` requests aligned prompt finishes for native A3B on M5 Ultra with batched attention, at least three slots, three partial prefills and a 6208-token step budget. | `EngineV2Factory+Configuration.swift` (`alignThreePromptFinishesKey`) |
| `DARKBLOOM_QWEN4_PREFILL_MAX_DEFERRALS` | off | `2` permits a second deferral when three-prompt alignment is enabled. | `EngineV2Factory+Configuration.swift` (`allowsSecondPromptDeferral`) |
| `DARKBLOOM_QWEN4_MTP_B3_EARLY_MOE` | off | `1` requests early expert work on exact, unconstrained three-row drafts at depth one with per-row state and no prefill. | SDK `EngineLoopV2+MTP.swift` (`CBv2ThreeRowPrefold`) |
| `DARKBLOOM_QWEN4_JOIN_B3_PREFOLD` | off | `1` requests joined draft submission for exact, parallel three-row verification at depth one without prefill. | SDK `EngineLoopV2+MTP.swift` (`CBv2PrefoldSubmission`) |
| `DARKBLOOM_QWEN4_MTP_B3_PLANE_HEAD` | off | `1` requests the three-pair head for eligible rectangular verification with internal greedy token selection. | SDK `CBv2ParallelArgMax.swift` (`threePairHeadEnabled`) |
| `DARKBLOOM_QWEN4_QSA_BLOCK_BITMAP` | off | `1` requests bitmap selection for three A3B rows of width one or two on M5 Ultra (`applegpu_g17d`). Requires a passing kernel check and supported partitions. | SDK `Qwen4ExpBlockBitmap.swift` (`requested`, `kernel`) |

### Qwen4 experimental launch restrictions

The service forwards these exact values via `LaunchAgentForwardingRegistry.sweepRules`.
Each row defaults to absent. `0` rolls back each option. Remove competing keys
entirely when the SDK checks for absence, then regenerate and reload the plist.

| Option | Accepted enabling values and dependencies |
|---|---|
| `DARKBLOOM_QWEN4_FAIR_TAIL_TRIO`, `DARKBLOOM_QWEN4_FAIR_TAIL_PROGRESS` | `1` joins fair tails or allows adjacent progress with joined tails. Requires native Ultra A3B, three partial prefills, 6208 step tokens, both caches off, 2048 effective grid and the fair-share recipe. |
| `DARKBLOOM_QWEN4_QSA_B3_K_FIRST` | `1` requests key-major scoring; omit wide for narrow or set wide to `1`. |
| `DARKBLOOM_QWEN4_B3_LONG_TOPK` | `wide`, `p4`, `simd`, `both`. Both caches off. Width two also requires explicit wide and sparse verify `1` and a cohort. |
| `DARKBLOOM_QWEN4_B3_GATEUP_REUSE` | `1` requests gate/up reuse with explicit exact shared gate `1`, caches off and no competing expert path. |
| `DARKBLOOM_QWEN4_HC_FOLD3_WIDTH` | `3` or `6` with `MLXFAST_QWEN4_HC_PAIRS=1`, caches off. Six needs fixed depth `3` and a cohort. |
| `DARKBLOOM_QWEN4_MTP_ACCEPT3`, `DARKBLOOM_QWEN4_MTP_HEAD6` | Choose one at `1` with cohort, reserved mask `1` and fixed depth `3`. HEAD6 also requires `DARKBLOOM_QWEN4_PLANE_HEAD_PAIR8=1`. |
| `DARKBLOOM_QWEN4_MTP_B3_PROJECT_ONE` | `1` requests a single projection per row with the cohort and fair tail trio. |
| `DARKBLOOM_QWEN4_MTP_B3_COLD_PREFOLD`, `DARKBLOOM_QWEN4_MTP_B3_PARALLEL_IDS` | `1` requires the trio, cohort, reserved mask `1` and `DARKBLOOM_QWEN4_MTP_FIXED_DEPTH=3`. Parallel IDs also requires `DARKBLOOM_QWEN4_MTP_DRAFT_PICK=1`. |
| `DARKBLOOM_QWEN4_MTP_SKIP_PROMPT_REPLAY` | `1` drafts carry-only, without replaying the prompt through the assistant; `0` replays it. Both override the SDK's default for the model and chip (`Qwen4ExpMTPPriming.defaultReplayPolicy`), so either value is the rollback for the other. Cold prefold and parallel IDs need replay. `DARKBLOOM_QWEN4_MTP_SKIP_COLD_PROMPT_REPLAY` stays foreground-only. |
| `DARKBLOOM_QWEN4_PREFILL_TAIL_ALIGN` | On unless an off word: `1` keeps aligned prompt tails, and `0`, `false`, `no` or `off` (exact spellings) rolls them back. Read once per process. It acts on the company-invariant prefill grid, in steps without decode rows, when the partial-prefill cap is not 1 (the [M5 Ultra shipping profile](#qwen4-35b-a3b-shipping-profile) sets 3): a prompt whose short last cell would finish one plan before its peers waits one plan, so concurrent prompts sample in the same step. |
| `DARKBLOOM_CBV2_ARRIVAL_ORDER_LEDGER_ROOM` | On unless an off word: before a shorter prompt goes ahead of a long one (`DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL`), `1` asks the memory ledger what that prompt needs (`CBv2StepCapacity.canReserve`); `0`, `false`, `no` or `off` (exact spellings) asks for the largest growth step per token instead, so for Qwen4-35B-A3B only very small requests go ahead. Prompts are cut at the same places either way. Read once per process. |
| `DARKBLOOM_CBV2_ARRIVAL_ORDER_FIRST_TURNS` | On (`8`) unless an off word: while a long prompt is read under arrival order (`DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL`), an answer with fewer than 64 tokens gets up to this many turns to write after each piece of it, instead of the usual one or two, so a short answer is finished early. A long prompt pays for at most one added turn per 4,096 of its tokens, and another short prompt that waits still goes first. `2`...`32` sets the number; `0`, `false`, `no` or `off` (exact spellings) turns it off. Prompts are cut at the same places. Read once per process. |
| `DARKBLOOM_CBV2_PREP_HOLD_MAX_MS` | Milliseconds, `0`…`10000` (default 500 in the SDK); `0` turns the hold off. While no request runs, an idle engine holds the first prompt step of a lone queued request until the other local prompts still being rendered and tokenized are queued, then starts them in one step. Never holds a running or decoding request, a deadline-admitted request or a request with nothing else in preparation. Read once per process. |
| `DARKBLOOM_QWEN4_PROMPT_ROOM_MS` | Milliseconds, `1`…`1000` (default: unset, off). On a Mac that serves both, Qwen4-35B-A3B starts no new prompt piece while a Gemma 4 26B prompt waits for its first word: at most this long for each Gemma prompt, counted from its arrival, and at most twice this long in all for any Qwen4 prompt. Answers that are being written go on, and prompts are cut where they always are. Does nothing while no Gemma prompt waits |
| `DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY` | `1` (default: unset, off): on a Mac that serves both, Qwen4-35B-A3B draws JSON answers after the step instead of under masks in the step (`DARKBLOOM_QWEN4_MTP_GRAMMAR_STEP_MASKS`) while Gemma 4 26B has requests and for half a second after the last one. Gemma then runs in the gaps between Qwen4's steps. Same answers; Qwen4's JSON answers are written more slowly for that time. Does nothing where the masks in the step are off |
| `DARKBLOOM_CBV2_PREP_HOLD_DEFER_TO_TAIL_ALIGN` | On unless an off word: the idle engine skips the hold when prompt tail alignment already brings the burst into one step (a short final cell), and holds otherwise. `0`, `false`, `no` or `off` (exact spellings forwarded) hold whenever peers are being prepared, the earlier behaviour. Read once per process. |
| `DARKBLOOM_QWEN4_MTP_SECOND_DRAFT_FIRST` | Off by default: the second draft of a request that writes alone is submitted with its round. `1` submits it as soon as the round before is read, ahead of counting and sending its tokens. Same tokens either way. |
| `DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST` | Off by default. `1` lets a text answer write its first 200 tokens while image jobs beside it wait; `16`…`2048` sets the tokens. A job waits only after its own first 64 tokens and at most 1.5 s at a stretch. |
| `DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST_BREATH_MS` | Milliseconds after which waiting image jobs take part in one step, `50`…`1000` (default 80); `0`: they wait without a break. Needs `DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST`. |
| `DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST_JOB_SHARE` | `1`…`25`: percent of its writing time an image job waits at most; no limit unless set. Needs `DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST`. |
| `DARKBLOOM_QWEN4_MTP_COPY_HEAD_WAIT` | Off by default: a copy draft reads the prefolded first draft only when it has finished. `1` waits for it (debugging, or the measured waiting head); `0` keeps the default. |
| `DARKBLOOM_QWEN4_MTP_LIST_IDS` | Committed ids a Qwen4 draft list carries past its leading rows. Unset, the SDK sizes each request's list up to 4,096 ids in 64-row blocks (64 with `DARKBLOOM_QWEN4_MTP_LIST_PRUNE`). `64` restores the earlier cap; `2048` caps the list at 2,048 ids. Only these two values are forwarded. Read once per process. |
| `MLX_ENABLE_TF32` | MLX reads it once per process. `0` keeps float32 math exact (the Qwen4-35B-A3B shipping profile's value); `1` allows TF32, the MLX default. Only these two values are forwarded, and a serving start keeps only these two. |
| `DARKBLOOM_QWEN4_MTP_RESCORE_K` | Exact rescoring of the best 4-bit Qwen4 draft candidates with the drafter head's own rows. `0` is off, the SDK default for Qwen4-35B-A3B; `8` rescores the best eight. Only these two values are forwarded. Drafts only: the target verifies every draft. |

The cohort requires explicit rows `5`, depth `1`, both prefix caches `0` and
no row budget. Supply the reserved mask explicitly for P3, ACCEPT3, HEAD6,
cold prefold or parallel IDs. No companion is inferred. SDK eligibility still applies.

Fair share uses `DARKBLOOM_CBV2_FAIR_SHARE_DECODE=1`, mixed prefill layers `1`
and `DARKBLOOM_CBV2_FAIR_SHARE_TARGET_ROUND_US` (1000…1000000). The service
canonicalizes integers within SDK bounds. `DARKBLOOM_CBV2_FAIR_SHARE_MIN_TOKENS`
and `DARKBLOOM_CBV2_FAIR_SHARE_DRAFT_DEPTH` must resolve to one. Optional costs:
`DARKBLOOM_CBV2_FAIR_SHARE_DECODE_FIXED_US`, `DARKBLOOM_CBV2_FAIR_SHARE_DECODE_ROW_US`
(0…1000000), `DARKBLOOM_CBV2_FAIR_SHARE_CONTEXT_NS` (0…1000),
`DARKBLOOM_CBV2_FAIR_SHARE_PREFILL_TOKEN_US` (1…100000),
`DARKBLOOM_CBV2_FAIR_SHARE_SHORT_GRACE_US`, `DARKBLOOM_CBV2_FAIR_SHARE_SLICE_OVERHEAD_US`
(0…100000), `DARKBLOOM_CBV2_FAIR_SHARE_MAX_STALL_ROUNDS` (1…1000000).

`DARKBLOOM_QWEN4_GDN_PREFILL_SLIDE` and `DARKBLOOM_QWEN4_PREFILL_ROW_OWNED_ROUTE`
default on in the SDK. Each accepts `0`, `false`, `off` or `no` for rollback.

The seven QSA diagnostic settings stay out of the
service environment. GQA 8 de-padding, headpack score, pooled overlay and
SB20 accept only the canonical SDK-reviewed values and restoring spellings.
Runtime eligibility is separate. Testing a foreground setting does not qualify
it for service use. Checkpoint keys preserve exact process and slot values.

### Inkling 2 installed service

The LaunchAgent forwards the following nonempty values unchanged. Regenerate
and reload the service plist after changing or removing an override. The SDK
decides which models and verification paths are eligible.

- `DARKBLOOM_INKLING2_GATE_FEW`, `DARKBLOOM_INKLING2_CERTIFIED_VERIFY`,
  `DARKBLOOM_INKLING2_ROW_SKIP` and `DARKBLOOM_INKLING2_SIBLING_VERIFY`
  control the individual Inkling paths. Set a switch to `0` to disable it.
  `DARKBLOOM_INKLING2_SIBLING_VERIFY` is off by default on every chip since
  0.11.3: with the small drafter the second candidate could change a word, and
  without it the switch did nothing. `1` brings it back.
- `DARKBLOOM_INKLING2_POST_VERIFY_OVERLAP` and
  `DARKBLOOM_INKLING2_DSPARK_POST_VERIFY_SPEC` control overlap and DSpark
  speculation after verification. The shared MTP switches
  `DARKBLOOM_CBV2_MTP_CERTIFIED_VERIFY` and `DARKBLOOM_CBV2_MTP_POST_VERIFY_SPEC`
  can also affect other models. Each accepts `0` independently.
- `DARKBLOOM_INKLING2_MTP_CB_MB` specifies the MTP command-buffer limit in MiB.
  Remove the override to use the SDK default.
- `DARKBLOOM_PREWARM_ALL=0` disables extended prewarming. Supply prompt row
  counts as a comma-separated list, for example
  `DARKBLOOM_PREWARM_PROMPT_ROWS=64,512,2048`. `DARKBLOOM_TTFT_SHAPE_WARMUP=0`
  takes precedence over prewarm enablement.

`DARKBLOOM_INKLING2_DECODE_CB_OPS` defaults to 400 operations. A positive
integer sets the limit. Use `0` to restore MLX command-buffer defaults
independently of `DARKBLOOM_INKLING2_MTP_CB_OPS`. `off` resolves to 400.

`DARKBLOOM_INKLING2_BOUNDED_PREFILL=1` requests smaller asynchronous prefill
groups for eligible Inkling 2 Mini prompts. Use `0` to restore the previous
cadence. The SDK also accepts `true`, `on`, `yes` and `false`, `off`, `no`.
Nonblank `DARKBLOOM_INKLING2_PREFILL_EARLY_STRIDE`,
`DARKBLOOM_INKLING2_PREFILL_EARLY_FIRST` or `DARKBLOOM_INKLING2_PREFILL_CB_OPS`
overrides take precedence. The service forwards nonempty strings unchanged.
Regenerate and reload the service plist to apply changes or remove overrides.

## Kernel qualification overrides

For M5 Ultra selector trials, set exactly one of `DARKBLOOM_QWEN4_B3_SCORE3`,
`DARKBLOOM_QWEN4_B3_RANK3` or `DARKBLOOM_QWEN4_B3_ADAPTIVE_TOPK` to `1`.
Use `0` for a matched rollback. Remove competing selectors entirely, including
explicit zeros, before changing arms. For width-two verification, disable both
prefix caches and explicitly set `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS=5`,
`DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH=1` and `DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH=1`.
Leave the cohort row budget unset. Adaptive selection also requires
`DARKBLOOM_QWEN4_B3_LONG_TOPK=p4`, `DARKBLOOM_QWEN4_SPARSE_BATCH_OPT=all` and
`DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK=1`. Leave these overrides and deferred
multi-row GDN unset for narrow selector trials. Reinstall and reload after changes.

For expert down-projection and GDN trials, use the same explicit verification
cohort with both caches off. `DARKBLOOM_QWEN4_B3_EXPERT_DOWN` requires
`DARKBLOOM_QWEN4_B3_EXPERT_REUSE=1`. Set `DARKBLOOM_QWEN4_EXACT_SHARED_GATE=1`
and `DARKBLOOM_QWEN4_SINGLE_DEDUP_FRONT=1` for that recipe. Test
`DARKBLOOM_QWEN4_B3_GDN3` separately with `DARKBLOOM_QWEN4_GDN_W23_VEC=1`.
Both switches default off. Use exact `1` to enable and `0` to roll back with
the same verification settings. Remove the companion settings after the trial.

`DARKBLOOM_QWEN4_SKIP_FINAL_SUFFIX_MIRROR=0` restores automatic mirror admission
for the final warm suffix. Leave the master mirror override unset. Remove the
key or set `1` to allow skipping eligible suffixes. The service accepts only
exact `0` and `1`; regenerate and reload the plist after changing it.

Use a fresh service environment for each arm. `P3:gdn` selects repaired multirow replay, `P3:gdn-parent` keeps single-row deferral and `P3:gdn-off` disables deferral. Remove raw GDN overrides first. Keep other P3 variants separate. For either experimental prompt router supply `DARKBLOOM_QWEN4_EXACT_SHARED_GATE=1` and explicitly disable both prefix caches. The following explicit keys are forwarded verbatim; `0` disables the individual feature.

- `DARKBLOOM_GEMMA4_MTP_COLUMNS_AS_ROWS`
- `DARKBLOOM_GEMMA4_MTP_DRAFTER_FUSED`
- `DARKBLOOM_GEMMA4_MULTIROW_QMV`
- `DARKBLOOM_QWEN35_VISION_FAST_PATH`
- `DARKBLOOM_QWEN4_GDN_DEFERRED_STATE`
- `DARKBLOOM_QWEN4_GDN_MULTIROW_DEFERRED`
- `DARKBLOOM_QWEN4_GDN_PREFILL_WINDOW`
- `DARKBLOOM_QWEN4_GDN_PREWORK_SLIDING`
- `DARKBLOOM_QWEN4_METAL_KERNEL_CACHE`
- `DARKBLOOM_QWEN4_MOE_FLASHNEXT_FOLDS`
- `DARKBLOOM_QWEN4_MOE_PREFILL_GROUPED`
- `DARKBLOOM_QWEN4_MOE_PREFILL_ROW_ROUTER`
- `DARKBLOOM_QWEN4_PFMOE_ROUTER`
- `DARKBLOOM_QWEN4_QSA_SELECTOR_FORWARD`
- `DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT_VSTAGE`
- `DARKBLOOM_QWEN4_ROUTER_PREFILL`

`DARKBLOOM_PREFIX_CACHE_SSD_BATCH_LRU=0` restores a linear scan per eviction probe. Batch candidate reuse is on by default.

`DARKBLOOM_CBV2_DEADLINE_RETIRED_INFLIGHT=0` disables the SDK’s default recovery of finished in-flight rows during first-token deadline projection.

`DARKBLOOM_QWEN35_DECODE_INTERLEAVE=0` removes the default four decode steps between mixed prompt chunks on Qwen 3.5. Qwen4 retains its own policy.

Complete checkpoints default to 12 GiB on Macs with at least 256 GiB. `DARKBLOOM_PREFIX_CACHE_SSD_CHECKPOINT_MAX_STAGE_MB=7168` restores 7 GiB and takes precedence over the general stage limit and the elevated 16 GiB setting. Attention staging is unchanged.

`DARKBLOOM_NATIVE_CHECKPOINT_DEFAULTS=0` restores global checkpoint precision for the qualified GLM, GPT-OSS and Bonsai artifacts. Explicit per-model settings still win.

`DARKBLOOM_DOWNLOAD_SEGMENTS` defaults to 4 ranges per eligible large file (16 connections total). Set `1` to use a single stream per file. The full digest is required before promotion.

`DARKBLOOM_QWEN35_PAGED_BANK=0` restores SSD-only storage for the Qwen3.5-9B paged recurrent tier. Its default bank uses at most one quarter of the grant, capped at 4 GiB. Explicit memory disablement wins.

`DARKBLOOM_GLM_GPU_LIMIT_KV=0` removes the default GPU limit on GLM-5.3-Flash KV grants. Physical-memory and activation reserves still apply.

`DARKBLOOM_PROFILE_MTP_INELIGIBLE=0` omits the default `engine.mtp_ineligible` gate flags from request profiles. Requires SDK #510.

`DARKBLOOM_CBV2_CANONICAL_PREFILL=0` disables automatic template-derived prefill cells (up to 512 tokens by default). `DARKBLOOM_CBV2_CANONICAL_PREFILL_GRID` selects a multiple of 128 within the scheduler limits. `DARKBLOOM_CBV2_CANONICAL_BOUNDARIES` (`OPEN;CLOSE[|CLOSE…]`, each a comma-separated token ID list) replaces the message-boundary rule a slot reads from its chat template, only while the grid is on; a malformed value is ignored. It is not forwarded to the LaunchAgent: foreground and local runs only (`LaunchAgent.unforwardedEnvKeyGroups`, engineering control). Fixed grids, Qwen4 and mismatches decline. Requires SDK #396.

`DARKBLOOM_CBV2_TURN_CONTINUATION=0` disables idle continuation after eligible scoped text replies. Requires canonical cells and a prefix tier. An explicit numeric grid can run without a template rule; supplied rules must agree with the template.

`DARKBLOOM_PREFIX_CACHE_SSD_COMPRESSION=0` writes raw complete checkpoints. The default `lz4` excludes MiMo. Readers accept either encoding regardless of the write setting.

`DARKBLOOM_PREFIX_CACHE_SSD_UTILITY_RETENTION=0` restores LRU. By default, eligible complete checkpoints outside MiMo receive credit for measured prefill savings per byte after adoption.

`DARKBLOOM_CBV2_ELASTIC_WINDOW=0` disables elastic window backing on Gemma 4 and GPT-OSS. Requires SDK #296 and #300.

Gemma tensor-parallel checks use `--mtp-depth` with an assistant directory; omit both for plain decode. Pair diagnostics are separate from local stream qualification.

`DARKBLOOM_GEMMA_TP_ASSISTANT=0` disables assistant selection for approved Gemma tensor-parallel pairs. Selection requires an explicit qualified artifact declaration. No new declaration is supplied.

`DARKBLOOM_GEMMA4_REQUEST_PROBE` sets how exact native Gemma QAT picks its draft depth. With the probe, a request starts at depth 2 and adapts within the chip's verification envelope, by its own acceptance and the measured time of a round, so its sampled text can differ between runs. The probe is on unless the value is exactly `0`, which restores the chip's policy without a probe: on M5 Ultra a lone request then drafts two tokens every round (`DARKBLOOM_GEMMA_MTP_TWO_DRAFTS`). Forwarded to the LaunchAgent. Requires SDK #386.

`DARKBLOOM_GEMMA4_PREFILL_LAST_QUERY`, `DARKBLOOM_CBV2_PAGED_LAST_QUERY`: For exact Gemma last-query prefill, set either switch to `0` to restore full queries. SDK #485 checks layer and cache eligibility.

`DARKBLOOM_GEMMA4_FUSED_QKV`: Set to `0` for separate Gemma projections. SDK #499 defaults to fused projections when supported.

`DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_MAX_ROWS`: SDK #504 defaults to 32 compiled rows; `16` restores the earlier ceiling. This does not raise the serving concurrency limit.

`DARKBLOOM_VISION_FEATURE_CACHE=0` disables memory-only Gemma image feature reuse. It requires a coordinator vision scope, an authenticated cache scope, and a matching image and processor in the same slot.

`DARKBLOOM_SSD_FIRST_SIGHT=0` ignores speculative checkpoint hints. Requires coordinator demand, eligible unseeded requests, a separate allowance and the ordinary root budget. Compressed speculative writes reserve the serialized upper bound.

`DARKBLOOM_CBV2_SELECTIVE_KV=0` restores dense controls. Eligible singleton contiguous Gemma 4 and GPT-OSS teacher-forced benchmarks default to `full` (SDK #295 retains every key). Serving stays dense; lossy modes are rejected. Compare both reports with `scripts/benchmarks/compare_selective_kv.py` before qualification.

`DARKBLOOM_MTP_STATEFUL_PREFIX_GUARD=0` restores previous attention prefix behavior for stateful drafters without checkpoint restoration. DFlash block verification and SDCM remain unavailable pending qualified SDK support; the switch cannot enable them.

### Planned moves

Set `DARKBLOOM_PLANNED_RECONNECT=0` to restore the fleet delay for `1012 planned move`.

Set `DARKBLOOM_CLUSTER_OWNER_APPROVAL=0` to disable owner requests and keep the public approval list.

### Request resume, usage history and slot review

Each of these is on unless set to exactly `0`, and is forwarded to the LaunchAgent.

`DARKBLOOM_REQUEST_RESUME=0` omits the capability from `register` and cancels a request when its coordinator connection drops ([request resume v1](protocol-messages.md#request-resume-v1); `provider-swift/Sources/ProviderCore/Coordinator/RequestResume.swift` (`RequestResume.enabled`)).

`DARKBLOOM_USAGE_SQLITE=0` writes usage history as JSON snapshots instead of the SQLite journal; restart the provider after changing it, and existing SQLite history stays readable ([SSD KV cache reference](ssd-kv-cache.md); `provider-swift/Sources/ProviderCore/Service/ProviderUsageHistory.swift` (`ProviderUsageHistory.sqliteKey`)).

`DARKBLOOM_MODEL_SLOT_REVIEW=0` skips the interactive `start` picker's resident-model review; noninteractive starts always skip it ([quickstart](../provider/quickstart.md#reviewing-resident-models); `provider-swift/Sources/darkbloom/ModelSlotPolicy.swift` (`ModelSlotPolicy.enabled`)).

## Local discovery and rollback

`darkbloom models list --lm-studio` reads loaded models from `127.0.0.1:1234` without following redirects or registering them. Set `DARKBLOOM_LM_STUDIO_DISCOVERY=0` to disable discovery. `DARKBLOOM_DESKTOP_EXTENDED_ACTIONS=0` disables extended desktop actions. For Muse, `DARKBLOOM_LOCAL_CATALOG=0` restores the stricter local capability check and `DARKBLOOM_MUSE_GLIMMER=0` disables admission. Neither setting authorizes a local-only model for network service.
