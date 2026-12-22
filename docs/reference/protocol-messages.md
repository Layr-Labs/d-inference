# Provider ↔ coordinator protocol messages

> Last updated: 2026-12-21

Every JSON frame on the provider WebSocket (`GET /ws/provider`), with the Go
type, the Swift type, and the presence rule for each field. Go is the canon in
the sibling [darkbloom-platform repository](https://github.com/Layr-Labs/darkbloom-platform/tree/master/coordinator/protocol),
not this provider repository. Swift mirrors
it (`provider-swift/Sources/ProviderCore/Protocol/Messages.swift`, `Types.swift`,
`InferenceProfile.swift`, `Autopilot/ModelAutopilot.swift`). The message inventory and additive lifecycle/attestation sections enumerate the accepted types.

Immutable backend links below, including
[coordinator/protocol/messages.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/messages.go),
preserve source evidence at the cited revision; they are not claims about current
platform behavior. Consult the platform default branch above for current contracts.

Local tests consume public fixed vectors under
`provider-swift/Tests/ProviderCoreTests/Fixtures/Protocol/`. They check the Swift
implementation against recorded expectations, not a running Go implementation.
Private cross-implementation qualification remains a separately recorded platform
gate at explicit revisions; no backend checkout or build is required here.

Conventions: **req** = always present; **opt** = Go `omitempty`, Swift
`encodeIfPresent` (absent when nil, and for scalars when zero/empty unless a
row says otherwise); **ptr** = Go pointer with `omitempty`, so absent ≠ zero.
JSON keys are snake_case and identical in the Go tags and the Swift
`CodingKeys`.

Terminal `profile` objects can include optional schema-1
[`deadline_decision`](prediction-decision-telemetry.md#provider-fields); since 0.10.25 it can
carry `prefill_rate_source`, which rule set priced the prefill rate, including the
contended fallback's floors (diagnostic).
Its optional `unbounded_reason` identifies the first engine guard family that
prevented an admissible projection; older profiles keep the cause absent.
This does not add a message type or change the public error code.

An `inference_complete` profile can also carry two optional counts (Swift
`InferenceProfile`): `tool_calls`, the tool calls the response returned, and
`tool_calls_breaking_declaration`, how many of those break the request's
declaration (returned as generated: an undeclared function, arguments the
declared schema refuses, or, with `DARKBLOOM_REFUSE_FAILED_STREAMED_CALLS` off,
a failed streamed call closed with the arguments it sent;
`ToolConstraintValidation.breaksDeclaration`). The schema check approximates
OpenRouter's SchemaMismatch with the provider's validator over the declared
schema, local `$ref`s inlined (a reference the coordinator kept reads as the
`type` beside it); references that still do not inline are not followed. Both
are absent when the response returned no call, and both are counts only: never
a name, an argument or a schema. A coordinator that does not read them ignores
them (`json.Unmarshal` keeps no unknown field); reading them per model needs a
platform change. A streamed call refused after it started carries no count: its
`inference_error` names the check (`tool_check` `malformed`, `diverged` or
`unterminated`).

The additive [App Attest shadow exchange](app-attest-shadow.md#wire-exchange) uses `register.app_attest_protocol = 3` and `app_attest_shadow` frames; the coordinator serves protocol 3 only, and a registration announcing protocol 1 or 2 gets no frames. A provider that also registers `app_attest_transcript = 4` signs [transcript version 4](app-attest-shadow.md#wire-exchange), which adds its serving mode and the coordinator host it authenticated over TLS. Protocol 3 binds the account, status, static hardware and the existing verification key. Shadow alone does not replace authoritative verification. The separately enabled [provider authorization](provider-authorization.md) path consumes qualified protocol 3 evidence and adds coordinator-derived `trust_status.authorization` diagnostics; legacy message meanings remain unchanged.

App Attest error replies optionally carry `apple_error: {domain, code, underlying_domain?, underlying_code?}`. Domain buckets and signed 32-bit bounds are defined by [coordinator/protocol/app_attest_error.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/app_attest_error.go) (`AppAttestAppleError.Valid`) and mirrored in `provider-swift/Sources/ProviderAppAttest/AppAttestAppleError.swift`. Failed `ready` replies may also carry closed `availability_reason`; synthetic `apple_error` replies may carry closed `apple_error_source`. [coordinator/protocol/app_attest_client_diagnostic.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/app_attest_client_diagnostic.go) (`ValidClientDiagnostics`) bounds both fields. `ready` replies may also carry optional `launch_session`, `boot_time` and `operation_stalled_seconds`; [coordinator/protocol/app_attest_runtime_diagnostic.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/app_attest_runtime_diagnostic.go) (`SanitizeRuntimeDiagnostics`) strips invalid values without rejecting the frame. These untrusted diagnostics are excluded from the signed transcript and cannot authorize serving; missing fields preserve older peers. See [wire details](app-attest-shadow.md#wire-exchange).

`ready` replies may also carry optional deep diagnostics (`process_started_at`, `previous_exit`, `start_reason`, `console_user_active`, `sip_enabled`, `authenticated_root`, `preflight`, `key_history`, `push_history`), and failed `attestation`/`assertion` replies with result `apple_error` or `apple_invalid_key` may carry `native_error_chain`; [coordinator/protocol/app_attest_deep_diagnostic.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/app_attest_deep_diagnostic.go) strips each invalid or misplaced member without rejecting the frame. See [Provider diagnostics](app-attest-shadow.md#provider-diagnostics).

Non-streaming response limits are enforced by the coordinator after decryption.
An over-limit attempt uses the existing `cancel` frame; no provider wire field
or failure-code vocabulary changes. The internal `response_limit` cause has
`json:"-"` and cannot be claimed by provider JSON. See the
[API limits](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/api-contracts.md#limits-and-validation).

Chat-completion SSE `choices[].logprobs.content` is encoded from ordered generation
metadata inside the canonical SDK service before provider relay/encryption.
Optional fields remain omitted when capture is absent. No WebSocket envelope,
billing, telemetry, token-capture grant or platform enum changes. Parser-held
metadata follows the [inference contract](../architecture/inference.md).
Source: `provider-swift/Sources/ProviderCore/ProviderLoop+InferenceHandler.swift`
and `libs/mlx-swift-lm/Libraries/MLXLMServer/Protocol/OpenAIChatLogprobs.swift`.

## App Attest endpoint resumption candidate

This provider-side Stage C addition is separate from Apple App Attest protocol
3 and legacy APNs `code_attestation_resume_challenge`. It requires a matching
implementation in [darkbloom-platform](https://github.com/Layr-Labs/darkbloom-platform),
which owns backend authorization, revocation and retained-proof policy. Provider
support alone does not establish deployed backend support or native qualification.

| Surface | Fields / presence | Provider source |
|---|---|---|
| Registration | `app_attest_resume_protocol: 1` and `app_attest_resume_nonce`: canonical base64 of 32 fresh random bytes, paired and omitted when no responder is installed | `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClientCodec.swift` (`registrationMessage`); `ProviderProtocolCodec.encodeRegisterPreservingRawAttestation` in `provider-swift/Sources/ProviderCore/Protocol/ProtocolCodec.swift` |
| Coordinator to provider | `{"type":"app_attest_resume","payload":{"protocol":1,"action":"challenge","id":"...","encrypted_challenge":{"ephemeral_public_key":"...","ciphertext":"..."}}}` | `provider-swift/Sources/ProviderCore/Protocol/AppAttestResume.swift` (`AppAttestResumeChallenge`) |
| Provider to coordinator | `{"type":"app_attest_resume","payload":{"protocol":1,"action":"response","id":"...","ciphertext":"..."}}` | Same file, `AppAttestResumeResponse`; `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient+AppAttestResume.swift` (`answerAppAttestResume`) |

Both directions use NaCl Box: the challenge is sealed to the existing process
X25519 endpoint and the response is sealed back to the challenge sender's
ephemeral public key. `ciphertext` is canonical base64 of nonce-prefixed Box
bytes, at least 40 decoded bytes. `id` and `ephemeral_public_key` each decode to
32 bytes. These are not bearer grants.

`AppAttestResumeWire` strictly limits each accepted envelope and decrypted
request to 4 KiB (`maximumBytes = 4096`), accepts only the specified members and
rejects duplicates, unknown members, trailing data and non-integer numbers.
`ProviderProtocolCodec` identifies the top-level resume type with a bounded-allocation
byte scan and applies the wire validator before full Codable decoding in both directions;
the live responder validates its encoded response before exact-socket submission.
Both codec `Data` decode APIs reject UTF-16/32 JSON before Foundation can transcode
it past the UTF-8 scan. Ordinary UTF-8 inference frames retain their existing limits.

The decrypted request has exactly these fields, checked by
`NodeKeyPair.appAttestResumeResponse` in
`provider-swift/Sources/ProviderCore/Crypto/AppAttestResumeCustody.swift`:

| Field(s) | Required binding / form |
|---|---|
| `domain` | `darkbloom.app-attest.endpoint-resume.request.v1` |
| `id`, `instance`, `client_nonce`, `record`, `endpoint`, `challenge` | Canonical base64 of 32 bytes each; `id` equals the outer ID, `endpoint` equals this process's key, `client_nonce` equals this socket's registration nonce |
| `account`, `identity` | 64 lowercase hexadecimal characters each; opaque coordinator bindings, not locally granted identity |
| `connection` | Nonempty string, at most 64 UTF-8 bytes |
| `issued_at`, `expires_at` | Integer Unix milliseconds; `issued_at > 0`, `expires_at > issued_at`, span at most `30_000`; accept only while `issued_at <= now < expires_at` |

The response plaintext is UTF-8
`darkbloom.app-attest.endpoint-resume.response.v1`, one NUL byte, then the raw
SHA-256 digest of the **exact decrypted request bytes**, not re-encoded JSON.
The provider does not independently validate the coordinator's record/account
policy; the backend must validate those bindings and current authorization.

`CoordinatorClient.connectAndRun` creates a fresh nonce for every `NWConnection`
and clears it on teardown. `answerAppAttestResume` answers at most once on that
registered socket, synchronously without Apple work, and never routes a reply
onto a replacement socket. The normal `ProviderLoop` installs this responder
independently of the default-off worker candidate. Resume does not grant local
trust, refresh an Apple proof, reset the assertion cadence, or extend proof
validity. It does not change the responsive model-work split.

Ordinary `app_attest_shadow` replies also carry an originating-socket capability:
`AppAttestShadowReply` in
`provider-swift/Sources/ProviderCore/Coordinator/AppAttestShadowReply.swift`
checks session, protocol and matching action, then current connection identity
and registration immediately before writing. A late Apple result on an old
reply capability cannot move through the stable outbound router into the next
connection. Sending is not acknowledgement or authorization. See
[provider reconnect lifecycle](../architecture/components/provider.md#reconnect-and-attestation-lifecycle).

## Provider lifecycle drain

| Direction | Type | Required fields | Behavior / source |
|---|---|---|---|
| Provider → coordinator | `provider_drain` | `request_id`: nonempty random barrier ID, at most 64 bytes | [coordinator/protocol/provider_drain.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/provider_drain.go) (`ProviderDrainMessage`), Swift `ProviderMessage.drainBarrier` |
| Coordinator → provider | `provider_drain_ack` | Matching `request_id` | Swift `CoordinatorMessage.drainAck`; only the issuing connection's current waiter can consume it |

The registered provider closes admission first, then sends a barrier over the
FIFO control writer. The coordinator fences that connection from new dispatch
and asynchronously waits for held/queued inference reservations to be removed,
then for completion/billing workers to settle. Pending removal signals an event;
there is no polling and ordinary serving allocates no reservation-wait tracking.
Billing begun during reservation cleanup or settlement is included before the
receipt. Heartbeat/challenge reads continue during that wait. Each connection
has one acknowledgement worker and one coalesced latest barrier, so overlapping
switch, preliminary-stop, and final-stop barriers cannot strand the final waiter.
Every received barrier gets a new internal generation. The control writer checks
that generation again at handoff: reusing a wire `request_id` cannot let an earlier
worker or queued receipt settle the latest drain. Disconnect cancels the wait and
clears its reservation tracking. A final barrier after accepted requests and local
response writes finish establishes that prior terminal usage has been processed.
The receipt includes synchronous ledger accounting, but does not wait for the
separate asynchronous public-usage INSERT in `completionAccounting`.
The Swift acknowledgement also passes through the ordered provider event queue,
so earlier inbound inference frames are refused before the barrier completes.
It is not a bearer credential or permission to serve. A stale idle heartbeat or
drain TTL cannot reopen this connection. Only a committing `models_replace`
(`validate_only` omitted or false) against the latest settled drain, followed by
successful receipt delivery and matching provider readiness, resumes the same connection; a restart instead
registers and authorizes a new connection. Code:
[coordinator/internal/provider/session/provider_completion_barrier.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/provider/session/provider_completion_barrier.go) (`providerCompletionBarrier`),
[coordinator/internal/provider/session/provider_drain_ack.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/provider/session/provider_drain_ack.go) (`providerDrainAcker`),
[coordinator/api/provider/session.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/provider/session.go) (`providerReadLoop`),
[coordinator/registry/drain_state.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/drain_state.go) (`CommitProviderDrain`, `ProviderDrainPending`, `WriteProviderDrainAck`),
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient+Drain.swift`
(`acknowledgeDrain`).

Missing/late acknowledgements, including an older coordinator that does not
support these additive frames, never imply success. Normal shutdown remains
draining and returns non-success at its deadline. Explicit force is separate.
Existing `heartbeat.status = draining` and typed `inference_error` draining
rejections remain compatible. The legacy string `provider draining for update`
is retained for load/prefetch and old rejection classifiers even on lifecycle
drains. Legacy authorization diagnostics can report `authorization.path = legacy`
without App Attest serving enabled; this is a current registry verdict, not a
change to legacy eligibility.
When public authorization is absent, `authorization.path = self_route` reports
an authenticated owner's existing private/preferred-owner liveness and privacy
checks (`ProviderOwnerServingAuthorized` in [coordinator/registry/owner_authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/owner_authorization.go)).
It relaxes only the existing owner trust floor; it does not grant public routing,
change dispatch policy, or infer authorization from an `online` status.
Unknown keys in `trust_status.authorization` are ignored
(`ProviderAuthorizationStatus.CodingKeys` in
`provider-swift/Sources/ProviderCore/Protocol/ProviderAuthorizationStatus.swift`).

All healthy planned disconnects use the drain barrier: lifecycle replacement,
manual/background update activation, late APNs registration, and model-inventory
reconciliation. Reconnect admission reopens only on the fresh session. A timeout
defers the reconnect/update rather than cancelling accepted inference. If a
barrier may have permanently fenced the old session, admission remains closed
until a confirmed drain and reconnect. Unexpected transport loss and explicit
force/fault recovery retain their cancellation paths; a dead connection cannot
deliver a graceful-drain acknowledgement. A lifecycle drain on a provider with
no registered session therefore completes without one once its accepted work
and local response writes finish
(`provider-swift/Sources/ProviderCore/ProviderLoop+Lifecycle.swift`,
`performLifecycleDrain`).

## Add-on hold busy fields

While a local add-on holds the Mac ([add-on hold](../architecture/addon-hold.md)),
or while its owner uses it through the local API ([owner pause](../architecture/owner-pause.md)),
the provider stays registered and reports `heartbeat.status = draining` with
three optional busy fields. `register` carries the same fields, so a connection
made during a hold is excluded before its first heartbeat. Neither sends
`provider_drain`: that barrier fences a connection until it closes, and both
return on the same connection with the next `idle` or `serving` heartbeat.

| JSON key | Swift | Presence | Meaning |
|---|---|---|---|
| `busy_reason` | `ProviderBusy.reason` (`ProviderBusyReason`) | opt | Closed vocabulary: `addon` (an add-on holds the Mac) or `owner` (the owner pause) |
| `busy_since_ms` | `ProviderBusy.sinceMs` (`Int64`) | opt, with `busy_reason` | Unix milliseconds at which the oldest active hold, or the owner pause, began |
| `busy_addon` | `ProviderBusy.addon` (`String?`) | opt | Holding add-on's code-signing identifier, for example `io.darkbloom.sandbox`; `operator` for `darkbloom addon hold`. Never sent with `owner` |

All three are omitted when the provider is not held, and a heartbeat sends
them only beside `status: draining` (`buildHeartbeatFrame` in
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient+Registration.swift`;
`ProviderMessage.encodeBusy` in `provider-swift/Sources/ProviderCore/Protocol/ProviderBusy.swift`;
the raw-attestation register path in `ProviderProtocolCodec.encodeRegisterPreservingRawAttestation`).
Decoders map an unknown `busy_reason` to absent. Coordinator support for the
fields is separate platform work; a coordinator that ignores them still stops
routing on the draining status and clears the mark on the release heartbeat.
Routed requests that arrive during a hold get the typed draining rejection.

An add-on hold outranks the owner pause: while both apply the fields describe
the hold, and its release hands them back to the pause (`ProviderBusy.publishing`).
Coordinators key the add-on hold on `addon` only, so they treat `owner` as a
plain drain for routing: the Mac leaves routing and keeps its uptime. Because a coordinator
does not act on `owner` in `register`, the first event heartbeat of a fresh
connection repeats the draining status. Routed requests that race the owner
pause's heartbeat get the same typed draining rejection. On a pair, only the
leader member (the slot's host) sends `owner`; every other member keeps its
control-only `draining` heartbeat with no busy fields. The whole pair then
leaves routing. Its base reward depends on the coordinator: on the coordinator
that ships with 0.10.11
([darkbloom-platform#709](https://github.com/Layr-Labs/darkbloom-platform/pull/709)
onwards) the pair keeps it while paused, as a single Mac does; on coordinators
before #709 both Macs lose it for the pause plus the idle minutes
([owner pause](../architecture/owner-pause.md#pairs)).


## Pressure and drain signals

`ProviderPressureSignal` (`provider-swift/Sources/ProviderCore/Protocol/ProviderPressureSignal.swift`)
is an optional, additive snapshot carried as `pressure` on `register` and
`heartbeat`. The same optional `pressure_protocol` key (`1`,
`ProviderPressureSignal.protocolVersion`) is emitted on both frames only while
the config-backed `pressure-signals` beta is enabled (`[provider]
pressure_signals = true`; see [`../reference/configuration.md`](configuration.md)
and [`../provider/beta-features.md`](../provider/beta-features.md)). With the
feature off (the default), no pressure keys are written and legacy frames stay
byte-for-byte identical. `DARKBLOOM_PROVIDER_PRESSURE_PROTOCOL` (primary) and
`DARKBLOOM_PROVIDER_PRESSURE_SIGNALS` (alias) explicitly override the config for
one process: `1`/`true`/`on`/`yes` enable, `0`/`false`/`no`/`off` disable, and
unset or unknown defers to `[provider] pressure_signals`; both are on the
LaunchAgent passthrough list.

| JSON key | Swift | Presence | Meaning |
|---|---|---|---|
| `state` | `ProviderPressureState` | req in object | Closed: `nominal`, `elevated`, `shedding`, `draining` |
| `drain_reason` | `ProviderDrainReason?` | opt | Closed: `update`, `lifecycle`, `owner`, `addon`, `thermal`, `memory`, `overload`, `unknown`; unknown values fold to nil |
| `admit_after_ms` | `Int64?` | opt | Predicted delay before this provider admits new work; bounded `[0, 600000]` |
| `shed_fraction` | `Double?` | opt | Planned share of new work to divert; `0...1` |
| `queue_depth` | `Int?` | opt | Queued work at observation |
| `queue_limit` | `Int?` | opt | Queue bound at observation |
| `inflight` | `Int?` | opt | Accepted work in flight at observation |
| `effective_concurrency` | `Int?` | opt | Effective serving width at observation |
| `thermal` | `ProviderThermalState?` | opt | Closed: `nominal`, `fair`, `serious`, `critical` |
| `memory_pressure` | `ProviderMemoryPressure?` | opt | Closed: `normal`, `warning`, `critical` |
| `accepting_new_work` | `Bool?` | opt | Whether new work is admitted now; `false` while draining or shedding |
| `drain_deadline_ms` | `Int64?` | opt | Unix milliseconds by which draining or the pressure deadline ends |
| `available_slots` | `Int?` | opt | Free serving slots at observation |
| `observed_at_ms` | `Int64?` | opt | Unix milliseconds when the sample was observed |
| `seq` | `UInt64?` | opt | Per-connection monotonic sequence |

Only `state` is always encoded inside `pressure`; every other key is omitted
when nil. An older coordinator ignores the object, and a newer provider
decoding a frame without it (or with a malformed object) decodes `pressure` as
absent without failing the frame. Closed enums decode fail-open: an unknown
`state` folds to `nominal`, an unknown `thermal` or `memory_pressure` becomes
absent, and an unknown `drain_reason` or `shed_reason` becomes absent.

The existing `provider_drain` frame keeps its legacy `request_id`-only shape
(`ProviderMessage.drainBarrier`). A provider with a reason or deadline to
publish sends the same frame with optional top-level `drain_reason` and
`drain_deadline_ms` (`ProviderMessage.drainBarrierNotice(ProviderDrainNotice)`);
a frame with neither extra field decodes as the legacy barrier. On
`inference_error`, optional `retry_after_ms` and `shed_reason` describe a
pressure/overload refusal; older coordinators ignore them.

Rolling-upgrade compatibility: 0.10.26/0.10.27 providers omit every added key
and 0.10.26/0.10.27-era coordinators ignore unknown keys, so no negotiation is
required and no existing frame changes meaning. The provider only refuses new
work for pressure while the flag is on, and never cancels active requests.

## Close codes and the reconnect wait

The provider reads the code of a WebSocket close frame from the coordinator side
to choose the wait before its next connection attempt
(`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorReconnectPolicy.swift`,
`CoordinatorReconnectPolicy`). It reads the close reason only to find the
coordinator's planned close. The code and the reason are part of the WebSocket
close frame, not of a JSON frame.

| Close from the coordinator side | Wait before the next attempt |
|---|---|
| Code `1012` with the reason `planned move` | None (`plannedCloseRange`); the backoff does not grow |
| Any other close with code `1001` (going away) or `1012` (service restart) | Drawn from `fleetCloseDelayRange` (0 to 15 s); the backoff does not grow |
| Any other code, or no close frame, after a stable session | Drawn from `stableSessionRetryRange`; the backoff does not grow |
| Any other code, or no close frame, after a shorter session | The next `ExponentialBackoff` range; the backoff grows |

A stable session stayed open for `stableSessionDuration` or more, counted from
its `register` frame; it also resets the backoff. The values are in the
[runtime constants](../provider/cli-reference.md#runtime-constants). Providers
from 0.10.5 until this change handle `1001` like any other close and wait 0 to
1 s after `1012`; earlier providers handle both like any other close. The
coordinator can therefore send them to every provider version. Every reconnect
sends a fresh `register`.

Only the coordinator's close pacer sends `1012 planned move`. It closes the
sockets of a planned event (an edge restart, a coordinator that stops, the move
of a pair to its home, the share move) at a bounded rate per coordinator, the
members of a pair first, so a provider that reconnects at once does not start a
reconnect storm. A provider that does not know the reason handles it as any
other `1012` close. A coordinator without the pacer never sends it, so this
provider keeps the 0 to 15 s spread there.

## Envelope and the single-parse rule

| Rule | Go | Swift |
|---|---|---|
| Discriminator | top-level `"type"` string | same |
| Decode | `DecodeProviderMessage` first tries the single-walk chunk scanner ([coordinator/internal/wire/chunk_scan.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/wire/chunk_scan.go), `ScanChunkFrame`); unsupported shapes fall back to `ProviderMessage.UnmarshalJSON` ([coordinator/protocol/messages.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/messages.go)), which reads `type` with `ScanTopLevelString` ([coordinator/internal/wire/type_scan.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/wire/type_scan.go)), a byte walk over the top-level keys, then `json.Unmarshal`s the frame **once** into the concrete struct | `ProviderMessage.init(from:)` / `CoordinatorMessage.init(from:)` decode `TypeValue` then switch (`Messages.swift`) |
| Scanner fallback | escaped string, non-string value, malformed input or missing key → decode a `struct{ Type string }` envelope first (the historic double parse), so error behaviour is unchanged | — |
| Unknown type | `protocol: unknown message type %q` | `DecodingError` — the decoder **throws**, so the coordinator version-gates `desired_models`, `prefetch_model`, `load_model` and `capacity_probe` sends |
| Tests | [coordinator/tests/protocol/type_scan_test.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/tests/protocol/type_scan_test.go) (`TestProviderMessageUnmarshalScanEquivalence`), `messages_envelope_test.go`, `messages_bench_test.go` | `provider-swift/Tests/ProviderCoreTests/Protocol/ProtocolTests.swift` |

## Message inventory

| Direction | `type` | Go struct | Swift case |
|---|---|---|---|
| provider → coordinator | `register` | `RegisterMessage` | `ProviderMessage.register` (`Register`) |
| provider → coordinator | `heartbeat` | `HeartbeatMessage` | `.heartbeat` (`Heartbeat`) |
| provider → coordinator | `service_reservation_released` | `ServiceReservationReleasedMessage` | `.serviceReservationReleased` |
| provider → coordinator | `inference_accepted` | `InferenceAcceptedMessage` | `.inferenceAccepted` |
| provider → coordinator | `inference_response_chunk` | `InferenceResponseChunkMessage` | `.inferenceResponseChunk` |
| provider → coordinator | `inference_complete` | `InferenceCompleteMessage` | `.inferenceComplete` |
| provider → coordinator | `inference_error` | `InferenceErrorMessage` | `.inferenceError` |
| provider → coordinator | `attestation_response` | `AttestationResponseMessage` | `.attestationResponse` |
| provider → coordinator | `code_attestation_response` | `CodeAttestationResponseMessage` | `.codeAttestationResponse` |
| provider → coordinator | `model_autopilot_status` | `ModelAutopilotStatusMessage` (`model_autopilot.go`) | `.modelAutopilotStatus` |
| provider → coordinator | `load_model_status` | `LoadModelStatusMessage` | `.loadModelStatus` |
| provider → coordinator | `prefetch_model_status` | `PrefetchModelStatusMessage` | `.prefetchModelStatus` |
| provider → coordinator | `models_update` | `ModelsUpdateMessage` | `.modelsUpdate` |
| provider → coordinator | `models_replace` | `ModelsReplaceMessage` | `.modelsReplace` |
| coordinator → provider | `models_replace_ack` | `ModelsReplaceAckMessage` | `.modelsReplaceAck` |
| provider → coordinator | `models_replace_ready` | `ModelsReplaceReadyMessage` | `.modelsReplaceReady` |
| coordinator → provider | `models_replace_resumed` | `ModelsReplaceResumedMessage` | `.modelsReplaceResumed` |
| provider → coordinator | `prefix_cache_lookup` | `PrefixCacheLookupMessage` | `.prefixCacheLookup` |
| provider → coordinator | `prefix_cache_ready` | `PrefixCacheReadyMessage` | `.prefixCacheReady` |
| provider → coordinator | `prefix_cache_lookup_v2` | `PrefixCacheLookupV2Message` | `.prefixCacheLookupV2` |
| provider → coordinator | `prefix_cache_ready_v2` | `PrefixCacheReadyV2Message` | `.prefixCacheReadyV2` |
| provider → coordinator | `capacity_quote` | `CapacityQuoteMessage` (`capacity.go`) | `.capacityQuote` |
| coordinator → provider | `inference_request` | `InferenceRequestMessage` | `CoordinatorMessage.inferenceRequest` |
| coordinator → provider | `cancel` | `CancelMessage` | `.cancel` |
| coordinator → provider | `attestation_challenge` | `AttestationChallengeMessage` | `.attestationChallenge` |
| coordinator → provider | `code_attestation_resume_challenge` | `CodeAttestationResumeChallenge` | `.codeAttestationResumeChallenge` |
| coordinator → provider | `runtime_status` | `RuntimeStatusMessage` | `.runtimeStatus` |
| coordinator → provider | `model_autopilot` | `ModelAutopilotMessage` (`model_autopilot.go`) | `.modelAutopilot` |
| coordinator → provider | `model_autopilot_control` | `ModelAutopilotControl` (`model_autopilot.go`) | `.modelAutopilotControl` |
| coordinator → provider | `load_model` | `LoadModelMessage` | `.loadModel` |
| coordinator → provider | `prefetch_model` | `PrefetchModelMessage` | `.prefetchModel` |
| coordinator → provider | `desired_models` | `DesiredModelsMessage` | `.desiredModels` |
| coordinator → provider | `trust_status` | `TrustStatusMessage` | `.trustStatus` |
| coordinator → provider | `capacity_probe` | `CapacityProbeMessage` (`capacity.go`) | `.capacityProbe` |

There is no standalone `unload` or `unload_model` message. Explicit opted-in
unloading uses [`model_autopilot`](#model_autopilot); see
[Model unloading](#model-unloading).

## Provider → coordinator

### `register`

Go `RegisterMessage` · Swift `ProviderMessage.Register`. Sent once per
connection, first.

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `hardware` | `Hardware` | `HardwareInfo` | req | [`hardware`](#hardware) |
| `models` | `[]ModelInfo` | `[ModelInfo]` | req | [`models[]`](#models) |
| `backend` | `string` | `String` | req | e.g. `"mlx-swift"`; the coordinator sends `load_model`, `prefetch_model` and `desired_models` only to `backend == "mlx-swift"` |
| `model_autopilot` | `*ModelAutopilotState` | `ModelAutopilotSnapshot?` | opt | Explicit consent and resident ownership; [state object](#model_autopilot-state). Missing state does not grant consent; scheduling/reconciliation requires a fresh paired backend-capacity snapshot |
| `runtime_capabilities` | `[]string` | `[ProviderRuntimeCapability]` | opt | connection-scoped runtime capabilities; Swift omits when empty. `glm5_next_v1` is reported only by builds that serve GLM-5.3-Flash on Apple M5 Max or M5 Ultra with at least 256 GiB (`GLM5NextHardwareRequirement`); the platform accepts it only beside an attested M5 chip family. `cache_policy_v1`: every build that honours the sealed [`cache_policy`](#sealed-cache-policy) reports it, here and in the signed attestation's `runtimeCapabilities` (one detected set feeds both, `ProviderRuntimeCapabilityDetector.detectPrepared`); a pair member reports it beside its hardware capabilities (`DistributedServingEligibility.memberRegistrationCapabilities`) |
| `version` | `string` | `String?` | opt | provider binary version, e.g. `"0.2.31"` |
| `public_key` | `string` | `String?` | opt | base64 X25519 public key `K` for E2E encryption |
| `encrypted_response_chunks` | `bool` | `Bool` | opt | Swift encodes only when `true` |
| `attestation` | `json.RawMessage` | `RawJSON?` | opt | Secure Enclave attestation blob; raw bytes kept for signature verification |
| `prefill_tps`, `decode_tps` | `float64` | `Double?` | opt | benchmark figures. The v0.8.16 provider never sets them (`registrationMessage`, `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClientCodec.swift`); the scheduler falls back to `defaultPrefillToDecodeRatio` |
| `auth_token` | `string` | `String?` | opt | device-linked provider token |
| `private_only` | `bool` | `Bool` | opt | owner self-route only; Swift encodes only when `true` |
| `prefix_cache_protocol` | `int` | `Int?` | opt | Swift omits nil/0 |
| `prefix_cache_v2_models` | `[]PrefixCacheV2Capability` | `[PrefixCacheV2Capability]?` | opt | [prefix-cache objects](#prefix-cache-objects) |
| `prefix_cache_memory_models` | `[]PrefixCacheV2Capability` | `[PrefixCacheV2Capability]?` | opt | additive resident-slot capabilities; independent epoch and no SSD durability claim; older coordinators ignore it |
| `prefix_cache_statuses` | `*[]PrefixCacheModelStatus` | `[PrefixCacheModelStatus]?` | ptr | omitted (legacy provider) ≠ `[]` (authoritative empty set) |
| `prefix_cache_donation_outcomes` | `*[]PrefixCacheDonationOutcomeCount` | `[PrefixCacheDonationOutcomeCount]?` | ptr | same pointer rule |
| `tool_constraint_protocol` | `int` | `Int?` | opt | forced-tool grammar protocol version; Swift omits nil/0 |
| `tool_constraint_models` | `[]string` | `[String]?` | opt | concrete model IDs the provider enforces |
| `gemma_prompt_contract` | `int` | `Int?` | opt | highest [Gemma 4 prompt contract](../architecture/inference.md#gemma-4-prompt-contracts) the provider renders when an `inference_request` asks for it: `2` (the template's text parts, vLLM's prompt for system and user content). Provider-wide: it says which contract the provider can render for the Gemma 4 model types it honours (`gemma4`, `gemma4_text`), not which models it serves. Swift omits nil and 1 (contract 1 only); `DARKBLOOM_GEMMA_PROMPT_CONTRACT_V2=off` omits it. Older coordinators ignore it |
| `terminal_fields_sealed` | `int` | `Int?` | opt | `1`: the provider sends a response's terminal fields only inside `encrypted_usage`, on every connection, and never their clear copies on `inference_complete` ([`inference_complete`](#inference_complete); `SealedTerminalFields`, `provider-swift/Sources/ProviderCore/Crypto/ResponseFrameSealer.swift`). A claim only: it proves nothing about the build that sent it. Older providers omit it; older coordinators ignore it |
| `response_padding` | `int` | `Int?` | opt | `1`: the provider pads the response chunks of an `inference_request` that carries `response_padding: 1` ([response padding](#response-chunk-padding); `ResponseFramePadding`, `provider-swift/Sources/ProviderCore/Crypto/ResponseFramePadding.swift`). Older providers omit it; older coordinators ignore it |
| `sealed_cache_scope` | `int` | `Int?` | opt | `1`: the provider reads the attempt's cache scope from the sealed `_darkbloom_cache` copy, and a release build serves the prefix cache only from it ([below](#sealed-cache-scope)). A coordinator sends such a provider the copy alone. Older providers omit it; older coordinators ignore it |
| `attestation_signing_protocol` | `int` | `Int?` | opt | `1` (`AttestationSigningProtocol.advertised`): the provider signs its [`attestation_response`](#attestation_response) signatures behind purpose labels when a challenge asks for them (`signing_protocol`). Fixed for the connection. Older providers omit it; older coordinators ignore it |
| `model_artifact_protocol` | `int` | `Int?` | opt | `1` (`ModelArtifactProtocol.v1`): the provider reports and signs `model_artifact_hashes` in its [`attestation_response`](#attestation_response) when a challenge asks for them (`model_artifact_protocol`). Older providers omit it; older coordinators ignore it and never ask Omitted with `DARKBLOOM_MODEL_ARTIFACT_PROTOCOL=0` |
| `chunk_framing_protocol` | `int` | `Int?` | opt | `1` (`CompactChunkFraming.protocolVersion`): the provider offers compact binary [`inference_response_chunk`](#inference_response_chunk) frames, sent only with `DARKBLOOM_COMPACT_FRAMING=1` (`CompactChunkFraming.offeredProtocol`, `provider-swift/Sources/ProviderCore/Protocol/CompactChunkFraming.swift`). The coordinator grants it with `compact_framing` only when its own `EIGENINFERENCE_COMPACT_FRAMING=1` is on. Omitted by default and by older providers; with either switch off the JSON chunk frame is byte-for-byte unchanged |
| `wire_protocol` | `int` | `Int?` | opt | `2` (`WireV2.protocolVersion`): the provider offers the negotiated [wire v2 streaming session](#wire-v2-streaming-session) by default (`DARKBLOOM_WIRE_V2=0`/`false`/`no`/`off` disables), accompanied by `wire_session_id` and `wire_session_public_key`. The coordinator grants it with `wire_v2` only when its own flag is on, a request-signing key is configured and the offer is valid. Omitted when disabled or by older providers |
| `wire_session_id` | `string` | `String?` | opt | base64 (standard) of this connection's fresh 16-byte session id; only with `wire_protocol: 2` |
| `wire_session_public_key` | `string` | `String?` | opt | base64 (standard) of this connection's fresh ephemeral 32-byte X25519 public key; only with `wire_protocol: 2` |
| `blind_protocol` | `int` | `Int?` | opt | `1`: the provider serves [blind requests](#blind-requests). Sent only when the build pins a coordinator request-signing key for blind requests that has not expired, the Mac has its Secure Enclave signer, serves alone (never as a cluster member) and its posture holds SIP on, Secure Boot full, debugger attachment denied and core dumps off (`ProviderLoop.blindRequestRegistration`, `provider-swift/Sources/ProviderCore/ProviderLoop+BlindRequest.swift`). Omitted otherwise, and by older providers |
| `request_signing` | `ProviderRequestSigning` | `ProviderRequestSigning?` | opt | `{"keys":[{"kid":…,"expires_at_ms":…}]}`: the coordinator request-signing keys the build pins for blind requests that have not expired by the Mac's clock (`kid` is the RFC 7638 thumbprint, unpadded base64url). Sent beside `blind_protocol` only. A hint: a peer that changes it can only cause refusals (`provider-swift/Sources/ProviderCore/Protocol/ProviderRequestSigning.swift`) |
| `apns_device_token` | `string` | `String?` | opt | hex APNs token for the `E_K(nonce)` code-identity push |
| `apns_environment` | `string` | `String?` | opt | `"production"` or `"development"` |
| `template_hashes` | `map[string]string` | `[String: String]` | opt | template name → SHA-256 (includes `mlx_metallib`); Swift omits when empty |
| `privacy_capabilities` | `*PrivacyCapabilities` | `PrivacyCapabilities?` | opt | [`privacy_capabilities`](#privacy_capabilities) |
| `sep_ephemeral_key_agreement` | — | `SEPEphemeralKeyAdvertisement?` | opt | [Current signed P-256 key advertisement](#sep_ephemeral_key_agreement). Older coordinators ignore it |
| `execution_role` | `ExecutionRole` | `ProviderExecutionRole` | opt | omitted/`""` keeps ordinary solo; `"cluster_member"` is the control-only member role (empty ordinary `models`, separate `cluster_models`, fresh `member_registration_nonce`) — grants no trust or model capability |
| `member_registration_nonce` | `string` | `String?` | opt | 64 lowercase hex chars, this connection's member negotiation nonce; invalid without the member role |
| `cluster_models` | `[]ModelInfo` | `[ModelInfo]?` | opt | separate cluster inventory for the member role; invalid on a solo registration; old coordinators ignore it and see no routable model |
| `cluster_membership` | `*ClusterMembership` | `ClusterMembership?` | opt | member role only (a solo registration carrying it is refused, and the provider never encodes it for one). `cluster_id`: the saved cluster label, 1–128 of `A–Z a–z 0–9 - . _`, not starting with `-`; `rank`: `0` leader or `1` follower; `policy_sha256`: 64 lowercase hex, SHA-256 of the canonical coordinator runtime policy the member installed. A claim the pair selector matches against a second member of the same account and the operator's approval catalog; it grants nothing. A member that omits it is acknowledged and never paired (`darkbloom-platform:coordinator/protocol/execution_role.go`, `ClusterMembership.Validate`; [pair formation](cluster-control-protocol.md#pair-formation)). The provider sends it only when its saved setup carries a pair approval, and derives it from the installed member control, so `policy_sha256` is the digest of exactly the policy bytes that control requires in a prepare frame (`provider-swift/Sources/ProviderCore/Protocol/ClusterMembership.swift`, `ClusterMembership`; `provider-swift/Sources/ProviderCore/Coordinator/NativePairMemberInstallation.swift`, `membership`). Each plan of a roster registration's `plans[]` names its generation `mode` (omitted is `pipeline_v1`) and that mode's `cuts`: none for `tensor_parallel_v1`, one fewer than `members` for every other mode (`provider-swift/Sources/ProviderCore/Protocol/ClusterRosterRegistration.swift`, `ClusterPlan.cutCount`; `darkbloom-platform:coordinator/protocol/cluster_generation_mode.go`, `ClusterPlanModeCutCount`). The provider does not encode `tensor_parallel_shares` yet, so a setup with unequal tensor-parallel shares is refused at registration (`provider-swift/Sources/ProviderCore/Coordinator/NativePairMemberRoster.swift`, `NativePairMemberRoster`). A plan for a model approval also carries `runtime`, exactly `native_runtime_sha256`, `capability_sha256`, `resource_policy_sha256` and `profile_sha256` (64 lowercase hex, nonzero), from the member's own saved setup; it is left out of a plan for a build-pinned approval and is part of the plan both members must register byte for byte (`ClusterPlan.runtime`, `samePlacement`; [model approvals](configuration.md#model-approvals)) |
| `busy_reason`, `busy_since_ms`, `busy_addon` | — | `ProviderBusy?` | opt | Present only while an add-on holds the provider or the owner pause is on; [add-on hold busy fields](#add-on-hold-busy-fields) |
| `pressure_protocol` | `int` | `Int?` | opt | `1` (`ProviderPressureSignal.protocolVersion`) only while the `pressure-signals` beta is on; omitted when off and by older providers. Older coordinators ignore it ([pressure and drain signals](#pressure-and-drain-signals)) |
| `pressure` | `*ProviderPressureSignal` | `ProviderPressureSignal?` | opt | Optional pressure/drain snapshot; omitted while off or unpublished. Older coordinators ignore it ([pressure and drain signals](#pressure-and-drain-signals)) |
| `request_resume_protocol` | `int` | `Int?` | opt | `1`: the provider keeps an interrupted request's work for a matching dispatch ([request resume v1](#request-resume-v1)). A coordinator puts `_darkbloom_resume_id` in the sealed body only for a provider that registered `1`. Never on the member role; older coordinators ignore it |
| `resumable_requests` | `[]string` | `[String]?` | opt | The resume ids (64 lowercase hex each) of the requests the provider holds or runs, newest first: at most 64, and never more than it runs at once. A routing hint only: unsigned, it grants nothing, and a false entry costs only the coordinator's wait. Omitted when empty |

An attested registration is encoded by the raw-attestation encoder, not the
Codable one (`provider-swift/Sources/ProviderCore/Protocol/ProtocolCodec.swift`,
`encodeRegisterPreservingRawAttestation`). It writes every field the Codable
encoder writes, under the same presence rules: `execution_role` and the three
member fields only for the member role.
`attestedRegistrationCarriesEveryFieldAnUnattestedOneSends` in
`provider-swift/Tests/ProviderCoreTests/Protocol/ProtocolTests.swift` holds the
two encoders to the same fields. The one difference: an empty
`prefix_cache_v2_models`, `prefix_cache_memory_models` or
`tool_constraint_models` list is omitted, where the Codable encoder writes
`[]`; the coordinator reads an absent and an empty list the same way at
registration.

A verified registration whose durable state cannot be recovered after bounded
retries closes with WebSocket code **1013** (`StatusTryAgainLater`). It receives
no inference work while recovery is pending. The provider's normal reconnect
retries registration; this is a transient store failure, not failed attestation
([coordinator/api/provider/](https://github.com/Layr-Labs/darkbloom-platform/tree/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/provider), `VerifyProviderAttestation`;
[coordinator/api/provider/provider_restore.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/provider/provider_restore.go), `RestorePersistedProviderState`).

#### `sep_ephemeral_key_agreement`

Both `register` and `heartbeat` can carry the current advertisement as an
optional top-level field. It is omitted when the provider has no live hardware
key and by cluster members. Older coordinators, including 0.10.23, ignore it.

| JSON key | Type | Meaning |
|---|---|---|
| `protocol_version` | integer | `1` |
| `suite` | string | `sep-p256-ecdh-hkdf-sha256-aes256gcm-v1` |
| `public_key` | string | Base64 of the 65-byte uncompressed X9.63 P-256 public key |
| `epoch` | unsigned 64-bit integer | Process-local key generation, starting at 1 |
| `issued_at_ms`, `expires_at_ms` | signed 64-bit integers | Unix milliseconds marking the current key's advertised lifetime |
| `binding_signature` | optional string | Base64 of the DER P-256 ECDSA signature. Present for live advertisements |

The binding starts with the UTF-8 bytes of
`darkbloom-sep-ephemeral-key-agreement-binding-v1` followed by a NUL byte. The
fields that follow are version, suite, raw attestation signing key, X25519
public key, X9.63 P-256 key, epoch, issuance and expiry. Each field has a
four-byte big-endian length and its bytes. Integers use decimal UTF-8 text.

The envelope codec uses `version` (1), `epoch`, `ephemeral_public_key` (base64
X9.63) and `ciphertext` (base64 12-byte nonce, AES-GCM ciphertext and 16-byte
tag). Its transcript starts with the raw UTF-8 domain
`darkbloom.sep-p256-ecdh.v1` followed by length-prefixed version, epoch,
recipient and sender X9.63 keys, request ID, reservation ID and additional
context bytes. A reservation encodes as byte 0 if absent or byte 1 followed by
its UTF-8 bytes if present. HKDF-SHA256 uses the transcript as info and the
SHA-256 of the length-prefixed recipient and sender keys as salt. The same
transcript is the AES-GCM associated data. The coordinator signature digest
covers the raw sender key followed by the raw combined AES-GCM body.

Code is in `provider-swift/Sources/ProviderCore/Crypto/SEPEphemeralKeyAgreement.swift`
(`SEPEphemeralKeyAdvertisement`, `SEPEphemeralEnvelope`). See
[key rotation and verification](../architecture/security/encryption.md#ephemeral-secure-enclave-key-agreement).

#### `hardware`

Go `Hardware` · Swift `HardwareInfo`. All fields required.

| JSON key | Go | Swift |
|---|---|---|
| `machine_model` | `string` | `String` |
| `chip_name` | `string` | `String` |
| `chip_family` | `string` | `ChipFamily` (`"M1"`, `"M2"`, `"M3"`, `"M4"`, `"M5"`, `"M6"`, `"Unknown"`; `Protocol/Enums.swift`) |
| `chip_tier` | `string` | `ChipTier` (`"Base"`, `"Pro"`, `"Max"`, `"Ultra"`, `"Unknown"`) |
| `memory_gb` | `int` | `UInt64` |
| `memory_available_gb` | `float64` | `UInt64` |
| `cpu_cores` | `CPUCores` `{total, performance, efficiency}` (`int`) | `CpuCores` |
| `gpu_cores` | `int` | `UInt32` |
| `memory_bandwidth_gbs` | `float64` | `UInt32` |

#### `models[]`

Go `ModelInfo` · Swift `ModelInfo` (`Types.swift`).

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `id` | `string` | `String` | req | catalog build id |
| `size_bytes` | `int64` | `UInt64` | req | |
| `model_type` | `string` | `String?` | req in Go | |
| `quantization` | `string` | `String?` | req in Go | |
| `weight_hash` | `string` | `String?` | opt | SHA-256 of the weight files |
| `is_vision` | `bool` | `Bool?` | opt | v0.6.0+; Swift encodes only `true`; absent decodes `false` → never selected for media. A cluster member sends it (and `native_media_tools`, `native_media_controls`) only when its pair's placed mode serves a media contract, GLM-5.3-Flash or Qwen3.8 27B in tensor parallel, whatever the artifact declares; that slot is published only while READY reports the contract (`provider-swift/Sources/ProviderCore/Inference/Distributed/Membership/ClusterMemberPreparation.swift`, `registeredModel`, `requireRegisteredMedia`) |
| `native_media_controls` | `bool` | `Bool?` | opt | Per-model support for a JSON `response_format` and non-empty `tools` together with image or video input; absent/false is ineligible. Advertised only for the managed Nemotron Super serving identity with `is_vision` and a template that renders (`ToolChoiceEnforcementPolicy.advertisesNativeMediaControls`); a cluster member drops it with `is_vision`. Carried by registration and `models_update`; Swift omits nil and preserves explicit false. A coordinator with platform [#729](https://github.com/Layr-Labs/darkbloom-platform/pull/729) (on platform `dev`, not yet in production) sends such Nemotron Super requests only to a Mac that advertises it; one without #729 sends them to any Super Mac, and a Mac without this build refuses them. See [coordinator/registry/native_media_tools.go](https://github.com/Layr-Labs/darkbloom-platform/blob/820c2755a85b9a9e7b033ea488d2f8d53a0d57a6/coordinator/registry/native_media_tools.go) (`BuildNeedsNativeMediaControls`, `providerAdvertisesNativeMediaControlsLocked`) |
| `native_media_tools` | `bool` | `Bool?` | opt | Per-model forced-media/tool-result-media support; absent/false is ineligible. Requires `is_vision` and matching `tool_constraint_protocol`/`tool_constraint_models`. Carried by registration and `models_update`; Swift omits nil and preserves explicit false. See [coordinator/registry/native_media_tools.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/native_media_tools.go) (`providerSupportsNativeMediaToolsLocked`) |
| `template_render_ok` | `*bool` | `Bool?` | ptr | 0.6.5+; **explicit `false` survives the wire** and excludes the model from tool requests; absent = no opinion |
| `tool_constraint_template_hash` | `string` | `String?` | opt | binds grammar capability to the loaded template bytes |
| `estimated_memory_gb` | `float64` | `Double` | Go opt; Swift always encodes | Full load estimate in GiB; explicit native Qwen4 offload or MiMo LOAD declarations require the family-matched supplement and source/catalog consistency checks |
| `ssd_offloaded_weight_bytes` | `int64` | `UInt64?` | opt | Validated immutable payload excluded from native weight allocation; Swift omits nil/zero. It is not a KV cache byte count or a claim that OS-mapped pages use no RAM |
| `native_load_transient_bytes` | `int64` | `UInt64?` | opt | Qwen4 SSD-offload allowance or exact `mimo_v2` supplement above raw stored bytes: at least 1 GiB. Exact `glm5_next` likewise adds its supplement to raw source bytes (no disk × 1.2): native copies, tokenizer allowance and a `ceil(disk / 32)` residual, at least 1 GiB + 321 MiB, with no SSD subtraction; see [raw GLM quotation](model-registry-format.md#raw-glm-discovery-quotation). Checked addition and source/catalog floors apply; invalid/missing declarations retain platform legacy pricing. OS, activation and request-KV reserves are unchanged |
| `parameters` | — | `UInt64?` | Swift only | encoded by Swift, dropped by Go |

Both memory fields are defined by [coordinator/protocol/messages.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/messages.go)
(`ModelInfo`) and `provider-swift/Sources/ProviderCore/Protocol/Types.swift`
(`ModelInfo`). The coordinator accepts the offload estimate only for native
Qwen4 types, an ID matching the requested model, finite positive memory, and a positive offloaded
payload smaller than the artifact; it floors the estimate against padded
remaining weight bytes ([coordinator/registry/offloaded_weights.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/offloaded_weights.go),
`advertisedOffloadedMemoryGBLocked`). Missing/invalid declarations retain the
existing catalog/measurement policy. Exact `mimo_v2` additionally requires zero
SSD offload, positive source bytes, a checked supplement and a full estimate no
smaller than their sum. Its load floor retains the greater raw catalog/source
size plus the supplement once; callers supply raw decimal catalog GB, not GiB,
minimum RAM or a padded estimate. See [offloaded-weight admission](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/routing.md#ssd-offloaded-model-weights).

#### `privacy_capabilities`

Go `PrivacyCapabilities` · Swift `PrivacyCapabilities`. Six required
booleans: `text_backend_inprocess`, `text_proxy_disabled`, `sip_enabled`,
`anti_debug_enabled`, `core_dumps_disabled`, `env_scrubbed`. `sip_enabled` is
true only for Apple's default SIP configuration. `env_scrubbed` is true only
when the serving process reduced its environment to its allowlist at launch,
before MLX read it, held Core Image's and ImageIO's diagnostics (such as
`CI_PRINT_TREE`) at `0` since, has no Core Image or ImageIO setting that cannot
be held off stored as a preference, and kept no environment variable outside the
allowlist and no setting that writes request content (`ServingProcessEnvironment`);
a registration with no collected posture sends false. Optional boot-settings
fields follow: `sip_configuration` (`uint32`, the kernel's exact
`csr_get_active_config` value, 0 = default; omitted when it could not be read),
`secure_boot` (`full`, `reduced`, `permissive`, or `unknown` when the
Secure Boot report could not be read; only `full` is at Apple's default),
`secure_boot_read_failure` and `secure_boot_read_attempts` (only with
`unknown`: why the last read failed, one of `timed_out`, `launch_failed`,
`exit_status`, `exit_unobserved`, `output_too_large`, `output_unreadable`,
`not_json`, `no_report`, `no_value` or `unrecognized_value`, and how many reads
were attempted, a read whose `system_profiler` couldn't start included, as
`int`) and
`authenticated_root` (`bool`, whether the signed system volume check is
enabled: from the kernel's SIP value, which `csrutil` can only turn to
`false`; omitted when neither could be read,
`BootSecuritySnapshot.authenticatedRoot(kernel:command:)`). The provider reads an unread
Secure Boot report again for up to a minute at startup
(`SecureBootPolicy.readRetrying`) and, in a debug build on a Mac that serves
alone, once more before each connection while it stays unread
(`ProviderLoop.privacyCapabilitiesBeforeConnecting`). Coordinators that predate
the two read fields ignore them. A provider does not connect when
the kernel value is not 0, or, if it can't be read, `csrutil status` is not
`enabled.`, when Secure Boot is `reduced` or `permissive`, when authenticated
root is disabled, or when it runs inside a macOS sandbox it didn't set up
(`BootSecuritySnapshot.servingRefusals`); a `reduced` or `permissive` policy
found before a connection keeps it from registering (`RegistrationRefused`):
serving ends as at a stop and the service holds as at startup. A release build
also does not connect when the Secure Boot report or authenticated root can't be
read (`BootSecuritySnapshot.refusesUnread`), so it never registers `unknown` or
omits `authenticated_root`; a debug build only warns. The coordinator decides what a
reported value means for routing. Only me is unaffected. The optional
`serving_volume` (Swift only so far; an older coordinator ignores it) reports
where the provider runs from: `internal`, `network`, `disk_image`, `removable`,
`external` or `unknown` (`ServingVolumeCheck`; `unknown` when the volume could not be
read or described). `internal` grants nothing; another class can only narrow where
the provider is eligible. The optional `bundle_signature` (`bool`, Swift only so
far; an older coordinator ignores it) reports whether the running app bundle
matched its code signature (`SecurityPosture.bundleSignatureValid`; false when
`codesign` could not check it). A release build does not serve when it is false,
so a registering release provider reports `true`; it is omitted when unread.
Four more optional fields report the serving process's own hardening
(`ServingHardening`; an older coordinator ignores them, and they are absent when
unread): `ipc_policy` (`uint32`, the Mach IPC policy the kernel reports for the
process, e.g. 771 = 0x303, enhanced level V2; absent before macOS 26.4),
`platform_restrictions` (`bool`, Apple's platform restrictions apply: enhanced
level V1 or later and not relaxed), `process_integrity` (`bool`, every
`ServingHardening` condition holds; a release build does not serve when it is
false) and `developer_mode` (`bool`, AMFI Developer Mode; reported only). Like
`serving_volume`, they are self-reports.

#### Prefix-cache objects

| Object | Fields |
|---|---|
| `PrefixCacheV2Capability` | Required: `model_id`, `model_aggregate_hash`, `prompt_contract_id`, `block_hash_version` (`string`); `block_size` (`uint32`); `cache_epoch` (`string`); `enabled`, `ready` (`bool`). Optional `ready_boundary_mode` (`string`): absent/empty retains legacy SSD coverage; `checkpoint` permits only explicitly committed input endpoints. Unknown values are rejected; the field is invalid on resident capabilities. [coordinator/registry/cache_capabilities_v2.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/cache_capabilities_v2.go), `validatePrefixCacheCapability` / `validateMemoryPrefixCacheCapabilities` |
| `PrefixCacheModelStatus` | `model_id`; `backend` ∈ {`contiguous`, `paged`, `unknown`}; `replay_strategy` ∈ {`direct`, `frozen_full`, `tail_replay`, `none`, `unknown`}; `state` ∈ {`ready`, `pending`, `disabled`, `error`}; `reason` ∈ {`ready`, `config_disabled`, `weight_hash_unavailable`, `runtime_identity_unavailable`, `unsupported_layout`, `unsupported_backend`, `paged_hybrid_unsupported`, `scan_pending`, `scan_failed`, `disk_unavailable`, `cache_init_failed`}; optional `detail`, only behind `state` `error` and omitted otherwise, ∈ `SSDPrefixCacheConstructionFailure` raw values (`missing_weight_hash`, `unsupported_plan`, `unsafe_path`, `key_unavailable`, `ephemeral_key_unavailable`, `block_contract_mismatch`, `epoch_unavailable`, `prompt_contract_unavailable`, `identity_unavailable`, `layout_unavailable`, `write_budget_unavailable`, `cache_closed`). Coordinators that predate `detail` ignore it. Enums validated at the coordinator boundary; Swift `PrefixCacheStatusBackend` / `ReplayStrategy` / `State` / `Reason` (`Messages.swift`), `SSDPrefixCacheConstructionFailure` (`KVCacheSSD/SSDPrefixCacheFactory.swift`) |
| `PrefixCacheDonationOutcomeCount` | The wire outcome stays the fixed vocabulary; finer SSD write-budget denial reasons (`token_bucket_exhausted`, `priority_limited`, `ledger_cap_exhausted`, `ledger_contended`, `ledger_unavailable`) are provider-local `/metrics` only. `outcome` ∈ {`donated`, `below_effective_token_floor`, `no_complete_block`, `lossy_snapshot` (pre-0.8.0 compat), `incomplete_layer_state`, `stage_size_exceeded`, `write_rate_limited`, `write_priority_limited`, `write_queue_full`, `already_durable`, `already_queued`, `cache_closed`, `disk_unavailable`, `write_failed`, `host_memory_unavailable`, `cache_epoch_changed`, `cache_maintenance_busy`, `disk_space_insufficient`, `unsafe_cache_root`, `write_io_failed`, `existing_cache_unreadable`, `cache_entry_evicted`, `skipped_novel`}; `count` (`uint64`, monotonic per process). `cache_maintenance_busy` is emitted only by providers older than the per-file eviction change. Unknown future outcomes are ignored individually by older coordinators. [coordinator/registry/cache_eligibility.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/cache_eligibility.go), `PrefixCacheDonationOutcomes`; Swift `PrefixCacheDonationOutcome` (`Messages.swift`). |
| `PrefixCacheAnchor` | `chain_hash` (lowercase SHA-256 hex), `token_count` (block-aligned `int`) |

### `heartbeat`

Go `HeartbeatMessage` · Swift `ProviderMessage.Heartbeat`. Built by
`buildHeartbeatJSON` (`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient+Registration.swift`);
consumed by `Registry.Heartbeat` ([coordinator/registry/heartbeat.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/heartbeat.go)). The
default cadence is the `heartbeat_interval_secs` row of
[`cli-reference.md` → `provider.toml` keys](../provider/cli-reference.md#providertoml-keys-read-by-the-cli);
the liveness timeout and what happens when heartbeats stop (stale → evicted,
in-flight requests) are owned by
[scheduling.md → Heartbeat cadence and eviction](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/scheduling.md#heartbeat-cadence-and-eviction);
the sinks of each field are in [telemetry-inventory.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/telemetry-inventory.md).

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `status` | `string` | `ProviderStatus` | req | `"idle"`, `"serving"` or `"draining"` (`Protocol/Enums.swift`, `ProviderStatus`; Go `HeartbeatStatusDraining`). A draining heartbeat excludes the provider from new routing; idle/serving clears the mark ([coordinator/registry/drain_state.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/drain_state.go), `applyHeartbeatDrainStateLocked`). |
| `active_model` | `*string` (**no** `omitempty`) | `String?` (`encodeIfPresent`) | see note | **Intentional asymmetry.** Go always emits the key and writes `null` when nil; Swift omits the key when nil. Both decode to nil = no model is generating right now, and the coordinator treats `null` and absent identically |
| `stats` | `HeartbeatStats` | `ProviderStats` | req | [`stats`](#stats) |
| `warm_models` | `[]string` | `[String]` | opt | resident models; Swift omits when empty |
| `system_metrics` | `SystemMetrics` | `SystemMetrics` | req | `memory_pressure` (`float64`, 0–1), `cpu_usage` (`float64`, 0–1), `thermal_state` ∈ {`nominal`, `fair`, `serious`, `critical`} |
| `model_autopilot` | `*ModelAutopilotState` | `ModelAutopilotSnapshot?` | opt | Explicit consent and resident ownership; [state object](#model_autopilot-state). Missing state does not grant consent; scheduling/reconciliation requires a fresh paired backend-capacity snapshot |
| `backend_capacity` | `*BackendCapacity` | `BackendCapacity?` | opt | nil on old providers; [`backend_capacity`](#backend_capacity) |
| `sep_ephemeral_key_agreement` | — | `SEPEphemeralKeyAdvertisement?` | opt | [Current signed P-256 key advertisement](#sep_ephemeral_key_agreement), refreshed when the key rotates |
| `prefix_cache_protocol` | `int` | `Int?` | opt | Swift omits nil/0. Coalescing (below) omits this together with the four further `prefix_cache_*` keys |
| `prefix_cache_v2_models` | `*[]PrefixCacheV2Capability` | `[…]?` | ptr | omitted (old provider) vs authoritative `[]` (v2 provider clearing its live set); coalesced heartbeat omission (below) when all five keys are absent means unchanged |
| `prefix_cache_memory_models` | `*[]PrefixCacheV2Capability` | `[…]?` | ptr | omitted preserves resident inventory; `[]` clears it; protocol downgrade clears it; `UpdatePrefixCacheSnapshot`, [coordinator/registry/cache_snapshot.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/cache_snapshot.go) |
| `prefix_cache_statuses`, `prefix_cache_donation_outcomes` | `*[]…` | `[…]?` | ptr | same pointer rule; a complete-checkpoint store whose startup scan fails reports `error` / `scan_failed` (`SSDHybridCheckpointStore+Maintenance.swift`, `markScanFailed`) |

With `DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE` on (default off; provider
[configuration](configuration.md#ssd-prefix-cache)), a heartbeat whose
advertisement equals the snapshot last sent on that connection omits all five
`prefix_cache_*` keys together. The first heartbeat after registration, any
changed snapshot and at least every 60 seconds send them in full; registration
never coalesces. The provider records a send only after the transport confirms
the frame was written, so a failed write leaves the next heartbeat full. A
coordinator that supports coalescing retains the connection's previous snapshot
on omission; older coordinators do not, so keep the switch off against them.
With the switch off (default) every heartbeat carries the full advertisement
exactly as before.
| `apns_device_token`, `apns_environment` | `string` | `String?` | opt | late or rotated APNs token so the coordinator can re-arm a code challenge without a reconnect; the token alone never grants `CodeAttested` |
| `busy_reason`, `busy_since_ms`, `busy_addon` | — | `ProviderBusy?` | opt | Only beside `status: draining` while an add-on holds the provider or the owner pause is on; [add-on hold busy fields](#add-on-hold-busy-fields) |
| `pressure_protocol` | `int` | `Int?` | opt | `1` only while the `pressure-signals` beta is on; omitted when off and by older providers. Older coordinators ignore it |
| `pressure` | `*ProviderPressureSignal` | `ProviderPressureSignal?` | opt | Optional pressure/drain snapshot, omitted while off or unpublished; [pressure and drain signals](#pressure-and-drain-signals) |
| `coordinator_connection_check` | `string` | `String?` | opt | How this connection compares with the build's coordinator host and certificate authorities: `matches`, `host_differs`, `certificate_differs` or `host_and_certificate_differ` (`CoordinatorServerPin.Report`, [encryption.md → Coordinator connection](../architecture/security/encryption.md#coordinator-connection)). Recorded during the TLS handshake; omitted for a connection without TLS or one a debug build pins to a local test certificate. A release build refuses a connection that differs, so its heartbeats carry only `matches`; a debug build continues and reports the difference |

#### `stats`

Go `HeartbeatStats` · Swift `ProviderStats`. All `int64` in Go, `UInt64` in
Swift; cumulative per provider session and delta-merged by the registry.
`requests_served` and `tokens_generated` are required; the rest are `omitempty`.

| Group | Keys |
|---|---|
| Serving | `requests_served`, `tokens_generated` |
| Cancels and errors | `cancellations_received`, `cancellations_before_output`, `cancellations_partial_complete`, `generation_errors_after_output`, `chunk_encryption_errors`, `stream_closed_without_terminal`, `cancel_during_model_load`, `usage_gaps` |
| Profiler cancel accounting (absent on pre-profiler providers) | `cancel_stage_pre_accept_total`, `cancel_stage_pre_engine_total`, `cancel_stage_prefill_total`, `cancel_stage_decode_total`, `cancel_stage_post_terminal_total`, `tokens_after_cancel_total`, `cancel_abort_ns_sum` |

#### `backend_capacity`

Go `BackendCapacity` · Swift `BackendCapacity` (`Types.swift`). Slot semantics
and how the scheduler reads them: [../architecture/scheduling.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/scheduling.md).

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `slots` | `[]BackendSlotCapacity` | `[BackendSlotCapacity]` | req | [`slots[]`](#slots) |
| `whole_mac_service_retirement_protocol` | `int` | `Int?` | opt | `1` opts this connection into explicit attempt retirement via [`service_reservation_released`](#service_reservation_released); sticky after an accepted capacity report with a service total. Omission/unknown version on a new connection retains legacy terminal cleanup |
| `whole_mac_service_used` | `*float64` | `Double?` | opt | Fraction of the shared machine service allowance owned by requests until engine retirement; `[0,1]` |
| `whole_mac_service_reservations` | `[]WholeMacServiceReservation` | `[WholeMacServiceReservation]` | opt | Exact coordinator attempts included in the aggregate above; omitted when empty, including local-only work. Missing decodes to an empty list; [entry schema and reconciliation](#service-reservation-correlation) |
| `gpu_memory_active_gb`, `gpu_memory_peak_gb`, `gpu_memory_cache_gb` | `float64` | `Double` | req | Metal active / peak / reclaimable cache, shared across slots |
| `total_memory_gb` | `float64` | `Double` | req | |
| `free_for_load_gb` | `*float64` | `Double` (always encoded) | ptr | **The single source of truth for cold-load admission**: max additional model-weight GB loadable now, net of the unified-memory cap (`defaultCapFraction`, [`../architecture/hardware-support.md#constants`](../architecture/hardware-support.md#constants)), the OS/operator reserve and activation + minimum-KV headroom, clamped to real OS-available memory, with idle resident models counted as evictable. Nil (legacy provider) → the coordinator falls back to its total-memory heuristic |
| `load_usable_gb` | `*float64` | `Double?` | opt | Owner diagnostic: live GB available to the no-eviction load gate before activation/minimum-KV headroom. Zero is an observed zero; omission means an older provider or invalid sample. Not a routing input. |
| `load_headroom_gb` | `*float64` | `Double?` | opt | Owner diagnostic: current serving-set activation + minimum-KV reserve. A cold model needs `estimated_memory_gb + load_headroom_gb` out of `load_usable_gb`. Not a routing input. |
| `load_transition_active` | `*bool` | `Bool?` | opt | Owner diagnostic: a model load or load-gate update is in flight, possibly before a slot exists. When true, defer a cold-load memory verdict; omission means older provider. Not a routing input. |
| `mlx_cache_reclaimer` | `*MLXCacheReclaimerTelemetry` | `MLXCacheReclaimerTelemetry?` | opt | cumulative allocator-reclaim counters (`uint64`, reset on restart): `cache_limit_bytes`, `sweep_signals`, `reclaims`, `reclaimed_bytes`, `last_reclaimed_bytes`, `last_reclaim_duration_ms` |
| `capacity_seq` | `uint64` | `UInt64` | opt | per-connection monotonic snapshot sequence; the coordinator discards stale or reordered snapshots, and any `seq > 0` marks the connection quote-capable (`capacity_probe`). 0/omitted = legacy last-write-wins |
| `telemetry` | `*CapacityTelemetry` | `CapacityTelemetry?` | opt | [`backend_capacity.telemetry`](#backend_capacitytelemetry) |
| `prefix_cache_maintenance` | `*PrefixCacheMaintenanceTelemetry` | `PrefixCacheMaintenanceTelemetry?` | opt | Process-lifetime whole-root removal counters: `ttl_expired_total`, `budget_evicted_total`, `temp_removed_total`; includes unloaded models, separate from active-store evictions |

#### Service reservation correlation

Go `WholeMacServiceReservation` ([coordinator/protocol/whole_mac_service.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/whole_mac_service.go)) ·
Swift `WholeMacServiceReservation`
(`provider-swift/Sources/ProviderCore/Protocol/WholeMacServiceReservation.swift`).
Each `whole_mac_service_reservations[]` entry has this shape:

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `id` | `string` | `String` | req | Opaque UUID echoed from the attempt's [`service_reservation_id`](#inference_request); independent of the client request ID |
| `used_fraction` | `float64` | `Double` | req | Actual service allowance still held by this attempt; finite and in `(0,1]` |

The provider snapshots the aggregate and this list atomically. Entries remain
until engine retirement; local or legacy work without an attempt ID contributes
only to the aggregate. Lists are bounded to 64 unique UUIDs, and their fractions
must sum to no more than `whole_mac_service_used`. With a reported aggregate,
malformed correlation metadata fails admission closed at full usage.

The coordinator credits overlap only for an exact attempt ID, adding every
unmatched pending or terminal-shadow charge and any positive difference between
a matched local reservation and its reported fraction. Omitting the list while reporting the
total is supported but conservatively counts all pending and shadow reservations
in addition to that total. Omitting the total retains legacy admission only before
retirement-protocol opt-in; afterward omission fails service admission closed
and cannot reset ownership. The list alone cannot establish overlap. Receipt
time never proves inclusion. Terminal shadows are frozen attempt UUID/fraction
pairs retained until explicit release; absence from a heartbeat, even at a newer
`capacity_seq`, does not prove retirement.

#### `slots[]`

Go `BackendSlotCapacity` · Swift `BackendSlotCapacity`. One entry per loaded
model. Every engine-health, `kv_backend` and `telemetry` field is **measurement
only**: the coordinator decodes them into the routing snapshot but does not gate
routing on them.

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `model` | `string` | `String` | req | |
| `state` | `string` | `String` | req | Coordinator accepts `running`, `idle`, `idle_shutdown`, `crashed`, `reloading`; `registry.SlotStateFold` ([coordinator/registry/gate_reason.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/gate_reason.go)) folds anything else to `other`. The v0.8.16 provider emits `running`, `idle`, `crashed`, `reloading` (`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Capacity.swift`); `idle_shutdown` stays accepted for older providers. `idle` means the model **is loaded** (`slotStateModelLoaded`, [coordinator/registry/scheduler.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/scheduler.go)); `reloading`/`crashed` make the slot unroutable |
| `num_running`, `num_waiting` | `int` | `UInt32` | req | |
| `max_concurrency` | `int` | `UInt32` | opt | |
| `performance_profile` | `*ServingPerformanceProfileReference` | `ServingPerformanceProfileReference?` | opt | Reviewed profile identity; omitted when no exact qualified profile applies |
| `prompt_work_identity` | `*PromptWorkIdentity` | `PromptWorkIdentity?` | opt | Loaded engine artifact and prompt renderer identity, independent of prefix-cache enablement; missing evidence keeps heuristic count admission |
| `deadline_profile` | `*DeadlinePerformanceProfileReference` | `DeadlinePerformanceProfileReference?` | opt | Exact scheduler identity for measured first-content cells; grants no concurrency or chunk-policy change |
| `deadline_work` | `*DeadlineWork` | `DeadlineWork?` | opt | Coherent existing-owner work bounds; [schema below](#slotsdeadline_work) |
| `performance_measurements` | `*PerformanceMeasurements` | `PerformanceMeasurements?` | opt | Transient routing observations; [schema below](#slotsperformance_measurements) |
| `request_limits` | `*SlotRequestLimits` | `SlotRequestLimits?` | opt | The request sizes a cluster pair leader's slot serves; [schema below](#slotsrequest_limits). Omitted by a single Mac's slot and by providers before 0.10.10 |
| `active_tokens` | `int64` | `Int64` | req | Σ (prompt + completion) tokens over running requests |
| `max_tokens_potential` | `int64` | `Int64` | req | Σ `max_tokens` over running requests |
| `observed_decode_tps` | `float64` | `Double` | opt | EWMA of per-request decode TPS; omitted when unmeasured, and when the slot is idle and its newest decode sample is older than `DARKBLOOM_DECODE_RATE_IDLE_MAX_AGE_SECONDS` (30 minutes by default), unless the connected coordinator advertises `trust_status.coordinator_features` `decode_rate_age_decay` |
| `observed_decode_tps_age_ms` | (not read yet) | `Int64?` | opt | Milliseconds since the newest sample that moved `observed_decode_tps` (a reply of at least 32 tokens, or a calibration cell; `EngineV2Bridge.publishedDecodeAt`). Sent only with a published rate. Informational in this release: the provider's rate and the coordinator's ranking are unchanged until the coordinator reads it (`DecodeRateIdleAge.publishedAgeMilliseconds`) |
| `observed_prefill_tps` | `float64` | `Double` | opt | Cold-prefill engine-phase EWMA, published at prompt completion; omitted when unmeasured |
| `active_token_budget_used`, `active_token_budget_max`, `queued_token_budget` | `int64` | `Int64` | opt | `queued_token_budget` is hard-coded `0` by the v0.8.16 provider (`backendSlotCapacity`, `EngineV2Bridge+Capacity.swift`), so it is always omitted |
| `kv_bytes_per_token` | `int64` | `Int64` | opt | Capacity price per reserved token (prompt + max output), excluding fixed per-request bytes; it divides `active_token_budget_max`. A GLM slot reports target KV plus native step scratch and embedded-MTP state per token; its capacity also excludes one step's setup |
| `model_load_time_ms` | `int64` | `Int64` | opt | measured cold load; omitted when unmeasured |
| `kv_backend` | `*string` | `String?` | ptr | resolved KV kind `"paged"` or `"contiguous"`. **Nil = unknown** (pre-0.8.0 provider), never read as `contiguous`; a non-nil `""` still marshals as `"kv_backend":""` |
| `kv_backend_fallback_reason` | `*string` | `String?` | ptr | why the slot is not on the requested backend: `kill_switch`, `"kernel_preflight: …"`, `"physical_capacity: …"`, `"ineligible: …"`, `"pool_construction_capacity: …"`. **Absent = did not degrade** (the opposite rule to `kv_backend`). Untrusted free text; `registry.KVBackendFallbackTag` ([coordinator/registry/kv_backend.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/kv_backend.go)) folds it to a bounded class before any metric tag |
| `steps_executed`, `admits`, `first_tokens_emitted` | `int64` | `Int64` | opt | cumulative engine-health counters |
| `seconds_since_last_step`, `seconds_since_last_first_token` | `float64` | `Double` | opt | |
| `wedge_suspected` | `bool` | `Bool` | opt | provider-computed: ≥ N consecutive admits, 0 first tokens, ≥ T s |
| `eval_in_flight_ms`, `idle_clear_in_flight_ms` | `int64` | `Int64` | opt | ms the current blocking eval / idle clear has run. `eval_in_flight_ms` comes from `EvalProbe.currentEvalElapsedMs`; `idle_clear_in_flight_ms` is never set by v0.8.16 |
| `telemetry` | `*SlotTelemetry` | `SlotTelemetry?` | opt | [`slots[].telemetry`](#slotstelemetry); **presence is the "profiler-aware provider" sentinel** — omission ≠ empty object |
| `prefix_cache` | `*PrefixCacheTelemetry` | `PrefixCacheTelemetry?` | opt | [Durable cache observation](#slotsprefix_cache); no store or disabled stats tick means absent |
| `paged_storage` | `*PagedStorageTelemetry` | `PagedStorageTelemetry?` | opt | [Paged storage observation](#slotspaged_storage); absent means uninstrumented, never zero ownership |

#### `slots[].request_limits`

Optional `SlotRequestLimits` ([coordinator/protocol/slot_request_limits.go](https://github.com/Layr-Labs/darkbloom-platform/blob/e7d0a03f1cab0bf4a8b8b6a0b61f49490760bd90/coordinator/protocol/slot_request_limits.go),
`provider-swift/Sources/ProviderCore/Protocol/SlotRequestLimits.swift`). It
describes the whole cluster, every member included. Only the member that serves
the cluster (its leader) sends it, on the cluster's slot, in every heartbeat.
Every value is a token count.

| JSON key | Presence | Meaning |
|---|---|---|
| `max_prompt_tokens` | req | The cluster refuses a longer prompt (`prompt_too_long`) |
| `max_output_tokens` | req | The cluster cuts a larger `max_tokens` to it, as one Mac cuts to its window |
| `max_context_tokens` | req | The cluster cuts `max_tokens` to what the prompt leaves of it, and refuses a prompt that fills it (`context_length_exceeded`) |
| `serving_context_tokens` | opt | The longest prompt plus `max_tokens` that every member's memory admits now: the minimum over the ranks (`ClusterWorkerPair.servingContextTokens`), at most `max_context_tokens`. Each rank works its own out again while idle. A longer request is refused for capacity (`request_exceeds_node_budget`). Omitted, never `0`, when the owner states none; a ready cluster always states one |

The first three are what the cluster serves in its generation mode
(`DistributedResidentExecutionProfile.served`,
`ClusterModelFeaturePolicy.servedProfile`). In tensor parallel, that is the
worker's whole profile: for Qwen3.8 27B, 262,143 prompt tokens, 65,536 output
tokens and a 262,144-token context. Gemma 4 26B serves its whole profile in the
pipeline too: 262,143 prompt tokens, 32,768 output tokens and a 262,144-token
context. In any other mode, it is the memory plan's request: 32,768 prompt and
32,768 output tokens in a 65,536-token context, and the pipeline's ranks refuse
any reservation beyond it. The leader refuses a prompt outside these limits
before it asks any rank, and cuts a larger `max_tokens` to fit.

A change of `request_limits` is a material capacity change
(`CapacityHeartbeatMateriality`): the next capacity rebuild, when a request
starts or ends, sends it at once as an event heartbeat. A serving context that
moves while the cluster idles rides the next 5-second baseline heartbeat. The
coordinator drops the whole object when a required value is not positive, when
one is above 1,048,576, or when the context is below the prompt or output limit.
It caps `serving_context_tokens` at the context. It then holds every request
routed to the cluster to these limits.

#### `slots[].prefix_cache`

Optional `PrefixCacheTelemetry` ([coordinator/protocol/prefix_cache_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/prefix_cache_telemetry.go),
`provider-swift/Sources/ProviderCore/Protocol/PrefixCacheTelemetry.swift`). Absence
means uninstrumented; all numbers are unsigned 64-bit integers. The console
mirror is `PrefixCacheTelemetry` in [console-ui/src/app/providers/types.ts](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/console-ui/src/app/providers/types.ts).
These heartbeat-only additions do not change canonical registration signatures.

| JSON fields | Meaning |
|---|---|
| `kind` | Closed `attention_blocks` or `complete_checkpoint` |
| `generation`, `sample_seq`, `sample_age_ms` | Loaded-cache generation, observation sequence, monotonic observation age; generation/sequence must be positive. Only the stats tick increments `sample_seq`; every capacity refresh advances age |
| `entries`, `disk_bytes`, `staging_bytes` | Current index entries, indexed on-disk bytes, live staging bytes at the observation |
| `stages_total`, `files_written_total`, `written_bytes_total` | Store-lifetime successful stages, writes and bytes; attention writes include sidecars |
| `donation_drops_total`, `corrupt_drops_total`, `evictions_total` | Existing store drop counters and active-store disk-budget removals. For complete checkpoints, `donation_drops_total` is queued-write `writesDropped`; prequeue refusals appear only in the separate donation outcome snapshot, which classifies every exported endpoint attempt |
| `ttl_expired_total` | Optional attention-store TTL removal counter; whole-root TTL maintenance uses the process counters above |
| `recurrent_capture_disarmed_packed_total` | Optional complete-store counter: recurrent (GDN/SSM) donors whose checkpoint capture a packed prefill cohort disarmed, once per request (requests, including prompts below the 1,024-token floor that could never have written a file); absent from attention stores and from providers before the chunk-agnostic capture rule |
| `io` | Optional complete-store `PrefixCacheIOTelemetry`; absent for attention stores whose read/duration counters are not instrumented |
| `io.staging_peak_bytes` | Peak charged staging reservation over this store's lifetime |
| `io.files_read_total`, `read_bytes_total`, `stage_read_bytes_total`, `donation_read_bytes_total` | Store-lifetime read attempts/bytes, with stage and donor-authentication byte components |
| `io.stage_us_total`, `write_us_total` | Cumulative wall time in microseconds; stage includes refused attempts, write includes donor authentication and maintenance. These are not latency samples |

`ClampPrefixCacheTelemetry` ([coordinator/internal/registry/capacityvalue/prefix_cache_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/registry/capacityvalue/prefix_cache_telemetry.go))
and `reconcileCapacitySamples` ([coordinator/registry/capacity_sample_freshness.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/capacity_sample_freshness.go))
drop unknown kinds/zero sequence,
cap entries at `1 << 32`, gauge bytes at `1 << 50` and other measurements at
`1 << 60`, and prevent repeated/reordered observations rolling back a live
baseline. Samples older than `capacitySampleFreshMS = 5 * 60 * 1000`
remain visible with age but do not produce current gauges or counter deltas
([coordinator/internal/provider/heartbeat/provider_prefix_cache_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/provider/heartbeat/provider_prefix_cache_telemetry.go)). None of these values
change routing or memory admission.

#### `slots[].paged_storage`

Optional `PagedStorageTelemetry` ([coordinator/protocol/paged_storage_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/paged_storage_telemetry.go)),
mirrored in `provider-swift/Sources/ProviderCore/Protocol/PagedStorageTelemetry.swift`
and [console-ui/src/app/providers/types.ts](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/console-ui/src/app/providers/types.ts). `PagedStorageTelemetryAdapter` reads
the immutable native queue capture through `EngineV2Bridge.backendSlotCapacity`. The object is observational, outside canonical registration signature
inputs. Older peers can omit or ignore it. All numeric fields are unsigned
64-bit integers; the optional fields distinguish missing instrumentation from
an observed zero.

| JSON fields | Meaning in `PagedStorageTelemetry` |
|---|---|
| `kind` | Closed value `segmented`; other values are dropped |
| `generation`, `sample_seq`, `sample_age_ms` | Pool generation, actual capture sequence, and monotonic capture age in milliseconds. Generation and sequence must be positive; a heartbeat must not create a new capture |
| `grant_bytes`, `committed_bytes` | Pool grant and actual allocated native segment bytes at capture time |
| `reserved_page_bytes`, `live_page_bytes` | Worst-case page bytes promised to admitted requests, window-capped where applicable; pages with live references. These overlap committed ownership and must not be added to it |
| `poison_bytes`, `slack_bytes`, `over_grant_bytes` | Segment guard-page ownership; usable logical slack `max(committed − allocator_padding − poison − reserved_page, 0)`; `max(committed − grant, 0)` |
| `allocator_padding_bytes` | Optional retained allocator bytes beyond logical segment storage. These bytes cannot hold KV pages and are excluded from slack |
| `last_allocation_allowance_bytes` | Optional unused conservative allowance released after the latest successful preparation. This is a last-operation gauge, not retained memory or a cumulative counter |
| `segment_count`, `address_pages` | Segment and logical address-page counts |
| `nominal_kv_bytes`, `physical_floor_overhead_bytes` | Optional Admission nominal KV accounting, including safely detached retiring owners; `max(physical_floor − nominal_kv, 0)`. These overlap other ownership gauges |
| `allocation_failures_total`, `admission_refusals_total` | Optional cumulative native preparation/evaluation failures and preallocation physical-floor ledger refusals, respectively |
| `grant_refusals_total`, `grant_epoch_retries_total` | Optional cumulative grant-policy refusals and discarded preparations after grant-epoch changes |

`PagedKVPool.segmentStorageSnapshot` assigns the pool UUID, sequence and
monotonic capture time. The provider maps pool UUIDs to positive numeric
generations below `1 << 53`; it does not send UUID metric labels. Repeated or
regressed captures retain their values and age from their original capture.
Off-queue grant changes update the separate slot capacity fields immediately
and leave the entire `paged_storage` observation unchanged until a queue capture.
Missing instrumentation is omitted; it does not manufacture zero ownership.

`ClampPagedStorageTelemetry` ([coordinator/internal/registry/capacityvalue/paged_storage_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/registry/capacityvalue/paged_storage_telemetry.go))
caps byte gauges at `1 << 50`, segment/address counts at `1 << 32`, and age and
counters at `1 << 60`. `reconcileCapacitySamples` uses the same freshness policy
as prefix-cache observations: repeated or regressed sequences retain the old
sample and advance its age by coordinator elapsed time. Missing samples clear
the baseline; a changed generation seeds a new one. No unbounded pool history
is retained. `reconcileCapacitySamplesLocked` keeps a separate accepted-sample
clock: rejected capacity frames update liveness without resetting sample age.
`recordPagedStorageTelemetry`
([coordinator/internal/provider/heartbeat/provider_paged_storage_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/provider/heartbeat/provider_paged_storage_telemetry.go)) emits age/freshness even
for repeated samples, but emits ownership gauges and positive counter deltas
only for new samples within the existing five-minute freshness limit. The
first observation, reload, missing optional counter, or decreasing counter
contributes no delta. These values do not affect routing or admission.

#### `slots[].telemetry`

Go `SlotTelemetry` ([coordinator/protocol/profile.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/profile.go)) · Swift `SlotTelemetry`
(`InferenceProfile.swift`). Every numeric is `*T` + `omitempty` in Go and
optional in Swift; inside a present object an absent numeric reads as 0.
Clamped by `registry.clampBackendCapacity`; persisted to `fleet_snapshots`
([../architecture/system-profiler.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/system-profiler.md)).

| JSON key | Type | Meaning |
|---|---|---|
| `queued_prefill_tokens` | `int64` | Σ prompt tokens of requests whose engine submit has not returned |
| `partial_prefill_rows` | `int64` | admitted rows with no first token yet |
| `prefill_tokens_total` | `int64` | Actual computed prompt/suffix tokens at prompt completion, including later cancellations |
| `prefill_requests_total` | `int64` | Prompt-completion count paired with actual work, including fully reused zero-work prompts |
| `generated_tokens_total`, `generation_requests_total` | `int64` | Actual output and terminal counts, including partial cancelled generations |
| `isolated_prefill_tps` | `float64` | isolated prefill EWMA |
| `ewma_initialized` | `bool` | whether `isolated_prefill_tps` has a sample |
| `pump_tasks` | `int64` | live stream-pump tasks |
| `mtp_rounds_total`, `mtp_proposed_total`, `mtp_accepted_total` | `int64` | cumulative MTP counters |
| `kv_bytes_in_use`, `kv_bytes_capacity` | `int64` | raw bytes |
| `eval_in_flight_ms` | `int64` | same read as the slot-level key |
| `step_wall_ns_total`, `decode_rows_total` | `int64` | cumulative engine counters (slice 3) |

#### `slots[].performance_measurements`

`slots[].performance_profile` optionally names reviewed release data with `id`,
`runtime_revision` and `context_tokens`; optional `mtp` binds the actual verified
assistant artifact and effective decode settings (`enabled`, `artifact_sha256`,
`max_draft_tokens`, optional `fixed_draft_tokens`, `max_speculative_batch`,
`verification_mode`, `max_automatic_rectangular_tokens`). Omission means plain
target execution. The reference carries no self-certified curve or margin.
The coordinator resolves the reference against its own catalog and registered
model artifact. Go [coordinator/protocol/performance_profile.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/performance_profile.go) and Swift
`provider-swift/Sources/ProviderCore/Protocol/ServingPerformanceProfileReference.swift`
define the mirror.

`performance_measurements` is defined in
[coordinator/protocol/performance_measurements.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/performance_measurements.go) and
`provider-swift/Sources/ProviderCore/Protocol/PerformanceMeasurements.swift`:

| Key | Meaning |
|---|---|
| `epoch` | Per-engine measurement lifetime; replacement resets counter baselines |
| `isolated_prefill`, `contended_prefill`, `decode`, `delivered_decode`, `end_to_end` | Optional `{tokens_per_second, sample_count, sample_age_ms}` observations; age is elapsed time since the newest observation at snapshot, even if an older completed observation arrives later |
| `workload_buckets` | Bounded numeric buckets with `phase` (`prefill`, `decode`, `native_media_prefill`), `prompt_token_bucket`, `context_token_bucket`, `cache_state`, `contention`, `other_model_activity`, `observation`, and optional `concurrent_requests` (peak observed request overlap; 1–64; omitted by legacy providers) |

The Swift producer applies the same age rule independently to each workload
bucket and current-posture series
(`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EnginePerformanceMeasurements.swift`,
`EnginePerformanceMeasurements.observe`).
Completed samples retain the existing receipt-order EWMA and sample counts;
snapshot time does not replace observation time. Wire fields are unchanged.

`native_media_prefill` records the target decoder's actual computed suffix for
owner-bound native media, after encoder preparation. It retains cache and
overlap classification but never updates `isolated_prefill` or
`contended_prefill`, and does not establish deadline or capacity eligibility.
Older coordinators discard this unknown diagnostic phase; existing scalar
observations and wire-message shapes remain compatible.

Prompt-completion receipts request a capacity refresh. Changed measurement
epochs, sample counts or cumulative work counters trigger the existing
rate-limited event heartbeat; sample-age changes alone do not. This uses the
existing payload and requires no additional wire message
(`CapacityHeartbeatMateriality`,
`provider-swift/Sources/ProviderCore/CapacityEventHeartbeats.swift`).

New peers use count/epoch/age to prevent heartbeat replay from refreshing old
samples. Malformed evidence clears its signal. Older peers may omit the entire
object and keep legacy changed-EWMA freshness behavior. No prompt text, token IDs
or cache keys appear in these measurements. Shared profiler fixtures pin the
Go/Swift shape; these are transient capacity fields, not persisted profiler
telemetry or telemetry-event fields. Numeric work counters remain in
`slots[].telemetry`; the epoch and bucket list are excluded from persisted
numeric-only provider telemetry.

#### `slots[].prompt_work_identity`

`PromptWorkIdentity` in [coordinator/protocol/prompt_work.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/prompt_work.go) mirrors
`provider-swift/Sources/ProviderCore/Protocol/PromptWork.swift`. The optional
object contains lowercase SHA-256 `model_artifact_hash` and `prompt_contract_id`
strings from the loaded engine's verified factory identity. It contains no
prompt content and does not enable prefix caching. Identity changes are material
capacity changes (`CapacityHeartbeatMateriality`).

The coordinator requires both values to match before using request count
provenance or an exact cache-plan count. A malformed or mismatched explicit
identity stays unqualified; it cannot borrow an older cache capability. Providers
without this field can establish the same pair through their existing validated
SSD or memory cache capability. Otherwise counts remain heuristic. These rules
do not change physical reservations, consumer usage or billing.

#### `slots[].deadline_profile`

Go `DeadlinePerformanceProfileReference` in
[coordinator/protocol/deadline_profile.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/deadline_profile.go) mirrors
`provider-swift/Sources/ProviderCore/Protocol/DeadlinePerformanceProfileReference.swift`.
The coordinator resolves this reference against a separate reviewed deadline
catalog. It cannot change serving width, mixed-prefill policy or memory limits.

| Key | Meaning |
|---|---|
| `id`, `runtime_revision` | Immutable reviewed deadline profile and serving runtime |
| `configured_context_tokens` | Exact constructed context limit; individual measured cells may cover a smaller domain |
| `effective_max_concurrency` | Actual constructed scheduler width, not a requested override |
| `prefill_chunk_size`, `solo_prefill_stripe_tokens`, `max_concurrent_partial_prefills`, `mixed_prefill_token_cap` | Exact scheduler settings; optional fields preserve absence versus explicit values |
| `mtp` | Optional verified assistant identity/settings, with the same shape as `performance_profile.mtp` |
| `minimum_whole_mac_quiescence_ms` | Required explicit measured idle prerequisite; zero is distinct from absence |
| `minimum_nominal_stability_ms` | Required observed nominal/non-Low-Power stability interval |
| `power_mode` | Required exact measured power policy, currently `automatic` |

Changing any scheduler identity field withdraws the profile. Neither the
reference nor a heartbeat supplies calibrated rates or claims measured coverage
for the full configured context. Unsupported cells retain conservative fallback.
Missing applicability fields invalidate the reference. The provider withdraws
it during ineligible posture or activity; the coordinator also requires explicit
nominal thermal state and `backend_capacity.telemetry.low_power_mode=false`.

#### `slots[].deadline_work`

Optional Go `DeadlineWork` / Swift `DeadlineWork`, defined in
[coordinator/protocol/deadline_work.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/deadline_work.go) and
`provider-swift/Sources/ProviderCore/Protocol/DeadlineWork.swift`.

| Key | Meaning |
|---|---|
| `version` | `1`; unknown versions cannot qualify |
| `epoch` | Must match the slot's performance-measurement lifetime |
| `known` | False means ownership/work is incomplete; zero work must not be inferred |
| `prefill_tokens`, `decode_tokens` | Conservative work bounds of existing owners, including pre-submit and retiring leases |
| `request_count`, `context_tokens_max` | Existing owner count and maximum committed context |
| `service_fraction` | Held whole-Mac service fraction for these owners |

The provider snapshots these fields with aggregate service use and reservation
IDs under one lock. The coordinator validates freshness, counts and correlated
ownership before using a qualified contended cell. This optional object cannot
certify a profile, reduce memory reservations or change the request clock.
Providers omit it when no resident engine has a resolved deadline profile.
When any engine has such a profile, all slots retain work evidence, including
while the profile is temporarily ineligible, so competing work and recovery
remain observable.

#### `backend_capacity.telemetry`

Go `CapacityTelemetry` · Swift `CapacityTelemetry`. Same presence rules as
`slots[].telemetry`.

| JSON key | Type | Meaning |
|---|---|---|
| `low_power_mode` | `*bool` | `ProcessInfo.isLowPowerModeEnabled` |
| `memory_pressure_level` | `MemoryPressureLevel` ∈ {`normal`, `warning`, `critical`, `other`}; `""` = absent | last kernel memory-pressure level |
| `mlx_num_resources` | `*int64` | live MLX buffers |
| `in_admission` | `*int64` | requests accepted but not finished |
| `inflight_tasks` | `*int64` | detached inference tasks |
| `process_memory` | `*ProcessMemoryTelemetry` | Optional coherent process admission observation; absence differs from measured zero |

#### `backend_capacity.telemetry.process_memory`

Go `ProcessMemoryTelemetry` ([coordinator/protocol/process_memory_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/process_memory_telemetry.go))
and the Swift/TypeScript mirrors report the same scalar snapshot. This object
is diagnostic and does not authorize admission, routing, or prefix reuse.

| JSON keys | Type | Meaning |
|---|---|---|
| `generation`, `sample_seq` | `uint64` | Nonzero JavaScript-exact producer identity and actual capture sequence |
| `sample_age_ms` | `uint64` | Elapsed monotonic age; another heartbeat preserves the capture sequence |
| `policy_epoch` | `uint64` | Process ledger policy revision at capture |
| `cap_bytes`, `activation_reserve_bytes` | `uint64` | Capacity policy and activation allowance |
| `active_bytes`, `cache_bytes` | `uint64` | One coherent MLX allocator observation; their sum is U |
| `charged_bytes`, `materialized_bytes`, `unmaterialized_bytes` | `uint64` | C, covered backing M, and C−M; admission projects U+(C−M) |
| `remaining_bytes`, `commitment_debt_bytes` | `uint64` | Available runtime capacity or existing commitment debt under that policy |
| `owner_count`, `closing_owner_count` | `uint64` | Live ledger owners and the subset retiring existing resources |
| `system_available_bytes` | `*uint64` | Optional OS free-memory observation; omitted when unavailable |

`ValidProcessMemoryTelemetry` ([coordinator/internal/registry/capacityvalue/process_memory_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/registry/capacityvalue/process_memory_telemetry.go))
discards inconsistent ownership identities and oversized samples instead of
clamping C and M independently. `reconcileCapacitySamples`
([coordinator/registry/capacity_sample_freshness.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/capacity_sample_freshness.go)) retains and ages repeated
or regressed samples within a generation, including providers with no loaded
slots. Only accepted capacity replacements advance the reconciliation clock.
New fresh captures emit gauges; repeated or stale captures emit only age and
freshness ([coordinator/internal/provider/heartbeat/provider_process_memory_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/provider/heartbeat/provider_process_memory_telemetry.go),
`recordProcessMemoryTelemetry`).

### `service_reservation_released`

Go `ServiceReservationReleasedMessage` · Swift
`ProviderMessage.serviceReservationReleased` (via `OutboundMessage`).

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `type` | `string` | discriminator | req | `"service_reservation_released"` |
| `service_reservation_id` | `string` | `String` | req | Exact attempt UUID; no client request ID, prompt or output content |

A provider advertising retirement protocol `1` sends this reliable control frame
exactly once after the request pipeline can no longer acquire service and every
acquired service lease has retired. It also covers requests rejected before any
lease was acquired and leases acquired/released entirely between heartbeats.
A consumer terminal alone is not release evidence. The coordinator accepts proof
before terminal (preventing a later shadow) or after terminal (removing the
shadow and waking queued requests). Malformed, duplicate and unknown IDs allocate
no retained history. Late callbacks from an old connection cannot release a new
attempt. Definitively unsent writer attempts are retired locally; ambiguous
socket writes retain ownership until proof or disconnect. Transient untrust and
missing capacity do not clear ownership; disconnect clears all session state.
Legacy providers that do not opt in keep their existing terminal cleanup.
Coordinator tracking is decided at the final authorized handoff after this
connection opts in, including reservations created before capability arrived.
Attempts handed off before opt-in retain their original cleanup behavior; later
heartbeats do not upgrade them because their release proof may already have
arrived and been ignored under the legacy protocol.

### `inference_accepted`

Go `InferenceAcceptedMessage` · Swift `InferenceAccepted`. `request_id`
(`string`, req). The provider accepted the request (it may still be reloading);
the coordinator extends the wait window to the full inference timeout but may
still retry before the first chunk.

### `inference_response_chunk`

Go `InferenceResponseChunkMessage` · Swift `InferenceResponseChunk`.

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `request_id` | `string` | `String` | req | |
| `data` | `string` | `String` | opt | SSE chunk text; empty when E2E encryption is active |
| `encrypted_data` | `*EncryptedPayload` | `EncryptedPayload?` | opt | [`EncryptedPayload`](#encryptedpayload); padded when the request asked ([below](#response-chunk-padding)) |

#### Compact binary chunk framing

Default off and negotiated per connection. With `DARKBLOOM_COMPACT_FRAMING=1`
the provider offers `register.chunk_framing_protocol: 1`; a coordinator with
`EIGENINFERENCE_COMPACT_FRAMING=1` that accepts the registration sends
[`compact_framing`](#compact_framing), and the provider then sends each
`inference_response_chunk` as one WebSocket binary message
(`ChunkFrameWriter` binary context) with these bytes:

1. `0xDA` (magic), `0x01` (version), `0x01` (frame type
   `inference_response_chunk`).
2. Four fields in order, each a uvarint (`binary.PutUvarint`) length followed
   by that many UTF-8 bytes: `request_id`, `data`, `ephemeral_public_key`,
   `ciphertext` (both empty when `encrypted_data` is absent).

Version 1 is the only supported version. Frames over 10 MiB
(`CompactChunkFraming.maxFrameBytes`) are rejected before decoding, and an
`encrypted_data` with only one of `ephemeral_public_key` or `ciphertext`
non-empty is refused by both encoders and decoders. The semantics equal the
JSON message above. The provider falls back to JSON on
every reconnect until granted again; a coordinator that never grants it gets
JSON. The provider-side encoder/decoder and negotiation state live in
`provider-swift/Sources/ProviderCore/Protocol/CompactChunkFraming.swift`; the
coordinator decoder is `darkbloom-platform:coordinator/internal/chunkframing`,
which also sniffs the `0xDA 0x01 0x01` header so split-shape sessions (which
lose the WebSocket message type) accept the binary frame only after the grant.

#### Wire v2 streaming session

Default on on the provider (`DARKBLOOM_WIRE_V2=0`/`false`/`no`/`off` disables) and negotiated per connection. When enabled, the
provider registers `wire_protocol: 2`, `wire_session_id` (base64 of 16 random
bytes) and `wire_session_public_key` (base64 of a fresh ephemeral X25519 public
key). A coordinator running `EIGENINFERENCE_WIRE_V2=1` with a configured
request-signing key that accepts the registration sends a signed `wire_v2`
grant. The provider verifies protocol, session id, pinned key id, 300 s
freshness and the Ed25519 signature over the handshake transcript with its
`CoordinatorRequestVerifier` pins (`WireV2Handshake`, `WireV2.swift`); an
invalid or unverifiable grant is ignored and the connection stays on the legacy
path. The coordinator → provider request leg, blind requests and every other
message stay v1/JSON.

Keys come from HKDF-SHA256 (extract salt = session id, ikm = X25519 shared
secret) into a master key and prefix key; each request derives
`HMAC-SHA256(master, "darkbloom-wire-v2 request-key" || request_id || 0x01)` and
nonce prefix `SHA256(prefixKey || 0x00 || request_id)[:16]`, and each frame
epoch derives `HKDF-Expand(master, "darkbloom-wire-v2 frame-mac" || uint32BE(epoch))`.
Chunks and sealed usage use the request key with nonce `prefix || uint64BE(n)`
and sealed usage stays `inference_complete.encrypted_usage` (JSON base64); raw
chunks travel as records in binary WebSocket frames:

1. `0xDB 0x02 0x01 0x00` (magic, version 2, `chunk_batch`, flags 0).
2. 16-byte session id, `seq` uint64 big-endian from 0 strictly +1 per frame,
   `epoch` uint32 big-endian equal to `seq / 4096`.
3. uvarint record count 1–4096; each record is `0x01` encrypted chunk (uvarint
   request id + uvarint raw `nonce || box` >= 40 bytes) or `0x02` plaintext chunk
   (uvarint request id + uvarint data).
4. 16-byte truncated HMAC-SHA256 over header + records under the epoch key.

Frames cap at 10 MiB; session id, sequence, epoch and MAC are checked before
records, malformed lengths/UTF-8/trailing bytes fail, and a failed decode does
not advance the sequence. A replay, reorder, gap, wrong-session or tampered
frame is refused. Reconnect creates a new session id/key pair; the MAC key
rotates every 4096 frames. With either side's flag off, no grant arrives or the
grant is rejected, legacy JSON chunks and per-request sealed usage remain
byte-for-byte unchanged, and a v2 connection still accepts legacy sealed usage.
Shared vectors: `provider-swift/Tests/ProviderCoreTests/Fixtures/Protocol/wire_v2_vectors.json`
and `darkbloom-platform:coordinator/tests/protocol/testdata/wire-v2-vectors.json`.

#### Response chunk padding

For an `inference_request` with `response_padding: 1` (never a blind one), the
provider pads each chunk's plaintext before sealing it, so a sealed chunk's
length shows its bucket rather than the length of the delta in it. The padded
plaintext is the SSE chunk, one `0x80` byte, then zero bytes up to a padded
length `P(n)` for an `n`-byte chunk: `n + 1` rounded up to a multiple of 256
bytes, or, past 8 KiB, to Padmé's step `2^(E − ⌊log2 E⌋ − 1)` for
`E = ⌊log2(n + 1)⌋`, at most 6.25% over
(`ResponseFramePadding`, `provider-swift/Sources/ProviderCore/Crypto/ResponseFramePadding.swift`).
The reader strips everything from the last non-zero byte on; a plaintext whose
last non-zero byte is not `0x80`, or whose length is not `P` of the chunk
inside it, is refused like a chunk that does not open. The frame number of the
nonce and the sealed usage (`encrypted_usage`, never padded) are unchanged.
Shared bytes: frame 2 of the response vector sealed padded
(`provider-swift/Tests/ProviderCoreTests/Crypto/ResponseFramePaddingTests.swift`).

A [streamed `auto` tool call](../architecture/inference.md#streamed-auto-tool-calls)
spans several chunks whose `choices[].delta.tool_calls` entries share one
`index`: the first carries `id`, `type`, `function.name` and an empty
`function.arguments`, later ones only `index` and a `function.arguments`
fragment. Consumers concatenate the fragments by `index`. Every other call is
one entry carrying the complete call
(`libs/mlx-swift-lm/Libraries/MLXLMServer/Runtime/MLXOpenAIService.swift`,
`streamChatCompletionFrames`).

### `inference_complete`

Go `InferenceCompleteMessage` · Swift `InferenceComplete`.

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `request_id` | `string` | `String` | req | |
| `usage` | `UsageInfo` | `UsageInfo` | req | [`UsageInfo`](#usageinfo) |
| `encrypted_usage` | `*EncryptedPayload` | `EncryptedPayload?` | opt | `{"chunk_count":N,"usage":{…}}`, and from a provider that registers `terminal_fields_sealed` also the terminal fields (`finish_reason`: `stop`, `length`, `tool_calls` or `cancelled`; `stop_sequence` when present, at most 4096 UTF-8 bytes: a request with a longer stop string is refused before acceptance with `invalid_request` (400) and `refusal_reason` `invalid_request_field` (Swift `SealedTerminalFields.maxStopSequenceBytes`, Go `responseseq.MaxSealedStopSequenceBytes`); `se_signature` when present; `response_hash`), sealed like a response chunk under the nonce `prefix ‖ UInt64 big-endian N`: the request's response chunk *i* is sealed under `prefix ‖ i`, with `prefix` 16 random bytes fixed for the request, so this follows the last chunk (`ResponseFrameSealer`, `SealedResponseUsage`). `usage` stays for coordinators that read only the plaintext copy |
| `stop_sequence` | `string` | `String?` (decoded only) | opt | exact caller stop string matched; only from providers that do not register `terminal_fields_sealed` |
| `se_signature` | `string` | `String?` (decoded only) | opt | Secure Enclave signature over `response_hash`; only from providers that do not register `terminal_fields_sealed` |
| `response_hash` | `string` | `String?` (decoded only) | opt | SHA-256 of the response data; only from providers that do not register `terminal_fields_sealed` |
| `blind_usage` | — | `SignedBlindStatement?` | opt | only on a served [blind request](#blind-requests): its usage statement, signed by the Mac's Secure Enclave key |
| `profile` | `json.RawMessage` | `InferenceProfile?` (encoded via `saturatedToWireRanges()`) | opt | the system-profiler per-attempt object. Go keeps the **raw bytes**: the WS read loop only length-checks it (`MaxInferenceProfileBytes = 4096`) so a malformed profile can never fail the terminal decode; the typed decode runs on the profile-sink worker ([coordinator/internal/observation/profile/profiler_provider.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/observation/profile/profiler_provider.go)). Observability only. Field list and validation: [../architecture/system-profiler.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/system-profiler.md) |

A provider that registers `terminal_fields_sealed` sends `stop_sequence`,
`response_hash` and `se_signature` only inside `encrypted_usage`, on every
connection: a coordinator opens it with the attempt's session key. Its outbound
terminal has no field for the clear copies (`OutboundMessage.inferenceComplete`,
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClientTypes.swift`),
and Swift's `InferenceComplete` decodes them but never encodes them
(`provider-swift/Sources/ProviderCore/Protocol/Messages.swift`).
If the usage cannot be sealed, the request ends with `inference_error`
`encryption_failure` (502), as a frame that cannot be sealed does
(`provider-swift/Sources/ProviderCore/ProviderLoop+InferenceHandler.swift`,
`handleInferenceRequest`), and it is not counted as served, nor in the
provider's local usage history. The clear `profile` names a stop string's
finish as `stop` (`EngineFinishReason.clearWireValue`); every other engine
finish reason keeps its value.

### `inference_error`

Go `InferenceErrorMessage` · Swift `InferenceError`. Outcome classification of
these fields: [../architecture/request-outcome-observability.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/request-outcome-observability.md).

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `request_id` | `string` | `String` | req | |
| `error` | `string` | computed `String` (`failureCode.message`) | req | Swift never emits raw error text. The coordinator never reads the provider-authored value: `sanitizeProviderInferenceError` ([coordinator/internal/inference/failure/inference_error_sanitize.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/inference/failure/inference_error_sanitize.go)) replaces it with the closed message for `failure_code` before anything downstream sees the frame |
| `status_code` | `int` | `UInt16` | req | |
| `error_reason` | `string` | `InferenceErrorReason?` | opt | closed, privacy-safe reason (`provider-swift/Sources/ProviderCore/Inference/Engine/InferenceFailure.swift`): `jinja_channel_tags`, `jinja_null_bridge`, `jinja_template`, `model_load`, `capacity_timeout`, `queue_full`, `token_budget_exhausted`, `media_memory_unavailable`, `media_preparation_refused`, `request_exceeds_context`, `request_exceeds_node`, `request_exceeds_node_budget`, `request_exceeds_batch_token_budget`, `capacity_busy`, `deadline_unreachable`, `draining`, `cancelled`, `client_error`, `tool_noncompliance`. The typed `draining` reason on a 503 marks a transient update drain: no provider-health or capacity penalty, and no capacity retry charge ([coordinator/api/inference/consumer.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/inference/consumer.go), `noteInferenceError`; [coordinator/api/inference/dispatch.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/inference/dispatch.go), `dispatchState.noteProviderError`). Swift emits it from `rejectIfDrainingForUpdate` (`provider-swift/Sources/ProviderCore/ProviderLoop+InferenceHandler.swift`). Swift also sends `queue_full` on a capacity 429, as the engine's queue does, to refuse an `inference_request` on arrival when its admission queue is past `CoordinatorQueueBudget` (`refuseCoordinatorRequestPastQueueBudget`, `provider-swift/Sources/ProviderCore/ProviderLoop+WorkFIFO.swift`). Unlike `draining`, that is an ordinary capacity refusal: the coordinator spends a capacity retry and records a capacity reject for the provider and model ([coordinator/internal/inference/failure/inference_error_sanitize.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/inference/failure/inference_error_sanitize.go), `safeInferenceFailureStatus`; [coordinator/internal/inference/providerhealth/policy.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/inference/providerhealth/policy.go), `RecordError`). |
| `failure_code` | `InferenceFailureCode` | `InferenceFailureCode?` | opt | closed enum ([coordinator/protocol/inference_failure.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/inference_failure.go)): `invalid_request`, `invalid_media`, `media_too_large`, `unsupported_media`, `template_render`, `model_unavailable`, `capacity`, `cancelled`, `encryption_failure`, `generation_failure`, `internal_failure`, `blind_refused` ([blind requests](#blind-requests)). Swift always sets it (`InferenceFailure.code` is non-optional). A missing or unknown value is drift: `sanitizeProviderInferenceError` fails it closed as `generation_failure` and counts `inference.invalid_failure_code`; status, `error_reason` and `terminal_cause` never reclassify it |
| `terminal_cause` | `string` | `InferenceTerminalCause?` | opt | closed: `admission_timeout`, `prefill_stall`, `decode_stall`, `safety_deadline`, `backpressure_timeout`, `watchdog`, `cancelled`, `engine_error`. Unknown → treated as absent plus a drift metric ([coordinator/api/inference/terminal_cause.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/inference/terminal_cause.go)); platform-policy terminals never strike health breakers |
| `attempt_usage` | `*UsageInfo` | `UsageInfo?` | opt | engine-reconciled usage of the failed attempt; observability only, never billing |
| `rejection_reason` | `CapacityRejectionReason` | `CapacityRejectionReason?` | opt | routing-v2 enriched rejection; enum shared with [`capacity_quote`](#capacity_quote) |
| `available_token_budget` | `*int64` | `Int64?` | ptr | **an explicit zero is encoded** (busy slot, zero free tokens); nil/absent = legacy frame |
| `feasible_after_ms` | `int64` | `Int64?` | opt | duration forecast, never a wall clock; Swift omits 0 |
| `retry_after_ms` | `int64` | `Int64?` | opt | advisory wait before retrying a pressure/overload shed; Swift omits nil; older coordinators ignore it |
| `shed_reason` | `string` | `ProviderDrainReason?` | opt | why a pressure/overload shed refused the request: the `drain_reason` vocabulary (`thermal`, `memory`, `overload`, …); omitted on other errors and ignored by older coordinators |
| `capacity_seq` | `uint64` | `UInt64?` | opt | the snapshot the gate decided from; Swift omits 0 |
| `profile` | `json.RawMessage` | `InferenceProfile?` | opt | same contract as `inference_complete`; the sanitizer passes it through as opaque bytes |
| `tool_check` | — (not yet read) | `ToolNoncomplianceCheck?` | opt | only beside `error_reason` `tool_noncompliance`: the check that failed, closed (`provider-swift/Sources/ProviderCore/Inference/Engine/InferenceFailure.swift`): `undeclared_name`, `schema`, `malformed`, `diverged`, `unterminated`, `parallel`, `response_format`, `forced_choice`, `native_output`, `other`. Names the check only, never the tool or its arguments. Also on the provider's local failure log line. Today's coordinator ignores the key (`sanitizeProviderInferenceError` copies named fields only); keeping it on the route row is a coordinator change |
| `refusal_reason` | — (not yet read) | `InferenceRefusalReason?` | opt | only on a client refusal (before the inference task, or while the prompt is prepared; `failure_code` `invalid_request`, or `template_render` with `invalid_tool_schema` for a Gemma 4 tool schema that does not render): why it refused, closed (`provider-swift/Sources/ProviderCore/Inference/Engine/InferenceRefusalReason.swift`), the same reason as the provider's [refusal line](../provider/cli-reference.md#refusal-lines), such as `missing_user_query`, `unmatched_tool_result`, `invalid_tool_history` or `request_exceeds_context`. Never request text. Today's coordinator ignores the key (`sanitizeProviderInferenceError` copies named fields only), so the requester's error is unchanged; recording it (for example on the route or rejection row) is a coordinator change that reads this key. Unknown values decode to nil |
| `refusal_message` | — (not yet read) | computed `String` (`InferenceRefusalReason.clientMessage`) | opt | beside `refusal_reason` only: one fixed sentence per reason, derived from the reason alone, safe to show the requester if the coordinator chooses to forward it. Never decoded |
| `blind_refusal` | — | `SignedBlindStatement?` | opt | only beside `failure_code` `blind_refused`: the refusal of a [blind request](#blind-requests), signed by the Mac's Secure Enclave key. Omitted otherwise |
| — (`CoordinatorCause`) | `json:"-"` | — | never on the wire | coordinator-synthetic only (`provider_disconnected`) |

`media_memory_unavailable` is a retryable `capacity`/503 failure for media
preparation, not a text/KV-budget observation. It carries no capacity enrichment
fields, does not strike model-wide capacity or health trackers, and still uses
the bounded failover budget. A contradictory native `terminal_cause` retains
normal terminal handling instead of this exemption. The provider emits it
(`MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable`) for a refused
media reservation, for a video or audio reader that failed twice with a
transient decoder fault (`EngineV2VisionPrefill.constructionRefusal`,
`MiMoV26EncodedMediaIngress.outwardFailure`, `SuperHTTPErrors.map`), and for a
spent Nemotron Super decode allowance (`SuperHTTPErrors.map`). The coordinator
enforces the contract in `sanitizeProviderInferenceError`.

`media_preparation_refused` is the retryable `capacity`/503 refusal of a media
preparation that failed on this Mac for a cause that is neither the request's
media nor the slot's text/KV capacity: the vision tower's budget on this GPU, an
MLX allocation or fault, or a disagreement between the processor's output and
the prompt's spans (`EngineV2VisionPrefill.constructionRefusal`,
`MultiModelBatchSchedulerEngineError.mediaPreparationRefused`). Faults of the
request's own media are 400s instead (`EngineV2VisionPrefill.clientFault(for:)`).
Like `media_memory_unavailable` it carries no capacity enrichment fields, and
another provider may serve the request, so it is meant for bounded failover
without a capacity strike or budget clamp. Providers sent `capacity_busy` for it
before. A coordinator whose closed reason set lacks it sanitizes it to
`capacity_timeout` (`safeInferenceErrorReason`), another retryable capacity
reason, so the coordinator that knows it should be deployed first.

A GLM slot refusal is a pre-stream `capacity`/503 failure with `error_reason`
`token_budget_exhausted`, enriched like other capacity rejections
(`rejection_reason` `token_budget`); its internal
`request_exceeds_slot_capacity`/`slot_capacity_committed` marker never reaches
the wire. See [GLM5Next implementation boundary](../architecture/inference.md#glm5next-implementation-boundary).

A grammar-constrained JSON `response_format` answer (exact Flint, and tool-free
`qwen3_5`/`qwen3_5_moe` text requests) whose completed content is not one JSON
value satisfying the requested format, including one cut short by `max_tokens`
or a `stop` string, fails after its content streamed with status 422,
`failure_code` `generation_failure` and `error_reason` `tool_noncompliance`; no
wire value is added. Qwen JSON requests outside that scope keep prompt-only
steering. See
[constrained Qwen JSON answers](../architecture/inference.md#constrained-qwen-json-answers).

### `attestation_response`

Go `AttestationResponseMessage` · Swift `AttestationResponse`. Reply to
[`attestation_challenge`](#attestation_challenge).

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `nonce` | `string` | `String` | req | echoed |
| `signature` | `string` | `String` | req | base64 SE signature over nonce + timestamp (liveness); when the challenge's `signing_protocol` is `1`, over `darkbloom-attestation-challenge-v1`, a NUL byte, then nonce + timestamp (`AttestationSigningProtocol.challengeBytes`) |
| `status_signature` | `string` | `String?` | opt | signature over the canonical JSON of nonce + timestamp + all status fields, behind `darkbloom-attestation-status-v1` and a NUL byte when the challenge's `signing_protocol` is `1` (`AttestationSigningProtocol.statusBytes`); (`attestation.BuildStatusCanonical`, [coordinator/attestation/](https://github.com/Layr-Labs/darkbloom-platform/tree/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/attestation)). Swift always sends it; for a provider with an attested SE key an absent or empty value fails the challenge |
| `public_key` | `string` | `String` | req | base64 |
| `rdma_disabled`, `sip_enabled`, `secure_boot_enabled` | `*bool` | `Bool?` | opt | fresh posture at challenge time; Swift always sends all three, and an omitted value fails the challenge |
| `binary_hash`, `active_model_hash` | `string` | `String?` | opt | SHA-256; `active_model_hash` is the current model slot's verified weight digest (`ProviderLoop.challengeModelHashes`) |
| `template_hashes`, `model_hashes` | `map[string]string` | `[String: String]` | opt | Swift omits when empty; `model_hashes` maps each installed model slot to its verified weight digest, `""` when its load could not be verified, and omits unloaded models ([loaded weight digests](../architecture/security/attestation.md#loaded-weight-digests), `ProviderLoop.challengeModelHashes`) |
| `model_artifact_hashes` | `map[string]map[string]string` | `[String: [String: String]]` | opt | Sent only when the challenge's `model_artifact_protocol` is `1`, and covered by `status_signature` (`StatusCanonical`, a nested object with sorted keys). For each loaded model of `model_hashes`, the lowercase SHA-256 of each file that its load captured and built the model's tokenizer from (`VerifiedModelArtifacts`: `config.json`, `tokenizer.json`, `tokenizer_config.json`, `chat_template.jinja`, `chat_template.json`, `preprocessor_config.json`, `generation_config.json`; `TokenizerHandle.artifactHashes`). A coordinator that asks compares them with its catalog's files of the revision whose weight hash the provider reports |

### `code_attestation_response`

Go `CodeAttestationResponseMessage` · Swift `CodeAttestationResponse`. `nonce`
(decrypted pushed nonce, base64) and `signature` (SE P-256 signature over the
nonce bytes), both required. Verified against the SE key bound at registration,
never a key carried in this message.

### `model_autopilot_status`

Go `ModelAutopilotStatusMessage` ([coordinator/protocol/model_autopilot.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/model_autopilot.go)) ·
Swift `ModelAutopilotStatus`
(`provider-swift/Sources/ProviderCore/Protocol/Autopilot/ModelAutopilot.swift`).

| JSON key | Go / Swift | Presence | Meaning |
|---|---|---|---|
| `command_id` | `string` / `String` | req | Identifies the immutable command on this provider session |
| `status` | `string` / `State` | req | `started`, `succeeded`, `failed` |
| `error` | `string` / `String?` | opt | The failure's bare code (`ProviderLoop.statusErrorCode`), such as `provider_busy`, `model_not_cached`, `autopilot_activation_reserve`, `provider_draining` or `model_load_refused_profile`; a failure without one reports its error's description. Not an authorization or capacity signal. `model_load_refused_profile`: this process applied the [Qwen4-35B-A3B shipping profile](configuration.md#qwen4-35b-a3b-shipping-profile) at start and refuses the target; answered before `started`, with nothing unloaded or loaded (`ShippingProfileLoadRefusal.code`, `autopilotRejection`) |
| `detail` | — / `String?` | opt; Swift only; with consent | With `provider_busy`, the first [busy reason](#model_autopilot-state); `autopilot_operation` when another accepted command owns residency. Absent otherwise; older coordinators ignore it |
| `model_autopilot` | `*ModelAutopilotState` / `ModelAutopilotSnapshot` | opt in Go; current Swift includes it | Provider command/residency state; status alone never changes scheduler capacity |

`Registry.HandleAutopilotStatus` accepts only the matching current session and
pending command. Completion requires a later accepted capacity sequence paired
with the same terminal command ID and matching actual residents
([coordinator/registry/autopilot_provider_state.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/autopilot_provider_state.go),
`reconcileAutopilotHeartbeatLocked`). Repeated status messages are acknowledgements,
not additional completed operations.

### `load_model_status`

Go `LoadModelStatusMessage` · Swift `LoadModelStatus`. `model_id` (req);
`status` ∈ {`started`, `succeeded`, `failed`} (`LoadModelStatus*` constants,
req); `error` (`string`, opt). `"provider draining for update"` in `error` is
matched as a transient failure. A preload cancelled without shutdown (an
add-on hold, an operator switch or a superseded request) answers `started`
then `failed` with `error: "preload_cancelled"` and leaves the provider's
preload table before the task ends, so a duplicate `load_model` starts a fresh
preload; shutdown still drops the terminal status with the connection
(`provider-swift/Sources/ProviderCore/ProviderLoop+Preload.swift`,
`preloadCancelledError`). A process that applied the
[Qwen4-35B-A3B shipping profile](configuration.md#qwen4-35b-a3b-shipping-profile)
answers a `load_model` for another model `failed` with `error:
"model_load_refused_profile"` and no `started` (`handleLoadModelRequest`). A
failed load reports its error as `model_autopilot_status` does
(`ProviderLoop.statusErrorCode`).

### `prefetch_model_status`

Go `PrefetchModelStatusMessage` · Swift `PrefetchModelStatus`. `model_id`
(req); `status` ∈ {`started`, `downloading`, `verified`, `failed`} — `verified`
is the terminal success: on disk, hash-checked, **not** loaded; `bytes_done`,
`bytes_total` (`int64`, opt; Swift omits 0); `error` (opt).

For an Autopilot download (below), `verified` also means the build joined the
Autopilot set, and `failed` carries a closed `error`
(`provider-swift/Sources/ProviderCore/Autopilot/AutopilotDownload.swift`,
`AutopilotDownloadRefusal`). A refusal that needs no catalog arrives as the only
reply; the others follow `started`:

| `error` | Meaning |
|---|---|
| `model_not_selected` | No saved consent (or a `private_only` Mac), downloads turned off by the operator, or consent was revoked before the build joined; unchanged from earlier providers |
| `autopilot_paused` | Saved consent, Autopilot paused |
| `model_not_supported` | Not an active catalog build with a manifest that this Mac can run: unknown or inactive, RAM floor, runtime capabilities, engine family, load budget, unreportable ID, a failed self-test, or the 256-ID bound |
| `model_limit_reached` | The operator's `max_models` cap is reached |
| `storage_limit_reached` | The download would exceed the operator's `max_storage_gb` cap |
| `insufficient_disk` | The download would leave less free disk than the reserve (`reserve_gb`, default `50` GiB) |
| `catalog_unavailable` | The catalog or manifest could not be fetched; retryable |
| `download_failed` | Transfer, verification, scan or hash failed, or the model was loaded when the download verified; retryable |

Shutdown and drain refusals keep their existing text (`provider is shutting
down`, `provider draining for update`).

### `models_update`

Go `ModelsUpdateMessage` · Swift `ModelsUpdate`. `models` (`[]ModelInfo`, same
encoding as `register`); `tool_constraint_protocol` (`int`, opt);
`tool_constraint_models` (`[]string`, opt). The coordinator cross-checks each
`weight_hash` against the catalog before merging, so a verified build becomes
routable without a re-register.

### `models_replace` / `models_replace_ack` / `models_replace_ready` / `models_replace_resumed`

Non-destructive target validation followed by atomic full inventory replacement
and resume on the same registered connection; `models_update` retains its existing
merge semantics.

| Message | Fields | Contract / source |
|---|---|---|
| `models_replace` | `request_id`, `drain_request_id`, nonempty `models`; optional `validate_only` (Bool, omitted means false), `tool_constraint_protocol`, `tool_constraint_models` | [coordinator/protocol/messages.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/messages.go) (`ModelsReplaceMessage`); Swift `provider-swift/Sources/ProviderCore/Protocol/ModelsReplace.swift` (`ModelsReplace`) |
| `models_replace_ack` | matching `request_id`, `drain_request_id`, and echoed `validate_only` (Bool, always present), `accepted`; optional `error` | [coordinator/protocol/messages.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/messages.go) (`ModelsReplaceAckMessage`); Swift `ModelsReplaceAck` |
| `models_replace_ready` | matching `request_id`, `drain_request_id`, and nonzero `capacity_seq` stamped after the provider opens local admission | [coordinator/protocol/messages.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/messages.go) (`ModelsReplaceReadyMessage`); Swift `ModelsReplaceReady` |
| `models_replace_resumed` | exact `request_id`, `drain_request_id`, and `capacity_seq` from the accepted readiness frame | [coordinator/protocol/messages.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/messages.go) (`ModelsReplaceResumedMessage`); Swift `ModelsReplaceResumed` |

`request_id` is nonempty and at most 64 bytes. `drain_request_id` must name the
latest committed **and settled** `provider_drain` on this exact live connection.
Every model ID must be unique and nonempty and meet the attested runtime
capability floor. When the catalog pins a hash, the model must carry the active
or an explicitly retained revision hash for that same model. Both validation
and commit check the current approvals, so retirement between those phases
rejects the replacement ([coordinator/registry/provider_models_replace.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/provider_models_replace.go),
`ReplaceProviderModels`).
As with registration, off-catalog local models may be advertised regardless of
`private_only` or whether the provider has a linked owner; advertising them does
not grant trust or ownership. With a configured catalog, they are eligible only
for their owner's self-route or preferred-owner requests, never public routing.
Sources: [coordinator/registry/provider_lifecycle.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/provider_lifecycle.go) (`Register`),
[coordinator/registry/model_catalog.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/model_catalog.go) (`modelServableForOwnerLocked`,
`providerServesCatalogModelLocked`).
The tool allowlist must contain unique selected IDs and use protocol 1; protocol
0 has no tool allowlist. The coordinator validates the entire set before mutation.
Pending inference reservations must be gone. Both phases require the same committed
and settled drain and validate the entire target. Rejection (`invalid_drain`,
`invalid_models`, or `disconnected`) does not mutate inventory or reopen the drain;
the provider may resubmit its old full set with `validate_only` false and the same
valid drain ID to resume.

Successful `validate_only: true` does not mutate any provider or registry state:
the old model/hash inventory, resident warm/current/slot evidence, trust, reputation,
challenge state, tool/cache/template capabilities, pending loads, routing indexes,
and settled drain are unchanged. The handler does not drain or reject queued work.
It is a preflight, not a reservation: the committing request revalidates the target.

Committing success preserves the provider object, session, trust, reputation, and
challenge state. Removed or hash-changed models lose warm/current/slot, pending-load,
template, and cache evidence; tool capabilities become the complete new allowlist.
Routing indexes reflect the new set immediately, but admission stays fenced until
the accepted committing acknowledgement is successfully written and the provider
reopens its own admission. It then sends `models_replace_ready` on the same
connection and emits a refreshed capacity heartbeat. The coordinator checks
the ready frame's request and drain IDs, then waits for an accepted `idle` or
`serving` heartbeat with `backend_capacity.capacity_seq` at least as new as the
nonzero sequence in readiness before resuming routing; either message may arrive
first. Earlier or stale `capacity_seq`, draining status, and omitted
capacity cannot release the fence. A failed write or missing readiness
does not dispatch or reject queued work and does not force a reconnect. A later
drain or another session cannot be reopened by stale readiness. Removed-model
queue cleanup survives a later same-session reconciliation drain and is consumed
only when routing resumes or the session disconnects. After resume the
coordinator sends a fresh `desired_models` snapshot
for the replaced inventory, bypassing its prior-snapshot deduplication, then
reconciles queues including requests for removed models. It then sends
`models_replace_resumed` on the same connection. The provider reports switch
success only after receiving the matching receipt. Before sending readiness,
the provider restores its prefetch subsystem; a desired snapshot received in
the brief restoration gap is deferred and a newer snapshot supersedes it.
If the receipt is lost or the connection drops, the result is unconfirmed even though routing may have
resumed; retrying the same readiness frame on that connection resends the
receipt without repeating the routing transition. A newer drain invalidates
that retry. A drain remains reusable
after validation but not after commit or disconnect. Sources:
[coordinator/registry/provider_models_replace.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/provider_models_replace.go) (`ReplaceProviderModels`, `ResumeProviderModels`),
[coordinator/internal/provider/inventory/provider_models_replace.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/provider/inventory/provider_models_replace.go) (`handleModelsReplace`, `handleModelsReplaceReady`).

Swift `prepareModelSwitch(timeout:)` returns the settled drain ID or nil.
`validateModelSelectionAfterDrain(_:drainID:timeout:)` checks the candidate before
the runtime unloads any resident model; it neither stages the candidate advertisement
or hashes nor consumes the acknowledged drain, including on rejection or timeout.
`replaceModelsAfterDrain(_:drainID:timeout:)` then commits. Both use the same sender
and receipt waiter, correlating the request ID, drain ID, phase, and exact connection
without reconnecting. A validation timeout is not validation success, but cannot
change the inventory. A committing timeout or dropped connection is an **unknown
outcome**, never success: the intended inventory and hashes remain staged for any
ordinary reconnect, and the runtime keeps admission closed until reconciliation.
An explicit commit rejection restores the client's pre-call advertisement; the
runtime owns local and durable rollback. Sources:
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient+Drain.swift`,
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient+ModelSwitch.swift`.

### `prefix_cache_lookup`

Go `PrefixCacheLookupMessage` · Swift `PrefixCacheLookup`.

| JSON key | Go | Swift | Presence |
|---|---|---|---|
| `request_id`, `cache_receipt_nonce` | `string` | `String` | req |
| `outcome` | `string` | `PrefixCacheLookupOutcome` (`hit`, `miss_absent`, `miss_corrupt`, `skipped_capacity`, `skipped_cost`, `skipped_policy`) | req |
| `tier` | `string` | `PrefixCacheTier?` (`memory`, `ssd`) | opt |
| `cached_tokens`, `prefill_tokens_saved` | `int` | `UInt64?` | opt |
| `stage_ms` | `float64` | `Double?` | opt |

### `prefix_cache_ready`

Go `PrefixCacheReadyMessage` · Swift `PrefixCacheReady`. May arrive after
`inference_complete`.

| JSON key | Go | Swift | Presence |
|---|---|---|---|
| `request_id`, `cache_receipt_nonce` | `string` | `String` | req |
| `ready_tokens` | `int` | `UInt64` | req |
| `required_recompute_tokens`, `expected_prefill_tokens_saved` | `int` | `UInt64` (always encoded) | opt in Go |
| `tier` | `string` | `PrefixCacheTier` (always encoded) | opt in Go |
| `stage_ms` | `float64` | `Double` | opt; Swift clamps to `[0, PrefixCacheReadyResult.maxStageMs]` |

### `prefix_cache_lookup_v2`

Go `PrefixCacheLookupV2Message` · Swift `PrefixCacheLookupV2`. Accepted only
for `tier = ssd` or `memory` with that tier's separately advertised capability.
Both require the exact nonce-bound prompt proof; memory cannot borrow an SSD
lookup or sequence. Acceptance: `applyLookupV2Result`,
[coordinator/registry/cache_receipts_v2.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/cache_receipts_v2.go).

| JSON key | Go | Presence |
|---|---|---|
| `request_id`, `cache_receipt_nonce`, `model_id`, `model_aggregate_hash`, `prompt_contract_id`, `cache_epoch` | `string` | req |
| `cache_seq` | `uint64` | req |
| `prompt_anchor` | `PrefixCacheAnchor` | req |
| `matched_anchor` | `*PrefixCacheAnchor` | opt |
| `outcome` | `string` | req |
| `tier` | `string` | opt |
| `required_recompute_tokens`, `expected_prefill_tokens_saved` | `int` | opt |
| `stage_ms` | `float64` | opt |

### `prefix_cache_ready_v2`

Go `PrefixCacheReadyV2Message` · Swift `PrefixCacheReadyV2`. SSD requires durable
settlement. Without `ready_boundary_mode`, the first SSD anchor must be the
input-prompt floor. With `ready_boundary_mode=checkpoint`, only supplied committed
input checkpoints are accepted, with zero recompute and positive `stage_ms`.
By default the provider's SSD complete store announces only the boundaries the
request committed (`positions`), matching the parent behavior. With
`DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS` (default off, opt-in) it announces
the full currently fresh durable anchor set for the prompt chain (each
indexed, safe, fresh and within read-byte and stage-time caps), ascending with
the deepest as `finalAnchor`; when more than 16 are fresh it keeps the earliest
checkpoint plus the deepest 15, and an unchanged set is not re-sent within one
request (`SSDHybridCheckpointStore+Maintenance.swift`, `publishReady`,
`parentReady`). With the flag on, unchanged lower anchors may still be
re-announced across requests; this is not a ReadyDedupe implementation. With
the `DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR` opt-in (default off), an
unmeasured SSD hit is sent at the conservative `>= 1.0` ms floor; off drops it
as in the parent.
Memory requires a published resident checkpoint and its own live
capability. Every explicit checkpoint must match an input boundary in the nonce-bound
coordinator plan; a shorter actual checkpoint is valid even when the longest
prompt boundary is not reusable. Acceptance: `applyReadyV2Result`,
[coordinator/registry/cache_receipts_v2.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/cache_receipts_v2.go).

For a complete-checkpoint slot, a pre-v2 coordinator's legacy attempt is settled
with `skipped_policy`; no count-only HIT/READY is emitted. Protocol v2 without
the matching echo emits no checkpoint receipt. Local cache reuse and normal
inference responses continue in both cases (`ProviderLoop+InferenceHandler.swift`,
`PrefixCacheReceiptEmitter.suppressLegacyCheckpointReceipts`,
`PrefixCacheEvidenceSequencer.callbacks`).

| JSON key | Go | Presence |
|---|---|---|
| `request_id`, `cache_receipt_nonce`, `model_id`, `model_aggregate_hash`, `prompt_contract_id`, `cache_epoch` | `string` | req |
| `cache_seq` | `uint64` | req |
| `outcome` | `string` | req (Swift default `"ready"`) |
| `tier` | `string` | req |
| `ready_anchors` | `[]PrefixCacheAnchor` | req; legacy SSD caps at 2 (prompt + continuation); checkpoint-mode SSD and memory cap at 16 actual input checkpoints |
| `required_recompute_tokens`, `expected_prefill_tokens_saved` | `int` | opt |
| `stage_ms` | `float64` | opt |

Memory holder lifetime is `min(configured TTL, 30s)` (`receiptTTL`,
[coordinator/registry/cache_tiers.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/cache_tiers.go)). `stage_ms = 0` means no external disk
staging for resident KV. Sequences increase independently per tier/model/epoch;
nonce, connection, model/hash/contract, epoch, order, and replay checks still
apply. Within one epoch the provider keeps its sequence increasing across a
same-epoch capability change or a transient store withdrawal; only a new epoch
restarts it at 1, and the capability is revalidated after sequence allocation
before a receipt is sent (`PrefixCacheEvidenceSequencer.swift`). An SSD lookup
hit with no engine-measured stage time keeps a nonnegative stage and floors to
`1.0` ms so its receipt is not dropped (`EngineV2RequestUsageSignal.swift`).
Repeated ready anchors cannot refresh expired evidence. Resident LRU
removal, and routine owned retirement in active SSD stores, use bounded TTL and
verified-miss invalidation; there is no per-anchor
eviction frame. Unload/reconnect replaces the capability snapshot.

An SSD epoch describes reusable-state identity, not guaranteed presence of every
previously advertised file. An accepted absent/corrupt lookup removes the
provider's hints for all boundaries in that attempt's plan. Native authentication,
nonce/sequence/scope/connection checks and generation-wide invalidation on unsafe
changes remain required; a stale routing hint never grants a cache hit.

### `capacity_quote`

Go `CapacityQuoteMessage` ([coordinator/protocol/capacity.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/capacity.go)) · Swift
`CapacityQuote`. Answer to one [`capacity_probe`](#capacity_probe). Quotes are
drift correction for the coordinator's ledger, not reservations.

| JSON key | Go | Presence | Notes |
|---|---|---|---|
| `quote_id` | `string` | req | echo of the probe's random, request-local id |
| `capacity_seq` | `uint64` | req | snapshot the quote was computed from; `applyFirstContentQuote` ([coordinator/registry/first_content_plan.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/first_content_plan.go)) rejects older accepted-capacity sequences and newer local reservations; response correlation remains bounded by `capacityProbeWindow` |
| `admissible_now` | `bool` | req | advisory — the inference request itself is the reservation |
| `rejection_reason` | `CapacityRejectionReason` | opt | present **exactly when** `admissible_now` is false: `token_budget`, `kv_headroom`, `memory_cap`, `slot_state`, `template`, `capability`, `deadline` |
| `ttft_p50_ms`, `ttft_p90_ms` | `float64` | req | end-to-end quantiles from completed comparable requests, never summed per-stage p95s |
| `queue_est_ms` | `float64` | req | |
| `available_token_budget` | `int64` | req | |
| `confidence` | `string` | req | `high` or `low` (`CapacityConfidenceHigh`/`Low`) |

## Coordinator → provider

The Go side of the member fields above and of `cluster_member_accepted` is in
`Layr-Labs/darkbloom-platform`; a `darkbloom-platform:coordinator/…` path named
for them on this page is a file in that repository.

### `cluster_member_accepted`

Go `ClusterMemberAcceptedMessage` (`darkbloom-platform:coordinator/protocol/execution_role.go`) ·
Swift `CoordinatorMessage.clusterMemberAccepted` (`ClusterMemberAccepted`).
Sent once per member-role connection as the last step of handling
[`register`](#register) (`acknowledgeClusterMember`,
`darkbloom-platform:coordinator/api/provider/cluster_member.go`): after every check that can
refuse the connection, and whether or not a native runtime catalog is
configured. A refused or solo registration is sent none. One acceptance per
negotiation, before a ten-second deadline; the negotiation is discarded on
reconnect. It proves protocol support and connection binding only — never
attestation, runtime approval, native-owner authorization or serving
readiness. A solo connection ignores it. See
[cluster-control-protocol.md](cluster-control-protocol.md).

A starting member waits for this frame for a bounded time (30 s for a
foreground `darkbloom start --local --distributed` or `--cluster-member`). Its
reconnects stay inside that wait: a retry the backoff would place after the
wait's end is made at the end and runs to its own terms (one ten-second window
for the handshake, then its connection's ten-second deadline); an attempt
already under way at the wait's end gets the same terms, so an acceptance
arriving inside its connection's deadline still connects. A reconnect begun
after the wait's end never extends it. A wait in which
no attempt reached the coordinator fails as "coordinator could not be reached",
not as a refusal of the member role; a reached coordinator that sent no valid
acceptance in time still ends the member (it is not reconnected under a new
nonce).

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `type` | string | String | req | exactly `cluster_member_accepted` |
| `execution_role` | string | `ProviderExecutionRole` | req | exactly `cluster_member` |
| `member_registration_nonce` | string | String | req | exact nonce from this connection's registration |
| `provider_id` | string | String | req | nonempty, at most 128 UTF-8 bytes |

### `compact_framing`

Go `CompactFramingMessage` (`darkbloom-platform:coordinator/protocol/messages.go`,
`TypeCompactFraming`) · Swift `CoordinatorMessage.compactFraming`. Sent once per
connection as a JSON text frame after `register` is accepted, only when the
coordinator has `EIGENINFERENCE_COMPACT_FRAMING=1` and the provider offered
`chunk_framing_protocol: 1`. On the grant the provider switches
`inference_response_chunk` to [compact binary frames](#compact-binary-chunk-framing)
on that connection; a connection teardown resets it to JSON. The provider
accepts a grant only while receiving on its active, registered, non-shutdown
connection, and only for `protocol: 1`; other versions and malformed grants are
ignored. Old providers never offer the field, so they never receive this message
type; a new provider against an old coordinator gets no grant and keeps sending
JSON.

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `type` | string | String | req | exactly `compact_framing` |
| `protocol` | `int` | `Int` | req | `1` |

### `wire_v2`

Go `WireV2GrantMessage` · Swift `CoordinatorMessage.wireV2` (`WireV2Grant`). Sent
once per connection as JSON text after registration, only when the coordinator
runs with `EIGENINFERENCE_WIRE_V2=1`, has a request signer and the provider's
`wire_protocol: 2` offer is valid. The provider verifies and installs the session
keys; otherwise it stays on v1. A fresh handshake is required on every reconnect.

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `type` | string | String | req | exactly `wire_v2` |
| `protocol` | `int` | `Int` | req | `2` |
| `session_id` | `string` | `String` | req | base64 of the provider's offered 16-byte session id |
| `coordinator_public_key` | `string` | `String` | req | base64 of the coordinator's fresh ephemeral 32-byte X25519 public key |
| `key_id` | `string` | `String` | req | RFC 7638 thumbprint of the coordinator request-signing key |
| `issued_at_ms` | `int64` | `Int64` | req | coordinator Unix milliseconds, strictly within 300000 ms |
| `signature` | `string` | `String` | req | base64 64-byte Ed25519 signature over the handshake transcript |

### `inference_request`

Go `InferenceRequestMessage` · Swift `CoordinatorMessage.InferenceRequest`.

| JSON key | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `request_id` | `string` | `String` | req | attempt UUID |
| `service_reservation_id` | `string` | `String?` | opt | Fresh opaque UUID for the committed service reservation, including retries of the same request; omitted by older coordinators. The provider echoes it with the actual held charge in [`whole_mac_service_reservations`](#service-reservation-correlation) until retirement. Distinct from `request_id`; missing or invalid IDs receive no overlap credit but still consume provider allowance |
| `encrypted_body` | `*EncryptedPayload` | `EncryptedPayload?` | opt | NaCl box; the only request body. There is no plaintext `body` key: the coordinator never sends one and Swift rejects a request without `encrypted_body` |
| `first_content_budget_ms` | `int64` | `Int64?` | opt | positive time left for this attempt to produce its first content chunk; 0 omitted. The coordinator omits this for accounts outside `EIGENINFERENCE_FIRST_CONTENT_SLA_ACCOUNTS`; missing means no coordinator first-content SLA, preserving existing Swift decoding. A Nemotron Super Mac refuses at once, as `inference_error` with error reason `deadline_unreachable`, an attempt whose first content its own measured pace cannot deliver within it ([first-content refusal](../architecture/inference.md#managed-nemotron-super-slot)); a request without it is never refused that way |
| `prompt_work` | `*PromptWork` | `PromptWork?` | opt | Numeric artifact/template-bound count provenance; older peers may omit it. Validated after provider tokenization; never changes billing usage or the inherited deadline |
| `cache_receipt_nonce` | `string` | `String?` | opt | binds the prefix-cache receipts to this attempt |
| `cache_scope` | `string` | `String?` | opt | Used only when the sealed body carries no `_darkbloom_cache` copy for this attempt, and then only by a local or test build: a release build serves such a request without the prefix cache ([sealed cache scope](#sealed-cache-scope)) |
| `prefix_cache_protocol` | `int` | `Int?` | opt | |
| `cache_receipt_boundary_mode` | `string` | `String?` | opt | `checkpoint` echoes support for the selected SSD capability. A provider emits checkpoint-mode receipts only with this echo; an older coordinator omits it and remains cold for this format. Copied from the prepared attempt and cleared on retry/fallback; [coordinator/internal/inference/providerwire/provider_wire.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/inference/providerwire/provider_wire.go), `snapshotProviderInferenceFrame` / `wireMessage`; [coordinator/registry/cache_receipts.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/cache_receipts.go), `ForgetCacheAttempt` |
| `cache_repeated_prefix_tokens` | `*int` | `Int?` | ptr | Coordinator-observed fleet-wide repeat demand: the deepest boundary another plan shared within the routing TTL among those a plan observes (multiples of 1,024 tokens, the final boundary, and a power-of-two ladder for very long prompts), 0 when none. Sent only with a granted scope; absent from older coordinators (providers then write every checkpoint) and cleared on retry/fallback (`CacheAttemptSnapshot.ApplyTo`, [coordinator/registry/cache_attempt_ownership.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/cache_attempt_ownership.go)). Integer count only, never a key, hash or boundary. Providers gate complete-checkpoint donations on it (`skipped_novel`; `SSDCheckpointDemand.admitsWrite`, `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDCheckpointDemand.swift`). Swift clamps a negative value to 0. The e2e wire relay projects it for `inference_request` (`copyFields`, [e2e/testbed/provider_wire_relay.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/e2e/testbed/provider_wire_relay.go)) |
| `tool_schema_metadata_protocol` | `int` | `Int?` | opt | `1` = the coordinator rejected client-forged reserved keys before normalisation |
| `gemma_prompt_contract` | `int` | `Int?` | opt | the [Gemma 4 prompt contract](../architecture/inference.md#gemma-4-prompt-contracts) the coordinator planned and counted this request with. `2` asks a provider that registered `gemma_prompt_contract: 2` for the text-parts render; absent (older coordinators, or a model the coordinator has not switched on) renders contract 1. A provider renders `2` only while it advertises it, only for the model types `gemma4` and `gemma4_text` (not `gemma4_vision` or `diffusion_gemma`) and only for text requests (no image, video or audio parts); any other value, or a malformed one, renders contract 1 and never refuses the frame. **Coordinator preconditions** (anything else serves a prompt other than the one planned, which fails the cache receipt and fences the provider): send `2` only to a provider that registered it, only for a text request, with contract 2's cache plan and prompt work (or none); choose again for every attempt, so a retry or handoff to another provider recomputes or clears it as it does the cache fields. For other model types both contracts plan the same prompt, so the ask changes nothing |
| `response_padding` | `int` | `Int?` | opt | `1`: the coordinator strips the padding of this attempt's response chunks ([response padding](#response-chunk-padding)). Sent only to a provider that registered `response_padding: 1`; absent, another value or a malformed one asks for none and never refuses the frame. In the `signed_request` payload, as every outer field the provider acts on (`SignedInferenceRequest.responsePadding`); not covered by `coordinator_signature` (version 1), where dropping it only leaves the chunks unpadded. A blind request's chunks are never padded |
| `answer_prefill` | `bool` | `Bool` | opt | A coordinator hint asking the provider to open an answer before generation. Local process settings take precedence. Eligible thinking-off Inkling 2 text requests without tools normally start inside an answer. With auto tools they start at the catalog message boundary unless the Mac explicitly enables `DARKBLOOM_INKLING_THINKING_OFF_TOOLS_ANSWER_PREFILL`. Disabling the global answer-prefill switch disables both. A .20 provider defaults the tools switch on. The profile reports `answer_prefill_applied` and, for an open answer with tools, `answer_prefill_tools_applied`. The hint is omitted when false and is outside the version 1 coordinator signature. |
| `cache_policy` | — | `RequestCachePolicy` | — | Never sent: the policy is sealed in `_darkbloom_cache` ([below](#sealed-cache-policy)). No signature covers the frame's key, so one that a frame carries anyway can only narrow the sealed policy: any value but the string `default`, a malformed one included, makes the request `memory_only` (`CoordinatorMessage.InferenceRequest.frameCachePolicy`) |
| `coordinator_signature` | `*CoordinatorRequestSignature` | `CoordinatorRequestSignature?` | opt | The coordinator's Ed25519 signature over this request: `version` (1), `key_id` (first 16 hex characters of SHA-256 of the public key), `issued_at_ms` (coordinator Unix time at dispatch), `model` (the build the sealed body asks for) and `signature` (base64, 64 bytes). Version 1 signs, each as a 4-byte big-endian length and its bytes: the domain `darkbloom-coordinator-inference-request-v1`, `key_id`, `issued_at_ms`, `request_id`, `service_reservation_id`, the provider's own X25519 public key, `model`, SHA-256 of the raw `ephemeral_public_key` followed by the raw `ciphertext`, `cache_scope`, `cache_receipt_nonce`, `prefix_cache_protocol`, `cache_receipt_boundary_mode`, `cache_repeated_prefix_tokens`, `tool_schema_metadata_protocol` and `gemma_prompt_contract` (an absent value is empty; an integer is decimal). A provider build checks it only against the keys it pins (`CoordinatorRequestSigningKeys`, `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorRequestSigningKeys.swift`): production builds pin the production coordinator's key (`key_id` `e7d53f46617e9494`), dev builds DevNet's (`7c638fff1a85dd4a`), staging builds none, and no build requires a signature yet. With a pinned key, a signed request is served only if it verifies for this provider's key and its `issued_at_ms` is within 300 s of the Mac's clock; a build that also sets `requireSignature` refuses a request without one. A refused request gets `inference_error` `encryption_failure` (502) and releases its reservation; the provider log names the reason (`coordinator signature unknown_key`, `stale`, …). The same signed request is served once: a second copy within its 300 s gets no answer, so the first copy keeps its reservation (`CoordinatorRequestVerifier.check`, `CoordinatorServedRequests`, `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorRequestSignature.swift`). A value that does not decode as this object reads as absent; one that decodes but fails a check is refused. Without a pinned key it is ignored, as older providers ignore it |
| `blind` | — | `BlindFrame?` | opt | `{"v":1,"meta":"<base64 of the clear meta bytes>"}`: makes the frame a [blind request](#blind-requests), whatever it holds. A member that does not decode is refused, never served as an ordinary request |
| `signed_request` | — | `String?` (in `BlindFrame`) | opt | the coordinator's JWS over a blind request (below). Read only on a frame with `blind`; every other frame's is ignored |

A coordinator can also put the attempt's prefix-cache identity inside the
encrypted body as the top-level member `_darkbloom_cache`:
`{"nonce": <cache_receipt_nonce>, "scope": <scope>, "repeated_prefix_tokens": <int, optional>}`
(`SealedPrefixCacheMetadata`,
`provider-swift/Sources/ProviderCore/Inference/PrefixCache/SealedPrefixCacheMetadata.swift`).
The provider applies it only when its `nonce` equals the frame's
`cache_receipt_nonce`: then its `scope` replaces the frame's `cache_scope`, and
its `repeated_prefix_tokens`, when present, replaces
`cache_repeated_prefix_tokens` (a negative value counts as 0)
(`RemotePrefixCacheContext.applying(sealed:)`). A copy with another nonce, a
frame without a nonce, or a member that is malformed or has a blank `nonce` or
`scope` leaves the frame's fields in force, so a coordinator that writes no
copy is served as before, and a copy without the attempt's receipt nonce never
selects a scope.

#### Sealed cache scope

A release build (`ServiceLaunchCheck.enforcedInThisBuild`) serves a request's
prefix cache only under a scope that reached it sealed: this attempt's
`_darkbloom_cache` copy, or a [blind request](#blind-requests)'s signed scope
narrowed by the client's sealed `cache_salt`. A request whose scope arrived only
in the clear `cache_scope` (or a blind request without a salt) is served without
the cache, its receipts settled cold, as a tool-call history with a null
argument is (`SealedCacheScopeRequirement`,
`provider-swift/Sources/ProviderCore/Inference/PrefixCache/SealedPrefixCacheMetadata.swift`).
The daemon state counts these requests as `promptCacheSkippedUnsealedScope`, and
the log line is `Prompt cache skipped: the cache scope was not sealed; served
cold`. The prompt is still rendered as the coordinator planned it. Local and
test builds keep the clear scope. Such a provider registers
`sealed_cache_scope: 1`; a coordinator that reads it sends that provider the
copy alone, with no `cache_scope` or `cache_repeated_prefix_tokens` in the frame.
A coordinator that does not read it, or whose copy would take the body over its
size limit, sends the frame's scope only, and a release provider then serves
cold.

#### Sealed cache policy

The same member may carry `"cache_policy"`; the member may hold that key alone,
with no `nonce` or `scope` (`SealedPrefixCacheMetadata.BodyProbe`,
`provider-swift/Sources/ProviderCore/Inference/PrefixCache/RequestCachePolicy.swift`):

| Value | Request |
|---|---|
| absent, or the string `default` | as before |
| `memory_only` | excludes the SSD tier, engine-resident tiers and prompt-token piece cache. A single-Mac text slot with a RAM-only checkpoint tier may reuse a scoped prefix when caching is enabled. Other slots run with prefix caching off. On a two-Mac pair the ranks get `ClusterWorkerPrefixCache.disabled` |
| anything else: another string, `null`, a number, an object, or a `_darkbloom_cache` that is not an object | `memory_only` |

The policy does not need the attempt's nonce: a member with another `nonce`
still narrows the request, while its `scope` stays unused as above. A
`memory_only` request sends no SSD-tier `prefix_cache_lookup_v2` or
`prefix_cache_ready_v2`, because each takes a sequence number that the epoch
record on disk persists. A compatible RAM-only slot can record a memory hit
(`MemoryOnlyCheckpointTier`). Requests count by policy on
the local [`/metrics`](../provider/direct-mode.md#cache-policy-of-local-requests)
(`darkbloom_cache_policy_requests_total`).

#### Request resume v1

A coordinator can also put a resume id in the encrypted body, only for a
provider that registered `request_resume_protocol: 1`: the top-level member
`_darkbloom_resume_id`, 64 lowercase hexadecimal characters (any other value
reads as absent). The provider never derives it and never echoes it. Like
`_darkbloom_cache`, it never reaches the model: the request decoders ignore it
(`RequestResume.BodyProbe`,
`provider-swift/Sources/ProviderCore/Coordinator/RequestResume.swift`). The
platform side, which writes it and resends the call, is the coordinator's
failover design, phase 5.

When the connection drops, the provider keeps each request whose body carried
a resume id and whose frame carried no `cache_receipt_nonce`: its generation
runs on and its output (every chunk and the terminal usage) stays in process
memory. Every other in-flight request is cancelled at once, as before. It holds
at most 64 such requests, and never more than it runs at once; a request whose
output passes 4 MiB is not kept. The next `register` lists their ids in
`resumable_requests`. A held request ends 15 s after the disconnect, or 15 s
after the end of its generation when that is later (monotonic clock): then it
is cancelled with the cause `connectionLost` and its output dropped, unanswered
and unpaid (`ProviderLoop+RequestResume.swift`).

An `inference_request` takes a held request's answer only when all of these
hold (`RequestResume.refusal`):

| Check | Rule |
|---|---|
| Resume id | its decrypted body carries the held id; one dispatch per id: a second runs as new |
| Body | SHA-256 of its exact decrypted body bytes equals the held request's, compared in constant time; the provider keeps the digest, not the body |
| Session key | its `ephemeral_public_key` differs from the held request's, so a copy of the dead coordinator's frame takes nothing |
| Outer fields | `cache_scope`, `prefix_cache_protocol`, `cache_receipt_boundary_mode`, `cache_repeated_prefix_tokens`, `tool_schema_metadata_protocol`, `gemma_prompt_contract` and the body's `model` equal the held request's |
| Receipts | it carries no `cache_receipt_nonce`: the held output has no receipt that could be bound to a new nonce |
| Role | not a pair or cluster request: a member never resumes |
| Signature | when the build pins coordinator request-signing keys, it carries a `coordinator_signature` that verifies (one that fails, or a missing one under `requireSignature`, never reaches the loop) |

A dispatch that fails any check runs as new. A frame that names a held
request's own `request_id` gets no answer. On a match the provider sends
`inference_accepted`, then every response chunk from the first as ordinary
`inference_response_chunk` frames under the new `request_id`, sealed to the new
session key with its static key `K` as sender and numbered from 0 for the new
sealer; then, once the generation ends, `inference_complete` with the whole
usage, `resumed: true`, the sealed usage after the last chunk, and a response
hash over the new `request_id`. A generation still running streams what it kept,
then continues live. The old `request_id` is forgotten: a `cancel` naming it
stops nothing, and a `cancel` naming the new one stops the generation; a second
frame under the new `request_id` gets no answer either. The window counts from
the moment the provider's connection reader sees the socket end. The new
dispatch acquires no service lease of its own, so its `service_reservation_id`
is released right after `inference_accepted`; the held generation keeps the
lease of the dead coordinator's reservation, and that reservation's release,
under its old id, goes out on the new connection when the generation's
pipeline ends.

A decrypted body that nests objects and arrays more than 64 deep
(`JSONNestingLimit.maximumDepth`,
`provider-swift/Sources/ProviderCore/Protocol/JSONNestingLimit.swift`) or holds
a NUL byte is refused before it is parsed, with `failure_code`
`invalid_request` (400) and `refusal_reason` `malformed_body`; a request whose
tool-call `arguments` nest that deep is refused with `invalid_tool_arguments`. The coordinator's own tool-schema
normalisation stops at depth 64 and forwards deeper nodes unchanged; see
[request JSON limits](../architecture/inference.md#request-json-limits-before-decoding).

The provider writes no value back out that Foundation's JSON writer would
raise on (`WritableJSON`,
`provider-swift/Sources/ProviderCore/Protocol/WritableJSON.swift`).
Foundation's parser reads a negative number literal past the range of a
double, such as `-1e400`, as negative infinity, and the writer raises an
Objective-C exception for it that ends the process. A body that holds one is
refused as `malformed_body`, or left as sent by a repair that cannot write it.
The local API applies the same check; see
[request JSON limits](../architecture/inference.md#request-json-limits-before-decoding).

`prompt_work` is defined in [coordinator/protocol/prompt_work.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/prompt_work.go) and
`provider-swift/Sources/ProviderCore/Protocol/PromptWork.swift`:

| Key | Meaning |
|---|---|
| `version` | `1`; unknown versions remain decodable but unqualified |
| `source` | `exact_contract`, `calibrated_template`, or `heuristic` |
| `prompt_tokens` | Positive central input count, bounded by 1,048,576 tokens |
| `upper_bound_tokens` | Exact count for exact provenance; measured upper bound for qualified calibration; `0` denotes unknown heuristic uncertainty |
| `model_artifact_hash`, `prompt_contract_id` | Lowercase SHA-256 identities required for qualified provenance |
| `calibration_id` | Required printable reviewed-corpus identity for `calibrated_template`; absent for exact counts |

The fields contain no content, token IDs, cache keys or consumer identity.
The coordinator may reconcile the SLA input-token term from current verified
exact work matching the serving candidate's advertised artifact and renderer
before dispatch, keeping the original ingress anchor and any earlier
caller cutoff. The provider inherits the resulting remaining budget; its recount
and calibrated uncertainty cannot extend that deadline or change billing usage.
An exact count must equal the provider's actual tokenization; a calibrated
count must bound it. Invalid identity, unknown source or an exceeded bound
withdraws calibrated admission and preserves the conservative fallback. The
coordinator retains the fallback deadline for candidates without matching
identity; a changed exact-bound identity is rejected before writer handoff.
The provider ignores a malformed optional `prompt_work` object and decodes the
rest of the inference request normally; required request fields remain strict.

#### Unserved content part types

A decrypted Chat body with a content part type no engine serves (none of
`text`, `input_text`, `output_text`, `image_url`, `input_image`, `video_url`,
`input_audio`) is refused before acceptance or any model load with
`inference_error` status 400 and `failure_code` `invalid_request`, without an
`error_reason`; the part type never crosses to the coordinator. Pair members
refuse it the same way. A `response_format` answer the service validates that
was cut off by `max_tokens` fails with 422 `invalid_request` / `client_error`;
GLM-5.3-Flash validates its withheld JSON itself and keeps 422
`generation_failure` / `tool_noncompliance` for a truncated one. Local HTTP names
the part type and the service-validated cut-off
([the local API](../provider/direct-mode.md#refused-request-shapes)). Sources:
`provider-swift/Sources/ProviderCore/ProviderLoop+InferenceHandler.swift`
(`handleInferenceRequest`), `provider-swift/Sources/ProviderCore/ProviderLoop+ErrorMapping.swift`
(`mapInferenceErrorToStatus`).

#### Native reasoning budgets

The existing `reasoning.max_tokens` body field can be admitted by supported
local Super/MiMo family routes under the [native budget contract](../architecture/inference.md#native-reasoning-token-budgets).
The provider carries it internally to the SDK; no WebSocket field or serialized
internal-budget field is added. Unsupported routes refuse it. The default-off
switch preserves the previous family refusal.

#### History reasoning under another name

A decrypted Chat body's message with no `reasoning_content` (absent or null) but a `thinking` or `reasoning` string
decodes with that string as its `reasoning_content`, the field the chat templates read. As transformers'
`apply_chat_template` aliases them, the first non-null of `reasoning_content`, `thinking` and `reasoning` wins; an
empty or non-string value aliases nothing and is otherwise ignored. Unlike transformers, which copies the first
non-null value even when it is empty or not a string, such a value leaves `reasoning_content` unset; outside GLM and
Gemma 4 the renders then differ only when that turn's `content` holds `</think>`, which the Qwen 3.5-family templates
split off as the thought. Gemma 4's template reads `reasoning` before `reasoning_content`, and only
`reasoning_content` reaches it here, so a Gemma tool-call turn whose `reasoning` string differs from the value used
(`thinking: ""` or `reasoning_content: "X"` beside `reasoning: "R"`) renders without R, where transformers renders R.
`reasoning_details` is read only by the [GLM contract](#glm-native-prompt-contract), where an alias
wins over GLM's own reading of `reasoning` and `reasoning_details` (so `thinking` beats `reasoning`), and a turn that
aliases nothing keeps that reading, which transformers does not have. Every serving decode applies it, through
`AliasedChatRequest`
(`provider-swift/Sources/ProviderCore/HistoryReasoningAliases.swift`): admission and the prompt pipeline
(`ProviderLoop.decodeInboundChatRequest`, `ProviderLoop.decodeOpenAIRequest`) and the local API (`LocalChatRequest`).

#### MiMo Chat tool-schema preservation

The decrypted Chat body adds no envelope field or schema-metadata trust grant.
Loaded exact `mimo_v2` selects restoration of the original typed tool declarations;
caller model names do not select this behavior. The public fixture is a fixed
provider contract, not evidence of a deployed platform implementation.

| Boundary | Contract | Provider source |
|---|---|---|
| Original tools | Preserve typeless enums and Boolean property schemas before native rendering, serving, recount and benchmark preparation. Other loaded families retain existing normalization. | `provider-swift/Sources/ProviderCore/Inference/Prompting/MiMo/MiMoV26ToolEvidence.swift` (`restoring`); [native inference](../architecture/inference.md#native-mimo-v26-candidate) |
| Hosted-tool fallback | Share the existing function-object/string-name structural filter. Malformed retained declarations still fail SDK decoding; unsupported hosted entries follow existing ingress repair. | `provider-swift/Sources/ProviderCore/InboundChatNormalization.swift` (`isRepresentableTool`); `MiMoV26ToolEvidence.OriginalTool` |
| Reserved metadata | Reject client-authored reserved schema metadata before tool-choice handling, including `none`. No new caller trust or forced-tool capability follows from capture. | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintValidation.swift` (`rejectReservedSchemaMetadata`); `MiMoV26ToolEvidence.restoring` |
| Public regression | Two newly authored reproductions exercise exact provider/local prompt IDs through scripted generation. Historical external-corpus and live platform qualification remain separate. | `fixtures/prompt-contract/mimo-v26-schema-parity-v1.json`; [fixture procedure](../developer/mimo-prompt-fixtures.md#tool-schema-ingress-regressions) |

#### GLM native prompt contract

GLM-5.3-Flash (catalog `glm-5.3-flash` and the local qualification download)
adds no WebSocket message or trusted caller field. `GLM5NextPromptPolicy`
selects its text prompt rules only from the loaded model's `model_type`; caller
model names cannot authorize the raw-schema path.

| Request-body control | Native text contract | Provider source |
|---|---|---|
| `reasoning.effort`, `reasoning_effort`, `chat_template_kwargs.reasoning_effort` | Exact `minimal`/`low` render `low`, `medium`/`high` render `high`, `xhigh`/`max` render `max`, matching the platform sidecar; nested, top-level, then template precedence; default `max`. `none` and `off` are thinking-off requests (below); other invalid values reject even when shadowed. `reasoning: null`, null `reasoning` members and a null top-level `reasoning_effort` (OpenAI's nullable field) are unset; `reasoning.summary` and `reasoning.generate_summary` accept `auto`, `concise` or `detailed` as no-ops, because the full reasoning is returned, and `reasoning.mode` accepts OpenRouter's default `standard` (`pro` names a model variant GLM does not have). Other `reasoning` members and values are refused. | `provider-swift/Sources/ProviderCore/Inference/Prompting/GLM5NextPromptPolicy.swift` (`RawControls`, `additionalContext`, `Effort`) |
| `reasoning.max_tokens`, `thinking.budget_tokens` | Positive integer. Selects the nearest effort when no effort alias is present (`reasoning.max_tokens` before `thinking.budget_tokens`): at most 1,024 renders `low`, at most 8,192 `high`, otherwise `max` (the budgets OpenAI-compatible APIs give `low` and `medium`). The template does not enforce a token budget. | Same source (`Effort.init(reasoningBudget:)`) |
| `reasoning.enabled`, `enable_thinking`, `chat_template_kwargs.enable_thinking`, `chat_template_kwargs.thinking`, top-level `thinking` | Boolean only, except top-level `thinking`, which also takes GLM's API object `{"type": "enabled"\|"disabled", "clear_thinking": Boolean}` and the Anthropic object the coordinator's Messages lowering forwards unchanged: `type` `adaptive` enables thinking, `budget_tokens` is the budget above, and `display` `summarized` is a no-op while `omitted` hides the reasoning (below). All members are optional; other members are refused, and null top-level `thinking` is unset. `true` is a no-op that leaves the rendered prompt unchanged. `false`, like effort `none`/`off`, turns thinking off: the render context adds `enable_thinking: false` (`thinkingOffContextKey`) and the GLM tokenizer appends `</think>` to the template's open generation `<think>`, the empty block the template writes for an assistant turn without reasoning, so the answer is content only. The platform sidecar appends the same text. Thinking-off beside a `true` switch, an effort level or a budget (`reasoning.max_tokens` or `thinking.budget_tokens`) is refused with 400 `invalid_request`. | Same source (`RawControls`, `validate`, `additionalContext`); `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextThinkingTokenizer.swift` (`GLM5NextThinkingTokenizer`) |
| `include_reasoning`, `reasoning.exclude`, `thinking.display` | Boolean or null (unset); `display` is a string. `include_reasoning: true` and `reasoning.exclude: false` are no-ops. `include_reasoning: false`, `reasoning.exclude: true` and `thinking.display: "omitted"` are OpenRouter's hidden reasoning: the prompt is unchanged, and with thinking on the reasoning is generated, classified on the native channel and withheld from every frame and logprob entry, while still counted in `reasoning_tokens`. With thinking off there is no reasoning to withhold. A cluster pair withholds it the same way on its text and media paths. | Same source (`RawControls`, `withholdsReasoning`); `provider-swift/Sources/ProviderCore/Inference/Engine/Scheduler/MultiModelBatchSchedulerEngine.swift` (`prepareCompletion`, `prepareClusterGLMMedia`, `prepareClusterGLMImage`); `provider-swift/Sources/ProviderCore/Inference/Streaming/WithheldReasoningLogprobsFilter.swift` |
| `clear_thinking`, `chat_template_kwargs.clear_thinking`, `thinking.clear_thinking`, `reasoning.context` | Boolean only; top-level, then template value, then the `thinking` object; default `false`. `true` clears historical reasoning, not newly generated reasoning: the template then keeps only the reasoning of assistant turns after the last user turn. OpenRouter's `reasoning.context` spells the same switch: `current_turn` is `true`, `all_turns` is `false`, and `auto` or null is unset. Other context values, and a context that contradicts the effective Boolean, are refused with 400 `invalid_request`, never reconciled. | Same source (`RawControls.contextClearThinking`, `validate`, `additionalContext`) |
| Tools and history | Preserve original schema values, nulls and correlated call IDs; reject reserved schema metadata and ambiguous native delimiters. An assistant turn without `reasoning_content` renders the reasoning it returns as `thinking` or OpenRouter's `reasoning` string ([aliases](#history-reasoning-under-another-name)), else its `reasoning_details` `reasoning.text` entries in order, as `reasoning_content`, in JSON-mode requests too (the service's inserted instruction turn is skipped when aligning); summary and encrypted entries are skipped. A history call with empty-string `arguments` renders as `{}`. A tool result pairs with its call by ID; its `name` is neither rendered nor compared with the call's function. A legacy assistant `function_call` and the `role: function` result right after it decode as one call and the result answering it (`InboundChatNormalization.normalizeLegacyFunctionCalls`). `strict` tools are served without constrained decoding: every `auto` call is validated against its declared schema before exposure, so a non-conforming call fails the request. | Same source (`normalizedTextInput`, `validateHistory`, `RawControls.returnedReasoning`); `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintValidation.swift` (`validate`); `provider-swift/Sources/ProviderCore/ProviderLoop+InboundDecode.swift` (`decodeOpenAIRequest`) |
| `response_format` `json_object` / `json_schema` | Text requests, with or without tools. Where `JSONAnswerPolicy` admits a tool-free answer (the default on one Mac, unless `DARKBLOOM_GLM_JSON_ANSWERS=0`; [inference](../architecture/inference.md#constrained-qwen-json-answers)) it is sampled under the JSON answer grammar; either way: the service's instruction message renders as a system turn, reasoning streams as generated, and the answer is withheld until generation ends. The exposed content is the decoded JSON value (markdown fences and surrounding prose removed); `json_object` needs a root object, and a `json_schema` value must satisfy the caller's schema: through the shared compiled subset when the schema fits it, otherwise against the schema itself (`ToolConstraintValidation.satisfies(_:jsonSchema:)`, which leaves `$ref` targets, `format` and patterns beyond literal prefixes, suffixes and substrings unasserted). Otherwise the request fails with 422 (`MLXOpenAIServiceError.invalidResponseFormatOutput`, error reason `tool_noncompliance`, retryable on another sample) and no content; with `DARKBLOOM_GLM_JSON_SCHEMA_MISS=release` on the Mac, a streamed answer whose value only misses the schema, at a natural stop, is exposed as that value instead ([configuration](configuration.md)). Beside tools the format governs only an answer: calls are exposed and validated as in any tool request, and text generated beside a call is exposed as generated. Image or video input is refused with 400 before any media decode, on one Mac and on a cluster pair alike. Withheld output ends the pre-content deadline interval when generated. | `provider-swift/Sources/ProviderCore/Inference/Prompting/GLM5NextResponseFormat.swift` (`GLM5NextResponseFormat`, `GLM5NextResponseFormatOutput`); `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintSchema.swift` (`compileResponseSchema`); `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintValidation.swift` (`satisfies`); `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2RequestUsageSignal.swift` (`recordWithheldOutput`) |
| `tool_choice` `required` / named function | Text requests. Served by structured post-validation, as Qwen 3.5/3.8 and Nemotron are: `ToolChoicePromptPolicy` renders its forcing instruction in the system and last user turns, a named choice offers only that function, reasoning streams on a separate typed channel, and the native GLM parser withholds the call until end of stream. It is exposed only after it parses and passes `ToolConstraintValidation.validate` (declared or named function, compiled schema, cardinality); visible text, a missing, malformed, truncated or schema-invalid call is a 422 `tool_noncompliance` with nothing exposed. Advertised under tool-constraint protocol v1 for the managed GLM identities, so the coordinator routes these requests to such providers. Image or video input with a forced choice is refused with 400 before any media decode, on one Mac and on a cluster pair alike. | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolChoiceEnforcementPolicy.swift` (`forcedStrategy`, `validateParser`, `advertisesCapability`); `provider-swift/Sources/ProviderCore/Inference/Prompting/GLM5NextPromptPolicy.swift` (`normalizedTextInput`); `provider-swift/Sources/ProviderCore/Inference/Streaming/NativeToolStreamRouter.swift` (`checkNativeToolFailure`) |
| Unqualified modes | Reject `preserve_thinking`, other `reasoning` or `chat_template_kwargs` keys and media. GLM image and video input use the native causal media path when the slot's engine accepts prepared causal media; otherwise local HTTP refuses with 400 before media decode or vision-tower work. A parser or prompt template is not constrained-decoding or media qualification. | Same policy (`normalizedTextInput`); `provider-swift/Sources/ProviderCore/Inference/Prompting/ProviderPromptContractPipeline.swift`; `provider-swift/Sources/ProviderCore/Inference/Engine/Scheduler/MultiModelBatchSchedulerEngine.swift` |

The platform prompt sidecar's GLM mirror still refuses `reasoning.context`,
`reasoning.mode`, hidden reasoning, a null `reasoning_effort` and the Anthropic
`thinking` members, so such requests get no coordinator cache plan; the
provider serves them.

`LocalResponseRequest` retains request-local raw controls for the same later
loaded-model check; capture alone grants no capability
(`provider-swift/Sources/ProviderCore/Server/LocalResponseRequest.swift`). The
fixtures under `fixtures/prompt-contract/glm53-flash/` keep the official template
as the golden authority and separately identify the `EigenLabs` artifact template
recognized by `GLM5NextPromptPolicy.templateSHA256`; a LOAD with any other
template is refused (`GLM5NextLocalQualification.requireShippedTemplate`). They do not
prove full HTTP/sidecar parity.
See the [integration gates](../design/glm53-flash-native.md).

#### Blind requests

In a blind request the client seals the request body to one provider's
X25519 key, and the coordinator relays it unopened under terms it signs. The
frame carries `blind` (the clear meta bytes the coordinator acted on) and
`signed_request`, a JWS (RFC 7515, compact) with the algorithm `Ed25519`
(RFC 8032). Its protected header is exactly
`{"alg":"Ed25519","kid":<kid>,"typ":"darkbloom-inference-request+jws"}`. Its
payload names `issued_at_ms`, `request_id`, `service_reservation_id`, `model`,
`recipient_public_key`, `sealed_body_sha256` (SHA-256 of the raw
`ephemeral_public_key` followed by the raw `ciphertext`), the frame's other
fields the provider acts on, and the `blind` terms: `v`, `meta_sha256`,
`model`, `max_tokens`, `prompt_token_bound`, `traits` (`tools`, `vision`),
`account_binding`, `client_nonce`, `client_ts`, `seal_set` and
`client_public_key`. The header is compared byte for byte with a pinned key's,
the signature is checked over the exact signed bytes (S below the group
order), and only then is the payload decoded; `issued_at_ms` must be within
300 s of the Mac's clock. Both base64url segments must use the canonical
spelling (RFC 4648 section 3.5: zero unused trailing bits), matching Go's
strict decoder; another spelling of the same bytes is refused as
`malformed_jws` before verification (`CoordinatorRequestJWS`,
`provider-swift/Sources/ProviderCore/Coordinator/RequestSigning/CoordinatorRequestJWS.swift`;
shared vectors:
`provider-swift/Tests/ProviderCoreTests/Fixtures/request-signing-vectors.json`).

The provider checks, in this order, refusing at the first that fails
(`BlindFrameCheck`, `BlindBodyCheck`,
`provider-swift/Sources/ProviderCore/Blind/BlindAdmission.swift`):

| Check | Refusal reason |
|---|---|
| a valid JWS from a key the build pins, for this request, this provider's key and this sealed body, whose payload has a `blind` member | `signature_invalid` |
| the terms and the frame's `blind` decode with `v` 1, the terms' `max_tokens` and `prompt_token_bound` are positive, and this Mac's key is in `seal_set` | `unsupported_version`, `not_in_set` |
| SHA-256 of the meta bytes is `meta_sha256` | `meta_mismatch` |
| the terms' `client_public_key` is the frame's `ephemeral_public_key` | `binding_mismatch` |
| that key is not of small order (all zero or a low-order point: its product with this Mac's key is not zero) | `seal_unopenable` |
| the Mac serves blind requests now (as for `register.blind_protocol`) | `posture` |
| the body opens | `seal_unopenable` |
| the body parses and carries `_darkbloom_blind` version 1 | `binding_missing` |
| its `meta_sha256`, `nonce`, `cred` and `ts` equal the signed `meta_sha256`, `client_nonce`, `account_binding` and `client_ts`; an optional `cache_salt` is 16 to 32 bytes of unpadded base64url | `binding_mismatch` |
| `client_ts` is within 600 s of the Mac's clock | `stale` |
| the client nonce has not been served in that window | `replayed` |
| the body's `model`, the payload's `model` and the terms' `model` agree | `model_mismatch` |
| the body's `max_tokens` and `max_completion_tokens` are at most the terms' `max_tokens` | `bound_exceeded` |
| declared tools need `traits.tools`; any media part needs `traits.vision` | `traits_mismatch` |
| the tokenized prompt has at most `prompt_token_bound` tokens | `prompt_bound_exceeded` |
| the target model, slot and resolved reasoning parser cannot emit reasoning (no reasoning-capable model family, no managed Super slot with thinking enabled, and resolved `reasoning_parser` is `none`) | `content_unsupported` |
| every engine here serves what the body asks for (below) | `content_unsupported` |

The posture is checked before the body is opened, so a Mac that cannot serve
blind requests never opens one. A cluster member or pair refuses every blind
request with `posture`. A second copy of a signed frame already received gets
no answer, so the first copy keeps its reservation. A frame's
`coordinator_signature` is not read for a blind request. A body that carries
`_darkbloom_blind` on a frame without `blind` is refused with
`invalid_request` and `refusal_reason` `sealed_for_blind_request`.

A blind request is served with the values the coordinator signed, never their
clear copies: generation is capped at the body's own limit, at most the
terms' `max_tokens`, on every engine path (the bridge holds every output
budget it sizes for the request to the signed bounds, `BlindRequestBounds`);
the template contract, tool-schema protocol and `prompt_work` are the
payload's; no prefix-cache receipt is bound to the frame's clear nonce; the
prefix-cache scope is
the payload's `cache_scope` (none: no cache), narrowed by the client's
`cache_salt` as `<scope>|s:<first 22 characters of unpadded base64url
SHA-256("darkbloom-blind-cache-salt-v1" ‖ 0x00 ‖ salt)>`, and the body's
`_darkbloom_cache` is not read.

Every other refusal that follows from the opened body (a content part type
or audio no engine here serves, template controls the model does not take, a
prompt or output too long for the model or this Mac, tool-schema metadata the
body may not carry, or any other client error) is the signed refusal
`content_unsupported`, 400, whichever check made it: the clear frame names
only that reason, never the part, the control, a count or a limit
(`BlindContentRefusal`,
`provider-swift/Sources/ProviderCore/ProviderLoop+BlindRequest.swift`, which
maps every such `inference_error` of the request once its frame verified). A
blind refusal carries no `profile`. Capacity, load and transport failures
keep their ordinary errors, and so does a generation failure; a frame without
a decodable sealed body is refused before the handler, as any other.

A served blind request's frames are sealed to the client's key as for any
request, and its `inference_complete` carries, beside the clear `usage` and
`encrypted_usage`, `blind_usage`:
`{"statement":{…},"signature":"<base64 DER>"}`. The statement has the members
`request_id`, `signed_request_sha256`, `recipient_public_key`,
`client_public_key`, `client_nonce`, `model` and `max_tokens` (the signed
terms'), `prompt_tokens`, `completion_tokens`, `reasoning_tokens` and
`cached_tokens` (the clear usage's; an absent count is 0), `finish_reason`
(`stop`, `length`, `tool_calls` or `cancelled`), `chunk_count` (the response
frames sent, as in the sealed usage), `frames_sha256` (base64 SHA-256 over the
raw `nonce ‖ box` of those frames, in order), `sealed_usage_sha256` (base64
SHA-256 of the raw `nonce ‖ box` of `encrypted_usage`) and `issued_at_ms`,
integers as JSON numbers. The signature is ECDSA P-256 over SHA-256, by the
Mac's Secure Enclave key, of the 4-byte big-endian length and bytes of
`darkbloom-blind-usage-v1` and then of each member's string form in that order
(integers in decimal) (`BlindStatement.usage`, `ProviderLoop.signedBlindUsage`).
A billable v1 completion requires positive native prompt and completion counts
from one submission that match the delivered stream and fit the signed bounds.
The engine cache count (after resident anchor resolution on memory-tier hits,
`EngineV2RequestUsageSignal.resolvedPrefixCacheHitTokens`) must agree with the
statement. Requests whose target model, slot, or resolved reasoning parser can
emit reasoning are refused up front with `content_unsupported` before generation;
the post-stream check also keeps `!hasReasoning` as defense-in-depth. When a
mid-stream cancel ends before measurable native counts are available, the
provider finishes with `inference_error`, `failure_code` `cancelled`,
`status_code` 499 and `terminal_cause` `cancelled` (health-neutral; never
strikes provider health breakers). Any non-cancel request that needs a count
reconstructed from output, a reasoning-text recount, or an aggregate across
submissions ends with `inference_error`, `failure_code` `internal_failure` and
`status_code` 502 with no `terminal_cause` (counts as a provider fault strike).
Both nonbillable terminals omit `profile`, `usage`, `encrypted_usage`,
`blind_usage` and `blind_refusal`, and the caller treats the attempt as
nonbillable even if it already received encrypted content.

A usage that cannot be signed ends the request with `encryption_failure`, as
one that cannot be sealed does.

A refusal is an `inference_error` with `failure_code` `blind_refused`,
`status_code` 502 for `signature_invalid` and `posture` and 400 for every
other reason, and `blind_refusal`:
`{"statement":{"request_id":…,"signed_request_sha256":…,"reason":…,"issued_at_ms":…},"signature":"<base64 DER>"}`.
`signed_request_sha256` is the base64 SHA-256 of the JWS as sent, or empty
before it verified. The signature is ECDSA P-256 over SHA-256, by the Mac's
Secure Enclave key, of the 4-byte big-endian length and bytes of
`darkbloom-blind-refusal-v1` and then of each field's string form in that
order (integers in decimal) (`BlindStatement`,
`provider-swift/Sources/ProviderCore/Blind/BlindStatement.swift`). A Mac
without its signer sends the refusal without `blind_refusal`.

### `cancel`

Go `CancelMessage` · Swift `Cancel`. Sent on the strict control lane.

| Field | Go | Swift | Presence | Notes |
|---|---|---|---|---|
| `request_id` | `string` | `String` | req | |
| `reason` | `string` | `CoordinatorCancelReason.code` | opt | The coordinator's cancel cause: `client_gone_post`, `client_gone_pre`, `hedge_loser`, `first_chunk_timeout`, `late_content`, `stream_timeout`, `overflow`, `pair_ended`, `stray_chunk`. Absent from coordinators before the field; Swift reads absent, empty or not a string as no reason, and still applies the cancel |
| `paid` | `bool` | `CoordinatorCancelReason.paid` | opt | True when the coordinator settles, and pays for, the partial `inference_complete` the provider sends after this cancel (today: a requester who left mid-answer, whose billing record waits 30 s). Read only with a `reason`; absent or not a boolean is false |

The provider counts each request that ended early under its cause for
`darkbloom status` (`EndedEarlyCounts`,
`provider-swift/Sources/ProviderCore/Inference/Engine/InferenceEarlyEnd.swift`).
A provider from before these fields ignores them, as it ignores any unknown key.

### `attestation_challenge`

Go `AttestationChallengeMessage` · Swift `AttestationChallenge`. `nonce`
(standard base64, 32 random bytes) and `timestamp` (UTC RFC 3339 to the second,
Go `time.RFC3339`), both required. The provider answers only a challenge of
exactly this shape whose timestamp is within five minutes of its own clock
([Layer 2](../architecture/security/attestation.md#layer-2--periodic-challenge)).
`signing_protocol` (`int`, opt): `1` from a coordinator that verifies
purpose-labelled signatures for this connection (the provider registered
`attestation_signing_protocol: 1`); absent from an older coordinator, which
gets unlabelled signatures, as does an explicit `0`. The provider answers no
challenge that names any other value.
`model_artifact_protocol` (`int`, opt): `1` from a coordinator that verifies
model artifact digests for this connection (the provider registered
`model_artifact_protocol: 1`); the answer then carries `model_artifact_hashes`
under its status signature. Absent from a coordinator that does not ask, whose
status the provider signs without them.

### `code_attestation_resume_challenge`

Go `CodeAttestationResumeChallenge` · Swift `CodeAttestationResumeChallenge`.
`code_challenge` (`EncryptedPayload`, req). Proves possession of the cached
registration X25519 key over the live WebSocket without spending an APNs push.

### `runtime_status`

Go `RuntimeStatusMessage` · Swift `RuntimeStatus`. `verified` (`bool`, req);
`mismatches` (`[]RuntimeMismatch{component, expected, got}`, opt in Go, always
encoded by Swift as `[RuntimeMismatch]`). For a `template:<name>` component
`expected` reads `one of <hash>,<hash>` — every hash the
[runtime manifest](../architecture/security/attestation.md#runtime-manifest)
accepts for that name.

### `model_autopilot`

Go `ModelAutopilotMessage` ([coordinator/protocol/model_autopilot.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/model_autopilot.go)) · Swift
`ModelAutopilotCommand` (`provider-swift/Sources/ProviderCore/Protocol/Autopilot/ModelAutopilot.swift`).
Sent only for explicit, compatible provider consent under live control after
whole-device reservation. Shadow leases cannot authorize this message.

| JSON key | Go / Swift | Presence | Meaning |
|---|---|---|---|
| `command_id` | `string` / `String` | req | Nonempty, at most64 bytes; exact payload/ID reused for bounded retries |
| `session_id`, `revision` | `string` / `String` | req | Must match the live control connection and approved consent revision; a started operation retains ownership until its terminal snapshot even when control or consent changes |
| `reason` | `string` / `String?` | opt | Closed reason: `demand`, `bootstrap`, `protected_floor`, or `idle_surplus`; displayed with target/victims, never free-form authorization |
| `load_model_id` | `string` / `String?` | opt | One advertised local cached build; omitted for unload-only commands |
| `unload_model_ids` | `[]string` / `[String]` | req | Explicit victims within `selected_models`, unique and at most32; `[]` means no eviction |
| `expected_resident_models` | `[]string` / `[String]` | req | Complete unique resident set expected before mutation, at most32 |
| `expires_at_ms` | `int64` / `Int64` | req | Unix milliseconds; must be in the future and no more than300s ahead at first acceptance; coordinator's configured default window is in [configuration](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/configuration.md#model-autopilot) |
| `lease_seconds` | `int` / `Int` | req | `0...86400`; minimum hold lease on a newly loaded target, separate from provider residence/idle dwell |
| `hold_seconds` | — / `Int?` | opt; Swift only | `0...86400` placement hold on the loaded target; absent or `0` records none and leaves an earlier hold; a positive value replaces it; without `load_model_id` it is `invalid_command`. A succeeded operation's hold keeps the target out of LRU eviction and idle unload after its lease ends; another operation may still unload it. Honoured only by providers reporting `placement_holds` |
| `exclude_seconds` | — / `Int?` | opt; Swift only | `0...86400` exclusion for the unloaded models; absent or `0` records none; without `unload_model_ids` it is `invalid_command`. After each victim's unload the provider keeps that model off the Mac until the expiry (at most a day ahead): the selected-model recovery, the next start's preload, `load_model`, `prefetch_model` and a network request's cold load leave it unloaded (a network request is refused as `capacity_busy`), and every model list leaves it out while it is not resident, listing it again with `models_update` when the exclusion ends. A later operation that loads the model clears it. It applies under saved consent while Autopilot is not paused, never to an operator pin, the `model` pin or a `preload_models` entry; the operator clears one with `darkbloom autopilot clear-exclusion`. Stored in `autopilot-exclusions.json` (owner-only) beside `loaded-models.json`. Honoured only by providers reporting `placement_exclusions` |

The provider rejects a changed resident set, busy device, pinned/young victim,
active lease, unsupported hardware, missing local primary/assistant or infeasible
total victim memory. A command must load a model or name at least one victim;
the target cannot also be a victim. It calls `ensureModelLoaded` with
`allowEviction: false` and retains disk files. Expiry bounds acceptance and first
mutation, not completion after a transition already began.

Every load target and unload victim must belong to the selected-model allowlist;
otherwise `ModelAutopilotPolicy.rejection` returns `model_not_selected`
(`provider-swift/Sources/ProviderCore/Autopilot/ModelAutopilotPolicy.swift`). The
provider's separate guarded local cleanup of superseded, unadvertised residents
is not permission for a coordinator command to unload an unselected model.

The provider caches a bounded command history. An identical active/completed
command returns its existing status; reused IDs with altered payload are
rejected. Same-ID recovery never extends the original expiration. See
[autopilot ownership](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/model-autopilot.md#invariants).

### `model_autopilot_control`

Go `ModelAutopilotControl` ([coordinator/protocol/model_autopilot.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/model_autopilot.go)) · Swift
`ModelAutopilotControl` (`provider-swift/Sources/ProviderCore/Protocol/Autopilot/ModelAutopilot.swift`).
Sent only to protocol-3 explicit enrollments, bound to the current connection and
approved configuration.

| JSON key | Go / Swift | Presence | Meaning |
|---|---|---|---|
| `type` | `string` / `String` | req | `"model_autopilot_control"` |
| `session_id`, `revision` | `string` / `String` | req | Current control connection and approved consent revision |
| `enabled` | `bool` / `Bool` | req | Whether this lease permits participation; consent is independently required |
| `observe_only` | `bool` / `Bool` | req; always emitted | `true` is shadow observation only and grants no residency ownership; `false` can activate live control after a matching acknowledgement |
| `expires_at_ms` | `int64` / `Int64` | req | Unix-millisecond lease expiry; bounds are in [configuration](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/configuration.md#model-autopilot) |

A matching unexpired shadow lease reports mode without activating control;
absent/expired control leaves ordinary policy in force unless the user explicitly
paused residency. Only a matching live lease can transfer residency ownership.

### `load_model`

Go `LoadModelMessage` · Swift `LoadModel`. `model_id` (req). Sent only to
`backend == "mlx-swift"`; the provider replies with `load_model_status`.
Active or explicitly paused Autopilot providers block this legacy residency path and use explicit
`model_autopilot` commands instead. Never sent to a `cluster_member` connection
or to a device held by a verified pair (`beginVerifiedPairAwareModelCommand`,
`darkbloom-platform:coordinator/registry/verified_pair_commands.go`). Without
Autopilot, a model outside the [operator filter](configuration.md#provider-model-selection)
is refused `model_not_selected` (`autopilotAllowsModel`).

### `prefetch_model`

Go `PrefetchModelMessage` · Swift `PrefetchModel`. `model_id` (req); `priority`
(`int`, opt, advisory). Download + verify only, no GPU load; for a build in
ordinary serving the provider replies with `prefetch_model_status` and then
`models_update`. Refused for a `cluster_member` connection or a pair-held
device, like `load_model`. Without saved Autopilot consent, a model outside the
[operator filter](configuration.md#provider-model-selection) is refused
`model_not_selected` before any download.

With saved Autopilot consent and downloads not turned off by the operator
(capability `inventory_downloads`; on by default), a build outside ordinary
serving is an Autopilot
download, even under a live lease: the provider downloads and
verifies it through the same pipeline, adds it to `selected_models` and the
registration inventory, and sends **no** `models_update`, because that would make
it ordinary and publicly routable. It never loads or advertises the build; an
Autopilot operation may load it. With consent but downloads off, such a request
is refused `model_not_selected` and never takes the ordinary path. The provider then re-registers once when idle (no busy reason,
operation, live lease or other download), or, after a bounded wait, when only
in-flight work or a live lease defers it,
so `register.autopilot_inventory` carries the build's `ModelInfo`
([Autopilot set](../architecture/model-autopilot.md#the-autopilot-model-set)).

### `desired_models`

Go `DesiredModelsMessage` · Swift `DesiredModels`. `models` (`[]DesiredModelEntry`):
`model_name` (public alias or concrete model ID), `desired_build` (concrete build ID),
`previous_build` (optional; still acceptable mid-rollout), `revision` (optional version),
`aggregate_sha256` (optional artifact hash). `DesiredModelsForProvider` in
[coordinator/registry/model_commands.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/model_commands.go) adds the revision fields and unaliased
concrete-model entries only for providers reporting `model_revisions_v1` in
`runtime_capabilities`. This is protocol feature detection, not a new trust grant.

Sent right after `register`, when desired identities or eligible capabilities
change, and freshly recomputed after matching provider readiness for a committed
replacement even when the snapshot equals the one sent before switching. The same
backend and attested capability guards apply. Alias entries describe aliases
whose desired, previous, or retired build is in the provider's advertised inventory;
an empty set revokes old targets. Revision-aware providers stage the exact artifact
and drain before activation; ID-only providers retain the legacy prefetch path.
Both announce completed updates through `models_update`. A provider with an
[operator filter](configuration.md#provider-model-selection) converges only to a
desired build inside it: an alias successor outside the filter is not fetched,
not staged, not served and does not drop the previous build
(`operatorFilterAllows`,
`provider-swift/Sources/ProviderCore/ProviderLoop+ModelSelection.swift`); the
provider logs `desired_models: <model> → <build> is outside the enabled model
filter; not converging`. With Autopilot enabled, only its lease and set gates can
admit such a build. A `cluster_member`
connection is offered no entries and receives only the empty set; a nonempty set
is refused for a member connection or a pair-held device. Source:
[coordinator/registry/model_commands.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/model_commands.go) (`DesiredModelsForProvider`, `RefreshDesiredModels`).
See [revision lifecycle](../architecture/model-revisions.md).

### `trust_status`

Go `TrustStatusMessage` · Swift `TrustStatus`. `trust_level` ∈ {`none`,
`self_signed`, `hardware`}; `status` (`online`, `untrusted`, …); `reason`
(opt in Go, `String` in Swift). Operator diagnostics only, except
`coordinator_features`.

`coordinator_features` (opt, list of strings; Swift `coordinatorFeatures`)
names coordinator behaviours a provider may rely on. Each `trust_status`
replaces the previous list, a disconnect clears it, and absent, malformed or
unknown names leave the provider as it was. `decode_rate_age_decay`: the
coordinator decays a stale `observed_decode_tps` by its
`observed_decode_tps_age_ms`, so the provider stops omitting an idle slot's
rate after `DARKBLOOM_DECODE_RATE_IDLE_MAX_AGE_SECONDS`
(`DecodeRateIdleAge.coordinatorDecays`). Shared cases:
`provider-swift/Tests/ProviderCoreTests/Fixtures/Protocol/coordinator_features_wire.json`.

### `capacity_probe`

Go `CapacityProbeMessage` ([coordinator/protocol/capacity.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/capacity.go)) · Swift
`CapacityProbe`. Sent on the bounded data lane to shortlist candidates in
parallel with the primary dispatch. Carries request **shape** only; the field
set is pinned by `TestCapacityProbeShapeClosed` ([coordinator/tests/protocol/capacity_test.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/tests/protocol/capacity_test.go)).

| JSON key | Go | Presence | Notes |
|---|---|---|---|
| `quote_id` | `string` | req | random, request-local; never the request id |
| `model` | `string` | req | |
| `prompt_tokens_bucket` | `int` | req | prompt estimate rounded **up** to a multiple of `CapacityProbePromptBucketTokens = 512` |
| `max_output_tokens` | `int` | req | |
| `requires_vision` | `bool` | opt | |
| `vision_image_count` | `int` | opt | count only |
| `deadline_remaining_ms` | `int64` | req | duration on the first-content clock, never a wall clock |

## App Attest protocol 3 hardware binding

`register.app_attest_protocol=3` negotiates the account/endpoint-bound shadow
exchange plus signed static hardware claims. `AppAttestStatus` adds optional
string fields `machine_model`, `memory_gb`, `cpu_total`, `cpu_performance`,
`cpu_efficiency`, `gpu_cores` and `attestation_public_key`; the version 3
transcript hashes them after the status fields under its own domain. It is the
only transcript: cached-response recovery resumes only a protocol-3 enrollment.
These fields
are app measurements, not Apple-certified hardware. See
[the App Attest reference](app-attest-shadow.md) and
[coordinator/protocol/app_attest_hardware.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/app_attest_hardware.go) (`AppAttestShadowHashV3`).

## Shared objects

### `model_autopilot` state

Swift also embeds `ModelAutopilotSnapshot` in the local daemon-state file.
From 0.9.16 the local file uses `autopilot_state` so the old 0.9.15 watchdog
ignores this optional detail and can still validate heartbeat health. New readers
also accept the old local `autopilot` key (`DaemonState+Coding.swift`). Its
decoder accepts both explicit wire keys and the state reader’s converted keys,
including nested residents and load history. Wire field names and requiredness
are unchanged (`ModelAutopilotSnapshot+Decoding.swift`).

Go `ModelAutopilotState` · Swift `ModelAutopilotSnapshot`, declared in the
`model_autopilot.go` / `ModelAutopilot.swift` files cited above. It appears on
registration and heartbeat, and in command status. The negotiated `protocol`
value, rather than a provider version string or advertised inventory, identifies
support.

| JSON key | Go / Swift | Presence | Meaning |
|---|---|---|---|
| `protocol` | `int` / `Int` | req | `3` for separate planning inventory and session activation |
| `enabled`, `cached_only` | `bool` / `Bool` | req | Current scheduling participation and cached-only scope; both must be true for planning |
| `consent_enabled` | `*bool` / `Bool?` | opt; absent remains unknown | Saved `ModelAutopilotSettings.hasConsent`, independent of readiness, inventory refresh, pause, shadow mode or control lease; explicit false is distinct from missing/null |
| `active`, `paused` | `bool` / `Bool` | req | Acknowledged live control and explicit local pause |
| `observe_only` | `bool` / `Bool` | req; always emitted | Acknowledged shadow mode; a valid shadow lease reports `true` with `active=false` and the matching session |
| `session_id` | `string` / `String?` | opt | Acknowledged control connection; shadow acknowledgement is not live ownership |
| `revision` | `string` / `String` | req | Approved consent configuration |
| `selected_models` | `[]string` / `[String]` | req | The Autopilot model set. Consent requires `1...256` IDs, each nonempty and at most `256` UTF-8 bytes. With saved consent: the persisted selection plus every verified catalog build in the local cache (`AutopilotModelSet`), at most `256`, persisted selection first, sorted. It grows when a download or prefetch verifies and shrinks when a build leaves the cache, under an unchanged `revision`. Without consent: the persisted selection, unchanged. Empty never grants permission |
| `min_idle_seconds` | `int` / `Int` | req | Inactivity guard separate from minimum residence |
| `load_history` | `[]ModelAutopilotLoadTiming` / `[ModelAutopilotLoadTiming]?` | opt | At most64 `{model_id, weight_hash, load_ms, measured_at_ms}` measurements; only recent matching bytes influence estimates |
| `last_elapsed_ms`, `last_release_ms`, `last_load_ms` | `int64` / `Int64?` | opt | Measured last operation phases; no ETA guarantee |
| `min_dwell_seconds` | `int` / `Int` | req | Provider minimum residence before replacement; inactivity is separate |
| `pinned_models` | `[]string` / `[String]` | req | Up to256 protected model IDs |
| `max_model_slots` | `int` / `Int` | req | Valid planning range `1...32` |
| `resident_models` | `[]ModelAutopilotResident` / `[ModelAutopilotResident]` | req | Unique resident inventory, at most32; must match the paired capacity snapshot |
| `free_for_load_no_evict_gb` | `*float64` / `Double?` | opt | Weight-only incoming headroom in GiB with all residents retained; absent is unknown and cannot authorize a load |
| `active_command_id`, `last_command_id` | `string` / `String?` | opt | Current owner and most recent terminal command ID |
| `last_command_status` | `string` / `State?` | opt | Most recent terminal `succeeded` or `failed` state for reconciliation |
| `capabilities` | — / `[String]?` | opt; with consent | Additive features beyond protocol 3 (`ModelAutopilotCapability`): `inventory_adoption`, `placement_holds`, `busy_reasons`, `placement_exclusions`, and `inventory_downloads` unless the operator turned downloads off. Absent on older providers, which do not adopt, hold, exclude or download |
| `download_storage` | — / `ModelAutopilotDownloadStorage?` | opt; only with `inventory_downloads` | `{disk_free_bytes, reserve_bytes, used_bytes, used_models, limit_bytes?, limit_models?}`, int64 bytes. Free space on the model cache volume (0 when unknown), the reserve a download keeps, the builds Autopilot downloaded that are still on disk, and the operator's caps (absent = no cap). Measured at most once a minute and after each download |
| `adopted_models` | — / `[String]?` | opt; with consent | Cached inventory targets of succeeded operations that keep serving without a lease; each is resident. Absent when none |
| `held_models` | — / `[ModelAutopilotHold]?` | opt; with consent | Active holds `{model_id, expires_at_ms}` (Unix milliseconds); each held model is resident and is never evicted for an ordinary cold load. Absent when none |
| `excluded_models` | — / `[ModelAutopilotHold]?` | opt; with consent | Active exclusions `{model_id, expires_at_ms}` (Unix milliseconds); each is kept off this Mac until then (`exclude_seconds`). Absent when none |
| `busy_reasons` | — / `[String]?` | opt; with consent | Every condition that would make the provider answer `provider_busy` now, in report order; absent when not busy |
| `busy_reason` | — / `String?` | opt; with consent | The first of `busy_reasons` |
| `busy_since_ms` | — / `Int64?` | opt; with consent | Unix milliseconds since `busy_reason` has been continuously observed |
| `transition_stalls` | — / `[ModelAutopilotTransitionStall]?` | opt; with consent | Cumulative watchdog stalls in this process, `{transition, count, last_age_ms}`; absent before the first |
| `plannable` | `*bool` / `Bool?` | opt; with consent; only `false` | `false` while this Mac takes no placement of another model: its process applied the [Qwen4-35B-A3B shipping profile](configuration.md#qwen4-35b-a3b-shipping-profile) at start and loads no other model (`ProviderLoop.autopilotPlannable`). Never `true`: absent is plannable, as from every older provider. `enabled` and `consent_enabled` stay as they are. The coordinator's planner (Go `ModelAutopilotState.Plannable`) places no other model on such a Mac and still plans commands for the model resident there; older coordinators ignore the key. A command for another model is refused anyway (`model_load_refused_profile`, [`model_autopilot_status`](#model_autopilot_status)) |
| `unplannable_reason` | `string` / `String?` | opt; only with `plannable: false` | Why, closed (`ModelAutopilotUnplannableReason`): `shipping_profile` |

The consent-gated fields above are additive: a provider without saved consent
omits all of them, and coordinators that predate them ignore them because they
decode provider frames without rejecting unknown keys
([coordinator/protocol/messages.go](https://github.com/Layr-Labs/darkbloom-platform/blob/f512258a5172ee8677746aba4bbd15c7a2d22f9f/coordinator/protocol/messages.go),
`ProviderMessage.UnmarshalJSON`). `protocol` stays `3`: the coordinator accepts
inventory only from protocol `3`. A coordinator may rely on adoption or holds
only after a provider reports the matching capability.

Closed vocabularies (`provider-swift/Sources/ProviderCore/Protocol/Autopilot/ModelAutopilotBusyReason.swift`).
Report order lists an owner before the work it owns:

| Field | Values |
|---|---|
| `busy_reason(s)` (`ModelAutopilotBusyReason`) | `autopilot_operation`, `shutting_down`, `addon_hold`, `draining`, `reconnect_after_retirement`, `model_switch`, `revision_activation`, `revision_update`, `startup_preload`, `preload`, `engine_recovery`, `mtp_upgrade`, `mtp_staging`, `model_advertisement`, `pending_advertisement`, `load_gate`, `model_loading`, `reslice`, `model_unloading`, `model_retiring`, `native_memory_retained`, `inflight_work` |
| `transition_stalls[].transition` (`ModelAutopilotTransition`) | `autopilot_operation`, `startup_preload`, `preload`, `model_loading`, `model_advertisement`, `model_switch`, `reslice`, `reconnect_after_retirement` |
| `capabilities` (`ModelAutopilotCapability`) | `inventory_adoption`, `placement_holds`, `busy_reasons`, `inventory_downloads`, `placement_exclusions` |
| `unplannable_reason` (`ModelAutopilotUnplannableReason`) | `shipping_profile` |
| Autopilot download `prefetch_model_status.error` (`AutopilotDownloadRefusal`, plus `model_not_selected`) | `model_not_selected`, `autopilot_paused`, `model_not_supported`, `model_limit_reached`, `storage_limit_reached`, `insufficient_disk`, `catalog_unavailable`, `download_failed` |

Bounds and the watchdog's cancellation rules are in the
[Autopilot architecture](../architecture/model-autopilot.md#busy-reasons-and-stalled-transitions).

Resident entries:

| JSON key | Go / Swift | Presence | Meaning |
|---|---|---|---|
| `model_id` | `string` / `String` | req | Concrete build ID |
| `resident_seconds`, `idle_seconds` | `float64` / `Int` | req | Nonnegative durations; current Swift emits whole seconds |
| `weights_gb` | `float64` / `Double` | req | Scanner-padded load estimate, not reclaimable free memory |
| `resident_gb` | `*float64` / `Double?` | opt | Actual slot-owned weight bytes expressed in GiB; the only victim reclaim credit, not OS RSS |

State validation and malformed-report fencing are in
[coordinator/registry/autopilot_provider_state.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/autopilot_provider_state.go) (`validAutopilotState`,
`cloneAutopilotState`, `autopilotStateMatchesCapacity`). A status frame cannot
replace the paired heartbeat, clear an uncertain operation by age alone or
make unconfirmed slots routable.

Provider `enabled` reports eligible scheduling participation, not activation.
When an ordinary successor extends serving permission beyond the Autopilot
set, the provider reports `enabled=false` and local phase `waiting_inventory`
until the successor joins the set (its verified prefetch, or an explicit
inventory refresh), preserving ordinary serving with old peers.
Saved consent remains independently visible as `consent_enabled=true`.
It does not itself
activate warm-only network admission. The default shadow rollout sends leases for
explicit mode/status but no residency commands. Shadow lease acknowledgement is
not live ownership or actual capacity credit.

The saved declaration is defined in [coordinator/protocol/model_autopilot.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/model_autopilot.go)
(`ModelAutopilotState.ConsentEnabled`) and
`provider-swift/Sources/ProviderCore/Protocol/Autopilot/ModelAutopilot.swift`
(`ModelAutopilotSnapshot.consentEnabled`).
`ModelAutopilotSnapshot+Decoding.swift` in that Swift directory preserves old
omission as `nil` and accepts the local daemon reader's converted key too.
`publishModelAutopilotSnapshot`
(`provider-swift/Sources/ProviderCore/Autopilot/ProviderLoop+Autopilot.swift`)
emits the saved setting explicitly, including false for unenrolled state.

`AutopilotRewardConsentSnapshot`
([coordinator/registry/autopilot_reward_snapshot.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/autopilot_reward_snapshot.go)) reads the accepted registry
state, not an unaccepted raw heartbeat. A supported protocol-3 explicit false
is a valid opt-out even without a selected inventory. True additionally requires
cached-only scope, a nonempty revision of at most 64 bytes, and the bounded
nonempty selection above; it does not require `enabled=true`. Missing,
unsupported or malformed declarations are nonqualifying unknown history, never
proof that no earlier opt-in occurred. Saved-consent capture uses the authenticated
socket account and server receive time, with no trusted client opt-in timestamp.
See [history and payout limits](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/billing.md#autopilot-rewards).
This additive field does not change protocol-3 control negotiation; qualifying
reward declarations require an updated provider build to be released separately.

With saved consent, the `selected_models` set is the persisted selection plus
every verified active catalog build in the local cache, including builds
downloaded on the operator's behalf; never arbitrary local or off-catalog
builds. The operator can turn downloads on their behalf off or limit them
(`[backend.autopilot_downloads]`). It can be broader than saved `enabled_models`; its metadata is carried
in optional `register.autopilot_inventory` (`[]ModelInfo`, at most 256 entries),
not in ordinary `register.models`. The inventory is built from the same
snapshot as that frame's `selected_models`, and the provider records which IDs
a registration carried. Only consented IDs with a nonempty verified
weight hash are accepted. Ordinary models win duplicate IDs and weight identity.
Observation-only models do not grant public/owner routing, capacity or legacy
load permission until a matching live lease is acknowledged. Shadow planning
can inspect that metadata without granting permission. Old coordinators ignore
the additive field and cannot activate protocol 3. Both the ordinary JSON encoder
and the raw-attestation registration encoder preserve this separation. A
restart recomputes the set from the cache and the catalog under the same saved
consent; no new consent step applies. Implementation: [coordinator/registry/autopilot_inventory.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/autopilot_inventory.go),
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClientCodec.swift`.

### `EncryptedPayload`

Go `EncryptedPayload` · Swift `EncryptedPayload`. `ephemeral_public_key`
(base64 X25519) and `ciphertext` (base64 `nonce || box`), both required.

### `UsageInfo`

Go `UsageInfo` · Swift `UsageInfo`.

| JSON key | Go | Swift | Presence |
|---|---|---|---|
| `prompt_tokens`, `completion_tokens` | `int` | `UInt64` | req |
| `reasoning_tokens` | `int` | `UInt64` | opt; subset of `completion_tokens` |
| `cache_outcome` | `string` | `PrefixCacheLookupOutcome?` | opt |
| `cache_tier` | `string` | `PrefixCacheTier?` | opt |
| `cached_tokens`, `prefill_tokens_saved` | `int` | `UInt64?` | opt |
| `cache_stage_ms` | `float64` | `Double?` | opt — the one provider-side duration outside `profile` |
| `resumed` | `bool` | `Bool` | opt — `true` only on the `inference_complete` usage (plaintext and sealed) of a dispatch that took a held request's answer ([request resume v1](#request-resume-v1)); omitted otherwise. The provider asserts it, unsigned: informational only. The coordinator never uses it for pricing, payout or any money decision |

## Model unloading

Opted-in providers under a live control lease accept explicit victim lists through `model_autopilot`.
There is no separate generic unload command. The provider's ordinary idle timer
is paused during active control or an explicit pause. Recorded consent alone
does not pause it during shadow, while waiting or after lease expiry. Commands cannot fall through to implicit LRU
victims. Standalone surplus unloading follows the configured quiet window; load-driven replacement
still requires all dwell, memory, pin and donor protections. A succeeded operation's
`hold_seconds` keeps its target out of the idle timer and LRU eviction until expiry, and its
adopted inventory serves after the lease; see [placements](../architecture/model-autopilot.md#placements-after-an-operation).

Non-enrolled providers keep their existing idle and legacy model lifecycle.
`desired_models` release reconciliation remains independent, is deferred behind
an active autopilot owner and resumes afterward. Explicitly superseded models
have a guarded cleanup path so the paused idle timer does not retain retired
builds. The coordinator observes actual results through the paired resident and
backend-capacity heartbeat. See [autopilot architecture](../architecture/model-autopilot.md).

## Tests that pin the wire

| Layer | Files |
|---|---|
| Go shape and envelope | [coordinator/tests/protocol/messages_register_heartbeat_test.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/tests/protocol/messages_register_heartbeat_test.go), `messages_backend_capacity_test.go`, `messages_inference_test.go`, `messages_terminal_cause_test.go`, `messages_attestation_test.go`, `messages_model_lifecycle_test.go`, `messages_envelope_test.go`, `prefix_cache_v2_test.go`, `prefix_cache_telemetry_test.go`, `capacity_test.go`, `inference_failure_test.go`, `tool_constraints_test.go`, `type_scan_test.go` |
| Autopilot command/state and saved consent | [coordinator/tests/protocol/model_autopilot_test.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/tests/protocol/model_autopilot_test.go); `provider-swift/Tests/ProviderCoreTests/Autopilot/ModelAutopilotTests.swift`, `AutopilotSnapshotCodingTests.swift`, `AutopilotInventoryTests.swift` in the same directory |
| Go ↔ Swift key pinning | [coordinator/tests/api/inference/provider_wire_test.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/tests/api/inference/provider_wire_test.go); `provider-swift/Tests/ProviderCoreTests/Protocol/ProtocolTests.swift`, `CapacityQuoteProtocolTests.swift` |
| `profile` fixture | [profiler_wire_fixture.json](../../provider-swift/Tests/ProviderCoreTests/Fixtures/Protocol/profiler_wire_fixture.json) — written by Go, loaded by Swift |

## Related

- [../architecture/scheduling.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/scheduling.md) — how slot state and budgets drive admission
- [../architecture/routing.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/routing.md) — gate reasons and candidate selection
- [../architecture/system-profiler.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/system-profiler.md) — the `profile` object, `request_profiles`, `fleet_snapshots`
- [`../architecture/telemetry.md`](../architecture/telemetry.md) — what the coordinator does with heartbeat data
- [telemetry-inventory.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/telemetry-inventory.md) — producer, sink and cadence of every datum
- [api-contracts.md#headers](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/api-contracts.md#headers) — the `X-Timing` header

## Private cluster still-image reservation

This worker-local additive field is separate from the coordinator WebSocket
contract and grants no advertised serving modality. Existing authenticated
worker records protect its transport; the native generation agreement binds
its bytes and spans before execution.

| Field | Presence and bounds | Source |
|---|---|---|
| `ClusterWorkerReservation.stillImages` | Optional; omitted when nil. Base64 JSON envelope, at most `135_000` decoded bytes; GLM pipeline only, no alternate route or MiMo envelope | `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterWorkerCodec.swift` (`reservation`) |
| `configurationSHA256` | Required lowercase SHA-256, equal to loaded immutable config | `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterStillImages.swift` (`ClusterStillImages`) |
| `images` | Exactly one still PNG; at most `96 * 1024` encoded bytes, `1024 * 1024` source pixels and `1024` feature tokens; exact causal token offset/count | `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterStillImages.swift` (`validateStructure`, `validate`) |

Each worker independently checks actual PNG metadata and SDK resize geometry.
Video, animation, unknown fields, overlapping/unowned spans and foreign model
admission refuse. Payloads and token IDs are not telemetry.

## Private paired batch setup adoption

This pair-control addition is separate from coordinator WebSocket contracts.
The existing keyed pairing authenticates the sender; the receiver independently
requires its saved serving rank 0, unchanged capability/model/peer/trust/request
identity and an empty local native lease before replacing setup pointers.

| Field | Contract | Source |
|---|---|---|
| `ClusterServiceCommand.op = batchSetup` | Carries `batchSetup.previousSHA256` and canonical configuration bytes. Exact current-target retry is idempotent; another selected digest refuses. No key or environment is carried. | `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/ClusterAutomaticBatchSetup.swift`, `ClusterServiceWire.swift` in the same directory |
| `ClusterServiceStatus.child.configurationSHA256` | Optional full digest of the setup the running child actually launched for or the leader supervisor acknowledged. Selected-pointer changes alone never set it. The new leader waits for this exact follower digest before opening a new epoch. | `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterService.swift` (`status`) |

An older receiver refuses the unknown operation. No fallback bypasses the
saved setup checks or starts a worker alongside an unreleased owner.

### Qwen27 TP assistant READY observation

The local cluster worker's optional `tensorAssistant` observation binds the actually loaded assistant policy, admitted `capacity`, and `maximumSpeculativeWidth`. An admitted-cohort policy requires the width field even at capacity one and requires it to equal capacity. Legacy singleton policy omits the width and resolves it to one. Missing, unexpected or unequal observations refuse the installed pair before publication; policy markers in a binary are compatibility checks rather than READY evidence. This remains the local installed cluster contract and introduces no coordinator telemetry field.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterQwenTensorAssistantReady.swift` (`ClusterQwenTensorAssistantReady`), `libs/darkbloom-cluster/Sources/DarkbloomClusterProcess/ClusterWorkerPair.swift`, and `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledSession.swift`.

Set `DARKBLOOM_REQUEST_RESUME=0` to omit the capability and cancel on disconnect. Blind, padded and wire v2 responses remain ineligible.

## Verified cluster session fields

A live encrypted, peer-verified session can add `data_plane_transcript_sha256` and `helper_code_directory_sha256` to `cluster_session`. Each is an optional nonzero SHA-256 digest in lowercase hex. Omit missing or ambiguous identities. `DARKBLOOM_CLUSTER_SESSION_DIGESTS=0` suppresses both fields while keeping the base report. The sovereign envelope type alone does not negotiate a tier or enable registration.
