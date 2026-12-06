<!--
> Last updated: 2026-12-06

The GitHub release notes of provider v0.10.23 (scripts/provider_release_notes.py publishes this file).
This comment holds the docs freshness stamp; GitHub does not show it.
-->

Qwen 3.5 9B tool calls read a parameter that admits only null as null by default, and a provider whose connection keeps being refused re-registers sooner the first time and then once an hour, where 0.10.22 backed off from 30 minutes to 4 hours. A new opt-in switch passes unchanged request bodies on as the caller sent them. Update with `darkbloom update`.

## Upgrade notes

- **Qwen 3.5 9B tool calls read a parameter that admits only null as null, on by default.** As for Qwen 3.6 35B and
  Qwen 3.5 35B, the tool-call parser of Qwen 3.5 9B (`qwen3.5-9b`) now reads a schema's JSON `null` (`enum: [null]`,
  `const: null`, an OpenAI `strict` nullable enum) as null instead of the text `"null"`. Other models stay off by
  default. `DARKBLOOM_TOOL_ARGUMENT_NULLS=0` turns it off for every model, Qwen 3.5 9B included.
- **Known limit:** with `DARKBLOOM_TOOL_ARGUMENT_NULLS` on (now including Qwen 3.5 9B by default), a parameter that
  combines a free string with a null listed as an `enum` or `const` value can receive JSON null where the model meant the
  string `"null"`.
- **Re-registration timing when the coordinator keeps refusing a connection.** A provider whose connection
  the coordinator keeps refusing to route (the blocked readiness verdict that `darkbloom status` and `darkbloom doctor`
  show) first re-registers 11 minutes plus a random 0 to 10 minutes after the refusal began, after the coordinator's
  own verification retries, and later attempts are at least an hour apart. A re-registration still cannot fix a cause
  outside the connection, and attempts still wait until the provider is idle.
  `DARKBLOOM_UNAUTHORIZED_RECOVERY=legacy` restores the 0.10.22 timing. The cost: the second attempt comes an hour after the first (0.10.22: 30 minutes), and a Mac whose cause persists keeps
  re-registering once an hour, where 0.10.22 slowed to once every 4 hours.
- **Tool schema passthrough (opt-in, off by default).** With `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH=1`, a request body whose
  tool schemas the provider's ingress repair leaves unchanged is passed on as the caller's own bytes instead of being
  re-encoded; a body the repair changes is re-encoded as before. Unset, it
  behaves as in 0.10.22.
- **Required order:** unchanged from 0.10.22.
- **Pairs:** both Macs of a pair must run the same version; a pair on 0.10.22 updates itself. `darkbloom update
  --rollback` puts back 0.10.22.

## For operators: the switches

Set the variable before `darkbloom start`, then restart; the installed service keeps it.

| Variable | Default | What it does |
|---|---|---|
| `DARKBLOOM_TOOL_ARGUMENT_NULLS=0` | on for Qwen 3.6 35B, Qwen 3.5 35B and Qwen 3.5 9B | Their tool calls keep a null-only parameter's `null` as text (`=1` turns it on for every model) |
| `DARKBLOOM_UNAUTHORIZED_RECOVERY=legacy` | the new timing | Re-registration after a refused connection uses the 0.10.22 timing: 15 minutes plus a random 0 to 15 minutes, then 30 minutes doubling to 4 hours |
| `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH=1` | off | A request body whose tool schemas the repair leaves unchanged is passed on as the caller's own bytes |

Every other switch keeps its 0.10.22 default. The full technical changelog is in [CHANGELOG.md](https://github.com/Layr-Labs/d-inference/blob/v0.10.23/CHANGELOG.md).
