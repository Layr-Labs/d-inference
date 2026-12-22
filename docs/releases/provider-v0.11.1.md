<!--
> Last updated: 2026-12-22

The GitHub release notes of provider v0.11.1.
-->

This update fixes one problem with Gemma 4 on Macs that serve the Darkbloom
network. Please install it if your Mac runs 0.11.0. Macs with automatic updates
get it by themselves.

- **Gemma 4 writes `#` again.** In 0.11.0, every single `#` that Gemma 4 wrote
  itself was missing: `C#` arrived as `C`, and Python comments lost their `#`.
  A `#` in a prompt was also read as something else. `##` was not affected.
- **JSON answers start sooner and follow their schema again.** Gemma 4 could not
  load the rules for JSON answers in 0.11.0 and tried again on every request.

Other models and models used only on your own Mac were not affected. Gemma 4 takes
about half a second longer to load.

To update now, run `darkbloom update`. To go back, run
`darkbloom update --rollback`.
