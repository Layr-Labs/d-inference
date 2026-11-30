### Harden release debug environment variables and `--no-auth` local API

- Ignore debug-only local error logging (`DARKBLOOM_DEBUG_LOCAL_ERRORS`) and desktop attach-only mode (`DARKBLOOM_DESKTOP_ATTACH_ONLY`) in release binaries.
- Ignore ambient test-only SSD prefix-cache environment variables (`DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL`, `DARKBLOOM_PREFIX_CACHE_TEST_ROOT`, `DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY`) on production serving paths in release binaries; explicit in-process benchmark/qualification environments and builds compiled with `DARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV` continue to work.
- Require a loopback `--bind` address (`127.0.0.1`, `::1`, or `localhost`) when running the local inference API with `--no-auth`; authenticated LAN and tailnet binds remain unchanged.
- Omit wildcard `Access-Control-Allow-Origin: *` and permissive `OPTIONS` CORS preflight headers under `--no-auth`, and reject non-loopback `Host` headers, non-loopback `Origin` headers, and `Sec-Fetch-Site: cross-site` requests with HTTP `403` to block DNS rebinding and cross-origin browser abuse.
- **Upgrade note:** Existing unified-mode (`--local-endpoint`) services configured with `--no-auth` on a non-loopback bind (such as `0.0.0.0`) keep Darkbloom network serving online after updating while refusing only the local HTTP API until `--no-auth` is removed or `--bind` is switched to loopback.
