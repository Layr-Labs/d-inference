<!--
> Last updated: 2026-12-08

The GitHub release notes of provider v0.10.23 (scripts/provider_release_notes.py publishes this file).
This comment holds the docs freshness stamp; GitHub does not show it.
-->

This release hardens how a release build proves what it is before it serves: every shipped executable carries Apple's platform restrictions, and a release build serves the network only on macOS 26.4 or later with System Integrity Protection on, and only when it can read its boot settings. Identity and cache keys move to a new keychain group, so each Mac registers a new key once and starts with a cold cache once. It adds support for Qwen4 35B A3B on Apple M5 Max and M5 Ultra Macs with 96 GB or more, offered once the model is promoted. Also: Qwen 3.5 9B tool calls read a null-only parameter as null by default, re-registration after a refused connection is spaced out, and a new opt-in switch passes unchanged request bodies on as sent. Sealed response chunks can be padded, the prefix cache serves a network request only under a sealed cache scope, GPT-OSS calls to undeclared functions are refused instead of redirected, and Inkling 2 Mini and Gemma 4 tool calls get new guards. Update with `darkbloom update`.

## Before you update

- **macOS 26.4 or later, with System Integrity Protection on, is now required to serve the network.** A release build
  checks that the kernel applies Apple's platform restrictions to it and refuses network serving otherwise. A Mac below
  macOS 26.4, or with System Integrity Protection off, stops serving after the update.
- **Boot settings must be readable.** A release build that can't read Secure Boot or the authenticated-root setting
  stops serving after a minute of retries and stays stopped until `darkbloom restart`.
- **New keys, once.** The first start of 0.10.23 creates a new Secure Enclave key and new cache and link keys in a new
  keychain group, and deletes the old ones without reading them. The coordinator sees a new registration; on a Mac whose
  App Attest key continues it stays the same machine. The SSD cache starts empty once, and a two-Mac pair pairs again.
- **Older releases are refused by the updater.** 0.10.23 does not install a release older than itself.
  `darkbloom update --rollback` still puts back 0.10.22.

## Upgrade notes

- **Cold caches after a restart.** A network-serving provider keeps its SSD cache key in memory only, so the SSD cache
  starts cold after every provider restart; "Only me" keeps its warmth across restarts. A two-Mac pair's SSD prompt
  cache starts cold each time the pair starts. Single-Mac caching within a session is unchanged.
- **Service lookups.** A release build refuses network serving when the system's check of who answers service lookups
  is switched off.
- **App bundle signature.** A release build refuses to serve when its app bundle's signature fails or can't be checked.
- **Coordinator certificate pin.** Release builds check the coordinator's TLS certificate against the pinned
  authorities in process.
- **Cluster worker.** The cluster worker starts only when Darkbloom starts it, and a release-signed worker checks its
  startup facts before it starts a rank.
- **Diagnostics.** `darkbloom doctor` and `darkbloom status` count Mach IPC guard crashes; `provider.log` is readable by
  its owner only.
- **Purpose-labelled signatures.** When the coordinator asks for them, the provider signs attestation challenges and
  status reports under purpose labels; until then nothing changes.
- **Keep the Mac's clock in sync.** A provider whose clock is more than 5 minutes off can't answer the coordinator's challenges and may stop getting work; macOS keeps it in sync when "Set time and date automatically" is on.
- **Qwen4 35B A3B (`qwen4-35b-a3b`).** This release can serve Qwen4 35B A3B on Apple M5 Max and M5 Ultra Macs with 96 GB
  of memory or more. It is not offered until the model is promoted; once it is, an eligible Mac downloads about 35 GB to serve it.
- **Qwen 3.5 9B tool calls read a parameter that admits only null as null, on by default.** As for Qwen 3.6 35B and
  Qwen 3.5 35B, the tool-call parser of Qwen 3.5 9B (`qwen3.5-9b`) now reads a schema's JSON `null` (`enum: [null]`,
  `const: null`, an OpenAI `strict` nullable enum) as null instead of the text `"null"`. Other models stay off by
  default. `DARKBLOOM_TOOL_ARGUMENT_NULLS=0` turns it off for every model, Qwen 3.5 9B included.
- **Known limit:** with `DARKBLOOM_TOOL_ARGUMENT_NULLS` on (now including Qwen 3.5 9B by default), a parameter that
  combines a free string with a null listed as an `enum` or `const` value can receive JSON null where the model meant the
  string `"null"`.
