### Provider startup security

- Release network serving requires a verified app on the internal disk, a readable sandbox check, and a native Metal device with capture disabled.
- Handled fatal crashes exit with a fixed local marker. Doctor skips credential reads when startup hardening could not be confirmed.
- The App Attest record and router account key use the current Keychain epoch, with migration from older storage on read.
- Release network serving keeps Qwen4 PLE weights in RAM.
- Release builds ignore `DARKBLOOM_QWEN4_PLE_RESIDENCY` and `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD`: a serving start removes them and the service never receives them. Because the residency now pinned at network start enters the prefix-cache fingerprint, expect one SSD prefix-cache miss per existing entry after the upgrade.
- `DARKBLOOM_ADDON_SOCKET` is honoured only in debug builds.
