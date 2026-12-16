# Experimental cluster control protocol

> Last updated: 2026-12-03

Exact member-role and native-pair public-control shapes on the provider
WebSocket, as staged in draft pull requests: the provider side in this
repository, the coordinator side in `Layr-Labs/darkbloom-platform`.
Since the repositories split, coordinator code is no longer developed or kept
here: a `darkbloom-platform:coordinator/` path on this page names a file in that
repository, and its own copy of this page is the reference for coordinator
behaviour. Member registration and negotiation are implemented end to end
(provider client and coordinator); native-pair authorization is implemented
on the coordinator and mirrored by the Swift codec; a provider whose saved
setup carries a pair approval registers its cluster membership and installs
the member control (see [provider member control](#provider-member-control)).
The default native runtime catalog is empty, so every native-pair handler fails
closed; a member registration is still acknowledged, because the acknowledgment
confirms the role and the connection binding only. A provider enters member
mode only through the explicit distributed start opt-in
(`provider-swift/Sources/darkbloom/StartCommand+ClusterMember.swift`,
`makeClusterMemberLoop`). When the operator configures an approval catalog the
coordinator's pair selector reserves pairs by itself (see
[pair formation](#pair-formation)) and routes its owner's requests to a pair
that is serving (see [serving a pair](#serving-a-pair)). A member whose setup
reaches the other Mac over the cable serves the committed start; any other
member declines the preparation (see
[provider member control](#provider-member-control)).

## Member registration and acknowledgment

Registration uses the additive fields in
[`register`](protocol-messages.md#register). An omitted or empty role retains
ordinary solo behavior. Member registration sends an empty ordinary model
inventory, a separate cluster inventory and a fresh connection nonce.

| `cluster_member_accepted` field | Type | Rule | Source |
|---|---|---|---|
| `type` | String | Exactly `cluster_member_accepted` | `darkbloom-platform:coordinator/protocol/execution_role.go`, `ClusterMemberAcceptedMessage` |
| `execution_role` | String | Exactly `cluster_member` | `provider-swift/Sources/ProviderCore/Protocol/ProviderExecutionRole.swift`, `ClusterMemberNegotiation.accept` |
| `member_registration_nonce` | String | Exact nonce from this connection's registration | `ClusterMemberNegotiation.accept` |
| `provider_id` | String | Nonempty, at most 128 UTF-8 bytes | `ClusterMemberNegotiation.accept` |

The coordinator queues the acknowledgment as the last step of handling
`register` (`darkbloom-platform:coordinator/api/provider/cluster_member.go`,
`acknowledgeClusterMember`, called from `providerReadLoop` in
`darkbloom-platform:coordinator/api/provider/session.go`): after every step that can refuse the
connection, including native-pair attachment when a runtime catalog is
configured, so a refused member never observes an acceptance. The frame carries
the registry's own record of the connection
(`darkbloom-platform:coordinator/registry/execution_role.go`, `ClusterMemberAcceptance`): the nonce
it registered with and the coordinator-assigned connection ID. A solo
registration is sent nothing. If the acknowledgment cannot be queued the
coordinator closes the socket with status 1013 so the provider negotiates again
on a new connection instead of waiting out its deadline.

The provider accepts no `native_pair_` frame before this acknowledgment and
ends the connection if one arrives first. The coordinator therefore attaches a
member to pair control in two steps: `Attach` records the connection without
making it selectable, the acknowledgment is queued, and only then does `Admit`
let the pair selector and the selection hook see it
(`darkbloom-platform:coordinator/registry/native_pair_connection.go`, `Attach` / `Admit`). The
acknowledgment and every native-pair frame travel the connection's one ordered
control lane, so no prepare can overtake it.

The provider accepts one acknowledgment before the negotiation's ten-second
deadline and discards that negotiation on reconnect (`memberRoleFailure` ends
the reconnect loop instead of cycling unacknowledged). The acknowledgment proves
protocol support and connection binding; it is not attestation, runtime approval,
native-owner authorization or serving readiness
(`provider-swift/Sources/ProviderCore/Protocol/ProviderExecutionRole.swift`,
`ClusterMemberNegotiation`).

## Pair formation

Pair formation is off unless the operator sets
[`EIGENINFERENCE_CLUSTER_PAIR_CATALOG`](configuration.md#experimental-cluster-pairs).
The selector (`darkbloom-platform:coordinator/registry/native_pair_formation.go`, `RunFormation`)
then examines attached member connections once a second, and at once when a
member attaches or a held pair is released. It offers two connections to the
reservation below when all of the following hold. It adds no authority: the
reservation repeats every identity, trust, release and idleness check itself.

| Condition | Rule | Source |
|---|---|---|
| Registered membership | Both members registered a `cluster_membership` with the same `cluster_id` and `policy_sha256` and the two distinct ranks. Rank 0 is the leader. A rank claimed by two connections is never resolved by guessing | `formationCandidates` |
| Account | Both connections are linked to the same nonempty account. A member cannot name a peer or another account | `formationCandidates` |
| Approval | Exactly the registered policy: an unrevoked catalog entry whose canonical bytes hash to `policy_sha256`, whose model is in both members' cluster inventories and before whose expiry a full 300-second session fits | `formationApproval` |
| Eligibility | Neither device is held by an earlier pair, and both members pass the pair identity, trust, release-evidence and idleness gates. A member's `draining` heartbeat status is not a disqualifier: a control-only member reports it on every heartbeat, because it refuses solo work for as long as it runs | `darkbloom-platform:coordinator/registry/native_pair_formation.go`, `verifiedPairAdmission`; `darkbloom-platform:coordinator/registry/verified_pair_membership.go`, `verifiedPairMemberLocked` |

The reservation gives the members 25 seconds to prepare. A member measures
that window against its own wall clock and drops the connection when it
exceeds 30 seconds, so the five seconds of difference is what a member's clock
may trail the coordinator's by, on top of the frame's transit time
(`darkbloom-platform:coordinator/registry/verified_pair_types.go`,
`verifiedPairPreparationLimit` / `verifiedPairMemberPreparationLimit`).

A session that stops before owners are committed is retried later, and how
much later depends on why it stopped. A committed session clears both counts.

| Why it stopped | Reported as | Next attempt |
|---|---|---|
| A member answered the prepare with a signed `native_pair_cancel`: it declined. This is the steady state of a provider build that cannot serve a committed start yet | `member_declined`, counted in `Declines` | 30 seconds, doubling to at most 15 minutes |
| Anything else: a member never answered inside the window, a frame was refused, a connection was lost | `retry_backoff`, counted in `Failures` | 2 seconds, doubling to at most 60 |

A declined or failed preparation holds nothing: the device holds are released
when the session stops, and the relay's session entry is dropped with them.
What it does cost is on the member: its control remembers 1,024 session epochs
per process, and every offer uses one. At the declined ceiling that is about
four an hour, so a member process that only ever declines is offered pairs for
over ten days before it must be restarted; the counts are forgotten when both
members of a cluster have disconnected
(`darkbloom-platform:coordinator/registry/native_pair_formation.go`, `nativePairDeclineRetryLimit`).

When a session ends at
its fixed lifetime and both owners report cleanup, or when an abandoned
quarantine is released, the same selector forms the next session with a new
epoch. `NativePairCoordinator.Pairs` (`native_pair_view.go`) lists every
registered cluster with its members, state (`waiting`, `preparing`, `active`,
`reforming`) and, while waiting or re-forming, the reason (`peer_absent`,
`no_approval`, `device_held`, `not_eligible`, `retry_backoff`,
`member_declined`). `reforming`
means the cluster's last session was committed and has ended, and the next one
starts as soon as both devices are released; `ReformExpectedAt` is the
coordinator's estimate of that moment, five seconds after the session stopped
(the member's own cleanup deadline is three). `ServingReady` is true while a
request from the pair's account would be handed to the leader. The owner reads
the same listing at
[`GET /v1/me/cluster-pairs`](https://github.com/Layr-Labs/darkbloom-platform/blob/master/docs/reference/api-contracts.md#owner-cluster-views).

## Serving a pair

A pair is one routable unit. The leader's connection (rank 0) is the routing
candidate: it is sent the ordinary
[`inference_request`](protocol-messages.md), encrypted to the process key it
registered, and answers with the ordinary accept, chunk, complete and error
frames. The follower's connection is never a candidate and is never sent an
inference request. Routing is enabled by the same operator configuration as
pair formation (`Registry.EnableClusterPairRouting`, called from
`darkbloom-platform:coordinator/api/server.go`); without it no member connection is ever a
candidate.

| Condition | Rule | Source |
|---|---|---|
| Whose requests | Only a request authenticated as the account that owns both members and scoped to that account's own machines: `X-Darkbloom-Route: self` or `prefer`, or a self-route-only key. A request of another account reaches the pair only while it serves the public: every public-serving condition holds, including the operator's public cluster routing and a promotable parity qualification of its placement. Otherwise the pair is neither a candidate nor capacity, and the request is answered exactly as if the pair did not exist. The handoff authorization repeats the check | `darkbloom-platform:coordinator/registry/pair_routing.go`, `requestPairLocked`; `darkbloom-platform:coordinator/registry/cluster_public_routing.go`, `pairOwnerUse` / `clusterPublicConditionsLocked`; `darkbloom-platform:coordinator/registry/inference_authorization.go`, `Authorize` |
| Serving | The exact pair is active, both key confirmations were relayed, and the leader's own heartbeat is not `draining` and reports one slot for the pair model in state `idle` or `running`. Until then, and whatever else the slot reports, the pair is a capacity wait (`pair_not_ready`), never a cold-load target | `pair_routing.go`, `pairCandidateGate`; `darkbloom-platform:coordinator/registry/verified_pair_reservation.go`, `MarkVerifiedPairKeysRelayed` |
| Trust | The leader passes the public routing gates with no owner relaxation: the trust floor, private-only admission and the catalog apply to a pair exactly as to the public fleet | `darkbloom-platform:coordinator/registry/scheduler.go`, `routingLocked` |
| Request faults | The leader's cooldowns, breaker and ejection keep a request from being routed to it while they last. They do not end the pair and do not keep two members from pairing: membership is an identity and trust decision, as is the member's `draining` status | `pair_routing.go`, `pairMemberLiveLocked`; `darkbloom-platform:coordinator/registry/verified_pair_membership.go`, `verifiedPairMemberLocked` |
| Remaining lifetime | A request is admitted only while the pair's remaining fixed lifetime covers the coordinator's estimate of it: prompt tokens at the leader's prefill rate plus the token allowance at its decode rate, capped at half the 300-second lifetime. Otherwise it is a capacity wait for the next pair (`pair_lifetime`) | `pair_routing.go`, `pairRequestBudget` / `pairRequestLifetimeCap` |
| Binding | The attempt records the exact pair it was reserved on with its pending debit. It is handed over only while that same pair is still serving; a later pair on the same connection is a different reservation | `scheduler.go`, `commit`; `inference_authorization.go`, `Authorize` |
| Pair's own work | The leader of an active pair may hold requests reserved on that pair and at most one slot, for the pair model, in state `idle` or `running`. Anything else on the leader, including that slot in any other state, and anything at all on the follower, ends the pair as before | `darkbloom-platform:coordinator/registry/verified_pair_reservation.go`, `validateVerifiedPairLocked`; `pair_routing.go`, `pairLeaderHoldsOnlyPairWorkLocked` |
| Pair end | When the relay cancels a session whose leader is still attached (fixed lifetime, a cancel, a lost follower, lost trust), every request still reserved on the pair is removed from the leader at once and given the coordinator's `provider disconnected` terminal with the health-neutral restart cause, and the leader is then sent a `cancel` for each. Only the request's error channel is used, because the leader's read loop may still be delivering a chunk for it. The request fails over as it does when a provider restarts gracefully: to another eligible provider if there is one, otherwise as HTTP 502. The leader's health trackers are not struck. When the leader's own connection is what ended, its disconnect fails its requests instead, with the cause that says how the socket ended. A request that arrives while the cluster is re-forming waits in the queue for the next pair | `darkbloom-platform:coordinator/registry/native_pair_relay.go`, `Cancel`; `pair_routing.go`, `failPairRequests` |
| Owner preflights | The owner's self-route preflight, alias resolution and forced-`tool_choice` check ask the pair through its leader on the same terms. A quarantined pair whose owners must have retired, and which a connected member has still not released, is no longer reported as serving | `scheduler.go`, `OwnedProviderSummary`; `darkbloom-platform:coordinator/registry/model_aliases.go`, `structuralBuildLocked`; `pair_routing.go`, `ledPairLocked` |

A member connection is not a provider of the public fleet. Neither connection
of a pair is counted in `/v1/models` provider counts or model availability,
listed in the public statistics roster or the public attestation listing,
counted as fleet capacity, a warm-pool or load target, sent a capacity probe or
sent an autopilot control lease, whether or not the pair is serving
(`pair_routing.go`, `listedForModelLocked`;
`darkbloom-platform:coordinator/registry/verification.go`, `ForEachProviderVerification`;
`darkbloom-platform:coordinator/registry/capacity_quotes.go`, `capacityQuoteReady`;
`darkbloom-platform:coordinator/registry/autopilot_activation.go`, `refreshControlLeases`).
Base rewards count a member only while its pair is publicly serving-ready, for
its share of the pair's capacity with the pair's model; a pair that serves only
its owner earns none
(`darkbloom-platform:coordinator/registry/provider_snapshot.go`, `providerRewardSnapshotLocked`;
`darkbloom-platform:coordinator/registry/cluster_serving_intervals.go`, `memberPubliclyServingLocked`).
While the pair is paused for its owner, its members keep that reward from
darkbloom-platform#709 on, and lose it on coordinators before #709
([owner pause](../architecture/owner-pause.md#pairs)). In its
owner's own views the pair is counted once, through the leader, for the pair
model. Every request a pair serves is its owner's self-route traffic, so it
settles free: no charge, no payout and no public usage row.

## Trust in the coordinator

The coordinator is trusted for pairing. It selects the two members, and it is
the only path by which each member learns the other's native ephemeral public
key: `native_pair_binding` carries both hellos, and a member has nothing but
the coordinator's word that the peer key in it is its peer's. Each member's
frames are signed with its attested Secure Enclave key, but those signatures
are verified by the coordinator and are not relayed, so a member cannot check
its peer's. A coordinator that substituted keys in the binding could complete
a separate key exchange with each member, compute both confirmation MACs
itself and read or alter everything the members exchange. The protocol
protects the members from each other and from a network observer; it does not
protect them from the coordinator. Removing that trust requires each member to
verify the peer's hello against the peer's attested key before deriving a key.

## Provider member control

A member registers a `cluster_membership` only when its saved setup carries a
[pair approval](configuration.md#coordinator-paired-member). The guided setup
saves one by itself, after its Test stage, from the coordinator's
`GET /v1/cluster/approvals` when the operator approval file holds an entry
whose digests are this pair's own (each Mac checks it against its own files
first), and removes it when it ends. The claim is
derived from the installed control, so its `policy_sha256` names exactly the
policy bytes the control requires in a prepare frame
(`provider-swift/Sources/ProviderCore/ProviderLoop+Serve.swift`, `serve`;
`provider-swift/Sources/ProviderCore/Coordinator/NativePairMemberInstallation.swift`,
`membership`). Every other member registers none and is never paired.

| Step | Provider rule | Source |
|---|---|---|
| Install | Once, before the first connection, and only when the client registers the control's own claim for this Mac's chip and model. The control outlives reconnects because it owns the member's native-owner obligation | `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient+NativePair.swift`, `installNativePairMember` |
| Attach | At this connection's `cluster_member_accepted`, only on a `wss` connection that reached its ready state. A member with an installed control that is acknowledged on a plain WebSocket fails its negotiation instead of attaching | `nativePairMemberAccepted` |
| Detach | At every connection boundary, and on a trust status of `untrusted` or `offline` or a failed runtime status. Detaching cancels the session's native work at once | `detachNativePairMember`; `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient+Inbound.swift`, `handleIncomingFrame` |
| Frames | A `native_pair_` frame is decoded by the closed codec and must carry the attachment's nonce and the next sequence (only `native_pair_cancel` may skip ahead). One that arrives before the acceptance, from another connection or outside that contract ends the connection | `consumeNativePairFrame`; `provider-swift/Sources/ProviderCore/Coordinator/NativePairMemberControl.swift`, `receive` |
| Prepare | The payload's policy must equal the installed policy byte for byte, the start must name this rank, and the frame must leave at most 30 seconds to prepare by this Mac's clock. The member then verifies its installed owner, native executable, metallib and resource library under the device gate and answers `native_pair_prepared` | `provider-swift/Sources/ProviderCore/Coordinator/NativePairMemberSession.swift`, `init` / `runOwned` |
| Committed start | Before launch the member checks the files it prepared again: the metallib the native worker reads itself and the resource library (the shipped copy of the paged-attention source built into the worker), by their bytes (hashed again), and the owner and native executable by their file metadata, the owner's launch verifier binding its running image (`NativePairMemberInstallation.requireUnchanged`). `native_pair_owner_start` launches this Mac's installed owner; the owner's native child drives `native_pair_hello` and `native_pair_confirmation`, and `native_pair_owner_released` is sent only after native cleanup, the owner's lease release and the owner's exit were all observed | `runOwned` / `exchange` |
| Cancel or expiry | Requests native cleanup at once, independently of signing or the socket. An uncommitted session is dropped and the member can prepare again; a committed one that cannot deliver its release stays quarantined in the control, which refuses every later attachment and prepare while it holds it | `cancel`; `NativePairMemberControl.finished` |
| Free without a receipt | The control frees a quarantined session once its owned run ended, its grant's expiry plus the 3-second native cleanup has passed on this Mac's uptime clock, and no owner process of it can still run (none was launched, or the owner's exit was observed). It checks at the next attachment and at the next prepare, so the member takes them without a restart. A session whose owner still runs, or whose grant and cleanup have not passed, is still refused. The coordinator holds the pair's devices until the last granted expiry plus 40 seconds, so it offers no new pair to the member before then | `NativePairMemberSession.endedPastCleanup`; `NativePairMemberControl.freeEndedSession` |
| Member stop | Every stop of a member while its connection is open, an app update's restart included, ends the session first, as a coordinator's cancel does: the session retires the slot it serves, fences its owner and sends `native_pair_owner_released` once the owner released. The stop waits for that at most 30 seconds, then retires any slot left and closes the connection. The member log says whether the receipt went out (`member stop: committed session … released its owner and sent its release receipt`, or `… sent no release receipt (…)`) | `provider-swift/Sources/ProviderCore/ProviderLoop+ClusterPairSlot.swift`, `releaseClusterMemberSessionBeforeClose`; `NativePairMemberControl.endSessionBeforeClose` |
| Serving on the leader | The leader serves one committed start at a time, from its serve until its session's stop. The stop releases the start at once, then waits for the pair slot to retire before the receipt. So after a lost rank or a fence, the next committed start is accepted even if a serve or the old slot's drain outlasts the session's bounded wait, and its slot cannot publish until the old slot has retired. A start whose session already stopped is never served. The slot's engine cannot deadlock that retirement ([provider inference engine](../architecture/inference.md)) | `provider-swift/Sources/ProviderCore/ProviderLoop+ClusterPairServing.swift`, `serveCommittedStart` / `stopServingCommittedStart`; `provider-swift/Sources/ProviderCore/Inference/Distributed/Engine/DistributedCBv2Engine.swift`, `onQueueWithoutWaiting` |

**What a real member does in this build.** The installed owner
(`darkbloom cluster worker-owner --stdio`) admits a start the coordinator
committed when the approval this Mac installed covers it, and runs the combined
profile: the prelude through the coordinator, then the mesh rounds over the
link (`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledOwner.swift`,
`servesCommittedNativeStart`, `memberAuthorizer`). Only a setup that reaches
the other Mac over the link control channel can serve such a start
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Membership/ClusterMemberPreparation+PairServing.swift`,
`installPairServing`): the plan's rank 0 hosts the link listener and the
pair's slot, rank 1 dials it. A member without that link declines: it answers
`native_pair_prepare` with a signed `native_pair_cancel`, the coordinator
never commits, reports the cluster as `member_declined` and offers it again on
the [declined backoff](#pair-formation). A member answers a coordinator
inference request only through its published pair slot
(`provider-swift/Sources/ProviderCore/ProviderLoop+InferenceHandler.swift`);
without one it answers 503 `model_unavailable`.

## Native pair messages

All rows use Go `NativePairMessage` in `darkbloom-platform:coordinator/protocol/native_pair.go`
and Swift `NativePairMessage` in
`provider-swift/Sources/ProviderCore/Protocol/NativePairMessages.swift`.
`IsNativePairInbound` / `IsNativePairOutbound` define the closed directions;
the Swift mirror names them `inboundTypes` / `outboundTypes` from the
coordinator's perspective. The member dispatcher
(`NativePairMemberControl` via `CoordinatorClient+NativePair.swift`) consumes
the coordinator→member frames on an attached member connection only; every
other connection refuses them with a policy violation.

| Direction | `type` | Public payload | Enforcement |
|---|---|---|---|
| Coordinator → member | `native_pair_prepare` | `DBNPR` version 1, length-prefixed canonical coordinator policy, then canonical native start proposal | `darkbloom-platform:coordinator/registry/native_pair_reservation.go`, `Reserve` |
| Member → coordinator | `native_pair_prepared` | Exact same canonical start | `darkbloom-platform:coordinator/registry/native_pair_handlers.go`, `handleLocked` |
| Coordinator → member | `native_pair_owner_start` | Committed canonical start | `handleLocked`; emitted only after `CommitVerifiedPairOwners` |
| Member → coordinator | `native_pair_hello` | Exact start plus native ephemeral X25519 public key | `darkbloom-platform:coordinator/protocol/native_authorization.go`, `ValidateNativeAuthorizationHello` |
| Coordinator → member | `native_pair_binding` | Ordered pair of validated public hellos | `NativeAuthorizationBinding` |
| Member → coordinator | `native_pair_confirmation` | 32-byte native confirmation MAC | `handleLocked` |
| Coordinator → member | `native_pair_peer_confirmation` | Peer confirmation MAC, relayed unchanged. An honest coordinator never holds the key it is computed with; see [trust in the coordinator](#trust-in-the-coordinator) | `handleLocked` |
| Member → coordinator | `native_pair_owner_released` | `DBNR` version 1, SHA-256 of start, three complete-cleanup flags | `nativePairReleaseReceipt` |
| Both directions | `native_pair_cancel` | `DBNC` version 1 | `handleLocked`; `darkbloom-platform:coordinator/registry/native_pair_relay.go`, `beginCancellationLocked` |

## Shared frame fields

The frame is a flat JSON object. `DecodeNativePairMessage` and
`NativePairMessage.decodePublicFrame` reject duplicate or unknown keys, explicit
nulls, newline bytes and frames larger than 65,536 bytes before accepting a
public-control operation.

| Field | Type | Required | Rule | Source |
|---|---|---|---|---|
| `type` | String | Yes | One of the direction-appropriate types above | `darkbloom-platform:coordinator/protocol/native_pair.go`, `Validate` |
| `version` | UInt8 | Yes | `1` | `Validate` |
| `member_nonce` | String | Yes | Nonzero 32-byte lowercase hex; exact current attachment nonce | `Validate`; `darkbloom-platform:coordinator/registry/native_pair_handlers.go`, `handleLocked` |
| `epoch` | String | Yes | Nonzero 16-byte lowercase hex; exact session epoch | `Validate`; `handleLocked` |
| `generation` | UInt64 | Yes | Positive; exact membership generation | `Validate`; `handleLocked` |
| `sequence` | UInt64 | Yes | Positive, exactly next for the original member connection; exhaustion refuses further use | `handleLocked`; `darkbloom-platform:coordinator/registry/native_pair_relay.go`, `messageLocked` |
| `payload` | String | Yes | Canonical padded base64; decoded size at most 32,768 bytes; type-specific bytes above | `Validate`; `handleLocked` |
| `signature` | String | Member → coordinator | Canonical base64 DER P-256 signature, 8–72 bytes; verified against the member's attested SE key | `Validate`; `nativePairSignatureValid` |
| `prepare_before_unix_nano` | Int64 | Coordinator → member | Fixed membership preparation deadline; member input must omit or equal zero | `messageLocked`; `handleLocked` |
| `expires_at_unix_nano` | Int64 | Coordinator → member | Fixed membership expiry; member input must omit or equal zero | `messageLocked`; `handleLocked` |

`SigningBytes` / `signingBytes` produce length-framed bytes under the dedicated
`darkbloom/coordinator-native-pair/member-message/v1` domain. The SE signs their
SHA-256 digest. The signature field itself is excluded. Traffic secrets,
prompts, activations, diagnostic tails and arbitrary worker JSON are outside
this protocol (`darkbloom-platform:coordinator/protocol/native_pair.go`, `SigningBytes`).

## Authorization and lifecycle limits

| Boundary | Exact rule | Source |
|---|---|---|
| Attachment | Actual accepted request has completed TLS, or it arrived from an operator-listed TLS-terminating proxy that marked it HTTPS (off by default); exact current `cluster_member` connection and nonce | `darkbloom-platform:coordinator/registry/native_pair_connection.go`, `Attach` / `NativePairTransport`; `darkbloom-platform:coordinator/api/provider/member_transport.go`, `memberTransport` |
| Selection | The pair selector, or the explicit in-process hook, chooses two current connections and an approved runtime ID; no public HTTP/provider selection route | `darkbloom-platform:coordinator/registry/native_pair_formation.go`, `RunFormation`; `darkbloom-platform:coordinator/api/native_pair.go`, `BeginNativePair` |
| Default | Nil/empty native runtime catalog disables handlers | `darkbloom-platform:coordinator/registry/native_pair_types.go`, `NewNativePairCoordinator` |
| Catalog | At most 64 immutable entries; each binds runtime, model, resources, profile, plan, chips, schedule, limits and expiry | `darkbloom-platform:coordinator/registry/native_pair_approval.go`, `NewNativeRuntimeCatalog` |
| Relay | At most 64 sessions, 16 queued/in-flight frames and 1,048,576 bytes per rank; one control write capped at five seconds and the unchanged membership expiry | `darkbloom-platform:coordinator/registry/native_pair_types.go`; `darkbloom-platform:coordinator/registry/native_pair_relay.go`, `enqueueLocked` / `writeLoop` |
| Revocation or failure | Closes admission and publishes cancellation; active device holds are released by both original owner-cleanup observations | `darkbloom-platform:coordinator/registry/native_pair_relay.go`, `Cancel`; `darkbloom-platform:coordinator/registry/verified_pair_lifecycle.go`, `ObserveVerifiedPairOwnerReleased` |
| Trust loss | A hard or transient untrust, a failed challenge or challenge timeouts at the deroute limit, an attestation or trust-level downgrade, lost SIP verification, a revoked runtime or code proof, and a release-policy generation change each close the grant at once instead of at the next revalidation; a later recovery never revives it. A periodic challenge that verifies does not: the verifier's clear-and-regrant of release evidence leaves the grant open, and validation refuses it while the evidence is absent | `darkbloom-platform:coordinator/registry/attestation_policy.go`, `markUntrusted` / `SetTrustLevel` / `RecordChallengeFailure` / `SetReleasePolicyGeneration`; `darkbloom-platform:coordinator/registry/provider_evidence.go`, `SetAttested` / `SetChallengeVerifiedSIP`; `darkbloom-platform:coordinator/registry/provider_capabilities.go`, `ReconcileAttestedRuntimeCapabilities`; `darkbloom-platform:coordinator/registry/verified_pair_reservation.go`, `validateVerifiedPairLocked` |
| Abandoned quarantine | A member whose original connection left the registry can never deliver its observation. Once every member has either delivered it or departed, the hold is released 40 seconds after the fixed membership expiry: the member's own 30-second preparation limit bounds how far an owner's lifetime deadline can trail the expiry, whatever shorter window the coordinator grants, and the rest covers native cleanup. A member that is still connected and owes its observation is never released by time alone. The relay drops its record of a released session at the next selection | `darkbloom-platform:coordinator/registry/verified_pair_lifecycle.go`, `releaseAbandonedQuarantineLocked`; `darkbloom-platform:coordinator/registry/verified_pair_types.go`, `verifiedPairOwnerRetirementLimit`; `darkbloom-platform:coordinator/registry/native_pair_relay.go`, `removeReleasedSessionsLocked` |
| Relay completion | `WaitControlStopped` joins public-relay workers only; it is not proof of native or lease cleanup | `darkbloom-platform:coordinator/registry/native_pair_types.go`, `WaitControlStopped` |
| Member eligibility | Cluster members and pair-held devices are excluded from ordinary routing, warming and load planning. The one exception is the leader of a pair its owner's request may use; see [serving a pair](#serving-a-pair) | `darkbloom-platform:coordinator/registry/gate_reason.go`, `GateMemberOnly`/`GatePairReserved`/`GatePairNotReady`/`GatePairLifetime`; `model_load_warm.go`, `warmplan` reasons |
| Model commands | `load_model`, `prefetch_model` and a nonempty `desired_models` are refused for a cluster member or a pair-held device, and a pair is not reserved while one is being written; the empty `desired_models` revoke still passes. A member is offered no desired models, so it only ever receives that empty set | `darkbloom-platform:coordinator/registry/verified_pair_commands.go`, `beginVerifiedPairAwareModelCommand`; `darkbloom-platform:coordinator/registry/model_commands.go`, `SendLoadModel` / `SendPrefetchModel` / `sendDesiredModels` / `DesiredModelsForProvider` |

The [security explanation](../architecture/security/encryption.md) owns the
trust and encryption boundary. The [platform routing explanation](https://github.com/Layr-Labs/darkbloom-platform/blob/master/docs/architecture/routing.md)
owns reservation and quarantine behavior.