- **Re-registration timing when the coordinator keeps refusing a connection.** A provider whose connection
  the coordinator keeps refusing to route (the blocked readiness verdict that `darkbloom status` and `darkbloom doctor`
  show) first re-registers 11 minutes plus a random 0 to 10 minutes after the refusal began, after the coordinator's
  own verification retries, and later attempts are at least an hour apart. A re-registration still cannot fix a cause
  outside the connection, and attempts still wait until the provider is idle.
  `DARKBLOOM_UNAUTHORIZED_RECOVERY=legacy` restores the 0.10.22 timing. The cost: the second attempt comes an hour after the first (0.10.22: 30 minutes), and a Mac whose cause persists keeps
  re-registering once an hour, where 0.10.22 slowed to once every 4 hours.
- **Tool schema passthrough (opt-in, off by default).** With `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH=1`, a request body whose
  tool schemas the provider's ingress repair leaves unchanged is passed on as the caller's own bytes instead of being
  re-encoded; a body the repair changes is re-encoded as before. Unset, it
  behaves as in 0.10.22.
- **Padded sealed responses and a sealed cache scope.** When the coordinator asks for it, each sealed response chunk
  is padded to a size bucket, so its size no longer follows each token's length. A release build serves a network
  request without the prefix cache when its cache scope was not sealed in the request, so until a provider's
  coordinator sends the sealed scope, that provider's prefix-cache hits stop.
- **GPT-OSS calls to undeclared functions are refused.** With `tool_choice: "auto"`, a GPT-OSS call to a function the
  request did not declare now fails with `undeclared_name` (HTTP 422) instead of being turned into a call to a declared
  function; expect more such errors. `DARKBLOOM_HARMONY_AUTO_TOOL_GRAMMAR=off` still removes the whole grammar.
- **Inkling 2 Mini tool calls.** A response ends at a tool call identical to the one just before it (on by default),
  and a tool-call response the token limit cut finishes `length`. Its `auto` tool grammar is off by default.
- **Gemma 4 tool calls.** A Gemma 4 `auto` call that breaks its declared schema, refused before any of the response
  left, is served once more on the same Mac, held to the schema (on by default).
- **Required order:** the coordinator that sends sealed cache scopes is deployed before this release; the production
  coordinator also keeps reading sealed terminal fields, as for 0.10.22. Never roll a coordinator back below either.
- **Pairs:** both Macs of a pair must run the same version; a pair on 0.10.22 updates itself, then pairs again once
  (new link keys). `darkbloom update --rollback` puts back 0.10.22; after a rollback the pair pairs again and the cache
  starts empty once more.

## For operators: the switches

Set the variable before `darkbloom start`, then restart; the installed service keeps it.

| Variable | Default | What it does |
|---|---|---|
| `DARKBLOOM_TOOL_ARGUMENT_NULLS=0` | on for Qwen 3.6 35B, Qwen 3.5 35B and Qwen 3.5 9B | Their tool calls keep a null-only parameter's `null` as text (`=1` turns it on for every model) |
| `DARKBLOOM_UNAUTHORIZED_RECOVERY=legacy` | the new timing | Re-registration after a refused connection uses the 0.10.22 timing: 15 minutes plus a random 0 to 15 minutes, then 30 minutes doubling to 4 hours |
| `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH=1` | off | A request body whose tool schemas the repair leaves unchanged is passed on as the caller's own bytes |
| `DARKBLOOM_GEMMA_AUTO_CALL_RETRY=0` | on | A Gemma 4 `auto` tool call refused by its schema check is not served again |
| `DARKBLOOM_INKLING_REPEAT_CALL_GUARD=0` | on | Inkling 2 Mini returns a tool call identical to the one before it instead of ending the response there |
| `DARKBLOOM_LENGTH_FINISH_WITH_CALLS` | Inkling 2 Mini `auto` tool calls | `=1` finishes every tool-call response the token limit cut as `length`, `=0` none |
| `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR=1` | off | Turns Inkling 2 Mini's `auto` tool grammar on, with its opt-in options (free arguments, widening, integer ranges) |
| `DARKBLOOM_HARMONY_AUTO_TOOL_GRAMMAR=off` | on | Removes GPT-OSS's tool-call grammar; every call is returned as generated |

The release-build checks above (platform restrictions, boot settings, service lookups, bundle signature, the
certificate pin, the cluster worker's start) and the sealed cache scope have no switch. Inkling 2 Mini's other new
options (`DARKBLOOM_INKLING_SAME_TOOL_GROUNDING`, `DARKBLOOM_INKLING_SAME_TOOL_CAP`) are off by default. Every other
switch keeps its 0.10.22 default. The full
technical changelog is in [CHANGELOG.md](https://github.com/Layr-Labs/d-inference/blob/v0.10.23/CHANGELOG.md).
