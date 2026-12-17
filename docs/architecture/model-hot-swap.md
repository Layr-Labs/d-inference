# Provider model load/unload/hot-swap architecture

> Last updated: 2026-12-16

The provider already swaps selections by draining inference, unloading retiring
slots, publishing the new advertised set, and loading new models on demand. The
optional model hot-swap architecture moves the residency decisions into one pure
planner and makes a selection transition transactional. It is default-off.

## Context

A selection change mixes three operations with different failure costs: keeping a
resident build, retiring a slot, and making room for a new build. Direct
`applyModelSelection` calls (and their tests) had no target-cap check before
unloading a resident model; the production `switchModels` path already checked
the requested models' cap in `performModelSwitch` before draining. The planner
makes the transaction's own pre-publication guarantee hold for every caller:
observation is separated from mutation so every refusal happens before the first
unload, and the runtime path records which residents it retired so a failed
transition restores them before rethrowing.

The switch is `DARKBLOOM_MODEL_HOTSWAP_ARCH`. It accepts `1`, `on`, `true` or
`yes` (trimmed, case-insensitive); unset, empty and every other value keep the
parent selection path byte for byte. `LaunchAgent.inferencePassthroughEnvKeys`
forwards non-empty values verbatim to an installed provider job; an explicit
empty value is dropped by the allowlist and also means off, so foreground and
launchd behaviour match for every value.

## Mechanism

`ModelHotSwapPlanner` (`provider-swift/Sources/ProviderCore/Inference/Memory/ModelHotSwapPlanner.swift`)
is Foundation-only and delegates memory arithmetic to `ModelLoadAdmission`:

- **Selection plan**: survivors keep a resident slot only when target and resident
  weight hashes are both present and equal; a removed model or a changed/missing
  hash retires. Retirements order by resident footprint, largest first, then
  model identifier; all new targets become on-demand loads after publication.
  Every target is checked against the physical-minus-reserve cap with the
  runtime load headroom before any retirement is emitted.
- **Load plan**: a resident target with the same hash is a no-op. Otherwise it
  checks the cap, releases reclaimable cache when it is what closes the gap, and
  picks LRU idle, unpinned residents only when eviction is allowed. Feasibility
  is checked against every idle resident plus reclaimable cache before the plan
  names a victim; an unreachable target is refused with zero evictions. The
  optional slot limit is part of the same preflight.
- **Hot-swap plan**: a same-ID revision cannot share a slot key, so it retires
  first and proves the post-retire memory can fit the new build before naming
  the retire. A different-ID replacement loads the new model first and retires
  the old one after it is resident (zero-gap) when memory and slots allow
  co-residency; otherwise it uses the retire-first fallback. A target that
  cannot fit even after retiring the old model is refused before any retire.

`ModelHotSwapSimulator` (`ModelHotSwapSimulation.swift`) executes planner steps
against a fake residency world without making scheduling or eviction decisions
of its own. It independently checks the slot cap, load weights plus headroom
against tracked free memory, eviction of busy or pinned residents, retirement
of missing residents, and that `restoresOnFailure` covers every resident the
rollback actually restores; its rollback verdict compares final residents,
advertised IDs, free memory and cache with the starting snapshot.

`ProviderLoop+ModelHotSwap.swift` runs the selection plan when the switch is on.
`applyModelSelection` has one gate at its top: switch off returns to the parent
body unchanged. Switch on refuses an over-cap selection before acquiring the
reslice gate or unloading anything, then retires slots in plan order under the
existing ownership checks, publishes the selection with the parent's field
updates and persistence, and schedules `ensureModelLoaded` restoration for
previously resident models if a retirement fails before publication. The parent
`commitModelSelection` rollback and coordinator protocol remain the authority
for coordinator-visible selection rollback.

```mermaid
flowchart LR
    S[Selection draft] --> P{switch on?}
    P -- off --> Parent[Parent applyModelSelection]
    P -- on --> Plan[ModelHotSwapPlanner.planSelection]
    Plan -- refused --> R[ModelSelectionFailure, no mutation]
    Plan -- planned --> Retire[Unload retiring slots in plan order]
    Retire -- error --> Restore[Schedule resident restoration]
    Retire --> Publish[Publish selection and persist]
```

## Invariants

1. **Default-off exact parent path**: with the switch unset or off, the new
   planner, snapshot and transaction code never runs. Enforced by
   `ModelHotSwapLoopTests`.
2. **Refuse before mutating**: a selection over the memory cap or a load/swap
   that cannot be reached even after every permitted eviction or retirement
   produces a refusal plan and no update steps. Enforced by
   `ModelHotSwapPlannerTests` and the simulator refusal test.
3. **Survivor cache identity**: a survivor requires matching, non-empty weight
   hashes; a missing hash fails closed and retires the resident slot.
4. **No busy or pinned eviction**: automatic eviction only selects idle, unpinned
   residents in LRU order; explicit selection retirement still retires only the
   models the plan names.
5. **Bounded rollback**: selection retirements record previously resident models
   for restoration after a failure before publication; the simulator reverses
   every applied step for an injected failure and restores prior residents,
   advertisement and free memory exactly.

## Scope and limits

The runtime gate wires the selection plan into `applyModelSelection`. The load
admission and single-model swap planners are pure architecture APIs exercised by
the test and simulator matrix; `evictUntilAvailable` and same-ID revision
loading remain on their parent paths and are not changed by this switch.
