### Sandbox setup verifies the add-on release natively before installing

- `darkbloom sandbox setup` no longer downloads and runs the service's
  `install.sh`. It fetches the add-on release's signed manifest
  (`/v1/addon/install`, else `/v1/addon/release`) and verifies its Ed25519
  signature under the add-on release keys the CLI pins, the release's version
  (1.3.8 or later, never older than the add-on installed here), the archive's
  size and SHA-256 before unpacking it, and the app's Developer ID signature
  and code directory hash. Only then does it run the app's own installer,
  `darkbloom-sandbox install --manifest <manifest> --server <server>`, for
  the plan and the install.
- A release that fails a check runs nothing, and setup says which check
  failed. A build that pins no release key refuses setup.
- Setup no longer supports installers from before add-on 1.3.8: one without
  progress events, plan mode or `--disk`.
