### App Attest proofs name how the provider was started and which coordinator it authenticated

A provider now advertises App Attest transcript version 4. A coordinator that knows it asks for version 4, whose proofs also sign two values:

- the serving mode: `serve` for `darkbloom start`, `diagnostic` for a qualification run;
- the coordinator host whose TLS certificate the connection accepted. It is empty on a connection without TLS.

A coordinator can then refuse public work to a diagnostic run, or to a connection that authenticated no coordinator.

The supervised worker candidate (`DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION`) still signs version 3 only.

A version 3 proof names neither value. The provider now signs one only as a serving process whose connection authenticated its coordinator; it refuses any other version 3 request before Apple attests or asserts. Older coordinators keep asking for version 3, so a serving provider behind TLS works as before. Each coordinator connection now runs a full TLS handshake, without session resumption, so it records the host it authenticated.

The native serving qualification registers as private-only, so it is never part of the public fleet. It also has its own deadline, which fails the run even while a step is blocked.

A model reload reuses a cached weight hash only when the config, tokenizer and chat template files match by content, not just by size and modification time.
