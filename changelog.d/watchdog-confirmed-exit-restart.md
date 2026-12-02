### Watchdog: restart within a minute after a confirmed unexpected exit

- A provider that exited without recording a clean stop (a fatal error or
  trap, a crash signal, SIGKILL, jetsam) while its job stayed loaded waited the
  full 5-minute grace before the watchdog restarted it. The watchdog now tells
  that case apart: launchd has no live process and `provider-run.json` still
  says `running`. It restarts such a provider at its next tick (30 s grace).
- A hung provider (still alive), a clean stop that left the job loaded, and an
  exit within 15 minutes of the last restart (a crash loop) keep the 5-minute
  window; the crash-loop guard and its threshold are unchanged, and
  `darkbloom stop` still keeps the provider stopped.
