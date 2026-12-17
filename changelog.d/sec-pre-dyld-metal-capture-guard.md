### Provider startup security

- Release network serving requires a verified app on the internal disk, a readable sandbox check, and a native Metal device with capture disabled.
- Handled fatal crashes exit with a fixed local marker. Doctor skips credential reads when startup hardening could not be confirmed.
- The App Attest record and router account key use the current Keychain epoch, with migration from older storage on read.
- Release network serving keeps Qwen4 PLE weights in RAM, excludes Flash-Next, and refuses single-Mac Both mode.
