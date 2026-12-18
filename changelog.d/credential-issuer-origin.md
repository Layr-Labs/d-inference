### Saved credentials stay with the coordinator that issued them

- The provider token saved by `darkbloom login` is now used only with the
  coordinator origin (scheme, host and port) that issued it. When the provider
  configuration names another coordinator, the desktop app's cloud view,
  insights, request history and earnings backfill, and `darkbloom waitlist`, no
  longer send it there; sign in to that coordinator instead. A token saved by an
  older build has no recorded issuer, so the desktop app asks you to sign in
  again.
- `darkbloom route key` now saves the account API key for the coordinator it was
  checked with, and the local API sends it only there. After changing
  coordinators, or after updating from an older build, run
  `darkbloom route key` again; until then requests stay on this Mac and the
  answer says why.
- Credentialed desktop account reads no longer follow redirects.
- `darkbloom login` opens the sign-in link in the browser only when it is an
  `https` link on the coordinator's own site. Any other link is still shown, to
  open yourself.
