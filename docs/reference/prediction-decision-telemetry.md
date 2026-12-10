# Prediction decision telemetry

> Last updated: 2026-12-09

Optional attempt records compare what the coordinator selected with what the
provider decided. They explain decisions; they do not establish whether a
refused request would have completed on time.

## Provider fields

`profile.deadline_decision` is an optional schema-1 object carried on existing
terminal messages. Sources: [coordinator/protocol/profile_deadline.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/profile_deadline.go)
(`DeadlineDecision`) and
`provider-swift/Sources/ProviderCore/Protocol/DeadlineDecisionProfile.swift`.

| Field | Meaning |
|---|---|
| `verdict` | `accepted`, `deadline_unreachable`, `expired_before_submit`, `cancelled`, `other`. `cancelled` without a returned verdict does not prove the engine never accepted. |
| `continuation` | `expired`, `cancelled`, `other`, or absent. Annotates a returned verdict when the bridge's immediate continuation is stopped; it does not replace the verdict. |
| `projection` | `bounded`, `unbounded`, `not_attempted`, `other`, or absent. Unbounded is distinct from a measured large duration. |
| `projection_reason` | No service-time prediction: `no_deadline`, `mode_off`, `unsupported_scheduler`, `multimodal`, `unmeasured_prefill`, `other`, or absent. Includes guarded native-media bootstrap; it does not describe an engine projection failure. |
| `unbounded_reason` | Optional closed engine cause for `projection=unbounded`, listed below. Missing means the engine supplied no cause; it is never reconstructed from occupancy or remaining time. Unknown future values fold to `other`. |
| `observed_us` | Offset from the provider profile anchor when the bridge receives a verdict or observes pre-submit expiry. **Not the engine's atomic refusal time.** |
| `remaining_us` | Remaining deadline at that provider observation, clamped at zero. |
| `submit_remaining_us` | Remaining deadline immediately before the engine call. |
| `projected_service_us` | Returned finite service-duration projection. Absent when unavailable/unbounded. |
| `projected_prefill_tokens`, `projected_decode_tokens` | Engine-projected scheduled work through the target's first-token step, including work ahead of the target; not just the target request's tokens. |
| `prefill_tps`, `decode_tps` | Effective rates passed to the engine. Native media reports the incoming target's observed prefill rate; existing queued work retains its separate legacy rate. Missing/unusable rates remain absent. |
| `prefill_rate_source` | Since 0.10.25: which rule set priced the prefill rate passed to the projection: `isolated_average`, `anchor_floor`, `anchor_stale`, `bucket`, `contended`, `native`, `calibrated` or `unavailable` (no rate; the projection was bypassed), or one of the contended fallback's lifts `contended_size`, `floor` or `fleet_floor` ([deadlines](../architecture/inference.md#deadlines)); an unknown value folds to `other`. Recording it changes nothing (`IsolatedPrefillAdmissionRate.resolveWithSource`). |

