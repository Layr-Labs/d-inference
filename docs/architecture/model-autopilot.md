# Provider Autopilot

> Last updated: 2026-12-28

Provider Autopilot offers an external controller the models of a Mac whose
operator saved Autopilot consent: the saved selection plus every verified
catalog build in the local cache. Unless the operator turns downloads off, a
controller can grow that set by downloading catalog builds on the operator's
behalf, within the operator's optional limits. Interest or shadow enrollment does not authorize live control, higher
earnings or relaxed memory limits.

## Mechanism

Before unloading each victim for a replacement, the provider rechecks the
target. An unadvertised target needs an inventory entry with a weight hash,
no recorded self-test failure and no retirement in progress. If that check
fails, the provider rejects the replacement before unloading the next model.
The subsequent load still requires its own memory admission.

`ModelAutopilotSettings` in
`provider-swift/Sources/ProviderCore/Autopilot/ModelAutopilotSettings.swift`
owns consent and the persisted selection. Ordinary startup selection remains
separate. The provider publishes typed snapshots, validates control leases and
rechecks actual work, pins, inventory and memory before changing residency.
`darkbloom autopilot enable` and `autopilot models` enroll through that startup
selector by running `darkbloom start --autopilot` inside themselves
(`Autopilot/AutopilotEnrollmentCommands.swift`), with a plain look
(`DarkbloomCommandLook.runNested`): in a terminal, that inner `start` draws no
Darkbloom mark of its own. Autopilot is for the Darkbloom network: a plain
interactive `darkbloom start` asks for consent only when it serves the Darkbloom
network alone; its prompt also says that, while enrolled, Autopilot downloads
catalog models for the operator (on by default, keeping
`AutopilotDiskGuard.defaultReserveGiB` of disk free) and names
`darkbloom autopilot downloads disable`. Both, me first never asks and keeps the saved answer
(`Start.resolveAutopilotChoice`,
`provider-swift/Sources/darkbloom/Start/StartCommand+Autopilot.swift`). Only me
has no Autopilot (`start --autopilot` is refused for it) and leaves the saved
answer as it is. An ordinary start with saved consent verifies the recorded
inventory without changing it (`Start.verifiedAutopilotInventory`): a recorded
build that is on disk and eligible but whose write lease another process holds
at that moment (`SelectedModelBusy`, for example an Autopilot download in
progress) is named and kept, and the start goes on while another recorded build
verified; the serving process hashes it again when it starts
(`attachWeightHashes`), and only a hashed build joins the Autopilot set. A build
that fails its check, a missing or ineligible build, or none verified, fails
the start. A check that ends for lack of free disk space
(`ModelCatalogError.insufficientDiskSpace`) counts as a failed check; where only
the class of a catalog failure is shown, it reads `catalog error`.

| Responsibility | Provider source |
|---|---|
| Control lifecycle, expiry and clearing | `provider-swift/Sources/ProviderCore/Autopilot/ProviderLoop+AutopilotControl.swift` |
| The Autopilot model set and its eligibility rules | `provider-swift/Sources/ProviderCore/Autopilot/AutopilotModelSet.swift`, `ProviderLoop+AutopilotModelSet.swift` and `AutopilotStartInventory.swift` in the same directory |
| Downloads on the operator's behalf | `provider-swift/Sources/ProviderCore/Autopilot/AutopilotDownload.swift`, `ProviderLoop+AutopilotDownload.swift` and `AutopilotDownloadLedger.swift` in the same directory |
| Command policy and terminal results | `provider-swift/Sources/ProviderCore/Autopilot/ProviderLoop+Autopilot.swift`, `ModelAutopilotPolicy.swift` in the same directory |
| Cached target preparation and ordinary load safeguards | `provider-swift/Sources/ProviderCore/Autopilot/ProviderLoop+AutopilotInventory.swift` |
| Adoption and placement holds after an operation | `provider-swift/Sources/ProviderCore/Autopilot/ProviderLoop+AutopilotPlacement.swift` |
| Busy reasons | `provider-swift/Sources/ProviderCore/Autopilot/ProviderLoop+AutopilotBusy.swift` |
| Stuck-transition watchdog | `provider-swift/Sources/ProviderCore/Autopilot/TransitionWatchdog.swift`, `ProviderLoop+TransitionWatchdog.swift` in the same directory |
| Load-time history | `provider-swift/Sources/ProviderCore/Autopilot/ModelAutopilotHistory.swift` |

