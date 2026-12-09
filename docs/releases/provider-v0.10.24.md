<!--
> Last updated: 2026-12-09

The GitHub release notes of provider v0.10.24 (scripts/provider_release_notes.py publishes this file).
This comment holds the docs freshness stamp; GitHub does not show it.
-->

This release fixes a 0.10.23 regression: on a Mac whose primary language is not English, 0.10.23 could not read the
Secure Boot setting and held serving off. 0.10.24 recognizes the setting in every language macOS reports it in and
still refuses a setting it cannot confirm. A held provider now also looks for a newer release while it holds, and the
security reads behind the coordinator's attestation challenges now each have a time limit.

## Before you update

- **A Mac held on 0.10.23 needs one restart.** 0.10.23 looks for a newer release only when it starts, so a Mac it holds
  takes 0.10.24 at its next start: once 0.10.24 is out, restart the provider (`darkbloom restart`) or the Mac. From
  0.10.24 on, a held provider also looks for a newer release while it holds (not where automatic updates are off, or on
  a cluster member).
- **Nothing else to do.** Keys, caches and pairs carry over from 0.10.23 unchanged. `darkbloom update --rollback` puts
  back 0.10.23 on a Mac that updated from it; there 0.10.23 can hold again if the Mac's primary language is not English.

## What changed

- **Secure Boot is read in every language.** 0.10.23 read the Secure Boot setting only when macOS reported it in
  English, so a Mac whose primary language is Traditional Chinese, Japanese, German or any other language held serving
  off as "Secure Boot could not be read". 0.10.24 recognizes the setting by exact match against Apple's own table of
  the names macOS uses. A value it doesn't recognize still holds serving off, and a reduced or permissive setting is
  still refused.
- **Updates reach a held provider.** A provider held for boot security looks for a newer release five minutes after it
  starts holding and then every 30 minutes. When one is there, it restarts itself, and the next start installs it
  before it would serve, without anyone restarting it. It does not look where automatic updates are off, or on a
  cluster member. A held Mac still never registers.
- **Attestation checks have a time limit.** The security reads behind the coordinator's attestation challenges each get
  at most 5 seconds (20 seconds in all), so a tool that never answers can't keep the reply past the coordinator's
  30-second limit. A read that doesn't answer in time reports the setting as not confirmed; it never reports a value it
  did not read.

## Pairs

Both Macs of a two-Mac pair must run the same version; a pair on 0.10.23 updates itself.
