# Provider Encryption And Privacy

> Last updated: 2026-12-21

This page describes the provider's plaintext boundary, encrypted network traffic
and local cache storage. Backend cryptographic implementation and consumer
transport details are maintained in the external platform, not copied here.

## Context

The provider runs the model, so the prompt must be plaintext inside the
provider process. The coordinator routes, bills, and enforces the request
contract, so it parses the request body in memory. Neither fact can be hidden
by cryptography at interactive latency; the design therefore protects the two
network legs and constrains the endpoints:

- The coordinator handles plaintext only for the life of one request and
  writes none of it to logs or the store (see
  [What the coordinator logs and retains](#what-the-coordinator-logs-and-retains)).
- The provider is the decryption endpoint, and the security claim is about
  *which* provider process holds the decryption key — see
  [`attestation.md`](./attestation.md) and
  [`identity-binding.md`](./identity-binding.md).

Primitive on all three hops: NaCl `box` (X25519 key agreement, XSalsa20-Poly1305
authenticated encryption) from `golang.org/x/crypto/nacl/box` on the
coordinator, `provider-swift/Sources/ProviderCore/Crypto/NodeKeyPair.swift` on
the provider, [console-ui/src/lib/encryption.ts](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/console-ui/src/lib/encryption.ts) in the console.

Fresh sender keys do not provide forward secrecy against compromise of a
recipient's private key. The provider's X25519 key lasts for its process
lifetime; that key and the transmitted ephemeral public keys can decrypt
recorded requests from the same lifetime
(`provider-swift/Sources/ProviderCore/ProviderLoop.swift`, `NodeKeyPair.generate`;
[coordinator/internal/e2e/e2e.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/e2e/e2e.go), `SessionKeys`).
Nothing stores or restores that key: every process generates a fresh one in
memory, so a later process (after a restart or an update) never registers an
earlier one's key. The byte-restoring initializer is internal and used only by
fixed test vectors (`provider-swift/Tests/ProviderCoreTests/Crypto/EndpointKeyLifecycleTests.swift`).

Hardened Runtime and debugger restrictions protect the provider process;
they do not guarantee that every prompt, response or model buffer is zeroed
after inference. `NodeKeyPair` zeroes the buffers it creates with `secureZero`
(`memset_s`, `provider-swift/Sources/ProviderCore/Security/SecurityHardening.swift`):
the decrypted request body, which the inference handler releases only after
the request's response has been sent, on every path including refusals,
cancellation and errors, and which a background queue then zeroes and frees
from a stable heap-allocated `ReleasedBuffer`, off the request's path; the copy
it makes of each response chunk to seal it, zeroed right after sealing; and its
copies of the endpoint secret and of the request's shared key. To avoid a
redundant Curve25519 scalar multiply and per-chunk base64 work on the hot path,
`NodeKeyPair` caches `publicKeyBase64` at initialization and exposes
`decryptAndPrecomputeSharedKey(senderPublicKey:ciphertext:)`, which computes
the X25519 `beforenm` shared key once for both inbound request decryption (via
swift-sodium's split `(authenticatedCipherText:nonce:)` overload) and outbound
SSE response sealing, zeroing `sharedKeyBytes` in place on decryption failure
and releasing both buffers through `ReleasedBufferWipe` on completion
(`provider-swift/Tests/ProviderCoreTests/Crypto/RequestBufferWipeTests.swift`
reads the test process's memory after each step). With
`DARKBLOOM_PROVIDER_WIRE_FAST_PATH=1` the sealer keeps one request-lifetime
copy of the shared key for libsodium and zeroes it when the sealer is
released, and its single padding-and-plaintext buffer is zeroed right after
sealing; the wire payload, nonce numbering and digest are unchanged. The
response text the inference handler gathers while it streams (the output the
response hash covers, the delivered text for the cancelled-stream billing floor
and the reasoning it counts) is held in storage it owns (`ResponseTextBuffer`),
zeroed as it grows and when the request ends; the response hash is computed
from it without another copy. Counting reasoning tokens (and, for a cancelled
stream, the delivered text) hands the tokenizer a string copy, which is not
zeroed. The default-on fast seal (`DARKBLOOM_PROVIDER_WIRE_FAST_PATH`, `0`/`false`/`no`/`off` disables
and byte-exact with the parent path) reuses those buffers to cut
per-chunk allocations, and digests the raw `nonce ‖ box` directly instead of
decoding the base64 payload back; rollback is setting the switch to `0`. Only these
buffers are zeroed; copies made by other layers are not.
Consumer-facing verification copy therefore describes process protections.
[Qualified App Attest serving authorization](../../reference/provider-authorization.md)
is an independent path and never implies legacy APNs verification; see
[`attestation.md`](./attestation.md).

### Legacy APNs registration

APNs registration runs in the serving process, as in 0.10.28; the AppKit split
is deferred to 0.11.1. A start that serves in its own process
(`ProviderAppKitHost.shouldHost`: the launchd `--foreground` daemon, a cluster
part, or `--local` serving here) runs under `NSApplication(.accessory)` in the
signed `darkbloom` CLI. It calls `registerForRemoteNotifications()` and never
requests user-notification authorization, so an alert-mode push is never
stored in the Notification Center database. The app delegate hands the device
token and each push to `APNsBridge`. Every loop the process starts waits for
the token before registering (`apnsStartupTokenWaitSeconds: Double = 10`),
answers code-identity pushes and reconnects when a late token arrives
(`apnsLateTokenWaitSeconds: Double = 60`); see `InProcessAPNsRegistration` and
`ProviderLoopConfig.apnsRelayAvailable`. The
loop that holds the keys decrypts and signs each challenge. AppKit therefore
runs in the process that holds the keys. The release binary gate allows AppKit
in the main CLI only; see
[Signing Validation](../../operations/provider-release.md#signing-validation).
See `provider-swift/Sources/darkbloom/ProviderAppKitHost.swift`
(`ProviderAppDelegate`).

The optional `darkbloom-apns-relay` executable is not shipped, and no release
launches it. It would move AppKit and APNs registration out of the serving
process. Returning to an AppKit-free CLI requires relay provisioning and
hardware qualification. In that design, the CLI passes the private Unix socket in
`DARKBLOOM_APNS_RELAY_SOCKET` and allowlists the helper's environment. Each
side verifies the peer's effective user ID. The CLI checks the PID of the
helper it launched, and the helper checks that the listener is its parent
process. The socket accepts bounded frames for a device token, a registration error or an opaque
push dictionary. Challenge decryption and signing stay in the serving
process. The relay requests remote notification registration only.
See `provider-swift/Sources/ProviderCore/Apns/APNsRelay.swift` (`APNsRelayServer`)
and `provider-swift/Sources/darkbloom-apns-relay/main.swift` (`RelayDelegate`).

## Mechanism

The external coordinator decrypts requests transiently for routing/billing, then
re-seals each request to the provider's registered X25519 key with a fresh session
key. The provider decrypts in-process and encrypts response chunks to that session.
Optional consumer sealing terminates at the coordinator; it does not hide content
from either endpoint. See the immutable [platform transport contract](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/security/encryption.md).

Each response chunk of a request is sealed under a nonce that numbers it: a
16-byte prefix drawn at random for the request, then the chunk's number as a
big-endian `UInt64`, from 0. `inference_complete` carries `encrypted_usage`:
the usage and the chunk count, sealed the same way under the number after the
last chunk. The box authenticates its nonce, so the coordinator can tell from
the numbers whether it received every chunk once and in order, and settle
from the sealed usage. The plaintext `usage` stays for coordinators that read
only it, and every chunk is still an ordinary NaCl box
(`provider-swift/Sources/ProviderCore/Crypto/ResponseFrameSealer.swift`).

A streamed delta is one chunk, so an unpadded sealed chunk is as long as the
text in it plus a constant. For a coordinator that asks
(`inference_request.response_padding`, sent only to a provider that registered
`response_padding`), the provider pads each chunk's plaintext before sealing it:
the chunk, a `0x80` byte, then zeros to a multiple of 256 bytes, or to Padmé's
step past 8 KiB. The coordinator strips the padding and refuses a malformed one
like a chunk that does not open
([response chunk padding](../../reference/protocol-messages.md#response-chunk-padding)).
A token's few bytes then stay inside one bucket, so anything that sees the
sealed traffic but not the session key no longer reads token lengths from chunk
sizes. It still sees how many chunks there are and when they leave, a delta that
crosses a bucket boundary, and the unpadded `inference_complete`. A blind
request's chunks, which the client opens, are never padded. Measured in a debug test build on an
Apple-silicon Mac with one-token OpenAI chunks (about 214 bytes of plaintext):
the `inference_response_chunk` frame grows from about 532 to 588 bytes (+56
bytes, about 10%, or about 4.5 KB/s at 80 tokens/s), ten different tokens give
one frame size instead of four, and sealing a frame takes about 27 µs instead of
10 µs, under 0.2% of an 80 tokens/s token interval. Chunks are not coalesced,
so no delta waits.

A release build serves the prefix cache only under a scope that reached it
sealed, so the clear `cache_scope` of a frame never selects cached state
([sealed cache scope](../../reference/protocol-messages.md#sealed-cache-scope)).

The sealed usage also carries the response's terminal fields: the finish
reason, the caller's stop string that ended it, the response hash and its
Secure Enclave signature. A request with a stop string longer than 4096 UTF-8
bytes is refused before acceptance (`invalid_request`, 400), so the stop string
that ended a response always fits the sealed usage
(`SealedTerminalFields.maxStopSequenceBytes` in Swift, the coordinator's
`responseseq.MaxSealedStopSequenceBytes` in Go). `inference_complete` never
carries their clear copies, on any connection, so on the wire only the holder of the attempt's
session key reads them; a usage that cannot be sealed ends the request with
`encryption_failure`. The clear usage counts and the profile's counts, timings
and closed-set categories stay readable for routing and billing
(`SealedTerminalFields`; [protocol messages](../../reference/protocol-messages.md#inference_complete)).

For a [blind request](../../reference/protocol-messages.md#blind-requests)
the sealer also keeps SHA-256 over the raw `nonce ‖ box` of each frame it
seals, in order (`ResponseFrameSealer.framesSHA256`). The Mac signs that
digest, the sealed usage's digest and the usage in the request's
`blind_usage`, so a client can check that the frames it received are the ones
the Mac sent. Blind requests honor the consumer's sealed `cache_policy`
(narrowed by any plaintext frame hint, so sealed `memory_only` is never
ignored), and the replay cache (`CoordinatorServedRequests`) fails closed at
its 65,536-entry capacity instead of evicting still-live unexpired entries.

WebSocket code-identity resume challenges (`code_attestation_resume_challenge`)
are domain-separated from APNs push and `app_attest_shadow` `assert` nonces:
`ProviderLoop` requires a one-shot per-connection pending resume state and
`SealedChallengeShape.isCodeIdentityResumeNonce` accepts only the 88-byte
`<44-byte-base64>.<43-byte-base64url>` shape, refusing bare 44-byte push or
`assert` nonces on the resume handler.

**Wire v2 streaming session (default on, negotiated).** With `DARKBLOOM_WIRE_V2` on a
provider (default on; `0`/`false`/`no`/`off` disables) and `EIGENINFERENCE_WIRE_V2=1` on the coordinator, a connection can
replace per-request X25519 key agreement for provider → coordinator chunks with
one authenticated ECDH session: the provider offers a fresh ephemeral X25519 key
and 16-byte session id in `register` (`wire_protocol: 2`,
`wire_session_id`, `wire_session_public_key`), the coordinator returns a signed
`wire_v2` grant bound by the coordinator request-signing key whose key the
provider pins (`WireV2Handshake`), and both derive per-request chunk/usage keys
and per-epoch frame MAC keys from the X25519 shared secret using HKDF-SHA256.
Raw `nonce || box` chunk records travel in strictly sequenced, HMAC-authenticated
binary frames (`0xDB 0x02 0x01`) with a fresh key pair/session id per connection,
4096-frame MAC-key rotation, and rejection of replayed, reordered, wrong-session
or tampered frames. Either flag off, a missing/invalid grant, blind requests and
the coordinator → provider request leg keep the v1 path; legacy JSON chunks and
legacy per-request sealed usage remain accepted. Shared conformance vectors live
beside `Protocol/WireV2.swift` and in the platform's
[coordinator/internal/wirev2](https://github.com/Layr-Labs/darkbloom-platform/tree/master/coordinator/internal/wirev2)
package (`wire_v2_vectors.json`).

Provider cryptography is implemented by
`provider-swift/Sources/ProviderCore/Crypto/NodeKeyPair.swift` and the provider loop.
Authentication, code identity and encrypted transport are distinct properties.
No inference result is proven correct merely by attesting its executable.

The provider puts the ephemeral node private key on a locked, non-inherited
page when macOS permits it. If locking fails, the key is still zeroed on wipe
and deallocation. A system sleep notification wipes the key, closes request
admission and starts teardown of the serving connection and inference work.
The provider releases the RAM-only checkpoint pool and drains queued plaintext
wipes. It acknowledges the notification when teardown finishes or after
10 seconds (`ProviderLoop.handleSystemWillSleep`); a longer teardown continues
in the background, so its remaining buffers can still be in RAM when the Mac
sleeps. It logs when the Mac's hibernation mode can write RAM to disk or cannot
be verified.

Daemon status lists progress only for explicitly local requests. It omits
remote request counts, and a model protected from eviction by active network
requests reports only that it is serving requests.

### Ephemeral Secure Enclave key agreement

A solo provider with a Secure Enclave and an attestation signer advertises a
rotating P-256 key alongside its X25519 identity. The provider keeps only
in-memory Secure Enclave key handles. It rotates on the first access at or
after expiry, keeps one prior key for in-flight requests during grace measured
from the old expiry, and releases both handles on shutdown. Rotation defaults
to 30 minutes (15–60 allowed). Grace defaults to 120 seconds and is capped at
the lesser of 300 seconds or half the rotation interval. Solo providers
advertise only hardware keys.

The envelope opener matches a verified coordinator signature or JWS to the
recipient's X25519 key, request ID, reservation ID and digest of the sealed body
before it takes the key manager lock. It checks the epoch and the sender's
uncompressed P-256 point before calling Secure Enclave ECDH. HKDF-SHA256 derives
an AES-256-GCM key from the shared secret and request transcript. AES-GCM also
authenticates the transcript, and the opener clears its local derived-key byte
buffer when it returns. Plaintext is available inside the provider process.

The provider's existing request dispatch continues to use its X25519 path.
The implementation is in `provider-swift/Sources/ProviderCore/Crypto/SEPEphemeralKeyAgreement.swift`
(`SEPEphemeralKeyManager`, `SEPVerifiedRequestAuth`, `SEPEphemeralEnvelope`).
See the [wire format and canonical bytes](../../reference/protocol-messages.md#sep_ephemeral_key_agreement).

### Coordinator connection

A release build connects to its coordinator only over TLS
(`CoordinatorTransportPolicy`). Every coordinator TLS handshake is checked
while it happens, before any frame or request is sent
(`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorServerPin.swift`):
the WebSocket through its TLS verify block (`CoordinatorServerPin.tlsOptions`),
and every HTTP API call (device login and logout, model catalog and manifests,
release check, reports, waitlists, the desktop's account reads, the local
router's pass-on) through `CoordinatorURLSession`, whose server-trust challenge
goes to `CoordinatorServerPin.handle`. Heartbeats and telemetry travel on the
WebSocket. A handshake passes when:

1. the system's trust evaluation accepts the chain for the URL's host;
2. the URL's host is the build's coordinator host (`api.darkbloom.dev` for
   production builds, `api.dev.darkbloom.dev` for dev builds,
   `api.staging.darkbloom.dev` for staging builds); and
3. the presented chain reaches a pinned authority key through signatures the
   provider verifies itself (`CoordinatorCertificatePath`).

The third check does not take the system's word. Every `SecTrust` evaluation,
including one restricted with `SecTrustSetAnchorCertificatesOnly`, is sent to
`trustd` over XPC (Apple Security `OSX/sec/Security/SecTrust.c`,
`handle_trust_evaluate_xpc_async`), so a root added to the trust settings or a
substituted trust service could answer it. Instead the provider:

- takes the leaf whose key the handshake proved (`SecTrustCopyKey`, which reads
  the input leaf locally, `SecTrust.c`), enforcing canonical DER minimal
  long-form lengths, strict booleans (`0x00`/`0xFF`), and unique extension OIDs;
- requires a subjectAltName dNSName for the host (RFC 6125 matching: one
  left-most wildcard label at most), leaf `digitalSignature` `KeyUsage` and
  `serverAuth` `ExtendedKeyUsage`;
- follows issuers whose signatures verify under the next key, each a
  certificate authority (`BasicConstraints` `cA` and `pathLenConstraint`) with
  `keyCertSign` `KeyUsage`, each within its validity, none carrying a critical
  extension the check does not genuinely evaluate (including critical
  `certificatePolicies` or `nameConstraints`), up to four issuers;
- stops when one of the pinned keys verifies a signature. Verification uses
  public `SecKey`s, which verify in this process (corecrypto: `SecECKey.m`
  `SecECPublicKeyCopyOperationResult`, `SecRSAKey.c`).

Certificates offered as issuers may come from the handshake or from the
system's chain; only verified signatures connect them.

A release build (`ServiceLaunchCheck.enforcedInThisBuild`) refuses a handshake
that fails the second or third check. A debug build logs it and continues. A
difference is logged once per process for each kind: a public warning
(`coordinatorHostRefused`/`coordinatorCertificateRefused` in a release build,
`coordinatorHostNotPinned`/`coordinatorCertificateNotPinned` in a debug build)
and a private line with the host and the reason. Each heartbeat reports the
connection's result (`coordinator_connection_check`,
[protocol messages](../../reference/protocol-messages.md#heartbeat)); a release
build's connection reaches a heartbeat only when it matches. A debug build given
a local test coordinator's certificate (`CoordinatorDebugCertificatePin`) skips
the check.

The daemon keeps the last refusal while it is disconnected
(`DaemonState.CoordinatorConnection.certificateRefusal`): `host_not_pinned`,
`system_trust_refused`, `unreadable`, `name_mismatch`, `outside_validity`,
`unread_critical_extension` or `unpinned_authority`. `status` and `doctor`
show it with what to do, and `doctor` adds a `coordinator certificate` row for
its own handshake.

Requests to other hosts keep the system's evaluation: the release archive (R2)
and model weights (CDN, Hugging Face) are checked against the hashes the pinned
release check and catalog return. An HTTP call to an overridden coordinator URL
on another host also keeps it; the WebSocket refuses such a host in a release
build. Revocation is checked only by the system's evaluation.

#### Pinned authorities and rotation

`CoordinatorPinnedAuthorities` holds eight root SubjectPublicKeyInfo values
(with their `pin-sha256` digests):

| Role | Authorities |
|---|---|
| Current issuer | ISRG Root X1 (RSA), ISRG Root X2 (P-384), ISRG Root YE (P-384), ISRG Root YR (RSA): Let's Encrypt |
| Backup issuer | Sectigo Public Server Authentication Root E46 and R46, USERTrust ECC and RSA Certification Authority: Sectigo, which issues ZeroSSL's ACME certificates |

On 2026-12-03 all three coordinators served a leaf from Let's Encrypt YE2
(expires 2028-09-02) under Root YE, cross-signed by X2 and then X1; the pin
verifies YE2's signature under Root YE's key. Pinning roots rather than the
coordinator's key or an intermediate keeps renewals and Let's Encrypt's
intermediate rotation out of provider releases: a leaf is renewed about every
60 days and lives at most 90 (Let's Encrypt is shortening this), and each
intermediate lasts about three years.

Rotation:

- **Leaf renewal or a new intermediate under a pinned root:** no provider
  change.
- **Moving the coordinators to another issuer:** use the backup. Obtain a
  ZeroSSL (Sectigo) certificate for each coordinator host through ACME and
  serve it; providers already accept it. Verify with
  `openssl s_client -connect <host>:443 -servername <host> -showcerts` that the
  chain verifies under a pinned key, and with a debug build's
  `coordinator_connection_check`.
- **Adding or replacing a pinned root:** ship it in a provider release first,
  wait until the fleet runs versions that carry it, and only then serve certificates from it. A release always keeps at
  least the current issuer's roots and one backup issuer's roots; the test
  `thePinnedSetHoldsTheCurrentAndBackupAuthorities` holds the list.
- **Release lane:** `scripts/provider-signing-validation.py coordinator-pin`
  refuses a signed CLI that lacks any pinned key or digest, or a source pin set
  without both a current and a backup authority. The live-chain check before
  tagging is in the [provider release runbook](../../operations/provider-release.md#coordinator-certificate-pin).
- **Cadence:** provider releases ship far more often than a pinned root
  expires (the earliest, USERTrust, in 2038; ISRG X1 in 2035), so root expiry
  is not the limit. Before each release, check that the live chain still
  verifies under a pinned key; Let's Encrypt announces root and intermediate
  changes months ahead.

A mis-pinned release stops every provider that installs it from reaching its
coordinator, serving included, until the next release; an issuer change made
before the fleet carries its root does the same to the whole fleet. Neither can
be undone from the coordinator side.

### Provider-bound field minimization

Before serializing and re-sealing an inference request, the shared
`parseInferencePrelude` ([coordinator/api/inference/prelude_parser.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/inference/prelude_parser.go)) runs
`Parser.Parse`, which invokes `stripProviderCallerIdentity` to remove only
caller-supplied top-level `user`, generic `metadata`, `safety_identifier` and
caller `prompt_cache_key`
([coordinator/internal/inference/prelude/request_prelude.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/inference/prelude/request_prelude.go),
[coordinator/internal/inference/prelude/provider_body_privacy.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/inference/prelude/provider_body_privacy.go)).
Direct, queued and retried requests use that prepared body. The original input
bytes remain available in request memory for existing validation; they are not
substituted back into the provider payload.

Nested fields, prompt text, tool/schema content, media and generation controls
remain unchanged. `metadata_details` is a distinct coordinator opt-in, and
coordinator-authored cache scopes and receipt controls retain their existing
account-bound derivation. The coordinator may append its own protocol-0 cache-bust
key after sanitization. Cache scope is a stable account/model pseudonym visible
to the provider, so it permits linkage within that scope; it does not isolate
individual end users sharing one authenticated account. Body-size-derived estimates and activation sampling
can change when unnecessary bytes are removed; authenticated account ownership
and prompt-bearing content do not change.

This does not provide anonymity: prompts, nested content or other caller fields
can still identify a person, and a provider can process requests from multiple
accounts. It remains the plaintext endpoint for requests routed to it.

### What each party can observe

This table is the privacy statement. [../../consumer/privacy-expectations.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/consumer/privacy-expectations.md) and [`../../provider/attestation.md`](../../provider/attestation.md) link to it and do not restate it.

| Data | Consumer | Coordinator | Provider |
|---|---|---|---|
| Prompt and attached media | yes | yes, in memory for the life of the request (parsed for routing, cache affinity, billing); never logged or stored | yes (decryption endpoint) |
| Completion text | yes | yes, in memory while relaying; never logged or stored | yes (generates it) |
| Model, sampling parameters, `stream`, `max_tokens` | yes | yes; stored as non-content request params | yes |
| Token counts, latency, request/trace IDs, selected provider | yes (headers, usage) | yes; stored and logged | own requests only |
| Consumer identity, API key, Privy DID, balance | own | yes | not forwarded as authentication/billing context; caller content can still disclose identity |
| Provider identity: SE public key, chip, model | yes (`X-Provider-*`, `GET /v1/providers/attestation`) | yes | own |
| Provider serial, APNs token | no | yes (stored) | own |
| Legacy MDM-era device data (UDID, MDA certificate chain), no longer written | no | yes (stored until the platform's MDM drop migrations remove the columns) | own |
| Provider X25519 private key, SE private key | no | no | own process / Secure Enclave |
| Other consumers' prompts | no | for requests it processes | only requests routed to that provider; it may serve multiple accounts |

## Sovereign serving primitives

The confidential hardware assessment requires Apple M3 or newer and
`hw.optional.arm.FEAT_DIT`. The synchronous timing guard saves and restores
the calling thread's DIT bit. The enforced variant requires a successful
readback before running the closure. KV key wrapping, memory-only checkpoint
hashing and TOPLOC signing use the best-effort variant.
`provider-swift/Sources/ProviderCore/Security/Sovereign/DataIndependentTimingGuard.swift`
(`AppleSiliconFloorEvaluator`, `DataIndependentTimingGuard`).

`SovereignWeightVault` reads pinned safetensors into anonymous pages, closes
the shard descriptor after the parallel read, verifies the SHA-256 or
domain-separated Merkle pin, then protects the pages read-only. A Merkle-only
pin hashes each chunk once. The optional Metal buffer retains the mapping
through its own lifetime. The receipt cache binds the path, device, inode,
modification time, change time and size. It records verification evidence for
the opened file identity. The separate `SovereignSensitiveArena` calls
`mlock()` for prompt and token buffers, with a 16 MiB default and a 64 MiB cap.
`provider-swift/Sources/ProviderCore/Security/Sovereign/SovereignWeightVault.swift`.

`ProviderLoopConfig.enforceSovereignWeightAdmission` opts the coordinated
model-load hook into refusing file-backed mmap and lazy pread. The hook checks
the resolved Qwen4 SSD residency. `DARKBLOOM_DISABLE_SOVEREIGN=1` bypasses
enforcement only in debug builds. Vaulted weights are available through an
explicit pinned-load helper. The stock model factories still own their tensor
loading.

TOPLOC commits up to 128 BF16 activations per chunk of up to 32 tokens. The
collector flushes a trailing partial chunk and signs the canonical,
length-prefixed envelope with the provider's P-256 attestation signer. The
collector and signer accept opt-in auditable or canary requests. Opaque-blind
requests are refused before collection or signing. The signing hook provides
the envelope to its caller.
`provider-swift/Sources/ProviderCore/Security/Sovereign/TOPLOCCommitment.swift`.

## Provider cache storage

The provider encrypts attention blocks and complete checkpoints before disk I/O
using the existing DBK3 authenticated-encryption format. Keys remain in the
Mac's Secure Enclave/Keychain hierarchy; selecting a different payload volume
does not copy keys there. A dev build has its own installation KEK and Secure
Enclave key (keychain prefix `io.darkbloom.dev`), so it cannot read a production
provider's cache, and the reverse. An ad hoc signed build has no keychain access
group, so it gets no persistent cache key: its SSD stores are refused with
`key_unavailable` unless an ephemeral key is explicitly allowed. In shipped release
builds, ambient process environment overrides
(`DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL`, `DARKBLOOM_PREFIX_CACHE_TEST_ROOT`,
and `DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY`) are stripped from the default
`ProcessInfo.processInfo.environment` fallback on production serving paths
(`SSDPrefixCacheFactory.sanitizedProcessEnvironment`), preventing ambient
downgrade to an in-memory KEK or redirected root while keeping explicit
in-process `environment:` dictionaries and compile-time
`-DDARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV` benchmark builds working. For
qualification only, a DEBUG build can instead derive the KEK from an
operator-created private file (`DARKBLOOM_DEBUG_CACHE_KEY_FILE`,
`provider-swift/Sources/ProviderCore/KVCacheSSD/SSDDebugCacheKeyFile.swift`).
The installation KEK and the Secure Enclave key that wraps it belong to a key
epoch: they live in the epoch's keychain access group,
`SLDQ2GJ6TL.io.darkbloom.provider.keys.e<epoch>`, which no build of an earlier
epoch names, so securityd refuses such a build both (threat T-073;
[key epoch](../../operations/provider-release.md#key-epoch)). The provider never
reads the entries earlier epochs and generations left (the shared group
`SLDQ2GJ6TL.io.darkbloom.provider`) and deletes them each time it loads the
current KEK, before opening or creating it; a failed deletion is logged and
retried at the next load (`KeychainWrappedKEKStorage.retireEarlierGenerations` in
`provider-swift/Sources/ProviderCore/KVCache/WrappedKEKStorage.swift`, called from
`SSDCacheKeyMaterial.load`). No key an earlier epoch held protects what a later
one writes; caches written under it are rebuilt once, as below. Cache files and
a keychain an owner copied before the update stay readable with each other on
that Mac: the epoch protects what is written after it.
That key material sits on disk protected only by file ownership, mode `0600`
and the volume's encryption, not the Secure Enclave; release builds do not
contain this path. The variable is a `DeveloperSwitch`
(`provider-swift/Sources/ProviderBuildEnvironment/DeveloperSwitch.swift`)
declared `debugOnly`, as are `DARKBLOOM_DEBUG_SE_KEY_FILE` and
`DARKBLOOM_KEYCHAIN_ACCESS_GROUP`: `value(environment:posture:)` returns nil in
every signed build, production's and DevNet's, and the two key-file reads also
sit inside `#if DEBUG` blocks
([developer switches](../../reference/configuration.md#build-posture-and-developer-switches)).
`SignedReleaseIdentity.verifyCurrent`, without which benchmark evidence is not
labelled signed, takes the release configuration from the same
`BuildPosture.current`. Lookup names remain keyed HMACs. Some operational
metadata (sizes, model/layout binding and times) remains visible; the precise
[format and observable fields](../../reference/ssd-kv-cache.md#dbk3-file-format)
list it. A delta checkpoint names its parent only through a keyed commitment, so
files of one conversation stay unlinkable without the cache key. Inside the
encryption no file holds a token ID: a complete checkpoint keeps a keyed digest
of its prefix under `K_lookup` and an MTP token tensor as zeros, both rebuilt
from the request's prompt on restore, and a pair's records keep their history
tokens as zeros ([format](../../reference/ssd-kv-cache.md#no-token-ids-in-complete-checkpoints)).
A request whose sealed `cache_policy` is `memory_only` excludes the SSD tier.
An eligible single-Mac text slot may reuse a scoped checkpoint in wired RAM ([files a request can leave](../../reference/ssd-kv-cache.md#what-one-request-can-leave-on-disk)). TTL checks on reuse, tenant binding and authentication remain in
force. Switching locations leaves earlier ciphertext in its old location; the
new location's maintenance does not sweep the old one or securely erase a disk.
TTL limits ordinary cache reuse, not physical retention: detached or inaccessible
media can retain ciphertext and metadata indefinitely. TTL/LRU deletion requires the
selected volume to be mounted and accessible. Destroying the installation KEK
provides a cryptographic purge for retained encrypted copies; it does not erase
their bytes or visible metadata. A Keychain KEK sealed to a Secure Enclave key
that no longer exists (the attestation key's self-repair re-mints it;
`darkbloom unenroll` deletes it) can never be unwrapped again, so the provider
replaces it with a fresh KEK sealed to the current key, and each store wipes
the files it can no longer read when it next starts
(`provider-swift/Sources/ProviderCore/KVCache/KVCacheKEK.swift`). Only a
ciphertext the current key cannot open triggers this; a failure to reach or use
the key, such as a locked keychain or an access-control refusal, leaves the
entry untouched
(`provider-swift/Sources/ProviderCore/KVCache/SecureEnclaveKeyWrappingService.swift`,
`unwrapError`).
Restart scanning seeds freshness from file modification times, so TTL is not
an anti-rollback guarantee against a malicious disk replaying data and metadata.

`darkbloom cache set --directory` accepts an existing private directory on local,
writable APFS with ownership enabled. External volumes additionally require APFS
encryption. The CLI pins the filesystem UUID in the provider config.
`CacheVolume.inspect` checks suitability at selection and cache construction;
`CacheStorage.validateOpenedDirectory` checks the opened directory's volume UUID,
filesystem flags, ownership and extended ACLs during descriptor-based cache access.
Each access walk also queries current encryption state for the opened volume's
device, so decrypting a selected external volume disables further cache I/O. A missing
mount, replacement filesystem or symlink refuses cache I/O and leaves inference
to recompute. It never creates the missing mount or redirects payloads to another
disk. The persistent write ledger stays on the Mac, including when payloads move.

These are local storage checks, not peripheral attestation. A malicious controller
can impersonate a device, lie about writes or retain ciphertext; an attacker able
to clone the filesystem UUID can defeat the identity pin. Authenticated encryption
rejects altered payloads, but does not prevent deletion, denial of service, traffic
analysis or every replay of still-valid ciphertext. No drive model is certified
safe by these checks. Reformatting a disk does not establish firmware trust.

For a storage recommendation, prefer the Mac's built-in disk; when capacity or
wear requires an external SSD, use a device and enclosure under the operator's
control from a trusted supply chain. This is an operational recommendation
[INFERENCE], not a tested vendor allowlist. Choose endurance against the configured
host-write budget and the manufacturer's specification; host writes are not NAND
writes. Do not attach found, loaned or otherwise untrusted peripherals merely to
run the storage check. The check runs after macOS has enumerated the device.

Evidence consulted on 2026-10-08:

- [Apple's filesystem guide](https://support.apple.com/en-ie/guide/disk-utility/dsku19ed921c/mac)
  identifies APFS encryption and external-storage support.
- [Apple's accessory controls](https://support.apple.com/en-us/102282) let Apple
  silicon laptop users require approval for USB/Thunderbolt accessories. Retain
  approval prompts; that approval is not a firmware-integrity proof.
- [Apple's DMA protections](https://support.apple.com/en-ca/guide/security/seca4960c2b5/web)
  describe IOMMU isolation for peripheral DMA. This is not a disk authentication service.
- [USBESAFE, RAID 2019](https://www.usenix.org/conference/raid2019/presentation/kharraz)
  demonstrates firmware-based USB attacks, which filesystem checks cannot certify away.

Code: `provider-swift/Sources/ProviderCore/KVCacheSSD/CacheVolume.swift`,
`provider-swift/Sources/ProviderCore/KVCacheSSD/CacheStorage.swift`,
`provider-swift/Sources/ProviderCore/KVCacheSSD/SSDNoFollowIO.swift`.
Operator steps: [cache storage](../../provider/cache-storage.md).

## Two-Mac cluster (experimental)

A [two-Mac cluster](../../provider/two-mac-cluster.md) keeps the same rules
across the Thunderbolt cable:

- **Pairing.** Each Mac's Secure Enclave identity signs the pairing (S17).
  Each Mac checks that the other's attestation is signed by the key it pairs
  with, binds this ceremony's ephemeral key and is fresh. That proves
  possession of the paired key, not that a Secure Enclave holds it: nothing
  Apple-rooted in the pairing vouches for the other Mac's key or for the
  hardware and boot posture its attestation reports. The posture shown gates
  nothing; `darkbloom cluster pair` shows it once, marked as reported by the
  other Mac, not verified (`ClusterPairingTerminal.reportedPosture`), and the
  stored pairing keeps no posture (`ClusterPairingPeerPosture.notRecorded`).
  Both screens show the same six-digit code, which commits to both keys, and
  both owners confirm it. The connector commits to everything it puts in the
  code (its identity and ephemeral keys, name, interface, attestation and
  nonce) before it sees the listener's nonce, and nothing either Mac sends
  after that enters the code: each Mac's known roster generation travels in
  its identity-signed proof instead (`ClusterPairingProtocol`, version 2). A
  Mac on another pairing protocol version is refused (`unsupported_version`)
  and nothing is stored.
  The peer's pin is stored owner-only (0600) before any data-plane key exists.
  A DEBUG build without the signed build's keychain entitlement may keep its
  Secure Enclave key's opaque handle in an owner-only file
  (`DARKBLOOM_DEBUG_SE_KEY_FILE`, `SecureEnclaveIdentity.debugPersisted`); the
  key itself never leaves the Secure Enclave, and a release build has no such
  path.
- **Cable bytes.** The link control channel (commands, control leases, model
  copies) is keyed by the pairing's edge secret with fresh nonces both ways;
  the data plane (activations, KV hand-offs, cache transfers) is encrypted and
  authenticated with rekeying, and tampered records are refused. The control
  lease runs on a listener and epoch label of its own; no key material crosses
  Macs when control fails over.
  Every installed paired-link text session requires the same keyed worker build
  on both Macs; unsupported or different builds are refused before launch.
  The leader issues fresh session credentials, sends each rank only its own
  credential over its authenticated owner route, and the follower checks the
  epoch and rank before opening its local owner. The native worker verifies
  the certificate and pinned peer. Serving begins only after both workers
  report one matching encrypted, peer-verified data plane. Authenticated
  control/bootstrap status alone cannot satisfy that condition
  (`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/ClusterMiMoPrivateImagePolicy.swift`,
  `keysDataPlane`, `followerDataPlaneTrust`;
  `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledSession.swift`,
  `launch`; `libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterDataPlaneLaunch.swift`).
- **Who is on the cable (link handshake v3).** On the link that carries
  prompts, each Mac proves in every connection's handshake that it holds the
  Secure Enclave key the other pinned (the pairing's, or the coordinator-verified
  roster's), and the session keys come from a fresh X25519 agreement; the edge
  secret is only a second factor and opens nothing by itself
  ([link control handshake](../inference.md#link-control-handshake-v3)).
- **Qwen batch records.** Both ranks derive one batch identity from their
  pinned membership epoch, execution plan, lane count and increasing batch
  ordinal. Control records bind the phase, direction and step. Residual records
  also bind the ordered local request identities, fingerprints and frontiers;
  prefill binds its frame bounds. The producer captures these facts before
  forward computation advances its state, and the consumer before receiving.
  The array codec additionally binds shape, dtype, chunk index and byte length.
  Directional record sequences continue across batches and rekeys: replay,
  wrong scope or authentication failure fences the session without a plaintext
  retry (`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Batch/QwenBatchRecordBinding.swift`,
  `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resident/QwenResidentRuntime+Batch.swift`,
  `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Transport/CollectiveAuthenticatedRecords.swift`).
- **Model copies.** A Mac accepts a model from its paired Mac only when this
  build's qualification records pin the manifest's aggregate digest, verifies
  every file as it arrives, has its own worker check the staged files before
  the folder is renamed into place, and refuses hard links and unexpected files.
- **Cluster prompt cache at rest.** AES-GCM under a random key of each Mac's
  cluster owner process, held only in memory and never written, in every
  serving mode
  (`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledPrefixSSD.swift`).
  It is passed to ranks on an input pipe (never in an environment) and scoped to
  model, plan, rank and Mac. The persistent Secure Enclave-rooted KEK is never
  opened for the pair, so records do not outlive the pair session; a key file
  an earlier build wrote is deleted.
- **Cluster prompt cache partitions.** Both ranks keep and look up every
  prompt prefix, in memory and in their SSD tiers, only under the request's own
  partition, as one Mac does with the request's cache scope: a coordinator
  request's authenticated cache scope reaches the ranks only as a SHA-256 digest
  (`ClusterWorkerPrefixCache.tenantDigest`, domain
  `darkbloom-cluster-prefix-tenant-v1|`), which every key and record
  scope carries, so one scope's requests never restore or probe another's prefixes. A
  request whose cache is off (a remote request without an authenticated scope,
  or one with GLM or Qwen media) restores and keeps nothing on either rank. The
  scope itself never leaves the leader's provider process; the digest stays out
  of descriptions and logs (`ClusterWorkerPrefixCache.description`), though it
  links one scope's requests within the cache as the scope does. Both ranks bind
  the partition into the request fingerprint they compare first, so ranks given
  different partitions fail the request rather than share state. Requests from
  the local API carry no partition and share only one another's prefixes
  (`libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterWorkerPrefixCache.swift`,
  `provider-swift/Sources/ProviderCore/Inference/Distributed/DistributedPipeExecutionOwner.swift`;
  [mechanism](../prefix-cache.md#cluster-prefix-tenant-partitions)).
- **Helpers.** The cluster worker and placement tool ship in
  `Darkbloom.app/Contents/Helpers`, Developer ID signed with hardened runtime
  and network client/server entitlements only
  (`provider-swift/entitlements-cluster-worker.plist`).

## Invariants And Failure Modes

- Do not fall back to plaintext when decryption/authentication fails.
- Bind the registered key to the attested process identity. Preserve fresh
  request session keys and terminal cleanup in the external protocol.
- A missing, replaced or no-longer-encrypted cache volume refuses cache I/O;
  inference may recompute, but must not redirect payloads to another disk.
- Keep cache keys and persistent write accounting on the Mac. Changing the
  payload volume does not reset accounting or erase old ciphertext.
- A cluster rank receives a request's cache scope only as its digest, and
  offers, restores and keeps prompt prefixes only within the request's partition.
- Do not claim guaranteed buffer zeroization, forward secrecy against recipient
  key compromise, peripheral attestation or correct computation from these controls.

## Related

- [Cache-storage procedure](../../provider/cache-storage.md)
- [Cache format](../../reference/ssd-kv-cache.md)
- [Attestation](attestation.md)
- [Identity binding](identity-binding.md)

### Drained batch setup adoption

The private `batchSetup` command uses the existing authenticated pair-control
channel. The receiver authorizes its saved serving rank 0 and checks unchanged
model, capability, peers, trust, ranks and request limits before publishing a
new setup under the ordinary empty-device lease gate. A compare-and-swap on
the previous full digest refuses an unrelated later choice; retrying the exact
already-selected target is idempotent. The running follower's full setup digest
fences a stale control client before a new native epoch opens. These checks
grant neither coordinator membership nor worker ownership. Sources:
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/ClusterAutomaticBatchSetupTransaction.swift`
and `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterService.swift`.

### Qwen media reservation identity

The optional `qwen35_tp_media_v1` carrier uses at most 16 images, eight videos and
32 MiB of encoded input, with bounded source-raster totals and checked grid/span
arithmetic. Its fingerprint binds all immutable identity and geometry fields but
not encoded-byte presence, so the local payload and peer metadata agree. Rank
zero must separately verify encoded and prepared-patch digests before execution;
a supplied digest is not a decoded-feature authorization. The carrier cannot be
combined with another media contract or request route. Existing record sealing,
worker trust and actual memory admission remain required; this codec change does
not advertise a media-capable runtime or endpoint.

The Qwen27 native media seam sends rank-zero vision features through the
existing authenticated TP collective records. The receiver copies rank-zero
values without a numerical sum, and both ranks verify the same media fingerprint
and recomputed three-axis position identity. Encoded source media is retained
only on its declared rank. `WorkerQwenMediaAdmission` rejects an unsupported
runtime, missing verified data plane, wrong rank payload or mismatched artifact
before reservation. These checks do not grant provider ingress or qualify media
numerics. Source:
`libs/darkbloom-cluster-worker/Sources/DarkbloomClusterWorker/Execution/WorkerQwenMediaAdmission.swift`.

Qwen media transport preserves the typed envelope through owner and peer-link
clock translation. The pair sends encoded inputs to rank 0 only; rank 1 receives
metadata and the same content-bound fingerprint. A caller cancellation or early
resource-release attempt cannot release the owner's encoded alias before the
request has retired. Other model media contracts retain their existing behavior.

Provider Qwen media ingress binds encoded bytes to the loaded artifact, model
configuration, resolved processor, expanded prompt, prepared patches and
three-axis position digest. The bridge checks this binding before submission;
local SDK engines refuse the opaque cluster carrier before allocating KV state.
The process-wide host reservation follows an explicit generation/request owner
through submission and definitive native retirement. Cancellation or HTTP stream
termination is not an encoded-buffer release receipt. No media, token IDs or
prompt content is added to telemetry by this path. The lifetime implementation is
`provider-swift/Sources/ProviderCore/Inference/Distributed/Requests/DistributedQwenMediaLifetime.swift`.
