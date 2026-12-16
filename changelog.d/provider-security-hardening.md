### Provider security hardening

- The saved provider auth token and its issuer metadata are written through owner-only `0600` sibling files renamed into place (`AtomicFile.write`); the token is never observable with default `0644` permissions between write and chmod.
- `verifyBundleSignature` verifies Darkbloom's designated requirement (`--verify --strict -R=...`) instead of structural validity alone, so an app bundle re-signed ad-hoc or with another certificate fails the release serving gate.
- Hardened-runtime detection parses the `flags=0x...(...)` field of the `CodeDirectory` line from `codesign --display --verbose` instead of matching the substring `runtime` anywhere in its output, so an executable path containing `runtime` (or `flags=(runtime)`) no longer reports hardened runtime enabled.
- The App Attest shadow client requires canonical standard base64 for the 32-byte session and endpoint key and a lowercase-hex 64-character account scope, matching the App Attest worker's validation.
