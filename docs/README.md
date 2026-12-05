# Darkbloom Provider Documentation

> Last updated: 2026-12-04

This repository documents the Swift provider, local native inference and
landing. Backend, console and admin source, development and operating guides
belong to
[the platform](https://github.com/Layr-Labs/darkbloom-platform/tree/48a198c71a2d30feec5597bacf1101120f7f955d/docs).

## Operate A Provider

- [Quickstart](provider/quickstart.md): install, then `darkbloom --opencode` for OpenCode or Hermes on this Mac's own models
- [Use your Mac yourself, first](provider/local-first.md): Only me, Darkbloom network, or Both, me first; what each runs, costs and earns, and switching
- [The local API](provider/direct-mode.md) for any OpenAI client, and [network self-route](provider/self-route.md)
- [Installation](provider/installation.md): what the installer checks, updates, uninstall
- [Run a provider against staging or DevNet](provider/staging-and-devnet.md): check the coordinator, point a Mac at it, link an account, verify, switch back
- [Set up with an AI agent](provider/agent-setup.md): point your agent at this page to set up one Mac or a two-Mac cluster end to end
- [CLI reference](provider/cli-reference.md) and [configuration](reference/configuration.md)
- [Hardware requirements](provider/hardware-requirements.md)
- [Check a missing base reward](provider/base-rewards.md)
- [Cache storage and daily writes](provider/cache-storage.md)
- [Attestation](provider/attestation.md) and [troubleshooting](provider/troubleshooting.md)
- [Fan control](provider/fan-control.md) and [beta features](provider/beta-features.md)
- [Always-on cluster members](provider/cluster-always-on.md): link wait, restart budget, coordinated update, permissions asked once
- [Host Darkbloom Sandbox CI jobs](provider/sandboxes.md) beside inference
- [Desktop app development](developer/desktop-app.md): build and validate the Electron frontend and its Swift CLI/backend interface

## Understand And Develop

- [Provider architecture](architecture/overview.md) and [architecture index](architecture/README.md)
- [Encryption, endpoint visibility and cache-storage limits](architecture/security/encryption.md)
- [Reference index](reference/README.md) and [glossary](glossary.md)
- [Ownership and navigation](developer/navigation.md)
- [Build](developer/build.md) and [test/qualification boundaries](developer/test.md)
- [MiMo public fixtures](developer/mimo-prompt-fixtures.md)
- [Serving-performance qualification](developer/serving-performance-qualification.md)
- [PR stacks](developer/pull-requests.md) and [threat-review tooling](developer/threat-model-review.md)
- [Landing application](../landing/README.md) and [public representations](architecture/components/landing.md)
- [Native KV and checkpoint quantization](architecture/kv-cache-quantization.md)

Public golden vectors validate fixed expected behavior. They do not execute the
private platform implementation or establish live routing, real Apple
attestation, full-model GPU qualification or service cutover.

## Publish And Review

- [Publication operations](operations/README.md): approved release/model API actions only
- [Retired MDM profile helpers](operations/retired-mdm-remnants.md): what is kept for the old profile, and when to remove it
- [Provider/native evidence and original archives](reports/README.md)
- [Design records](design/README.md) and [historical-source navigation](developer/historical-references.md)
- [Machine-readable provider threat model](threat-model.yaml)
- [Documentation rules](AGENTS.md)
- [Published privacy policy](legal/privacy-policy.md) and [terms](legal/terms-of-service.md)

Frozen records are retained unchanged or retired with their inbound dependency
closure. Raw retained evidence is not reinterpreted as a new successful run.