Failed or expired control cannot manufacture ownership of accepted work.
Cancellation, disconnect and shutdown must preserve native retirement and
restore ordinary serving eligibility only through the existing lifecycle.
Files already on disk are not evidence that a model can load safely.

A control-only cluster member never participates, whatever consent its saved
configuration records: `autopilotConsented` is false in that role, so it
advertises no participation and downloads nothing on the operator's behalf
(`autopilotDownloadsEnabled`), and `consumeClusterMemberEvent` drops a control
lease or command that arrives anyway. The coordinator does not send one either;
that guard is in `Layr-Labs/darkbloom-platform`.

## The Autopilot model set

Release providers exclude Flash-Next from inventory and pending verification
unless [its switch](../reference/configuration.md#flash-next) is on, the Mac is
an Ultra with at least 192 GB and the full resident quote
fits its [load budget](../provider/hardware-requirements.md#qwen4-learned-table-offload).
A quote with SSD-offloaded bytes is ineligible even on a qualifying Ultra.

With saved consent, every Autopilot gate uses one set, reported as
`selected_models`: the persisted selection plus every verified catalog build in
the local cache that this Mac can run (`autopilotModelSet`,
`autopilotSetAllows`). The policy target and victim checks, serving
(`autopilotAllowsModel`), inventory restoration, adoption, holds and the
registration inventory all read it. No consent step, prompt or revision change
widens it; the saved opt-in is the gate. Without consent, or on a
`private_only` Mac, the report is the persisted list exactly as before.

A cached build of the start scan qualifies under the opt-in picker's
default-selection rules (`AutopilotBuildEligibility`): an active catalog build,
the catalog RAM floor and runtime capabilities met, a supported engine family, a
footprint inside the load budget, and a reportable ID (1 to 256 bytes of visible
ASCII). It is verified when its weight hash is the catalog's current
`weight_hash` (or the manifest aggregate), rather than by a second manifest
read (`AutopilotStartInventory`). Start time does not grow with the cache:
`runForeground` hashes only the persisted selection and the ordinary builds, as
before, and the provider hashes the other candidates one at a time after
registration (`startAutopilotCandidateVerification`). Pins stay a subset of the
persisted selection, so they are a subset of the set.

| Event | Effect on the set |
|---|---|
| Daemon start with the catalog | The persisted selection and verified ordinary builds join at once; every other verified current catalog build joins after its background hash |
| Daemon start without the catalog | A build recorded in `autopilot-downloads.json` joins while its bytes still hash to the recorded value |
| Next scheduled window | Builds verified at start or by the previous window's provider stay while their bytes are unchanged (`ScheduledWindowSelection`, `autopilotCachedBuildHashes`) |
| Consent revoked at runtime | Cached builds outside the persisted selection leave, unless resident or advertised (`dropAutopilotCachedBuildsWithoutConsent`) |
| A verified Autopilot download | Joins, persisted in the ledger |
| An ordinary prefetch verifies a build | Joins with its advertisement (`publishVerifiedPrefetch`) |
| The operator's own `darkbloom models download` completes while the provider runs | Joins within about a minute, as a restart would: the start rule's catalog test and the same background hash (`rescanAutopilotOperatorDownloads`). Never a build this process downloaded (`ModelRevisionsPublishedInProcess`), a build without the downloader's revision receipt (partial, stalled or failed), a recorded Autopilot download, or without the start catalog. Off with `[backend.autopilot_downloads] join_operator_downloads = false` |
| A build is superseded or its files disappear | Leaves (`dropAdvertisedBuild`; `sweepAutopilotCachedBuilds`, once a minute, never for a saved, resident, loading or ordinary build) |

The union is capped at 256 IDs, persisted selection first, because the
coordinator fences a machine whose report exceeds its bounds; a build joins
only as a member or while there is room (`autopilotSetHasRoom`), so no member
is ever pushed out. Changes never
touch the consent `revision`, so a live lease or accepted operation stays
valid. The coordinator learns inventory metadata (`ModelInfo`) only from
`register.autopilot_inventory`: a build added at runtime appears in the next
heartbeat's `selected_models`, and the provider re-registers once
(`refreshAutopilotInventoryRegistration`, a planned reconnect) on the first
capacity tick with no busy reason, no operation, no live lease, no running or
queued download and the background verification finished. A registration made
for any other reason also ends the wait (`registeredAutopilotInventoryIDs`).
After `autopilotInventoryRegistrationMaxWait` (10 minutes), in-flight work and a
live lease no longer defer it. The planned reconnect then closes admission, lets
accepted work finish, and reconnects; it never cancels accepted work. An
operation, every other busy reason, a download and the verification still
defer it. `models_update` cannot carry the build: the coordinator would make it
ordinary and publicly routable.

## Downloads on the operator's behalf

Downloads are on by default for a Mac with saved consent
(`autopilotDownloadsEnabled`). The operator can limit them or turn them off in
provider configuration (`[backend.autopilot_downloads]`,
`AutopilotDownloadSettings`), for example with `darkbloom autopilot downloads
enable --max-storage-gb N` or `darkbloom autopilot downloads disable`. They are
not part of the consent record: turning them on or off or changing a limit
never changes the consent `revision` or a lease, and the running provider
applies the change at its next policy refresh (`refreshAutopilotSettings`).

| Key | Default | Meaning |
|---|---|---|
| `enabled` | `true` (table or key absent) | Allow downloads |
| `max_storage_gb` | absent: no cap | GiB the builds Autopilot downloaded may use together |
| `max_models` | absent: no cap | Builds Autopilot may have downloaded at once |
| `reserve_gb` | absent: `AutopilotDiskGuard.defaultReserveGiB = 50` | GiB of free disk a download must leave on the model cache volume |

With saved consent and downloads on, a `prefetch_model` for a build outside
ordinary serving is a download into the set (`handleAutopilotDownloadRequest`),
even under a live lease, so it is never advertised or sent in `models_update`.
It reuses the ordinary resumable, manifest-verified prefetch on a separate
prefetch coordinator (`autopilotDownloadCoordinator`), replies `started`,
`downloading` and a terminal `verified` or `failed`, and never advertises,
loads or deletes anything; a later Autopilot operation may load the build.
Serving is never fenced for a download. Without consent or with downloads off,
any prefetch outside ordinary serving is refused `model_not_selected` and never
takes the ordinary path.

Usage counts the builds Autopilot downloaded that are still on disk
(`AutopilotDownloadLedger.usage`); deleting one frees its share. The budget
(`AutopilotDownloadBudget`) is reported as `download_storage` and checked
before and during each download:

| Step | Check | Refusal (`AutopilotDownloadRefusal`) |
|---|---|---|
| Request | Autopilot not paused | `autopilot_paused` |
| Request | Reportable ID, runtime capabilities | `model_not_supported` |
| Request | Below `max_models`; below `max_storage_gb` (a member re-verifies without counting) | `model_limit_reached`, `storage_limit_reached` |
| Download task | Catalog and manifest fetched | `catalog_unavailable` |
| Download task | Active catalog build with a manifest, RAM floor, capabilities | `model_not_supported` |
| Download task | The build's size within `max_storage_gb` | `storage_limit_reached` |
| Download task | Free space minus the download keeps the reserve (unknown free space refuses) | `insufficient_disk` |
| Download task | Transfer and verification | `download_failed` |
| Publication | Scan and weight hash; not loaded meanwhile | `download_failed` |
| Publication | Supported family, load budget, these bytes not refused by a self-test, room in the set | `model_not_supported` |
| Publication | Consent still saved and not paused | `model_not_selected`, `autopilot_paused` |

A member with a verified hash answers `verified` without a download while it is
loaded, or its files are present and it has neither failed a self-test nor begun
retiring. Different bytes from a build that failed its self-test are a new build
and clear the record, as in ordinary publication. A verified download is
recorded in `autopilot-downloads.json` beside the config
(`AutopilotDownloadLedger`: model, weight hash, size, time; owner-only), so a
restart keeps it, its size counts against the cap, and a future cleanup can
tell it from the operator's own downloads. A download already verified when the
operator turns downloads off still joins the set, like any verified cached
build.

## Placements after an operation

A coordinator may grant a live lease only for one operation. A succeeded
operation's placement then outlives that lease in two per-model forms, recorded
by `recordAutopilotPlacement` before the command releases ownership:

| Placement | Recorded when | Effect | Ends when |
|---|---|---|---|
| Adoption | The target is cached inventory: in the Autopilot set, outside ordinary serving | `autopilotServesModel` admits it to network, local and `load_model` serving without a lease; `withdrawInactiveAutopilotModels` keeps it advertised | The slot leaves residency for any reason; consent is revoked, Autopilot disabled or the model leaves the Autopilot set; a failed self-test, retirement or unverifiable weight hash; selected-model recovery releases it after its hold (below); shutdown |
| Hold | The command carries `hold_seconds` above zero | LRU eviction (`evictableModelSlots`) and idle unload skip the slot until expiry; afterwards the idle timeout restarts at the expiry; `free_for_load_gb` gives its weights no reclaim credit | Expiry; any end of the adoption basis above; the model stops being advertised; an operation unloads it |

`reconcileAutopilotPlacements` enforces the end conditions before every snapshot
and when an unload removes a slot (including Nemotron Super retirement in
`finishNemotronSuperRetirement`), then withdraws inactive inventory. Even while
a live control lease is active (`modelAutopilotEnabled`), `withdrawInactiveAutopilotModels`
drops any non-ordinary inventory entry without a resident slot (`modelSlots[id] == nil`)
that is neither the active command's `load_model_id` nor awaiting startup
relaunch settlement, preventing unloaded or failed-load targets from leaking in
`advertisedModels` (which would disable warm-direct WorkFIFO and inflate
`resolvedActivationReserveBytes`); failed-target cleanup and `clearAutopilotControl`
relax the activation reserve and regrow survivors (`relaxAutopilotReserveAfterWithdrawal`).
During an active Autopilot command (`autopilotCommand != nil`), the provider
reports `load_transition_active: true`, sends an immediate swap-start event
heartbeat (`sendEventHeartbeat`, with `isUrgentAvailabilityEdge` bypassing the
heartbeat throttle on `reloading`/`crashed` entry, slot removal, and both
`loadTransitionActive` edges), fences warm-direct WorkFIFO admission and
short-circuits arriving network requests before NaCl decryption, and pauses
surviving slots' `IdleResidencyHeartbeat` keepalives until the swap or load
finishes (`syncIdleResidencyHeartbeatSuppression`). Under early donor terminal
(`DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION`), `autopilotBusyReasons`
also treats any slot with pending post-terminal publication retirement
(`EngineV2Bridge.hasPendingPublicationRetirement`) as `inflight_work` so an
Autopilot command never races a fresh checkpoint write or un-released KV budget.
Adoption grants serving only. Verified publication, desired-build and revision
changes still need the ordinary selection or a live lease
(`autopilotAllowsModel`); a prefetch outside them is a download into the set. A
local pause, a pending inventory refresh or a new consent revision that keeps
the model in the set does not end an adoption. A later
operation's `hold_seconds` replaces the target's earlier hold; an absent or zero
value leaves it. Placements live in memory: a provider restart restores the
operator's ordinary selection and idle policy.

An operation's `exclude_seconds` works the other way round, and survives a
restart (`ProviderLoop+AutopilotExclusions`, `AutopilotExclusions`). After each
victim's unload, that model is kept off the Mac until the expiry, at most a day
ahead: the selected-model recovery skips it, the next start's preload plan drops
it, `load_model` and `prefetch_model` are refused (`model_excluded`), and a
network request that would cold-load it is refused before acceptance as
`capacity_busy`. Every model list sent to the coordinator leaves it out while it
is not resident (`AutopilotExclusionFilter`), and the capacity tick lists it
again with `models_update` when the exclusion ends. A later operation that loads
it clears it: the newest explicit command wins. An exclusion applies only under
saved consent while Autopilot is not paused, never to an operator pin, the
`model` pin or a `preload_models` entry; a pause or withdrawn consent clears
them all, and `darkbloom autopilot clear-exclusion <model> | --all` clears them
locally (`darkbloom autopilot status` lists them). The owner's local requests
are never refused. They live in `autopilot-exclusions.json` beside
`loaded-models.json`: owner-only, replaced atomically, never through a link, and
changed only by a read-modify-write under a lock, by the provider and the
command alike. An unreadable file reads as no exclusions.

Neither form is machine-level control. The idle timer keeps running, other
models keep their ordinary idle and eviction policy, and cold loads into free
memory proceed. A load that would have to evict a held slot fails with the
existing transient slot or insufficient-memory refusal, which names each
resident model the load could not evict and why
(`Not evictable: <model> (<GB>: Autopilot hold until <UTC>; adopted by Autopilot
outside the selected models)`, `ProviderLoop.evictionExclusions`). Eviction
exclusion summaries and selected-model recovery blockers report active serving
without exposing remote per-model request counts in `daemon-state.json`.
`darkbloom status` prints the placements with each hold's expiry and the models
served outside the saved `enabled_models`; `darkbloom autopilot status` prints
`Adopted` and `Held` lines.

An adoption, unlike a hold, now survives a restart (`ProviderLoop+AutopilotRelaunch`,
`AutopilotPlacementRecord`). A succeeded operation records its target as
`placed` in `autopilot-placements.json` beside `loaded-models.json` (owner-only,
replaced atomically, never through a link, changed under a lock); the entry is
dropped when the model unloads or its adoption ends, so a model the operator
loads is never `placed`. The next start keeps a persisted model that is
`placed`, when it still meets every basis: saved consent, not paused, no
operator `preload_models` list, in the Autopilot set and not ordinary, not
excluded, eligible, and a build hashed at this start whose files have not
changed since. Kept models load last, into whatever room the operator's own
models leave (the preloader never evicts); each is listed only in the Autopilot
inventory, never as ordinary, and is adopted once resident with its live hash
equal to the start hash, else withdrawn and unloaded. The first start that finds
no record at all (the update from a release that never wrote one) keeps, once,
as `bridge`, each persisted model meeting the same basis that the previous run
reported as Autopilot's: listed in `autopilot_state.adopted_models` or
`held_models` (an older writer's `autopilot`) of the `daemon-state.json` it
left, read at the top of `run()` before this
process writes that file (`captureAutopilotPriorOwned`; only those two fields,
by their on-disk keys, so an earlier schema still reads). A model whose owner
is unknown (no file, an unreadable one, or neither field) is the operator's and
is not kept. A bridge entry that no succeeded operation confirms within 24 h is
un-adopted, withdrawn and unloaded. An unreadable record keeps nothing. The
record is written at every start, so a missing file means a start that never
wrote one.

Selected-model recovery ([load gate](hardware-support.md#load-gate-modelloadadmission))
queues every selected model an operation that loads a target unloads, as it
leaves residency (`noteSelectedModelUnloaded`): after the operation, whether it
succeeded or failed, the model loads again once it fits. An unload-only
operation queues nothing. Recovery treats an adoption like any model outside
the selection that no request can load back: it may unload an adopted slot
that has no unexpired hold or request in flight and that meets the victim
rules an operation obeys (`selectedModelRecoveryVictimWait`): resident
`min_dwell_seconds`, no unexpired per-model lease, and idle, measured from the
hold's expiry when one ended, for the longer of two minutes and
`min_idle_seconds`. That ends the adoption as any unload does, so the evicted
model cannot reload over the selected one. It never evicts the ordinary
selection, including a stale start selection, an Autopilot pin or an advertised
model a request could load straight back (`isProtectedFromRecoveryEviction`),
never touches a held slot, and waits while a live lease or a pause manages
residency, or while the owner uses the Mac under me first. A recovery attempt is busy as `preload`, so an operation is refused
while it evicts or loads. An [add-on hold](addon-hold.md) pauses recovery like
any drain and cancels an attempt in progress, as it cancels coordinator
preloads (`enterAddonHold`). The policy refresh also re-reads `enabled_models`,
which the recovery uses only to stop retrying a model the saved filter dropped
and to name a model that stays in the running daemon's selection until a
restart.

The operator's selection outranks a placement outside it once the placement's
hold is over (policy pending owner review,
`ProviderLoop+SelectedModelPlacementPolicy.swift`). When an adopted, unheld
target keeps a waiting selected model out only because it serves Darkbloom
requests, recovery releases the adoption ten minutes after the later of its
hold's expiry (when it had a hold) and the moment the selected model began
waiting, and never before the target's `min_dwell_seconds` or per-model lease
ends (`adoptionReleaseTime`, `adoptionReleaseDelay`), and only if evicting it
would make the room. The released model is withdrawn and refuses new requests
as `model_not_selected`; its requests in flight finish, and a later check
evicts it without waiting for the idle threshold: the check 15 seconds after
the release, or, while its requests still run, the first backoff check after
they finish (up to 10 minutes later). An unexpired hold, a model in the
ordinary selection, an Autopilot pin and a model a local request is using (the
owner's, with or without me first, or the startup self-test) are never
released. The selected model's own `min_dwell_seconds` then protects it from
an operation's victim list as for any resident model.

## Busy reasons and stalled transitions

`autopilotBusyReasons` names every condition behind `provider_busy`. It is empty
exactly when the operation policy's busy input is false. A `provider_busy`
status carries the first reason as `detail`, and consented snapshots report the
reasons and their age ([protocol](../reference/protocol-messages.md#model_autopilot-state)).
While a local add-on holds the Mac the reason is `addon_hold`, reported instead
of `draining` for the drain the hold owns; operations are refused until the
[hold](addon-hold.md) ends. While the [owner pause](owner-pause.md) holds
Darkbloom work the reason is `draining`, so a command racing its heartbeat is
refused and cannot evict the model the owner is using.

`superviseTransitions` runs on the capacity tick while consent is saved. It ages
each occurrence of a bounded transition (`ModelAutopilotTransition.stallBound`).
Each load, startup candidate, advertisement and model switch is its own
occurrence (`TransitionGenerations`), so a retry that starts between two ticks
does not inherit the previous age. The capacity monitor starts only after the
startup preload gate, but a startup candidate is aged from when it began
(`markStartupPreloadReached`): one that has already outlived its bound stalls at
the first observation. The watchdog never runs during the gate itself.

| Transition | Bound | On stall |
|---|---|---|
| `autopilot_operation` | 600 s | Cancel the operation; it fails as `transition_stalled`, records no lease or placement, and keeps any unload or load that completed after the cancellation |
| `startup_preload` (per candidate) | 600 s | Stop the driver before its next candidate |
| `preload` (per coordinator `load_model`) | 600 s | Answer `failed` with `transition_stalled` and stop tracking the task |
| `model_loading`, `model_advertisement`, `model_switch` | 600 s | Report only |
| `reslice`, `reconnect_after_retirement` | 300 s | Report only |

Every stall increments `transition_stalls` and logs `transition_stalled`. Only
an operation is interrupted: it excludes every other load and admission, and its
own failure path releases its flags and pending-load reservation. A preload or
the startup driver can own a load that other requests wait on, and cancelling it
would fail those requests and discard a slow but healthy load. The watchdog
therefore answers the coordinator and lets a new `load_model` start afresh, or
stops the driver at its next candidate, and the current step finishes normally.

## Invariants

1. Consent off reports no placement, busy, watchdog, planning or capability fields,
   reports the persisted `selected_models` exactly, records no placement and
   downloads nothing; serving and residency are unchanged
   (`ProviderLoop.publishModelAutopilotSnapshot`, `superviseTransitions`,
   `handlePrefetchModelRequest`).
2. Only a succeeded operation's resident target is adopted or held
   (`recordAutopilotPlacement`).
3. No placement outlives consent, selection, residency or a verified build: a
   live weight hash (`liveModelHashes`, cleared by `markWeightHashUnavailable`)
   and no failed self-test. This applies to holds on ordinary models too
   (`reconcileAutopilotPlacements`).
4. An expired hold protects nothing (`autopilotHoldsModel`).
5. The watchdog clears no load, admission, drain or reconnect flag and
   interrupts nothing but a stalled operation; untracking a preload removes only
   the coordinator's handle. An owner that may still allocate memory keeps its
   fence (`resolveStalledTransition`).
6. `provider_busy` reasons are exactly the policy's busy conditions
   (`autopilotBusyReasons`).
7. The set holds at most 256 IDs, keeps the whole persisted selection, adds
   only reportable verified catalog builds and never changes the consent
   `revision` (`AutopilotModelSet.effective`, `AutopilotStartInventory`).
8. A download never advertises, loads or deletes a build and never fences
   serving; every refusal is a closed code (`AutopilotDownloadRefusal`,
   `publishAutopilotDownload`).
9. Without saved consent, or with downloads turned off, there is no download, no
   `inventory_downloads` capability and no `download_storage`
   (`autopilotDownloadsEnabled`, `handlePrefetchModelRequest`).
10. Without Autopilot, coordinator `load_model`, `prefetch_model` and desired
    builds stay inside the
    [operator filter](../reference/configuration.md#provider-model-selection), and
    a selected build's alias successor becomes ordinary only inside it, with or
    without consent (`autopilotAllowsModel`, `operatorFilterAllows`). Consented
    downloads and operations keep their own gates.
11. Selected-model recovery never evicts a selected, pinned, held or busy model
    or one a request could load straight back, and evicts a model that still
    serves only within an operation's victim rules
    (`isProtectedFromRecoveryEviction`, `selectedModelRecoveryVictimWait`).
12. Neither an operation nor the selected-model recovery unloads anything for a
    model this process's shipping profile refuses to load: both refuse first
    (`autopilotRejection`, `attemptSelectedModelRecovery`,
    `shippingProfileRefuses`).
13. A consented snapshot says `plannable: false`, with `unplannable_reason`,
    exactly while a shipping profile limits this process's loads, and never
    sends `plannable: true` (`autopilotPlannable`,
    `attachAutopilotProviderReport`).

## Failure modes

- A wedged native load or bridge shutdown ignores cancellation. Its flags stay
  set and keep refusing operations; the stall is reported, not cleared.
- Deliberate retentions (unproven GLM or MiMo native work, a failed revision
  restore, a timed-out lifecycle drain) stay busy until their own recovery or a
  restart. `native_memory_retained`, `revision_update` and `draining` name them.
- A restart drops adoptions and holds. Startup preload skips unadvertised
  inventory, so adopted inventory is not reloaded; the operator's ordinary
  selection and idle policy apply.
- An unload by an Autopilot command or by the retired-build cleanup is recorded
  with its cause (`autopilot`, `superseded_build`) in the daemon state's
  `recent_unloads` for `darkbloom status` (`Last unloaded:`), and writes one
  public notice line that names the cause only (`noteResidencyUnload`).
- A restart also drops the selected-model recovery queue, which lives in
  memory. Only the startup preload rebuilds it, from the selected models it
  skips or fails to load for memory or a slot: with `startup_preload = false`,
  or a nonempty `preload_models` that omits a model, a model that waited before
  the restart is not queued again and loads on request.
- A saved `enabled_models` edit reaches the running selection only through a
  restart or a committed `switch`; until then the old selection keeps serving,
  recovery never evicts it, and `darkbloom status` prints `Configuration change
  needs a restart to apply` (`enabled_models_at_start`,
  `enabled_models_at_last_switch`).
- A process that applied the Qwen4-35B-A3B shipping profile at start for that
  model alone loads no other model. An operation whose target the profile refuses fails with
  `model_load_refused_profile` (`ShippingProfileLoadRefusal.code`) before it
  takes residency, so no `started`, no victim unloaded, nothing published,
  reserved or hashed, and the A3B keeps serving (`autopilotRejection`; the load
  guard in `ensureModelLoaded` stays behind it). An operation for the A3B, or
  another ID of its build, runs. With consent, the snapshot reports
  `plannable: false` and `unplannable_reason: shipping_profile` meanwhile
  (`autopilotPlannable`, `attachAutopilotProviderReport`), so the coordinator
  places no other model there and still plans commands for the A3B; `enabled`
  and `consent_enabled` keep their meaning
  ([protocol](../reference/protocol-messages.md#model_autopilot-state)). A start
  with saved consent applies only the
  [shared form](../reference/configuration.md#shared-form-beside-other-models),
  which limits no placement and reports no `plannable`
  (`SDKFeatureDefaults.shippingProfileRefusal`); consent granted to an already
  profiled process meets this refusal until the next start.
- A failed operation reports its closed code in `error`
  (`ProviderLoop.statusErrorCode`), including a code its load path throws as an
  `InferenceError` (`provider_draining`, `expired_command`, `model_not_selected`,
  `model_not_cached`, `model_inventory_changed`, `autopilot_activation_reserve`):
  `InferenceError` has no description of its own. Any other failure reports its
  description, which the coordinator reads as a provider error.
- A healthy operation slower than its bound is cancelled and can be retried. A
  slow preload is answered as failed even if it later warms the model, which then
  appears in heartbeats; the startup preload skips its remaining models.
- An unreachable catalog at start leaves only the persisted selection and the
  recorded downloads in the set until the next start.
- A start with saved consent that cannot validate every enrolled model refuses
  and names each such model with one reason: not downloaded on this Mac, not
  offered by the network catalog now (absent, inactive, or a 404 / 410 manifest),
  not runnable on this Mac, an older build, failed verification, could not be
  checked now (retry), or held by another download or update. The persisted
  selection is unchanged and nothing is deselected; `darkbloom autopilot models`
  is the explicit refresh. An unreadable catalog refuses as temporary. No error
  text, path or URL is printed (`AutopilotInventoryRefusal`).
- The running provider tells an operator's download from its own only within
  one process: `ModelRevisionsPublishedInProcess` lives in memory. At the next
  daemon start every cached current catalog build is a candidate again under the
  start rule, whoever downloaded it, exactly as before.
- Until the provider re-registers, a coordinator sees a newly downloaded build
  only as an ID in `selected_models`; operations on it are refused as not
  cached. A provider that is never idle at a capacity tick waits at most
  `autopilotInventoryRegistrationMaxWait`.
- A build at the 256-ID bound downloads but stays out of the set and its
  download reports `model_not_supported`.
- A re-registration closes admission briefly, like any planned reconnect, and
  fails coordinator-side operations queued for that machine; it waits for an
  idle tick, or for the end of the bounded wait, and happens once per batch of
  new builds. After the bounded wait it also ends a live lease, as any
  reconnect does.

## External Policy

Machine selection, demand planning, rewards, accounting and rollout controls
belong to [platform Autopilot](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/model-autopilot.md).
Do not administer those systems by reintroducing backend code here. Wire changes
require coordinated review; fixed provider fixtures alone do not qualify live
controller behavior or a production cohort. A coordinator uses adoption, holds
and downloads only for providers reporting the matching `capabilities`
(`inventory_adoption`, `placement_holds`, `inventory_downloads`); it can
pre-check a download against `download_storage`, but the provider decides.

## Related

- [CLI settings](../provider/cli-reference.md)
- [Configuration](../reference/configuration.md)
- [Protocol](../reference/protocol-messages.md)
- [Memory safeguards](hardware-support.md)

## Local catalog entries

Exclude entries marked `local_only` from automatic network downloads and registration, including when matching scanned IDs. Desktop Studio can still offer an eligible local entry. Network capacity and the local hardware check are evaluated separately.
