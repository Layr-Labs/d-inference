### Watchdog: restart one to two minutes after a confirmed unexpected exit

- A provider that exited without recording a clean stop (a fatal error or
  trap, a crash signal, SIGKILL, jetsam) while its job stayed loaded waited the
  full 5-minute grace before the watchdog restarted it. The watchdog now tells
  that case apart: launchd has no live process and `provider-run.json` still
  says `running`. The tick that first sees the outage arms a 30 s grace and the
  next tick restarts it, 60 to 120 s after the exit.
- A hung provider (still alive), a clean stop that left the job loaded, and an
  exit within 15 minutes of the last restart (a crash loop) keep the 5-minute
  window; the crash-loop guard and its threshold are unchanged, and
  `darkbloom stop` still keeps the provider stopped.
