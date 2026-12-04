### Coordinator certificate pin enforced in release builds

- Release builds now refuse a coordinator connection unless its certificate
  chains, through signatures the provider verifies in its own process, to one of
  the pinned certificate authorities (Let's Encrypt's ISRG roots, with Sectigo's
  roots as a backup) and the host is the build's coordinator. This covers the
  WebSocket and every coordinator HTTP call, the release check included. A root
  added to the Mac's trust settings or a TLS-inspecting proxy no longer
  satisfies it. Debug builds log the difference and continue, as before.
- `darkbloom status` and `darkbloom doctor` say when the coordinator's
  certificate was refused and why, and `doctor` adds a `coordinator certificate`
  row.