`projected_decode_tokens` remains the per-row decode sum. Without a reviewed
calibration, the provider charges decode once per projected batch step
([deadlines](../architecture/inference.md#deadlines),
`DARKBLOOM_TTFT_ADMISSION_FIXES`), so `projected_service_us` is usually below
`projected_prefill_tokens / prefill_tps + projected_decode_tokens / decode_tps`,
the per-row charge at the same rates. There `decode_tps` is the rate implied by
the smoothed measured decode step
(`provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift`,
`MeasuredDecodeStep`), which can differ from the per-request
`observed_decode_tps` the heartbeat publishes. On an MTP engine such a
projection also caps each decode row at the depth the live planner can use, so
`projected_decode_tokens` can count fewer than the configured `1+k` per row:
one token per row in steps beyond the batch gate or where the automatic
verification envelope leaves no depth. Wire fields are unchanged.

`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+DeadlineDecision.swift`
records returned evidence before post-submit expiry/cancellation checks can
throw. Existing accepted-only stamps and projection fields keep their meaning;
`accepted` with `continuation=expired` can therefore coexist with a missing
old `engine_admitted_us` stamp. Ordinary submit uses `not_attempted` and never
fabricates projected work.

A guarded native-media bootstrap also uses `not_attempted` with
`unmeasured_prefill`: the SDK validates physical work and an idle ownership
grant but has no service-time prediction. Its actual projected token work is
retained, while `projected_service_us` and `prefill_tps` stay absent. The original
absolute deadline is still enforced; this is not an unbounded request timeout.

### Unbounded projection causes

`unbounded_reason` reports the first failed guard family. It does not prove
that a refused request could have completed, nor identify the ultimate cause
of an inconsistent scheduler state. The SDK creates these values in
`firstTokenWorkProjection` and the engine's duration/capacity conversion; Swift and Go share the
[deadline_unbounded_reasons.json](../../provider-swift/Tests/ProviderCoreTests/Fixtures/Protocol/deadline_unbounded_reasons.json).

| Cause | Guard that failed |
|---|---|
| `unsupported_scheduler` | Required scheduler configuration or authoritative projection support is unavailable. |
| `target_missing` | The incoming target has no scheduler record. |
| `invalid_in_flight_assignment` | In-flight work has an invalid count, missing owner, or no remaining known work. |
| `inconsistent_token_cursor` | A computed cursor cannot be reconciled with launched work and known tokens. |
| `unowned_pending_sample` | A pending sample has no corresponding in-flight assignment. |
| `multimodal_work` | A row with bidirectional media blocks (a Gemma 4 image or video) still has prompt work, which this text-token projection cannot bound. Once that row has sampled from its whole prompt and is decode-ready, it is priced as an ordinary decode row and no longer refuses text. |
| `invalid_prefix_reservation` | A projected prefix/capacity reservation cannot be represented. |
| `invalid_projection_assignment`, `invalid_projection_transition` | The projection cannot construct an assignment or advance a row consistently. |
| `projection_arithmetic` | Projected work/count arithmetic fails its bounds. |
| `chained_step_unprojectable` | An additional chained decode step cannot be bounded. |
| `iteration_limit` | The bounded projection simulation reaches its complexity limit. |
| `prefix_geometry_blocked` | Prefix replay geometry prevents progress under the projected chunk policy. |
| `speculation_bound_missing` | Speculative decoding has no configured draft-work upper bound. |
| `no_scheduling_progress` | No row can be assigned work in the projected step. |
| `target_not_sampled` | The target leaves the projection without a first sampled token. |
| `invalid_work_totals` | Projected phase/step totals fail engine validation. |
| `capacity_model_unsupported` | The configured capacity implementation cannot supply the required guarantee. |
| `capacity_not_guaranteed` | The physical capacity projection cannot guarantee its reservation operations. |
| `prefill_rate_unavailable`, `decode_rate_unavailable` | A needed phase has no finite positive usable rate. |
| `service_duration_invalid`, `service_duration_underflow` | Work cannot be converted to a valid representable duration. |
| `other` | The receiver does not recognize a future cause. |

Bounded decisions and ordinary-submit bypasses do not generate this field.
An older engine's reasonless unbounded result keeps it absent. The field adds
no tensor reads, prompt text, token IDs, or extra scheduling passes. The same
unbounded result still refuses admission, with the same deadline and memory
guards.

On the read replica, use a bounded read-only diagnostic query after both
components are released:

```sql
BEGIN READ ONLY;
SET LOCAL statement_timeout = '15s';
SET LOCAL lock_timeout = '1s';
SELECT model,
       COALESCE(provider_profile->'deadline_decision'->>'unbounded_reason',
                'not_reported') AS unbounded_reason,
       count(*) AS retained_attempts
FROM request_profiles
WHERE created_at >= now() - interval '15 minutes'
  AND provider_profile_valid
  AND provider_profile->'deadline_decision'->>'projection' = 'unbounded'
GROUP BY 1, 2 ORDER BY 3 DESC;
ROLLBACK;
```

These are retained attempt profiles, not distinct customer requests or a
count of proven false rejections. Missing historical reasons remain
`not_reported`; the change does not reconstruct earlier records.

## Boundaries and compatibility

- These provider observations cover the engine bridge. Earlier loading or
  prompt-preparation failures outside it can still omit the object; later
  streaming failures remain represented by existing terminal fields.
- Offsets use local clocks. Do not subtract coordinator and provider offsets
  as if they shared an origin. The interval between submit and verdict receipt
  brackets the engine operation; its exact refusal instant is unavailable.
- Older providers omit the object or its new cause field. Older coordinators
  ignore the optional `unbounded_reason` field; schema remains 1. Unknown enums fold to `other`; numeric fields are
  bounded and free-form provider text is not persisted. The full profile cap
  remains 4,096 bytes. Sources: [coordinator/internal/observation/profile/profiler_provider_deadline.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/observation/profile/profiler_provider_deadline.go)
  (`StoreDeadlineDecision`) and [coordinator/protocol/profile.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/profile.go).
- Existing profiler enablement, retention, sampling, asynchronous persistence
  and loss limits remain in effect. Refusals/retries are retained by existing
  rules when profiling is enabled; this is not an unsampled traffic ledger.
- No error codes, prediction coefficients, provider acceptance policy, retry
  policy, billing, or public response bodies change because of these fields.

## Storage and rollout

[coordinator/store/postgres/](https://github.com/Layr-Labs/darkbloom-platform/tree/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/store/postgres) adds three columns idempotently. Historical
budgets/ceilings stay NULL and historical bypass stays empty. Provider fields
use existing `provider_profile` JSONB after the allowlist validation; no new
telemetry service or table is introduced.

Deploying coordinator support first makes later provider observations readable.
Both components must carry the change for paired evidence. A rollback leaves
columns present and optional fields unknown; it does not reconstruct history.
The manually applied [coordinator/store/postgres/migrations/request_waterfall.sql](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/store/postgres/migrations/request_waterfall.sql)
appends the three new outputs, preserving previous view-column positions. It
is not executed at coordinator startup.

For existing pipeline behavior see [system profiler](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/system-profiler.md).
