### A model you download joins Autopilot without a restart

- With Autopilot consent, a model you download yourself while the provider runs (`darkbloom models download`)
  now joins your Autopilot set within about a minute, as it would at the next start: only a complete download whose
  bytes are the catalog's current build. Models the provider downloaded itself keep their own path, and nothing
  downloads on your behalf because of this. Set `[backend.autopilot_downloads] join_operator_downloads = false` to
  keep the earlier behaviour, where such a model waits for a restart.
