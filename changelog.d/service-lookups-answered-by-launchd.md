### Release providers refuse to serve when macOS does not check their service lookups

- macOS checks that launchd itself answers each system-service lookup a provider makes, except in a build-environment
  mode that a start can select (`XBS_IS_CHROOTED=1` in its environment, or `/AppleInternal/XBS/.isChrooted`).
- A release provider, always-on cluster member or cluster part started in that mode now says so and exits 1 instead
  of serving the network, without asking launchd to start it again. Darkbloom never selects the mode, which exists
  for Apple's build environment. Debug builds are unchanged.
