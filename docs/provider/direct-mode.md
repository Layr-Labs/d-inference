# The local API: an OpenAI-compatible server on your Mac

> Last updated: 2026-12-23

Your Mac's models as an OpenAI-compatible HTTP server for your own tools,
served two ways: **Both**, the default (`darkbloom start`: beside the Darkbloom
network, which keeps serving while you use the Mac; `--me-first` pauses it for
you), or **Only me** (`darkbloom local` or `darkbloom start --local`: no
coordinator, no earnings). For anyone whose own tools should call the models this Mac
hosts. A request this Mac serves never leaves it and is never billed. With an
account key saved, one it can't take can go on to your other Macs, free, and
with `my-macs-first` to the Darkbloom network, billed
([the local router](#when-this-mac-cant-take-a-request-the-local-router)). A first
`darkbloom start` serves Both and saves it, asking nothing ([Use your Mac
yourself, first](./local-first.md)); `darkbloom --opencode` also sets OpenCode up
([Use it from OpenCode or Hermes](./local-first.md#use-it-from-opencode-or-hermes)).

Chat completions accept `stop` as a string or string array and pass explicit
`min_p` to the engine. JSON and SSE responses include requested captured
logprobs, reasoning-token usage (`completion_tokens_details.reasoning_tokens`),
and prefix-cache hit counts (`prompt_tokens_details.cached_tokens` when
`prefixCacheHitTokens > 0`) when available, using the same HTTP wiring
as a pair's local API. Capture still depends on the selected native
runtime: an unsupported cluster mode returns `logprob_capture_unsupported`
before reservation. Shared API tests do not establish native feature support.
See [inference and logprob admission](../architecture/inference.md).
A pair's local API does not start when the pinned tokenizer assigns a token
id at or past the pair's vocabulary, and every API refuses a prompt whose
token ids fall outside the model's token tables before the model runs
([token id bounds](../architecture/inference.md)).

Saving a router account key requires the current epoch's data-protection
Keychain access group. A build without the entitlement can still read an
existing legacy login-keychain item.

## Prerequisites

Release builds refuse Flash-Next unless [`DARKBLOOM_FLASH_NEXT=1`](../reference/configuration.md#flash-next)
is set. It then requires an Ultra with at least 192 GB and room for the [full resident model](hardware-requirements.md#qwen4-learned-table-offload).
If the Mac cannot load it, local startup skips Flash-Next and keeps other
eligible selections. Choosing local mode does not enable SSD offload.

- Provider installed ([installation](./installation.md)); no account or
  `darkbloom login` is needed for **Only me**.
- A model with an engine-v2 adapter (gpt-oss, gemma-4 families);
  `darkbloom models list`. For either choice, `darkbloom start`'s model list
  also downloads the ones you pick; without a model it can serve, the start
  ends with ``No model to serve yet. See them: `darkbloom models catalog`. Get
  one: `darkbloom models download <id>`, then `darkbloom start`.``
- A free port: this Mac's one local API port, `[local] port`. The first start
  that serves a local API, whichever way it starts, keeps the port this Mac's
  local API already uses (`8000` on a Mac updated from 0.10.10), or on a Mac
  with none chooses the first free port from 8001, and saves it; every later
  start uses it. `--port` picks another and
  saves it.

## Steps

1. Pick how this Mac serves. `--local` and `--me-first` (or `--local-endpoint`)
   are mutually exclusive; `darkbloom start` refuses the combination
   (`provider-swift/Sources/darkbloom/Start/StartCommand.swift`, `Start.validate`,
   `Start.run`).

   | Choice | Command | Coordinator | Models come from | Earns |
   |---|---|---|---|---|
   | Only me | `darkbloom start --local` | not contacted | `StandaloneServer`'s own slot cache (`provider-swift/Sources/ProviderCore/Server/StandaloneServer.swift`) | no |
   | Both, me first | `darkbloom start --me-first` (older flag: `--local-endpoint`) | connected as usual | the live `ProviderLoop` slots — weights load once and local + fleet requests share one continuous-batching engine and KV budget (`provider-swift/Sources/ProviderCore/ProviderLoop+LocalEndpoint.swift`) | yes, for fleet traffic while you are not using the Mac (step 3) |

2. Start **Only me**. It asks for your models (the list downloads the ones you
   pick) and the memory setting, as the other choices do, then serves in the
   background: the provider LaunchAgent runs `darkbloom start --foreground
   --local --port <n> --bind <address> --model <id>…` (`Start.launchOnlyMeService`,
   `provider-swift/Sources/darkbloom/Start/StartCommand+OnlyMe.swift`), which
   starts at login, has the crash-recovery watchdog, updates itself (a check 5
   minutes after it starts, then every 30 minutes; `StandaloneServer+AutoUpdate`,
   whose steps `darkbloom logs --last` keeps, as the
   [update lines](cli-reference.md#update-lines) say)
   and unloads models idle past the memory setting
   (`StandaloneServer+IdleUnload`). The provider that served before is drained
   first; when it served Darkbloom, the start says
   ``Darkbloom network serving stops: this Mac serves only you from now on
   (`darkbloom start --me-first` serves Darkbloom and you).`` Without a
   terminal nothing is asked: the models you last chose that are still on this
   Mac, else every one it can serve. `--here` serves in the current terminal
   instead (no LaunchAgent), until Ctrl-C:

   ```bash
   darkbloom start --local                              # the model list, then the memory question
   darkbloom start --local --model <model-id>           # only this one (repeatable)
   darkbloom start --local --port 8080 --bind 0.0.0.0   # another port / every interface
   darkbloom start --local --here                       # in this terminal, for this session
   ```

   The port is this Mac's one local API port (`LocalAPIPort`,
   `provider-swift/Sources/ProviderCore/Config/LocalAPIPort.swift`):
   `[local] port`, else the port this Mac's local API already uses (its running
   API's, else its installed service's: `8000` on a Mac updated from 0.10.10),
   else the first free port from 8001 (from the build's `defaultLocalPort`,
   never `8000`; a dev build starts from its own, see
   [Dev build identity](../operations/provider-release.md#dev-build-identity)),
   saved the first time; a `--port` you name is saved too. `--bind` defaults to
   `127.0.0.1`. Before serving,
   `Start.runLocalStandalone` (`provider-swift/Sources/darkbloom/Start/StartCommand+Modes.swift`)
   loads or creates the API token, filters the chosen models to those with an
   engine-v2 adapter (exit 1 with ``No model to serve yet. See them: `darkbloom
   models catalog`. …`` if none remain), and preloads the selected models before listening
   when `[backend] startup_preload` is enabled (the default). When a load is
   short of headroom the server first releases retained paged KV segments and
   drops the MLX buffer cache once, then evicts the least recently used idle
   slot (`StandaloneServer.ensureMemoryHeadroomForLoad`). Resident models share
   the KV budget as [KV slot grants](../architecture/hardware-support.md#kv-slot-grants)
   describes; a load that would leave any model below its minimum grant fails
   with HTTP 503 (`StandaloneServer.resliceKeepsSlotsServiceable`). After an
   unload the models that stay regrow as that section describes; with
   `[backend] regrow_idle_unload` on, a regrow can unload an idle model, which
   refuses new requests until it is gone (`StandaloneServer.resliceGrowSurvivors`,
   `StandaloneServer.throwIfRegrowUnloading`). The explicit
   `preload_models` list takes precedence; slot and memory limits can skip a
   model, which still loads on request. A local GLM qualification load reads its
   weights for its own per-file SHA-256 verification and the tensor reads only;
   that verification is the artifact hash, with no separate weight-hash passes
   (`GLM5NextManagedLoad.verifiedArtifactSHA256`). Only me's preload does not run the
   coordinator-serving one-token startup self-test. Each preloaded model does run
   the excluded [shape warmup](../architecture/inference.md#model-startup-calibration)
   before the listener opens: a short shader-cache probe, plus the shape cells
   after a new install or a macOS or MLX kernel update. The 5-second sweep tick
   warms a deferred, lazily loaded or MTP-upgraded engine once the server is
   idle; a request that arrives first preempts it and may still compile Metal
   kernels. `DARKBLOOM_TTFT_SHAPE_WARMUP=0` disables the warmup. Ctrl-C during preload cancels startup
   without opening the listener. It then waits for the socket to bind (`waitUntilBound`,
   bounded by the local bind wait in [runtime constants](./cli-reference.md#runtime-constants);
   otherwise it stops with ``This Mac's local API couldn't listen on
   127.0.0.1:8001: another program may use port 8001. Free it, or run
   `darkbloom start --port 8002`.``, naming the next free port), writes the
   discovery file and holds a fan-control lease while running
   ([fan control](./fan-control.md)). `darkbloom stop` stops it and removes
   the discovery file. With `--here`, Ctrl-C does the same, and so does closing
   the terminal window ([stop signals](./cli-reference.md#graceful-stop-and-restart)),
   unless the command was started with hangups ignored (for example under
   `nohup`), in which case it keeps serving. `--here` stops the background
   service while it runs and says so (``Darkbloom network serving stops while
   this runs; it starts again with `darkbloom start`.``); when it ends it says
   that nothing serves now and how to serve again.

3. Or start **Both, me first**. This goes through the normal LaunchAgent path,
   so the flags are recorded in the plist and survive reboots:

   ```bash
   darkbloom start --me-first
   ```

   The provider daemon starts the local server in a child task once it is
   running, on the same port as Only me. If the port is busy the daemon logs
   `Local OpenAI endpoint did NOT bind on <host>:<port> (port already in use?)`
   and keeps serving the fleet, and its state records why
   (`DaemonState.localAPIFailure`, cleared once the API listens or stops), so
   `darkbloom status` and `darkbloom local` say ``the local API isn't up: port
   8001 is in use (`darkbloom start --port 8002`)`` instead of "network only".
   The discovery file is written only after the
   provider's own socket is bound, never on a probe another process could
   answer (`ProviderLoop.onLocalEndpointBound`). With Both, me first a local
   request first loads the model if needed and then holds a reservation until
   its stream ends, so the coordinator's advertised capacity reflects local
   load too.

   That reservation is your use of the Mac: by default ("me first") the
   provider stops taking Darkbloom requests from the moment one of your
   requests holds a model, and takes them again once none of your requests
   has run for `[local] me_first_idle_minutes` (2 minutes by default).
   Darkbloom requests the engine has started finish. While one of your
   requests waits for the engine's memory or room, each Darkbloom request on
   that model still waiting in the engine's queue ends with the typed
   `capacity / 503 / draining` refusal, with no health strike against this
   one (`ProviderLoop.giveWayToOwner`): the coordinator serves it on another
   Mac, or answers its client with a retryable 429 if no other Mac has room.
   Your request then waits for the requests the engine has started, as long
   as that takes, unless you bound the wait
   ([refused request shapes](#refused-request-shapes)). Model lists, health checks,
   `/metrics`, the tokenizer utilities and requests refused before they hold
   a model do not count. This is on for every Mac that serves Both, me first,
   including the desktop app's "Alongside the network". To share the Mac
   between your requests and Darkbloom's, as before, start once with
   `--no-me-first`, which saves `me_first = false` under `[local]` in
   `provider.toml`; `--me-first` turns it back on
   ([configuration](../reference/configuration.md#local-first-use-local),
   [owner pause](../architecture/owner-pause.md)).

4. Get the address and key:

   ```bash
   darkbloom local          # address, key, how this Mac serves, a curl example (starts Only me where nothing serves)
   darkbloom local --json   # the raw ~/.darkbloom/local.json record (only reads)
   ```

   `Local` (`provider-swift/Sources/darkbloom/LocalCommand.swift`) reads the
   discovery file through `LocalEndpoint.readLiveInfo`, which checks the
   recorded `pid` is alive so a crashed server is never advertised; with no
   live server it exits 1 (`{}` under `--json`).

5. Call it with any OpenAI client:

   ```bash
   export OPENAI_BASE_URL=$(darkbloom local --json | jq -r .base_url)
   export OPENAI_API_KEY=$(darkbloom local --json | jq -r .api_key)
   curl -s "$OPENAI_BASE_URL/chat/completions" \
     -H "Authorization: Bearer $OPENAI_API_KEY" -H "Content-Type: application/json" \
     -d '{"model":"<model-id>","messages":[{"role":"user","content":"hi"}]}'
   ```

## Authentication and files

| Item | Value | Source |
|---|---|---|
| API key | `~/.darkbloom/local_token`, mode `0600`; `dk-local-` + base64url of 32 random bytes; created once, reused across restarts | `provider-swift/Sources/ProviderCore/Server/LocalEndpoint.swift` (`loadOrCreateToken`, `tokenPrefix`) |
| Discovery record | `~/.darkbloom/local.json`, mode `0600`: `base_url`, `api_key`, `host`, `port`, `pid`, `version`, `updated_at`; removed on graceful shutdown | `LocalEndpoint.Info`, `writeInfo`, `removeInfo` |
| Directory | `~/.darkbloom`; a dev build (`darkbloom-dev`) uses `~/.darkbloom-dev`. In a debug build, `DARKBLOOM_LOCAL_DIR` replaces it for both files; a release build ignores it | `LocalEndpoint.directory`, `BuildEnvironment.installDirectory` |
| Key file for tools | A tool that reads the key from a file instead of keeping a copy (OpenCode's `{file:}`, Hermes' `key_cmd`) uses the file holding exactly the key the discovery record names for that port: this Mac's own `local_token`, whatever serves here, a pair's API or its relay included (`cluster_local_token` only for a pair API an older build started). Both files hold only the key and are replaced atomically, never partly written. A start without `--opencode` / `--hermes` says in one line when a tool set up for Darkbloom reads another file than `local_token` (or points at another address), and changes nothing. See the [config writers](../architecture/tool-integrations.md) | `LocalEndpoint.keyFile(forPort:)`, `LocalEndpoint.tokenPath()`, `provider-swift/Sources/ProviderCore/Service/AtomicFile.swift` (`AtomicFile.write`) |
| A pair's key | `~/.darkbloom/cluster_local_token`, the same on every Mac of a pair (the leading Mac sends it with each start). A pair's API (**Only me**, or **Both, me first**) takes it beside that Mac's own key: every other Mac's relay passes its requests on with it, in place of that Mac's own key | `LocalEndpoint.loadOrCreateClusterToken`, `LocalInferenceHTTPConfig.pairToken`, `ClusterLocalRelay.Keys` |
| `--bind 0.0.0.0` | Advertised `base_url` uses `127.0.0.1`; other hosts use the machine's address, and `darkbloom local` prints its Bonjour URL on a `network:` line. [`darkbloom cluster local`](./two-mac-cluster.md#serving-locally-only) binds the cluster's API this way by default | `LocalEndpoint.Info.init`, `Local.networkURL` |
| `--no-auth` | Loopback-only (`127.0.0.1`, `::1`, or `localhost`); non-loopback `--bind` addresses are refused for standalone starts and new service installs (`LocalBindPolicy.validateBind`), while an already-installed `--local-endpoint` service keeps coordinator serving online and refuses only the local HTTP API (`ProviderLoop.startLocalEndpoint`). No token check; `api_key` is empty in the discovery record. Omits wildcard `Access-Control-Allow-Origin: *` and permissive `OPTIONS` CORS preflight headers, and rejects non-loopback `Host` / `:authority` (`invalid_host`), non-loopback `Origin`, and `Sec-Fetch-Site: cross-site` (`cross_origin_forbidden`) requests with `403` to block cross-origin browser abuse and DNS rebinding. The [local router](#when-this-mac-cant-take-a-request-the-local-router) passes nothing on and never uses the account key | `LocalBindPolicy`, `LocalInferenceHTTPConfig.authToken == nil`; `LocalAuthPolicy.noAuthRefusal`; `CORSResponder.allowWildcardCORS`; `LocalRouterConfig.localKeyRequired` |

`LocalAuthResponder` (`provider-swift/Sources/ProviderCore/Server/LocalAuthResponder.swift`)
is the outermost auth layer. With an API key configured (the default), `OPTIONS`
preflights, `GET /health`, `GET /v1/health` and `GET /` pass without a token;
everything else needs `Authorization: Bearer <token>` (on a pair's API, this
Mac's own key or the pair's), compared in constant time; failures return `401`
with an OpenAI-style error envelope and `Access-Control-Allow-Origin: *` so
browser clients can read it, and LAN/tailnet `--bind` addresses remain
supported. Under `--no-auth`, standalone starts and new service installs refuse
non-loopback `--bind` addresses (an already-installed `--local-endpoint`
service keeps coordinator serving online while `ProviderLoop.startLocalEndpoint`
refuses only the local HTTP API and records the failure, and an
already-installed Only me service serves on `127.0.0.1` instead, with a warning
in its log: `Start.onlyMeServiceOnLoopback`), `LocalAuthResponder`
and `CORSResponder` reject non-loopback `Host` / `:authority` headers (and a
request over a network socket with no `Host` at all), non-loopback `Origin`
headers, and `Sec-Fetch-Site: cross-site` requests with `403`;
`LocalDisconnectResponder` applies the same `Host` / `Origin` checks only to its
drain `503` refusal. `CORSResponder` (along with local router, pair-gate, and
drain refusals) omits `Access-Control-Allow-Origin: *` and permissive preflight
headers.

Two kinds of client that worked before are refused under `--no-auth`:

- A container reaching the Mac as `host.docker.internal` (for example Open
  WebUI in Docker) sends that name as its `Host`, which is not loopback: it gets
  `403` `invalid_host`. Give the container the local API key and serve without
  `--no-auth` on an address it can reach.
- A page served from another local origin, such as `http://localhost:3000`,
  calling `http://127.0.0.1:8000`: browsers mark that request `Sec-Fetch-Site:
  cross-site`, so it gets `403` `cross_origin_forbidden`. Call the local API
  from the page's server, or serve with the local API key. Raw internal error text logging via
`DARKBLOOM_DEBUG_LOCAL_ERRORS=1` in `CORSResponder` is compiled only in `DEBUG`
builds and never emitted by release binaries. There is no rate limiting and no
TLS: keep the default loopback bind, or put a reverse proxy in front before
exposing it.

## When this Mac can't take a request: the local router

The local API routes your requests the way the iPhone app does: this Mac first,
then your other Macs, then the Darkbloom network only if you chose so. The
`[local] route` setting ([configuration](../reference/configuration.md#local-first-use-local))
and a saved account API key decide where a request goes when this Mac can't
take it (`LocalRouter`, `provider-swift/Sources/ProviderCore/Server/LocalRouter*.swift`):

| `[local] route` | When this Mac can't take the request |
|---|---|
| `this-mac` (the default without an account key) | This Mac's own answer; nothing leaves the Mac |
| `my-macs` (the default once a key is saved) | Passed to the coordinator with `X-Darkbloom-Route: self`: only your Macs answer, free |
| `my-macs-first` | Passed to the coordinator with `X-Darkbloom-Route: prefer`: your Macs first (free), then the network, billed to your balance. The coordinator picks among the Macs that can take the request now, so a busy Mac of yours doesn't hold it while another Mac, yours or the network's, can take it. `prefer` reserves the price up front even when one of your Macs answers: on any `402` (no balance, or the key's spend cap), the request is sent once more with `self` (your Macs only, free, never spending) |

**Requests from other machines, or relayed through a reverse proxy on this Mac,
never use the paid network; they can use this Mac and your other Macs.** A local
API that listens beyond loopback (a pair's Both, me first or Only me API on
`0.0.0.0`, or any `--bind`), or a loopback listener fronted by a reverse proxy on
the same Mac, can be reached by external callers with its key, and a request this
Mac can't take would go on with this Mac's account key. So the router requires a
direct local caller (`LocalHTTPClient.isDirectLocalCaller`,
`paidNetworkFallbackPermitted`): a peer that isn't loopback (`127.0.0.0/8`,
`::1`, or an IPv4 loopback peer seen as `::ffff:127.x.y.z`), any request
carrying reverse-proxy forwarding headers (`Forwarded`, `Via`,
`X-Forwarded-For`, `X-Forwarded-Host`, `X-Forwarded-Proto`, `X-Real-IP`,
`CF-Connecting-IP`, `True-Client-IP`, `X-Original-Forwarded-For`,
`X-Client-IP`), or any request failing direct-local host/origin checks gets
`my-macs-first` as `my-macs` (`self` only, never `prefer`), and its `/v1/models`
lists no network model. Direct programs on this Mac keep the route as saved. A
connection's peer is read once, when it opens, and reverse-proxy header
detection fails closed per request.

`darkbloom route this-mac`, `darkbloom route my-macs` and
`darkbloom route my-macs-first` save the route; the last two need a saved
account key and refuse without one
([CLI reference](./cli-reference.md#darkbloom-route-this-mac-my-macs-my-macs-first)).
A running local API uses a saved route from its next request that needs it,
with no restart and no model reload: its router reads `[local] route` again
when the provider config file it started with changes (`LocalRouterRouteFile`,
`provider-swift/Sources/ProviderCore/Server/LocalRouter.swift`). Only a
request this Mac can't take and a model list look at the file, one `stat` each
(its device, inode, size and modification time); a request this Mac serves
never does. A change is logged (`local router: route is now my-macs-first
(provider.toml changed)`). A file that doesn't read as a provider config, a
malformed edit or a file that is gone, keeps the last good route and is said
once in the log until it reads again (`local router: provider.toml doesn't read
as a provider config now; requests keep the route my-macs until it does`); the
line holds nothing from the file. Only a whole file counts: an editor that
saves in place empties the file before it writes it, so a read that finds it
empty, or shorter than its `stat` said, keeps the last good route the same way,
and a saved `this-mac` never passes a request on while the file is saved. A
pair's local API reads the leading Mac's `provider.toml`. The
key is read once, by the first request that needs it, and kept in memory:
`darkbloom route key` tells a running local API when it saves or removes the
key (a Darwin notification, `<keychain prefix>.route-key-changed`), and the
next request reads it again, with no restart.

- **Save the key:** `darkbloom route key` (hidden input, or `--stdin`), from
  the Darkbloom console. It is checked once with `GET /v1/models` and
  `X-Darkbloom-Route: self`, then kept in this Mac's Keychain. It is never
  printed, logged, or written to `provider.toml`, `local.json` or a tool's
  config, and a running local API uses it from its next request: no restart.
  `darkbloom route key --remove` keeps every request on this Mac again.
- **Reading the key never asks.** The local API reads the key without a
  Keychain dialog, so a request never waits on one. When the Keychain won't
  hand the key over without asking (a locked keychain, or a new local build
  the item doesn't trust yet), the local API says so once in its log and keeps
  requests on this Mac; a failed read isn't kept, so the next request tries
  again. Run `darkbloom route key` again to let a new build read it. Signed
  builds read the data-protection Keychain, which never asks. Unsigned and
  ad-hoc builds keep the key in the login keychain, and only that read turns
  off the process-wide `SecKeychainSetUserInteractionAllowed` switch, for its
  moment.
- **Without a local key (`--no-auth`) nothing is passed on.** Anything that
  reaches the port is then a client, a web page included, so the router
  serves this Mac only, never reads the account key and never dials the
  coordinator, whatever the route. The start banner, `darkbloom local` and
  `darkbloom route key` say so.
- **A route that needs the key, with none saved, says why.** That is a saved
  `my-macs` or `my-macs-first` with no account key, or no route saved after
  `darkbloom route key --remove` removed a key this local API had used. A
  request this Mac can't take stays on this Mac. Its answer keeps this Mac's
  status (`404`, `429` or `503`), `Retry-After` and
  `X-Darkbloom-Served-By: this-mac`, with code `account_key_needed`:
  ``This Mac doesn't serve <model>, and reaching your other Macs needs an
  account key: run `darkbloom route key`.`` A `429` or `503` starts `This Mac
  can't take this request right now`. With `my-macs-first` it says `your other
  Macs or the Darkbloom network`, except to a client on another machine. The
  log says it once, until a key is read again, never with the key:
  ``local router: a request this Mac can't take stays on this Mac: reaching
  your other Macs needs an account key, and none is saved (`darkbloom route
  key` saves one)``. With no route saved and no key read while the local API
  ran, or with `this-mac`, the answer is this Mac's own, as before
  (`LocalRouter.needsAccountKey`,
  `provider-swift/Sources/ProviderCore/Server/LocalRouterResponder.swift`).
- **The key goes only to the coordinator it was saved for.** `darkbloom route
  key` records the origin (scheme, host and port) of the coordinator it checked
  the key with. A key saved for another origin, or one saved by an older build
  with no recorded origin, counts as no key: the router sends nothing upstream
  (no inference request, model list or catalog read), answers
  `account_key_needed` as above, and logs ``… needs an account key, and the
  saved one isn't saved for this coordinator (`darkbloom route key` saves
  one)``. The upstream request attaches the key only when its URL has the
  recorded origin (`LocalRouterConfig.effectiveRoute`,
  `LocalRouterAccountKey.issued(to:)`). That URL starts with the
  configured coordinator address's HTTP base, which keeps the address's host and
  port and changes only its scheme and path (`coordinatorHTTPBaseURL`), or with
  the build's own coordinator when the address can't be read.
- **What passes a request on:** only this Mac's own `404` (it doesn't serve
  the model), `429` (its queue is full) or `503` (draining, an add-on hold, a
  refused load, no capacity), before any byte reached the client. A client
  error (`400`, `413`, `422`), a wrong local key (`401`), a cancel, an engine
  failure, a request that ran here to its overall deadline (its busy `503`:
  run again elsewhere it would start over) and anything after the first
  streamed byte stay this Mac's answer.
  The routed paths are chat completions, completions and responses, in any
  spelling the router resolves to them ([request limits](#request-limits));
  every other route is this Mac's only. A `404` for a public alias of a build this
  Mac serves (the name the coordinator lists it under) is first answered by
  this Mac, under the build's own id.
- **What is sent:** the request body as the client wrote it, with the account
  key and the route header. The client's own `Authorization` and
  `X-Darkbloom-Route` are never forwarded, so a tool can't choose a billed
  route. A streamed answer is passed through chunk by chunk as it arrives.
- **A client that leaves stops the request at the coordinator too,** so the
  network doesn't go on generating, billed, and your other Mac doesn't stay
  busy. A reset connection stops it at once, even while nothing flows (a
  long prompt). A normal close reads as a half-close, which the local API
  allows, as for this Mac's own streams, so it stops the request when the
  next chunk can't be delivered: mid-stream within a chunk or two, during a
  long prompt at its first token.
- **A client that stops reading but stays connected** makes this Mac hold at
  most 32 MiB of the answer for it
  (`URLSessionLocalRouterTransport.backlogCeiling = 32 * 1024 * 1024`). The
  coordinator's bytes are passed on as the client takes them; once more than
  32 MiB of the answer waits for it, the request is stopped at the
  coordinator and the client's response ends there. This Mac holds what
  already waits until the client reads again or leaves; reading again, it
  gets what was already sent to it, then the connection closes without the
  body's end, so the answer never reads as whole. The ceiling bounds what
  waits, not an answer's size: a client that keeps reading, however slowly,
  gets the whole answer while no more than 32 MiB of it waits at once. The
  coordinator is not slowed for a slow client, and no other passed-on request
  waits on one: URLSession delivers every request's bytes on one queue, which
  never waits (`UpstreamTaskHandler`,
  `provider-swift/Sources/ProviderCore/Server/LocalRouterUpstream.swift`).
- **The bodies being passed on share one budget.** A request body is copied
  for its upstream request only once its size fits 64 MiB shared by every
  pass-on in flight, twice the largest body the local API takes
  (`LocalRouterUploadBudget.standardCapacity`,
  `provider-swift/Sources/ProviderCore/Server/LocalRouterUploadBudget.swift`);
  the copy's share comes back when its upstream request ends. A request that
  would go past it is not sent: HTTP `503`, code `local_router_busy`,
  `Retry-After: 1` (`URLSessionLocalRouterTransport.send`).
- **What comes back:** the coordinator's answer with its status, body and
  `Retry-After` as sent, plus `X-Darkbloom-Served-By: darkbloom` and
  `X-Darkbloom-Route-Used: self|prefer`. This Mac's own answers carry
  `X-Darkbloom-Served-By: this-mac`. These answers are this Mac's own words:
  - a `402` from `prefer` that `self` couldn't turn into an answer keeps its
    status, type, code and `Retry-After`. Its message starts with
    `No balance for the network fallback:` when Darkbloom's `error.type` is
    `insufficient_funds`, and with `Network fallback refused:` for any other
    reason (the key's spend cap, a promotion's limit), followed by
    Darkbloom's own message;
  - a refused account key is `502` `account_key_refused` (not the client's
    `401`);
  - an unreachable coordinator is `502` `darkbloom_unreachable`;
  - an error body that can't be read is `502` `darkbloom_error_unreadable`;
  - a body over the local API's limit is `413`, before anything else.
- **Never back to this Mac:** the coordinator can't leave one Mac out of a
  `self` request, and a `self` request to a Mac that can't take work waits
  120 s for `429 machine_busy`. So on a Mac that also serves Darkbloom
  (Both, me first, or a pair through Darkbloom), when this Mac serves the
  requested model (or a build of the alias it names), the router first asks
  the coordinator's `self` view of that one model (`GET /v1/models/<id>`). With
  no other Mac of yours serving it, `my-macs` answers this Mac's status with
  code `this_mac_only`, and `my-macs-first` answers `prefer`'s `402` without
  the `self` retry. Only me (`--local`, `cluster local`) never takes coordinator
  work, so it never asks, and neither does a pair's API without a cluster approval
  (`start --local --distributed`): even when its leader registers with the
  coordinator, it is a control-only member that hosts no pair slot, and the
  `self` view doesn't count it.
- **Timeouts:** 10 s to put a request on the wire, then up to 5 minutes
  without a byte, with no limit on a stream's length. With `my-macs`, a `self`
  request for a model only busy Macs of yours serve queues at the coordinator
  for up to 120 s before `429 machine_busy`. `my-macs-first` doesn't wait on a
  busy Mac of yours while another Mac, yours or the network's, can take the
  request now. When none can, the coordinator queues the `prefer` request too,
  for up to 120 s before `429 machine_busy`, and keeps it queued while you
  have a Mac serving the model. Model lists from the coordinator wait at most
  3 s.
- **A plain `ws://` coordinator URL** (a test coordinator) sends the account
  key without TLS, as the provider already sends its own token there.
- **`max_completion_tokens`:** every local API serves a chat request that
  names only `max_completion_tokens` (what newer OpenAI clients send) with
  that value as `max_tokens`; with both, `max_tokens` wins
  (`LocalChatRequest`, `provider-swift/Sources/ProviderCore/Server/LocalChatRequest.swift`).
  Passed on, the body goes unchanged, as the coordinator reads all three names.
- **A past turn's `reasoning` or `thinking`:** every local API reads it as that
  turn's `reasoning_content`, as Darkbloom requests do
  ([History reasoning under another name](../reference/protocol-messages.md#history-reasoning-under-another-name)).
- **Cost on this Mac's path:** none of the above runs for a request this Mac
  serves. It stays in the process, its body is collected once (the engine
  collects it anyway) and not parsed by the router, no Keychain read happens,
  and the engine's response, streamed or not, is returned as it is with one
  header added. The upstream client is made by the first request that needs
  the coordinator (a pass-on, or a model list with a route that dials out). A
  CPU benchmark (`LocalRouterOverheadTests`) measures a few microseconds added
  per request.

`GET /v1/models` (and `/models`) answers this Mac's models first, then, with
an upstream route, your Macs' models (`self`), then with `my-macs-first` the
public list, each model once. A public alias of a build this Mac lists is that
build, listed once as `this-mac`: on a Mac that also serves Darkbloom, the
coordinator's `self` list names this Mac's own builds by their aliases.

| Field | Value |
|---|---|
| `owned_by` | `this-mac`, `my-macs` (your other Macs, free) or `darkbloom` (the network, billed). Before the router, this Mac's entries said `local` |
| `context_length`, `max_model_len` | This Mac's engine for its resident models (a pair's leader and `cluster local`: the context the pair's mode serves your own requests, `DistributedResidentExecutionProfile.ownerServed`: 262,144 for a GLM-5.3-Flash pipeline, which reports 65,536 to the coordinator); else the Darkbloom catalog (`/v1/models/catalog`), by model or by the alias's build; omitted when unknown |
| `max_output_length` | This Mac's loaded models: their context window too, as a request's prompt and output together may fill it ([each model's whole window](#each-models-whole-window-on-this-mac)). A pair's leader and `cluster local` list the output the pair's mode serves your own requests (65,536 for a GLM-5.3-Flash pipeline, whose slot reports 32,768 to the coordinator); a larger `max_tokens` is cut to it (`ProviderLoop.localModelLimits`, `DistributedLocalServer.localModelLimits`). Else the catalog's; omitted when unknown |
| `input_modalities` | What a request may carry, as this Mac's engine serves the model, loaded or not: `["text", "image"]` for a model it serves with vision (`is_vision`, which the coordinator routes images on), else `["text"]`. On a pair's leader, the media the pair takes in its mode: `["text", "image", "video"]` for GLM-5.3-Flash and Qwen 3.8 27B in tensor parallel, `["text", "image"]` on the GLM and MiMo image candidate profiles, `["text"]` for every other pair, and nothing until its slot is up. Your Macs' and the network's models keep the coordinator's, when its list has one (`provider-swift/Sources/ProviderCore/Server/LocalInputModalities.swift`, `LocalInputModalities`) |
| `supported_features` | For a model this Mac or its pair serves, loaded or not: `["reasoning"]` when the model reasons, `[]` when it doesn't, by the `model_type` it registers (a pair: its installed one). A model reasons when it takes every [reasoning effort](#reasoning-effort) and refuses one that is none of the names, the same table (`ReasoningEffortPolicy.reasons`): the Qwen 3.5 template family (Qwen 3.5, 3.6 and 3.8, Bonsai 2), Qwen4 Flash-Next, Gemma 4, DiffusionGemma, GPT-OSS, Nemotron 3.5 Lightning and Super, MiMo V2.6, GLM-5.3-Flash and Flint; a Qwen3-VL build (`qwen3_vl_moe`, instruct only) lists `[]`. Nothing else is listed here: tools, JSON output and the rest stay the catalog's. Your Macs' and the network's models keep the coordinator's, the catalog's capabilities in OpenRouter's names (`reasoning`, `tools`, `json_mode`, …) (`provider-swift/Sources/ProviderCore/Server/LocalModelFeatures.swift`, `LocalModelFeatures`) |
| `name` | The coordinator's or the catalog's display name for your Macs' and the network's models |

The coordinator's lists are cached for 30 s and the catalog for 5 minutes; a
coordinator that can't be reached leaves this Mac's models alone in the list
and is asked again after 10 s. With `this-mac`, the list never leaves the Mac.
Integrations (OpenCode, Hermes) read this list and name each model with where
it runs: `this-mac` is `(this Mac)`, or `(your pair)` on a pair's API (the
leading Mac's, or a member's relay to it; the pair's model, whatever the pair's
size), never on the solo server a paired Mac runs while its other Mac is away,
which serves this Mac alone; `my-macs` is `(your Macs)`, and `darkbloom` is
`(Darkbloom network, billed)`.

### Each model's whole window, on this Mac

A model this Mac has loaded takes a prompt and its answer within its context
window, the `context_length` above: the model's own, from its config, except
GLM-5.3-Flash and Nemotron Super, which are held to 262,144 tokens on one Mac.
It writes up to what the prompt leaves of the window: up to 32,768 tokens when
the request names no `max_tokens` (Diffusion Gemma keeps its generation
config's `max_new_tokens`, 256 when it names none), and up to the rest of the
window when `max_tokens` asks for it. A larger `max_tokens` is cut to fit, on
every model, and the answer ends with `finish_reason: length` if it gets there;
only a prompt that leaves no room is refused. Within the window, this Mac's
memory decides: each request reserves room for its prompt and its output when
it starts. The answer says which bound a request met
([refused request shapes](#refused-request-shapes)): the window (400
`context_length_exceeded`, in words that name it) or this Mac's memory (503),
both before any SSE header, streamed or not. A streamed request's head waits
until the engine admits it; one the engine queued for memory and couldn't
admit (its 120 s admission lease, or a full paged pool's requeues) is submitted
again and keeps waiting, and gets the busy 503 only past a bound you set. The
router passes a 503 on when a route dials out.

Each model's input is in the list too (`input_modalities`, above), and for a
model served here (this Mac, or the pair it leads or relays to) the engine's
word is the one the tools follow: `start --opencode` and `--hermes` offer images
for it exactly when its engine takes them, whatever the catalog says. A Gemma 4
pair, which serves text alone, gets none (an image would be refused with 400);
MiMo V2.6 on one Mac gets them, though its catalog row lists text only. So does
whether it reasons (`supported_features`): `start --opencode` offers reasoning
for a model served here exactly when the list says `reasoning`, so Qwen 3.8 27B
gets it though its catalog row lacks it. For your other Macs' and the network's
models, the catalog decides.

<!-- pending R-FULL: GLM-5.3-Flash and Nemotron Super at their 1,048,576-token configs on one Mac; video and audio input for the models this Mac serves them for, in this list; a memory refusal that names how many tokens this Mac holds; the same for direct use through the network; OpenRouter is separate. -->

## Routes

The responder stack is auth → the local router → CORS → `/metrics` →
chat-upload interception, behind the [request limits](#request-limits) →
the upstream `MLXLMServer` router
(`provider-swift/Sources/ProviderCore/Server/LocalInferenceHTTP.swift`,
`makeLocalInferenceApplication`). Routes are registered in
`libs/mlx-swift-lm/Libraries/MLXLMServer/HTTP/MLXServerApplication.swift`
(`buildRouter`):

| Method | Path | Notes |
|---|---|---|
| GET | `/health`, `/v1/health` | Unauthenticated |
| GET | `/models`, `/v1/models` | Advertised catalog, not just resident models, merged by the [local router](#when-this-mac-cant-take-a-request-the-local-router) |
| GET | `/props`, `/metrics` | `/metrics` adds per-slot MTP and serving-posture lines (`provider-swift/Sources/ProviderCore/Server/LocalMetricsResponder.swift`): `mtp_enabled`, `mtp_active`, the `mtp_rounds_total` / `mtp_tokens_proposed_total` / `mtp_tokens_accepted_total` counters; with `DARKBLOOM_CBV2_MTP_ACCOUNTING`, `mtp_tokens_emitted_total` (every token emitted while the drafter was attached: verify rounds plus the plain loop, `CBv2MTPMetrics.totalEmittedTokens`) and `mtp_tokens_plain_emitted_total` (the plain loop's share), omitted without the switch and for cluster pairs; `mtp_controller_fallbacks_total{reason}` (the SDK's per-reason plan counts, `CBv2MTPMetrics.controllerFallbacks`: every planned round with decode rows under its reason, such as `ineligible` when a row of the step could not draft, plus skipped rows), `mtp_inactive_reason`, `darkbloom_tool_call_schema_failures_total{model,cause,action}` (tool calls that failed their declaration as OpenRouter's validator reads it, by model, broken assertion family and what `ToolCallSchemaGuard` did: `repaired`, `refused` or `dropped`; counts only), and the [cache policy counters](#cache-policy-of-local-requests); see [SSD cache observations](../reference/ssd-kv-cache.md#verification) for `prefix_cache_status`; when provider admission control is on (`DARKBLOOM_PROVIDER_ADMISSION_CONTROL`), `provider_admission_waiting_requests`, `provider_admission_waiting_bytes`, `provider_admission_backpressure`, the `provider_admission_*_total` counters and the `provider_admission_admission_wait_seconds` histogram (closed reason labels only); with `DARKBLOOM_HARDWARE_TELEMETRY=1`, read-only `darkbloom_hardware_*` load, power, thermal, memory, fan RPM and GPU temperature gauges from `ProviderHardwareTelemetry` (unavailable readings omitted) |
| POST | `/v1/chat/completions`, `/chat/completions` | Streaming and non-streaming; inline media; body capped at `localInferenceMaxUploadBytes` |
| POST | `/v1/chat/completions/batch` | Same cap; at most 64 requests ([refused request shapes](#refused-request-shapes)) |
| POST | `/v1/completions`, `/completions`, `/completion` | Text; upstream 2 MiB body ceiling |
| POST | `/v1/responses`, `/responses` | Responses API; provider continuation history and SDK response-object storage, with distinct retention below |
| GET / POST | `/v1/responses/:response_id`, `/v1/responses/:response_id/cancel` | |
| POST | `/tokenize`, `/detokenize`, `/apply-template` | Tokenizer utilities |
| POST | `/v1/embeddings`, `/embeddings`, `/embedding` | Registered upstream; the provider configures no embedding model, so they return an OpenAI error envelope with code `embeddings_not_configured` |

The cap `localInferenceMaxUploadBytes`
(`provider-swift/Sources/ProviderCore/Server/LocalChatUploadResponder.swift`;
value in [runtime constants](./cli-reference.md#runtime-constants))
matches the coordinator WebSocket frame allowance. Per-image, per-video and
per-audio limits are the same as fleet serving and are configured through the
variables in [`reference/configuration.md`](../reference/configuration.md).
Every route's body is held to the [request limits](#request-limits) before it
is parsed.
A request that omits `max_tokens` may write up to 32,768 tokens (`SlotSizingSnapshot.defaultOutputTokens`, as on a pair), cut to the context window its prompt leaves; a `max_tokens` may ask for the rest of the window ([each model's whole window](#each-models-whole-window-on-this-mac)).

For Chat/Completions streaming, inspect every SSE event for `error`, even after
HTTP 200. A late generation failure ends with a sanitized error chunk and
`finish_reason: "error"`, without a success `[DONE]`; the HTTP transfer closes
normally. Pre-header errors retain their HTTP status, and client cancellation
still cancels generation. Responses uses `response.failed` for late failures.
The provider chat-upload interceptor selects the SDK service's HTTP framing
policy (`LocalChatUploadResponder.respond` and `MLXOpenAIService.streamChatCompletionFrames`).
A failed required tool call is still a failure; no argument repair or fabricated
call is performed. On a [two-Mac cluster](./two-mac-cluster.md) the leader's
local API ends such a stream with the same error chunk. This holds also when
the provider rejects the output mid-stream (a forced `tool_choice` answered
with text, a streamed tool call that fails validation) while the pair is still
finishing the cancelled request
(`provider-swift/Sources/ProviderCore/Server/Distributed/DistributedHTTPEventStream.swift`,
`DistributedHTTPEventStream`). A pair's request that a Mac's memory refuses
while it runs ends instead with that refusal's error chunk, after the tokens
already sent: `code` `request_exceeds_node_budget` and the busy memory 503's words
([refused request shapes](#refused-request-shapes)).

### Cache policy of local requests

`DARKBLOOM_LOCAL_CACHE_POLICY=memory_only` serves every request on this API
as a coordinator request whose sealed
[`cache_policy`](../reference/protocol-messages.md#sealed-cache-policy) is
`memory_only`. Nothing it sends is read from, staged on or written to the SSD
tier. On a slot with the
[RAM-only tier](../architecture/prefix-cache.md#ram-only-tier-for-memory_only-requests)
its text prefixes are kept in page-locked RAM only; elsewhere its prefix cache
is off (`RequestCachePolicy.localServing`,
`provider-swift/Sources/ProviderCore/Inference/PrefixCache/RequestCachePolicy.swift`).
Unset, empty or `default` keeps the cache; any other value is `memory_only`.
Whichever policy applies, this API's requests reuse prefixes (KV, SSD
checkpoints and prompt tokens) only within one scope per start of the local
API, for every model (`nativeLocalCacheScope` in `makeLocalInferenceApplication`,
`provider-swift/Sources/ProviderCore/Server/LocalInferenceHTTP.swift`): no
request from outside it finds what they cached, and a restart starts their
caches cold.
Coordinator requests never read it. `/metrics` counts the coordinator's
requests by policy (`darkbloom_cache_policy_requests_total{policy}`), the SSD
tier's refusals of a `memory_only` request's engine calls
(`darkbloom_memory_only_ssd_refusals_total`) and every time one reached an SSD
read, write or index path, each refused there
(`darkbloom_memory_only_ssd_tier_touches_total`, which stays 0)
(`RequestCachePolicyCounters`). Both SSD counts stay 0 while `memory_only`
requests run with their cache off, and on a slot with a RAM-only tier the SSD
store hands their calls to that tier before any SSD path. The RAM-only tier's
`darkbloom_zdr_prefix_ram_*` lines follow: lookups by outcome, hit tokens,
stores by outcome, evictions by reason, bytes, entries and budget
(`MemoryOnlyCheckpointPool+Metrics.swift`). A standalone server releases that
tier on an OS memory-pressure warning or critical, before a model load and when
it stops.
### Request limits

Every request but a GET, HEAD or OPTIONS passes one guard, `LocalIngress.admit`
(`provider-swift/Sources/ProviderCore/Server/LocalIngress.swift`), before a
parser or a model reads its body. It checks, in this order:

| Limit | Value | Over it |
|---|---|---|
| Body size | `LocalRoute.bodyCeiling`: `localInferenceMaxUploadBytes` for chat and batch, `LocalIngress.defaultBodyCeiling = 2 * 1024 * 1024` for every other route | HTTP `413`: `request body exceeds the <N> MiB local endpoint limit` |
| JSON nesting | 64 levels of objects and arrays (`JSONNestingLimit.maximumDepth`), and no NUL byte, which every UTF-16 or UTF-32 text holds | HTTP `400`: `request JSON nests deeper than 64 levels or is not UTF-8` |
| Batch length | `LocalRoute.maxItems`: 64 requests in a `/v1/chat/completions/batch` array ([refused request shapes](#refused-request-shapes)) | HTTP `400`, code `batch_too_large` |

The JSON parsers recurse once per level on the request task's 512 KiB stack,
which a few KB nested a few hundred deep would exhaust, ending the process.
For the same reason a chat, batch, Responses or `/apply-template` request
whose tool-call `arguments` nest more than 64 deep or hold a NUL is HTTP `400`
once its body is decoded (`LocalChatUploadResponder.respond`). A batch's
requests are counted without being decoded (`LocalIngress.itemCount`), behind
a UTF-8 byte-order mark as without one; a comma after the last request counts
as one more.

The limits belong to the route, not to the path as the client wrote it. The
SDK router splits a path on `/` and drops its empty segments, so
`/v1/chat/completions/`, `//v1/chat/completions` and `/v1//chat/completions`
are the route `/v1/chat/completions`. `LocalRoute` reads the path the same
way, so every such spelling gets its route's limits, its handler and its
[local router](#when-this-mac-cant-take-a-request-the-local-router) hops.

A request no route was given limits for keeps the default body ceiling and the
nesting check (`LocalRoute.other`): `/v1/responses/:response_id/cancel`,
`/tokenize`, `/detokenize`, embeddings, a route a later SDK registers, and a
path or method no route serves, which gets the router's `404` only within
them. No GET or HEAD route reads a body, and theirs is left unread; an OPTIONS
request is answered as a CORS preflight before the guard, its body unread too.
The local router takes the body of a request it may pass on from the same
guard, before it reads it (`LocalRouter.route`,
`provider-swift/Sources/ProviderCore/Server/LocalRouterResponder.swift`).

### A long prompt's progress

A long prompt takes minutes before its first token: a 255K-token prompt took 9
minutes on an M3 Ultra. While it is processed, a streamed request (chat
completions or Responses) gets an SSE comment every 5 seconds, from the moment
the engine admits the request until its first token:

```text
: prefill in progress, 254953 prompt tokens
```

OpenAI clients ignore comments; to curl and to a client that reads the stream
they say the request is still working through its prompt, and connections that
end after a silence stay open. The number is the prompt's tokens as the engine
counts them, after the chat template and with any media. Once the engine
reports how much of the prompt it has computed, the comment gives that count
instead, `: prefill <done>/<total> tokens`. Today's engines report it only when
the prompt is done, so a long prompt reads "in progress" until its first token,
which ends the comments. A prompt done within 5 seconds gets none. The local
router and a pair member's relay pass them on unchanged. On a pair's own API
(`darkbloom cluster local`) the comment takes the place of the leader's 500 ms
keep-alive probe every 5 seconds, on the probes' own clock (`LocalPrefillProgress`,
`provider-swift/Sources/ProviderCore/Server/LocalPrefillProgress.swift`; the
pair's writer, `DistributedHTTPEventStream`).

On a two-Mac pair, which prefills one prompt at a time, your request has no
first-token allowance: a short request sent while another request's long prompt
is prefilling, or the first request after a long idle, waits for its first token
(with these comments when streamed) and is served: after the pair's lane queue
and the memory wait, only its request deadline bounds it. Darkbloom requests,
including yours that reach the pair through Darkbloom (`my-macs` or
`my-macs-first`, or a `self_route_only` key), keep the pair's allowance
([time budgets](./two-mac-cluster.md); `DARKBLOOM_LOCAL_FIRST_TOKEN_WAIT=0`
restores it for local requests).

Each streamed request has one timer, from its first frame to its first token,
and nothing runs per token. A client that leaves, or a connection that closes
while a frame is written, ends the timer at once. A request that isn't streamed gets nothing until its
answer, as HTTP has no interim bytes: give such a client a timeout of minutes
for a long prompt (the OpenAI SDKs wait 10 minutes by default), or stream.
Before the engine admits a request (on a pair, accepts it), nothing is sent
either, not even the headers: while the model loads for it, while it waits for
a pair's lane, while its prompt is tokenized, and, on one Mac, while it waits
in the engine's queue for memory or room. That queue wait has no end of its
own: one Mac prefills one prompt at a time, so behind another request's long
prompt a request can see no bytes for minutes (a 187K-token prompt took about a
minute on an M5 Ultra with Qwen3.5-9B). One the engine admits at once gets its
headers within a few milliseconds. A client that limits how long it waits for
headers must allow a cold model load and, on a busy Mac, that wait, or send
`X-Darkbloom-Max-Wait: <seconds>` to get the busy 503 at that bound instead.

### Limits that depend on whose request it is

Your own request on the local API gets a different limit from a Darkbloom
request in five places: it waits for memory instead of a refusal at once; one
the engine queued and could not admit is submitted again; on a two-Mac pair
it has no first-token allowance, runs for up to the protocol's hour, and is
held to what the pair serves its owner. One rule decides whose request it is,
and one table what each of these limits does with it
([the serving route and its policy table](../architecture/inference.md#the-serving-route-and-its-policy-table)).

Three limits do not make that difference today:

- A request with images or video that the media memory gate cannot hold now
  is refused at once, yours too: HTTP `503` without `Retry-After`. The memory
  wait above covers the engine's memory, not this gate.
- On a pair, a request waiting for a lane is refused with `503` at the queue's
  ceiling, which is counted from the setup's request timeout even though your
  requests ahead of it may each run for the hour.
- Nemotron Super's local requests never wait for memory, and wait for a busy
  slot at most 1 second (a media request at most 3) before `429`.

### Reasoning effort

Every model this Mac serves that reasons takes each effort your tool sends,
as `reasoning_effort` or `reasoning: {"effort": …}` (Responses:
`reasoning.effort`): `none`, `minimal`, `low`, `medium`, `high`, `xhigh` or
`max`. The model gets the nearest of its own levels, the higher one between
two; `minimal` is its lowest and `max` its highest; `none` switches thinking
off where it can. So Hermes's `max` and an OpenAI client's `high` on Qwen 3.8
27B reach its template as `xhigh`, its highest level. One Mac, a pair and the
[local router](#when-this-mac-cant-take-a-request-the-local-router) answer
alike. Each family's levels are in
[reasoning effort](../architecture/inference.md#reasoning-effort). A model
that doesn't reason ignores the effort. `GET /v1/models` says which models
reason: `"supported_features": ["reasoning"]` on exactly these, `[]` on the
others ([the list](#when-this-mac-cant-take-a-request-the-local-router)). Send
the effort in one field: `reasoning.effort` wins over `reasoning_effort`, and
Nemotron 3.5 Super, which reads both, refuses two that differ.

```bash
curl -s "$OPENAI_BASE_URL/chat/completions" \
  -H "Authorization: Bearer $OPENAI_API_KEY" -H "Content-Type: application/json" \
  -d '{"model":"EigenLabs/Qwen3.8-27B-4bit-mtp","reasoning_effort":"max","messages":[{"role":"user","content":"hi"}]}'
```

### Tool JSON as the model was trained on

Add `"_darkbloom_template_json": "transformers"` to a request on
`/v1/chat/completions`, or start the provider with
`DARKBLOOM_TEMPLATE_JSON=transformers` for every such request on this API, and
Qwen 3.5, 3.6 and 3.8, Ternary Bonsai 2, MiMo v2.6, GLM-5.3 and GPT-OSS read
your tool declarations and earlier tool calls as Hugging Face Transformers
renders their templates: members in the order you sent them, `", "` and `": "`
separators, non-ASCII text as written and `null` arguments kept. Without
either, they read them as before: members sorted and compact. Nemotron 3.5
Lightning takes the order; Gemma 4 and Nemotron 3.5 Super already read them as
Transformers does, and Inkling 2 Mini always reads your tool declarations and
earlier tool calls' arguments as you sent them. Requests with images, audio or video, batch requests and
`/v1/responses` render as before, and the variable does not change requests
the network sends your Mac. `DARKBLOOM_TEMPLATE_JSON_LEGACY=1` turns this off
([inference architecture](../architecture/inference.md#tool-json-as-transformers-renders-it)).

### Tool schemas with `$ref`

A tool declared with `$ref` / `$defs` (Pydantic models, tau2-bench's airline
tools) reads on this API as a routed request does: for Gemma 4 26B and Qwen 3.8
27B the references are inlined, or kept with their target's type, before the
schema is repaired, instead of reaching the model as strings. Large or hostile
reference graphs (long alias chains, references to non-schema values) are kept
and typed, never inlined without bound.
`DARKBLOOM_TOOLSCHEMA_REF_RESOLVE_MODELS` picks the models (`off` restores the
earlier typing); it reaches an installed service on `darkbloom start`, not
`restart` ([inference architecture](../architecture/inference.md)).

### Refused request shapes

For local engine and media failures the diagnostic on standard error contains
the failure code and bounded reason. `DARKBLOOM_DEBUG_LOCAL_ERRORS=1` adds the
HTTP status; it does not print the engine error description. This also applies
when a response schema fails to compile.

The chat routes and Responses input answer these shapes with an OpenAI error
envelope, the same on one Mac and on a [two-Mac cluster](./two-mac-cluster.md):

| Request | Answer | Source |
|---|---|---|
| On one Mac, a prompt that fills the model's context window: the context it advertises (GLM-5.3-Flash and Nemotron Super: 262,144; MiMo V2.6, Qwen4, Flint, Bonsai 9B and Diffusion Gemma: their configs'), else its model's own (Gemma 4, Qwen 3.5, 3.6 and 3.8, GPT-OSS, Nemotron Lightning) | HTTP `400`, code `context_length_exceeded`, before the engine and before any SSE header: `The prompt fills this model's context window of <N> tokens, leaving no room for an answer. Shorten the prompt or start a new conversation.` A `max_tokens` beyond what a shorter prompt leaves is cut to it instead, on every model, and the answer ends with `finish_reason: length` if it gets there | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Translation.swift` (`outputTokens(requested:promptTokens:)`); the words, which a pair refuses in too: `provider-swift/Sources/ProviderCore/Inference/Distributed/DistributedResidentExecution.swift` (`DistributedRequestRefusal.contextLengthExceededMessage`) |
| On one Mac or a pair's API, a request its memory can't start now: the whole Mac's request limit, a GLM-5.3-Flash slot's held requests, the shared KV reservation of a contiguous slot, the engine's own admission of a paged slot (the automatic backend; it refuses one that can never fit and queues the rest), or a pair's memory gate | A request the memory would hold with nothing else running waits for the requests already running, in arrival order behind your other waiting requests, and starts as soon as one of them gives its memory back, as long as that takes, unless a bound is named: yours for every request (`DARKBLOOM_LOCAL_MEMORY_WAIT_SECONDS`, whole seconds; `0` refuses at once; `darkbloom start` passes it to the launchd provider) or the request's own (`X-Darkbloom-Max-Wait: <seconds>`; `0` refuses it at once), the shorter of the two. A client that goes away ends its wait. A pair's first-token allowance starts after the wait. A request the local router would pass on (another of your Macs serves the model with `my-macs`, or `my-macs-first` reaches the network) waits nowhere and is passed on at once. With me first on, a waiting request asks Darkbloom work still queued to give way, as one waiting in the engine's queue does; with me first off, Darkbloom requests are not ordered behind yours, and one that fits takes the memory first. Darkbloom requests never wait: they are refused at once and sent elsewhere. Nemotron Super's local requests keep their own admission and don't wait: a busy Super answers at once. A bound is checked between attempts and while the request waits in this Mac's engine queue, and one attempt on a pair can itself wait for a rank's gate, so the longest wait is the bound plus one such attempt. While it waits, a request keeps its pair lane and its local reservation of the model (a hard swap or drain waits for it). Past the wait, HTTP `503` with `Retry-After: 10` before any SSE header, streamed or not: `This Mac is at capacity. Retry when more memory is available.` Only a request larger than the memory holds with nothing else running (a paged engine's whole capacity, a GLM slot's capacity with the other models unloaded, the context a pair's memory holds idle, a shared budget that wouldn't hold it once every request reservation is released) is refused at once with `This request needs more memory than this Mac can give it, even with nothing else running. Lower max_tokens or shorten the prompt (or send less media).` A request the engine queued and then couldn't admit (its 120 s admission lease, as behind another request's prompt that takes longer to prefill, or a paged pool full through its requeues) is submitted again and waits on, streamed or not: its head waits for its admission. Past a bound it gets the busy 503 (one still in the engine's queue at the bound is taken out of it). One the engine can't fit with nothing else running gets the larger-than-memory 503 at once. A request whose logprobs ride the raw-body side channel isn't held this way: the admission lease still ends it with the busy 503. Only a request admitted and later preempted, and never admitted again, still ends a streamed answer with an error event, as does a Nemotron Super request that asks for logprobs, whose head doesn't wait (its entries are spliced as the stream is read) | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+OwnerMemoryWait.swift` (`OwnerMemoryWait`, `submittingOwnerRequest`, `OwnerMemoryRefusal`); `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift` (`submitTokenized`); `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+HeadHold.swift` (`holdHeadUntilAdmitted`); `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`CORSResponder`, `LocalMemoryRefusal`) |
| On a pair's API, a request a Mac's memory refuses while it runs: a pipeline stage's or tensor-parallel rank's running memory check, after kept prefixes (and a pipeline request's own prefix capture) gave way. Both Macs end that request alone and keep serving, in every pair mode: pipeline and tensor parallel, one request or several | One that isn't streamed: HTTP `503` with the words above. A streamed one, whose head went out when the pair accepted it: the tokens already sent, then an error chunk with `finish_reason: "error"`, `code` `request_exceeds_node_budget` and the same words, and no `[DONE]`. Through the coordinator: `503` `capacity`, `request_exceeds_node_budget` | `provider-swift/Sources/ProviderCore/Inference/Distributed/DistributedPipeExecutionOwner.swift` (`DistributedMemoryAbort`); `provider-swift/Sources/ProviderCore/Server/Distributed/DistributedHTTPEventStream.swift` (`memoryFailureFrame`); [inference architecture](../architecture/inference.md#a-pipeline-stages-memory-refusal-ends-that-request-alone) |
| On this Mac's API or a pair's, your request that reaches its overall deadline: one Mac's engine safety ceiling (a generous bound from the prompt and `max_tokens`, for a request that stopped progressing) or its legacy total wall (`DARKBLOOM_CBV2_LEGACY_REQUEST_TIMEOUT`), a pair's request deadline (an hour for your requests) | Busy, never \"Response generation failed\": before any SSE header, HTTP `503` with `Retry-After: 10`, code `capacity_busy`: `This Mac is busy: the request reached its time limit before it finished. Retry in a moment.` Once its stream has started, the tokens already sent, then its error event in those words with `code` `capacity_busy`: a chat or completions chunk with `finish_reason: \"error\"` and no `[DONE]`, or a Responses `response.failed` whose response's `error` says so. It stays this Mac's answer: the local route never passes it on. Any other engine end keeps its answer; through Darkbloom the request keeps its typed terminal | `provider-swift/Sources/ProviderCore/Server/LocalDeadlineAnswer.swift` (`LocalDeadlineOutcome`); `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`CORSResponder`); `provider-swift/Sources/ProviderCore/Server/LocalRouterResponder.swift` (`LocalRouter.answerHere`); `provider-swift/Sources/ProviderCore/Server/Distributed/DistributedHTTPEventStream.swift` (`deadlineFailureFrame`) |
| A content part whose `type` is none of `text`, `input_text`, `output_text`, `image_url`, `input_image`, `video_url`, `input_audio` (for example `input_file`, `input_video`, `refusal`) | HTTP `400` before model acquisition or SSE headers: `Content part type "<type>" is not supported. Send text, image_url, video_url or input_audio parts.` The type is shown with at most 64 of its letters, digits and `_.-:/`. Models without native audio still refuse `input_audio` | `libs/mlx-swift-lm/Libraries/MLXLMServer/Runtime/OpenAIRequestValidation.swift` (`OpenAIRequestValidationError.unsupportedContentPart`) |
| A reasoning effort that is none of `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` (for example `turbo`), on a model that reasons | HTTP `400` before the prompt renders or any KV is reserved, code `invalid_reasoning_effort`, `param` the field it came in (`reasoning_effort`, `reasoning.effort`, or GLM-5.3-Flash's `chat_template_kwargs.reasoning_effort`): `reasoning_effort must be one of: none, minimal, low, medium, high, xhigh, max.` The request may hold its model first: a cold model loads, and with Both, me first it counts as your use of the Mac. Through the coordinator the same request gets HTTP `400` `invalid inference request` | `provider-swift/Sources/ProviderCore/Inference/Prompting/ReasoningEffort.swift` (`ReasoningEffortPolicy.validate`); `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`CORSResponder`) |
| On Nemotron 3.5 Super, `reasoning_effort` and `reasoning.effort` that differ, even two names (`high` and `max`). The same effort in both, in any spelling, is served | HTTP `400` at the same point, code `invalid_reasoning_effort`, `param` `reasoning_effort, reasoning.effort`: `reasoning_effort and reasoning.effort must be the same when both are sent, one of: none, minimal, low, medium, high, xhigh, max.` Through the coordinator, HTTP `400` `invalid inference request` | `provider-swift/Sources/ProviderCore/Inference/Prompting/NemotronSuperPromptContract.swift` (`controls(body:)`); `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`CORSResponder`) |
| `response_format` `json_object`/`json_schema` whose answer stopped at `max_tokens` before it was complete (a reasoning model can spend the whole budget thinking) | HTTP `422`: `The output was cut off by max_tokens before the structured (response_format) answer was complete. Raise max_tokens or lower the reasoning effort, and retry.` Invalid JSON at a natural stop keeps its `422` with the closed internal-failure message. A grammar-constrained answer (Qwen 3.5, 3.6 and 3.8; Bonsai 2 27B and Nemotron 3.5 Lightning on one Mac when the prompt starts in the answer) is checked by the provider instead: one cut at `max_tokens` ends `finish_reason: length` with its content as generated; one that misses at a natural stop is HTTP `422` with the family's closed message, `<family> content does not satisfy the json_schema` (or `is not a single JSON value`, `json_object content must be a JSON object`), after the content already streamed. GLM-5.3-Flash validates its withheld JSON answer itself (`GLM5NextResponseFormat`) and answers a truncated one with that closed `422` | `libs/mlx-swift-lm/Libraries/MLXLMServer/Runtime/MLXOpenAIService.swift` (`MLXOpenAIServiceError.responseFormatCutOffByMaxTokens`); `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`CORSResponder`); `provider-swift/Sources/ProviderCore/Inference/Prompting/JSONAnswerFormat.swift` (`JSONAnswerOutput`); `provider-swift/Sources/ProviderCore/Inference/Prompting/GLM5NextResponseFormat.swift` (`validatedContent`) |
| A non-streamed answer the model's own output broke: a `response_format` answer that is not the requested JSON or schema (a family whose answers are not grammar-constrained, or a constrained answer's check after generation), or a second tool call under `parallel_tool_calls: false` | HTTP `422` `invalid_request_error`, code `tool_noncompliance`: `The model's answer did not match the requested response_format. Another attempt may succeed.` or `The model returned more than one tool call, but parallel_tool_calls is false. Another attempt may succeed.` It never quotes the request or the output. `DARKBLOOM_LOCAL_NONCOMPLIANCE_CODE=0` restores `Internal inference failure.` with no code | `provider-swift/Sources/ProviderCore/Server/LocalNoncomplianceRefusal.swift`; `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`CORSResponder`) |
| A Gemma 4 text request with a declared tool whose `parameters` the chat template cannot render (more than 100,000 schema nodes, with a malformed `type`) | HTTP `422` `Tool schema not supported: …`, code `tool_schema_unsupported`, `param` `tools`, before generation |
| GLM-5.3-Flash with images or video and a required or named `tool_choice` on any Mac, or `response_format` `json_object`/`json_schema` on a cluster pair | HTTP `400` `Invalid inference request.` (failure code `invalid_request`) before any media decode: only the text path withholds and validates a forced call, and a pair's media routes withhold neither. One Mac serves `json_object`/`json_schema` with images or video as on text: reasoning on its own channel, the answer withheld and validated (`422` when it isn't the JSON asked for). Hidden reasoning (`reasoning.exclude: true`, `include_reasoning: false`, `thinking.display: "omitted"`) is served with media too, its reasoning withheld | `provider-swift/Sources/ProviderCore/Inference/Engine/Scheduler/MultiModelBatchSchedulerEngine.swift` (`prepareCompletion`); `provider-swift/Sources/ProviderCore/Inference/Prompting/GLM5NextPromptPolicy.swift` (`withholdsOutput`, `withholdsReasoning`) |
| An image or video the model's processor refuses: for Qwen 3.5 and 3.8 a side below `patch_size × merge_size` (32 pixels) or an aspect ratio above 200:1, which it does not upscale; for Qwen4 an aspect ratio above 200:1; a video without a decodable track, or for a model build that takes none; more images or videos than the processor takes; a prompt whose image or video placeholders do not pair with its media, such as a placeholder token written in the message text | HTTP `400` `Invalid media input.` (failure code `invalid_media`), before the vision tower or any native reservation, never the retryable `503` | `provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VisionPrefill.swift` (`clientFault(for:)`) |
| A video whose reader fails on GLM 5.3, MiMo V2.6, Qwen 3.5 to 4 or Nemotron Super after its metadata checks passed, or whose audio track's reader fails on MiMo V2.6 | The provider decodes the track once more with a new reader. If that succeeds, the request is served. If it fails again with a code of the Mac itself (decoder, hardware, memory, disk, file handles or interruption), HTTP `503` (failure code `capacity`, error reason `media_memory_unavailable`), which a coordinator retries on another provider; any other second failure is HTTP `400` `Invalid media input.` (failure code `invalid_media`). Each failed pass, except on Qwen 3.5 and 3.8, logs a WARN `engine_health` event, `video_reader_failed` or `audio_reader_failed`, with the reader status and error codes only | `libs/mlx-swift-lm/Libraries/MLXLMCommon/VideoReaderFailure.swift` (`VideoReaderRetry`); `provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VisionPrefill.swift` (`clientFault(for:)`); `provider-swift/Sources/ProviderCore/Inference/Vision/MiMo/MiMoV26EncodedMediaIngress.swift` (`outwardFailure`); `provider-swift/Sources/ProviderCore/Server/NemotronSuperLocalImageHTTP.swift` (`SuperHTTPErrors.map`) |
| A Nemotron Super video whose decoding outlasts its decode allowance (5 s, then 2 ms a frame and 4 ns a coded pixel, at most 120 s of wall time waiting on the decoder), as on a slow or loaded Mac | HTTP `503` (failure code `capacity`, error reason `media_memory_unavailable`), which a coordinator retries on another provider. The video's own limits (coded frame size, frame grid, source frames, control markers, decoded pixels) are HTTP `400` `Media input is too large.` (failure code `media_too_large`; the coordinator answers 413) | `provider-swift/Sources/ProviderCore/Inference/Vision/NemotronSuperVideoDecode.swift` (`decodeAllowance`); `provider-swift/Sources/ProviderCore/Server/NemotronSuperLocalImageHTTP.swift` (`SuperHTTPErrors.map`) |
| A `/v1/chat/completions/batch` array of more than 64 requests. A batch's requests run one after another and its answer waits for the last, so its count is bounded as well as its body | HTTP `400`, code `batch_too_large`, after the body is read and before its requests are decoded (the array's items are counted first) or any model is acquired: `batch exceeds the 64-request local endpoint limit`. Send the rest as further batches | `provider-swift/Sources/ProviderCore/Server/LocalChatUploadResponder.swift` (`localInferenceMaxBatchRequests`, `respond`); `provider-swift/Sources/ProviderCore/Server/LocalIngress.swift` (`LocalIngress.admit`, `itemCount`) |
| While the provider serves under the [Qwen4-35B-A3B shipping profile](../reference/configuration.md#qwen4-35b-a3b-shipping-profile), a model it lists other than the one it started for (a model it does not list is not found) | HTTP `503` before any eviction, load or SSE header, code `model_load_refused_profile`, with the refusal's words: the model, the profile, the keys it set (never their values) and the `darkbloom start --model ...` that serves it | `provider-swift/Sources/ProviderCore/Config/ShippingProfileLoadRefusal.swift` (`ShippingProfileLoadRefusal`); `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`CORSResponder`) |

For GLM sharing a Mac with other models, a request larger than its current share but small enough for GLM alone waits for the grant to grow. By default this wait lasts up to 120 seconds; an explicit memory-wait setting or request header sets its limit instead. Finishing generation on the other model does not itself unload its weights. `DARKBLOOM_GLM_SHARED_GRANT_WAIT=0` (or `false`, `no`, `off`; `darkbloom start` passes it to the launchd provider) turns this off: such a request is refused at once with the larger-than-memory words, and the busy 503 reads `This Mac is at capacity: requests already running are using the memory this request needs. Retry in a moment, when they finish.`, both as in 0.10.17.

## Responses continuation and retention

Send a stored response's string `id` as `previous_response_id` on the next
Responses POST. Send only the new input; the provider prepends the stored input
and assistant output. Supply the new request's instructions and tool settings
again: previous top-level instructions and settings are not inherited. Keep
your own history if a conversation must survive eviction or an application
restart (`provider-swift/Sources/ProviderCore/Server/LocalResponseConversation.swift`,
`prepare`, `conversation`).

| Behavior | Local contract | Source |
|---|---|---|
| Input limit | Responses POST bodies use `min(maxUploadBytes, 2 * 1024 * 1024)`; the larger Chat upload cap does not apply. A continuation's stored history and its body together must fit `maxUploadBytes` (32 MiB), counted as serialized bytes before the history is parsed or joined to the body; past it, JSON HTTP `413`, code `continuation_too_large`, before model acquisition or SSE setup. Reconstructed history still passes ordinary token/context admission. | `provider-swift/Sources/ProviderCore/Server/LocalChatUploadResponder.swift` (`respond`); `LocalResponseConversation.prepare` |
| Continuation ID | Omitted or JSON `null` starts without prior history. Non-null non-string values, empty/unknown IDs, evicted IDs and IDs whose history was too large to keep return JSON HTTP `400`, code `previous_response_not_found`, before model acquisition or SSE setup. | `LocalResponseConversation.prepare`; `LocalChatUploadResponder.respond` |
| Saved history | Input plus one assistant turn containing answer, reasoning and tool calls; tool-result `call_id` is preserved. A streamed completed/incomplete response is recorded before its terminal frame is forwarded; a failed frame is not recorded. | `LocalResponseConversation.conversation`, `finalResponse`; `provider-swift/Sources/ProviderCore/Server/LocalResponseConversationStore.swift` (`record`, `recording`) |
| Continuation lifetime | One history store per local application. Defaults are `maxResponses = 256`, `maxBytes = 64 * 1024 * 1024` and `maxEntryBytes = localInferenceMaxUploadBytes` (32 MiB, the largest body the local API takes), measured as retained serialized histories including inline media. Reads refresh recency; oldest entries are evicted. A history larger than `maxEntryBytes` (or the byte cap) is not saved and evicts nothing: it is larger than any request body the local API takes, and each continuation parses its history and serializes it again before admission. Continuing it returns `previous_response_not_found`. This is not a total process-memory bound. | `LocalResponseConversationStore.init`, `conversation`, `save`; `provider-swift/Sources/ProviderCore/Server/LocalInferenceHTTP.swift` (`makeLocalInferenceApplication`) |
| Retrieval lifetime | GET reads a separate application-shared SDK object store. It has no matching count/byte eviction or TTL; objects remain in memory for that store's lifetime. A successful GET does not imply the ID is still available for continuation, and GET does not refresh history recency. Neither store is persistent. | `libs/mlx-swift-lm/Libraries/MLXLMServer/Runtime/InMemoryResponseStore.swift` (`save`, `get`); `makeLocalInferenceApplication` |
| Storage opt-out | `store: false` suppresses both new saves. It can still read an available previous history; it does not delete an older response. | `LocalChatUploadResponder.respond`; `libs/mlx-swift-lm/Libraries/MLXLMServer/Runtime/MLXOpenAIService.swift` (`createResponse`, `streamResponseFrames`) |

If continuation returns `previous_response_not_found`, resend the conversation
you retained as explicit input without the expired ID. GET may still retrieve
the old response object. See [reasoning state](../architecture/inference.md#collected-and-streaming-reasoning-state)
for parser selection and incomplete thinking, and the
[regression recipe](../developer/test.md#local-responses-and-reasoning-regressions)
for isolated helper/router checks.

Flint (`model_type: flint`) reads the same reasoning controls on Chat
Completions and Responses. Effort values and thinking switches are accepted
with no effect; `reasoning.exclude: true`, `include_reasoning: false` or
`reasoning.enabled: false` omit reasoning from the response while its tokens
are still counted. `stop` and JSON `response_format` apply to the answer after
reasoning. See [Native Flint](../architecture/inference.md#native-flint).

## Verify

```bash
darkbloom local
BASE=$(darkbloom local --json | jq -r .base_url)    # http://127.0.0.1:<port>/v1
curl -s "${BASE%/v1}/health"
curl -s "$BASE/models" -H "Authorization: Bearer $(darkbloom local --json | jq -r .api_key)"
```

`darkbloom status` says how this Mac serves, for both choices
(`Serving: only you, on this Mac …` or `Serving: Darkbloom and you, me first …`),
from the running provider's `~/.darkbloom/daemon-state.json`, which Only me
writes too (`StandaloneServer.startLifecycleControl`). Under it, `Answers in
progress` lists each answer the models are writing, both ways: Only me's
server samples its resident models every 2 s into that file
(`StandaloneServer.runningRequestsForState`), and `darkbloom status --json`
prints the same list. A pair that serves only on its local API (`darkbloom
cluster local`) doesn't list them yet.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `--local and --local-endpoint are mutually exclusive` | Use one flag |
| `401 Unauthorized` | Send `Authorization: Bearer $(cat ~/.darkbloom/local_token)`; the token in `local.json` is authoritative |
| `413` on a chat request with images | Body above `localInferenceMaxUploadBytes`; downscale or send fewer images |
| `darkbloom local` says no server is running but a process is listening | The listener is not a Darkbloom server (foreign process on the port) or a stale `local.json` was cleaned; restart with a free port |
| ``the local API isn't up: port 8001 is in use (`darkbloom start --port 8002`)`` (`status`, `local`) | Another program listens on this Mac's local API port. Free it and run `darkbloom restart`, or run the command it names: the new port is saved, and the start names each tool still set up for the old one: `darkbloom --opencode` or `--hermes` points it at the new one |
| Model not in `/v1/models` | Only models with an engine-v2 adapter are advertised; `darkbloom models list` |
| A request the engine or the media check fails leaves only `local API: request failed: …` in the log | That line names the failure's code and kind, never its text. `DARKBLOOM_DEBUG_LOCAL_ERRORS=1` in the server's environment adds up to 400 characters of the error's text on the next line (`CORSResponder` in `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift`). The installed service does not receive the variable, so it applies to a server started from a terminal; every build reads it ([developer switches](../reference/configuration.md#build-posture-and-developer-switches)) |
| Endpoint unreachable from another machine | Default bind is loopback; `--bind 0.0.0.0` and open the port, then set a reverse proxy with TLS |
| A DevNet build (`darkbloom-dev`) fails a request for a model it hasn't loaded with ``The production Darkbloom on this Mac holds this Mac's GPU: … no model of this build loads here until production stops serving`` | The production app serves on this Mac, and two models don't fit one Mac's memory: a DevNet build refuses each cold load at its start, before any eviction, weight hash or reservation (`StandaloneServer.ensureModelLoaded`, `ClusterGPUHold.productionServesHere`). A model it loaded before production started keeps serving. Retry once production stops serving here; production's own build never refuses this way |

## Nemotron Super

With Both, me first, chat completions for `nvidia-nemotron-3.5-super` load the
managed slot through the ordinary local acquisition and run on its owner
(`provider-swift/Sources/ProviderCore/Server/NemotronSuperLocalEndpointEngine.swift`):
the controls in the table below apply, prefix reuse uses one partition per
local API (text checkpoints are complete SSD checkpoints by default; an
image turn reuses only with the resident bank, `DARKBLOOM_PREFIX_CACHE_MEMORY=1`,
and only checkpoints of the same images at the same positions), a text
response's `usage.prompt_tokens_details.cached_tokens` counts the prompt tokens
it restored, and inline images are served as described below, target-only on
the default speculating owner. Other routes for that id
(`/v1/completions`, `/v1/responses`) are refused; the generic engine never
serves Super. Only me (`darkbloom start --local`) does not list it.

To a client that streams (the body's own `stream: true`), Super's tool calls
(`auto`, `required`, named) leave as they are generated: the name, then
argument fragments, as on the other models
([streamed tool calls](../architecture/inference.md#streamed-auto-tool-calls)).
A tool frame that does not parse is refused, streamed or not, before its text
leaves. An answer that stops at `max_tokens` (`finish_reason: length`) leaves a
call it cut open, unfinished, instead of refusing it. A client that does not
stream gets whole calls, as before
(`provider-swift/Sources/ProviderCore/Server/NemotronSuperLocalImageHTTP.swift`,
`provider-swift/Sources/ProviderCore/Inference/Streaming/NemotronSuperLocalOutput.swift`).

### Experimental Nemotron Super owner fixtures

The optional `NemotronSuperLocalImageHTTP` owner hook in
`provider-swift/Sources/ProviderCore/Server/NemotronSuperLocalImageHTTP.swift`
uses the existing local authentication, body limits, JSON/SSE framing and
request-cancellation scope. Its default is absent; only the qualification
runner installs it as a hook, and it does not advertise a new model. When installed it serves
every chat request for the Super model ID: text on the owner's text binding with
its own tokenizer, and bounded inline images on the owner's image binding:
inline base64 URIs under any image media type (`data:image/png;base64,`,
`data:image/jpg;base64,` and the like, in any case) whose content, not the
label, selects PNG, JPEG, WebP, GIF (frame 0) or BMP (see the
[image format reference](../reference/nemotron-super-image-formats.md)), or one
`data:video/mp4;base64,` or `data:video/quicktime;base64,` video as the only
media of the request ([managed slot](../architecture/inference.md#managed-nemotron-super-slot)).
Image prompts carry the reference `<img>`, one `<image>` per visual feature,
`</img>` span for each image; a video carries one per tubelet behind its
frame-timestamp label.

An eligible Super answer (text, image or video) that repeats one block verbatim is stopped by the loop guard when
the repetition is detected, no earlier than 4,096 generated tokens, and ends as `length`
([loop guard](../architecture/inference.md#loop-guard), with its thresholds and exclusions). With the default
settings, an answer stopped inside its reasoning can end with reasoning and no answer content.

| Request control | Hook behavior |
|---|---|
| `enable_thinking` absent or `true` | Template default; `reasoning_content` streams until `</think>` |
| `enable_thinking: false` | All output is `content`, including literal markers |
| `chat_template_kwargs.force_nonempty_content` | Unterminated reasoning becomes `content`: moved in a complete response; a stream sends it as reasoning, then repeats it as `content` at the end |
| `tools`, `tool_choice`, `parallel_tool_calls` (text, image or video) | `<tool_call>` frames become validated `tool_calls` (with `parallel_tool_calls: false`, the first one only); violations return 422, or end a stream with an error event |
| `response_format` `json_object`/`json_schema` (text, image or video) | Content is withheld and validated; invalid JSON returns 422, or ends a stream with an error event. With `tools`, calls return as `tool_calls` and only an answer without calls must be JSON |
| `logprobs: true`, `top_logprobs` 0 to 20 (text, image or video) | `choices[0].logprobs.content`, streamed and complete: one entry per generated token in generation order, covering reasoning, answer and tool-call tokens (as vLLM and SGLang return them), each with at least one alternative. Joined, the entry tokens spell the reasoning, the `</think>` marker and then the answer, not the answer alone. Reasoning chunks carry their tokens' entries, and a response that ends while reasoning still carries them. A complete response carries the stream's entries. Tool-call tokens lack entries only in the rare case that nothing follows the call. The provider reads the logprobs request specification only when `logprobs: true` is a JSON boolean. The request does not speculate; others keep speculating ([logprob rows](../architecture/inference.md#nemotron-super-logprobs)) |
| Contradictory controls, `top_logprobs` outside 0 to 20, `logit_bias`, `min_p` other than 0, `n > 1`, `prompt_cache_key` (text, image or video) | 400 `Invalid inference request.` before generation |
| No owner slot or compatible media row is available | 429 before prompt rendering or any response starts, unless admission opens during an allowed wait. The managed slot serves up to 8 requests at once (fewer where its memory fit halves that, or as `engine_v2_max_concurrent` sets); this hook serves one unless `DARKBLOOM_NEMOTRON_SUPER_MAX_CONCURRENT` raises it. By default either serves two media rows at once when the owner serves at least three requests (`DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_IMAGES`; an off word restores one image or video at a time). An image request or a request whose only media is one video takes one row (`DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_VIDEO`; an off word makes video exclusive with other media). Frame decoding and vision encoding are serial; answer decoding can overlap. A request can wait up to 1 s for cleanup once the answers ahead of it have ended (`NemotronSuperServingPolicy.finishingWait`). A media request can also wait up to 3 s behind streaming media while a slot remains available for text (`NemotronSuperServingPolicy.stackedMediaWait`). One request waits at a time for admission without reserving memory. Text does not wait behind an answer still being generated |
| An admitted media row waits for the preparation lane behind a cancelled video's outstanding frame read | 429 before native preparation if that read keeps the lane past `NemotronSuperServingPolicy.videoReaderDrainWait`. Unlike an admission waiter, the admitted row reserves its full charge before waiting for the lane and, if it proceeds, holds it through native settlement. The refused row's reservations are released; the cancelled video keeps the lane and its charges until its queued reads return ([managed slot](../architecture/inference.md#managed-nemotron-super-slot)) |
| Image input while speculation is installed | Served target-only: no speculation for that request, while text keeps speculating |
| A coordinator request (text, image or video) whose first content the owner's own measured pace cannot deliver before its forwarded `first_content_budget_ms` | `inference_error` with reason `deadline_unreachable`; the coordinator re-routes to another Mac within the same budget. The owner checks after prompt rendering, before the media reservation, tower or prefill. If an admitted media row waited for the preparation lane, the owner checks again after acquisition and before native preparation. Either refusal releases the request's reservations. The pace comes only from this owner's recent coordinator requests of the same kind (text, images or a video) that ran alone; without such evidence nothing is refused. A local or own-machine request carries no budget and is never refused this way. An off word in `DARKBLOOM_NEMOTRON_SUPER_FIRST_CONTENT_REFUSAL` disables this check ([first-content refusal](../architecture/inference.md#managed-nemotron-super-slot)) |
| Image or video whose media reservation does not fit the shared budget | 503 before image or frame decoding; nothing stays reserved |
| Visual tokens or an image or video prompt beyond the context, or text, a tool declaration or a response format that names `<image>` or `<video>` | 400 `Invalid inference request.` before decoding; nothing stays reserved |
| A media request body above `localInferenceMaxUploadBytes` | 413 from the chat route; the owner's own 40 MiB bound (`NemotronSuperServingPolicy.maximumEncodedBodyBytes`) is above it |
| A second video, a video with images, another container, a codec other than H.264 or HEVC, an image label or encoding outside the image format reference, an extreme aspect ratio, audio, more than 16 images | 400 `Media input is not supported.` (failure code `unsupported_media`; the coordinator answers 415) |
| An image above its byte, pixel or resize limit, frames of more than 8,847,360 pixels (`4096 * 2160`, in any shape), more decoded pixels than `NemotronSuperVideoDecode.maximumDecodedPixels` | 400 `Media input is too large.` (failure code `media_too_large`; the coordinator answers 413) |
| An undecodable movie or a corrupt image | 400 `Invalid media input.` (failure code `invalid_media`) |

Image and video requests take the text route's request plan, so they serve the
same tools, tool choice, response format and settings, and refuse the same
controls. The host calls the hook's `drain()` before the
owner's `closeAfterDrain()`. This is not full image support or full-checkpoint
serving qualification.

The [portable component harness](../../scripts/nemotron-qualification/README.md)
exercises this hook on isolated loopback endpoints. Admission/reservation
calibration and full-checkpoint throughput remain separate gates. Cancellation
must retain media/KV and response ownership until native terminal retirement.

## Related

- [Use your Mac yourself, first](./local-first.md) — Only me, Darkbloom network
  or Both, me first, and OpenCode or Hermes on this API.
- [Self-route](./self-route.md) — route your *fleet* requests to your own
  provider through the coordinator instead of a local socket; the local router
  uses it when this Mac can't take a request.
- [CLI reference](./cli-reference.md) — `start`, `local` flags and paths.
- [Beta features](./beta-features.md) — MTP and paged KV apply to local serving too.
- [`reference/configuration.md`](../reference/configuration.md) — media limits and engine variables.

## Graceful drain

After local admission closes for shutdown, a new POST receives HTTP `503`
with a structured capacity response (`invalid_request_error`) from `LocalDisconnectResponder`.
A pair's API answers its own typed `503` instead (`pair_api_unavailable`,
`Retry-After: 10`, [above](#a-pairs-leader-beside-darkbloom)), and a POST
without its key the `401`. CORS headers remain present. Health checks and
preflight requests still work, and already admitted responses retain their
existing owner. Retry a rejected request after the provider is serving again.


### Queued cluster requests during a mode change

A cluster host configured for automatic batch replacement keeps the same authenticated local API while changing native modes for queued demand. Running requests finish on their existing workers. Requests still waiting keep their place, cancellation state and original queue wait limit while the old workers release and the replacement loads. A disconnected or expired request is not admitted after loading finishes. Diagnostics report the temporary reconfiguration as not ready; the bounded request queue remains available.

If a short burst drains before planning finishes, the host may retain the metadata-only proposal for up to 30 seconds. It uses that proposal only when fresh requests wait in the same serving generation; an idle endpoint does not reload. The planner considers the largest independently priced capacity first, and the deferred load still checks current memory after both previous workers release. Request cancellation and the original queue wait limit remain unchanged.

The replacement must preserve the exact model and request limits and must fit both Macs. If a wider mode cannot start, a fresh previous-mode session may be restored after the failed replacement releases. Missing release proof stops the transition; it is never treated as free memory. The HTTP API gains no mode-selection parameter or credential change from this mechanism.

### A pair's leader beside Darkbloom

The member that hosts a pair's slot while the pair serves through Darkbloom
(the coordinator-paired part on the plan's rank 0 Mac) can run this local API
too. It serves the published slot through the slot's own bridge and lanes, so
local and Darkbloom requests share one engine: no second process, engine or
copy of the stream (`provider-swift/Sources/ProviderCore/ProviderLoop+ClusterPairLocal.swift`,
`acquireClusterPairForLocal`). `darkbloom cluster` starts it when you choose
**Both, me first** for the pair
([Both, me first](./two-mac-cluster.md#both-me-first-the-pairs-own-api-beside-darkbloom)):
the cluster service adds `--local-endpoint --port <port> --bind <address>` to
that part's `darkbloom start --foreground --cluster-member`, which takes that
Mac's own key and the pair's. The port is that Mac's own saved `[local] port`,
as for every local API on it (`LocalAPIPort`, [above](#steps)). Every
other member's part runs none. With the API on every address, each other Mac's
cluster service passes that Mac's own port, its own `[local] port`, to it
(`ClusterLocalRelay`, as for **Only me**), swapping that Mac's own key for the
pair's, so tools on each Mac of the pair use their own Mac's address and key.
While Darkbloom doesn't have the pair, the API answers on its Mac only, and the
other Macs pass nothing on.

| Case | Answer | Source |
|---|---|---|
| A member that does not host the slot, or a local API without a key | The member refuses to start (`ClusterMemberControlError.incompatibleConfiguration`), as before | `ProviderLoop.prepareClusterMemberControl`, `admitsClusterPairLocalAPI` |
| The pair is not serving (forming, re-forming, retired) | HTTP `503` at once, `code` `pair_api_unavailable`, `Retry-After: 10`: ``The pair's API takes no requests right now: the pair is starting or stopping. Requests resume when it serves, or run `darkbloom stop`, then `darkbloom start --solo`, to serve this Mac alone (`darkbloom start --solo` by itself is refused while this Mac's part of the pair holds its serving lock: up to 15 minutes after the other Mac last answered over the cable).`` (words true on every Mac of the pair, and through the other Mac's port), to a request with either key; one without gets the `401`. Never held: the API's gate reads whether the pair takes requests without waiting for anything else, and the router passes the `503` on as any of this Mac's. `darkbloom cluster local` answers the same | `LocalPairGateResponder`, `ClusterPairAPIRefusal`, `ProviderLoop.clusterPairNotServing` |
| A model the pair does not serve | HTTP `404` | `acquireClusterPairForLocal` |
| Every lane busy | Waits in arrival order with at most `DARKBLOOM_CLUSTER_QUEUE_WAITING` (default `64`) others; `429` when the queue is full; `503` after waiting longer than `requestTimeout * ((waiting + lanes) / lanes)` (`DistributedRequestQueue.Limits.waitCeiling`); a cancelled request or a reset connection leaves the queue at once, a connection closed normally only at its turn (below) | `ClusterPairLocalLanes` |
| The pair's warm-up request is running | That `503` at once: the gate opens with admission | `ProviderLoop.publishClusterPairSlot` |
| A stop or an update drain | New requests get that `503` at once at the API's door (one without a key its `401`), waiting ones too; running ones finish before the slot retires | `LocalDisconnectResponder`, `ProviderLoop.beginServingDrain` |
| A lost rank | Waiting requests get that `503`; running ones end with their terminal | `ProviderLoop.retireClusterPairSlot` |
| A request on another Mac's port while this Mac can't be reached (unplugged, asleep) | `503` at once, `{"error":{"code":"pair_mac_unreachable","message":"Your pair's other Mac (…) isn't reachable; this Mac relays to it. Requests resume when it's back, or run `darkbloom stop`, then `darkbloom start --solo`, to serve this Mac alone (`darkbloom start --solo` by itself is refused while this Mac's part of the pair holds its serving lock: up to 15 minutes after the other Mac last answered over the cable).","type":"server_error"}}`, `Retry-After: 10`, to a request with that Mac's own key or the pair's; the same without the name to one with another key in the local key format, such as this Mac's own, which that Mac can't judge. Any other gets this API's own `401`, as if it had reached it, and a liveness check or a CORS preflight, which need no key, the `503` with no names, chip, memory or commands. Relaying resumes once this Mac answers over the cable again; this Mac is away after 12 s without an answer there, and until then the same `503` comes within 3 s. Never a connection that just closes | `ClusterLocalRelay.pass`, `ClusterLocalRelay.Refusals`, `ClusterLocalRelay.Caller`, `ClusterService.relayAway` |
| A request on another Mac's port while this API doesn't listen (its part starting again) | `503` with `code` `pair_api_unavailable`, ``The pair's API on your pair's other Mac (…) isn't answering yet; this Mac relays to it. Requests resume when it answers, or run …``, to the same callers the same way. That port stays up while this Mac's status says its pair's API is down for now, and its `status` says so | `ClusterLocalRelay.connect(_:within:)`, `ClusterLocalRelay.rankZeroAPIDown` |

A waiting request costs nothing: it is parked, not polled, until a local
request releases a lane, a Darkbloom request ends (the capacity refresh that
follows it), admission opens, a drain begins or the slot retires. A request
that finds a lane free and nobody waiting takes it at once. Darkbloom requests
never wait for this queue, and their path through the pair is unchanged.

A client that closes its connection normally while it waits, as curl and
URLSession do when they give up, keeps its place in the queue until its turn,
then reaches the pair, the same as on `darkbloom cluster local`. Only a
cancelled request or a reset connection frees the place at once. The close is
noticed at the request's first write, which ends the request and frees its
lane: that bounds the waste to its turn, up to its first write. A stream
writes as its answer starts; an answer sent whole is written when it is done
(`provider-swift/Sources/ProviderCore/Server/LocalHTTPConnectionCancellation.swift`).

Me first applies to the whole pair. From the moment one of your requests
starts waiting for a lane, the leader's heartbeat says `draining` with
`busy_reason: owner`, and the pair takes no new Darkbloom requests. Darkbloom
requests already running finish; one that races the heartbeat is refused with
the typed draining answer and goes to another Mac. Two minutes after your last
request ends (`[local] me_first_idle_minutes`), the pair takes Darkbloom
requests again. `[local] me_first = false` keeps the shared serving above. The
other members don't change, and the pair keeps its session and its loaded
model ([owner pause](../architecture/owner-pause.md#pairs)).

While the pair is paused for you, the coordinator routes nothing to it, your
own `self` and `prefer` requests included. Its base reward depends on the
coordinator ([owner pause](../architecture/owner-pause.md#pairs)):

- On the coordinator that ships with 0.10.11
  ([darkbloom-platform#709](https://github.com/Layr-Labs/darkbloom-platform/pull/709)
  onwards), the pair keeps its base reward, as a single Mac does.
- On coordinators before #709, such as `90ee29fc0d`, which production ran with
  0.10.10, both Macs lose it for the pause plus the 2 idle minutes, counted in
  5-minute periods, whereas a single Mac keeps it.

`[local] me_first = false`, or choosing *Darkbloom network*, avoids the pause
altogether.

### Speed records of cluster requests

A cluster endpoint records how fast each request ran that computed its whole
prompt, completed and had the pair to itself, for the next plan of the pair
(`~/.darkbloom/cluster/served-speed.json` on the Mac where requests enter;
values only: no prompt, output or client identity). Each record
names the worker build each Mac served the request with, and a plan or route
uses a speed only for the build that served it, so speeds an earlier build
served no longer steer the pair's plan after an update
([served speed records](../architecture/inference.md#served-speed-records-and-worker-builds)).
Each record also says the request came through this local API (not
Darkbloom) and whether Qwen's tensor assistant decoded it; a plan for serving
through Darkbloom uses none of the local records.
The HTTP API is unchanged. Source:
`provider-swift/Sources/ProviderCore/Server/Distributed/DistributedLocalServer+Startup.swift`
and `provider-swift/Sources/ProviderCore/Inference/Distributed/Observability/DistributedPairTelemetryRecorder.swift`.

### Qwen27 image and video requests on a pair

An installed pair that explicitly reports the Qwen media contract accepts the
existing OpenAI image/video content parts through the same local API.
The provider validates the exact registered 27B configuration and resolved
processor before preparing media. A model name or vision configuration alone
does not enable the route. The native pair must independently load and report
the supported media path; selecting an unsupported mode is not repaired by
silently discarding media.

Use default processing controls. Nondefault resize/pixel settings, forced media
tool choices and JSON/schema output constraints are refused on this route.
Image/video preprocessing and transport tests do not establish full-model
answers, native concurrency or automatic TP selection; retain those separate
qualification records. The implementation is in
`provider-swift/Sources/ProviderCore/Inference/Engine/Scheduler/MultiModelBatchSchedulerEngine.swift`
and `provider-swift/Sources/ProviderCore/Inference/Distributed/Requests/DistributedQwenMediaIngress+Preparation.swift`.

For every registered Qwen TP row (9B, 27B, Qwen3.5/3.6 35B A3B), a queued-demand
replacement can select a priced TP batch or plain pipeline. The chosen mode still follows measured stage/link rates,
qualification shape gates and current memory on both Macs. The installed width
default remains one; a wider saved plan propagates through both owners to the
native ranks. This integration does not claim a full-artifact throughput result.
See [automatic cluster batching](../architecture/inference.md#automatic-local-cluster-batching).
