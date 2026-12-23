### Saved credentials stay with the coordinator that issued them

- The provider token saved by `darkbloom login` is now used only with the
  coordinator origin (scheme, host and port) that issued it. When the provider
  configuration names another coordinator, `darkbloom start` registers without
  it and says how to link this Mac there, and the desktop app's cloud view,
  insights, request history and earnings backfill, and `darkbloom waitlist`, no
  longer send it there. A token saved before issuer records were kept counts as
  issued by the build's own coordinator.
- `darkbloom route key` now saves the account API key for the coordinator it was
  checked with, and the local API sends it only there. After changing
  coordinators, or after updating from an older build, run
  `darkbloom route key` again; until then requests stay on this Mac and the
  answer says why.
- Credentialed desktop account reads no longer follow redirects.
- The desktop dashboard sign-in now converts the configured coordinator address
  once and accepts a session only from the address it was requested from. A
  saved session is used only with the coordinator that issued it; one saved by
  an older build for an unusual address whose sign-in went to another host or
  port is no longer used, and you sign in again. Every command derives
  coordinator URLs from the configured address the same way.
- `darkbloom login` opens the sign-in link in the browser only when it is an
  `https` link on the coordinator's own host, or, for the build's own
  coordinator, on its domain. Any other link is still shown, to open yourself,
  with anything outside printable ASCII shown as `?`. Its device calls follow no
  redirect.
- `darkbloom route key` saves nothing when the provider configuration can't be
  read.
- `darkbloom start`, `status`, `local` and `route` say when the saved account
  key is for another coordinator, so it isn't sent to this one, and that
  `darkbloom route key` saves one for it. `darkbloom doctor` warns when the
  saved login is another coordinator's, with `logout`, then `login`. The
  desktop app shows such a login as "Linked to another coordinator" and offers
  Unlink before linking again.
