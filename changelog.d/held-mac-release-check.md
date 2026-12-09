### A held Mac still takes a newer release

- A Mac whose boot security keeps Darkbloom serving off (macOS before 26.4, System Integrity Protection not at its
  default, Secure Boot or the authenticated-root setting downgraded or unreadable) now still looks for a newer
  release, five minutes after it starts holding and then every 30 minutes. When one is there, it restarts the service,
  which installs it before it would serve. A held Mac still never registers.
