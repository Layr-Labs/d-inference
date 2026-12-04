### Coordinator request signatures on ordinary requests

- A provider build that pins a coordinator request-signing key now checks the coordinator's signature (`signed_request`, a JWS with Ed25519) on every ordinary request, not only on blind requests. A signed request is served only if its signature verifies for this Mac, is fresh, and names the model the request asks for; it is then served with the values the coordinator signed, and only once. A request the provider refuses is answered with `signature_refused` and the reason, and the coordinator retries it elsewhere.
- Each environment's build decides whether a request without a signature is refused. No build pins a key or requires a signature yet, so this release serves requests as before.
- The provider no longer reads the coordinator's earlier signature format (`coordinator_signature`), which coordinators no longer send.
