<!--
> Last updated: 2026-12-26

The GitHub release notes of provider v0.11.3.
-->

DarkBloom 0.11.3 makes Qwen4 faster on M5 Ultra and fixes several problems.

The speed gains with a figure were measured with early builds of this release on an M5 Ultra, unless another chip is named.

## Highlights

### Several Qwen4 requests at once write faster

On an M5 Ultra, two or three Qwen4-35B-A3B requests at once write faster. In one test run against 0.11.2, long answers about images wrote about 22% faster with two at once and about 34% faster with three. In the same run, texts beside them were finished 9 to 15% sooner.

With three or more requests at once, Qwen4 also keeps drafting words ahead when one of them writes a tool call or JSON.

These changes don't change Qwen4's answers.

### Short requests no longer wait behind a long prompt

On an M5 Ultra, a short Qwen4 request is read before the rest of a long prompt when there is enough free memory. The long one then starts later, by up to about 1.5 seconds in our test.

### Photos are prepared side by side

On an M5 Ultra, Qwen4 now prepares a request's photos side by side. The first word of a request with seven photos came about 60 to 80 ms sooner. With a single photo we saw no clear gain.

### Inkling 2 Mini starts sooner at a new prompt length

On an M5 Ultra, the first word of Inkling 2 Mini no longer waits about 130 ms at each new prompt length.

### Gemma 4 and Qwen4 share a Mac better

- The first image after an update with new GPU programs no longer stops every loaded model (M5 Ultra and M3 Ultra). In our tests that took 1.4 to 3 seconds.
- Qwen4 now leaves Gemma 4 room when both run on the same Mac.

## Fixes

- **First tool request without the wait.** With Qwen4, the first request with a tool that sets only a minimum or only a maximum for a whole number no longer waits 6 to 14 seconds.
- **Switching models.** A switch is no longer refused because of memory that was just freed.
- **Possible crash fixed.** The app could end when a Mac ran out of memory while Qwen answered about a picture. We know of no case in real use.
- **Damaged cache folder or full disk.** DarkBloom no longer quits at its first start. Text works, and pictures come back once the folder does.
- **Updates that don't fit.** A model update that doesn't fit on the disk now waits for free space instead of reading tens of gigabytes again every few minutes.
- **Long thoughts end at their limit.** When a Qwen request with thinking asks for a JSON answer, a very long thought now ends at the same word every time, whoever writes beside it.
- **Inkling 2 Mini on an M1.** Since 0.11.0 Inkling 2 could not load on a Mac with an M1 chip. It now uses its full output layer there.
- **Gemma and larger tools.** A Gemma 4 request that has to call a tool is no longer refused when its tools are ordinary but larger, such as lists of objects with many text fields. This had happened since 0.11.0.

## Good to know

If you send the same long prompt again right after its answer, your Mac may have to read it in full once more, because it's still being saved. Since 0.11.2, this also applies to requests with a `seed`.

On an M5 Ultra, a few GPU programs are still missing from Qwen4's list. In our tests, a request that is the first to need some of them waited up to about 0.3 seconds longer. macOS keeps each program afterwards, so this happens only once for each one per Mac and version.

On an M3 Ultra, Inkling 2 Mini still has to prepare briefly for the GPU the first time it meets a new prompt length, short prompts included, as in 0.11.2. We expect about 0.15 seconds, once for each new length. We measured this on an M5 Ultra running the M3 Ultra's GPU programs, not on an M3 Ultra; there it may take longer.

On an M5 Max, a single Inkling 2 Mini request wrote 21 to 23% faster in our test, with the same answers. In Only me mode, the first start after this update takes about 5 to 6 seconds longer there; later starts take as long as before. With prompts of about 1,000 to 2,000 words the first word can come up to 0.05 seconds later.

If a request to Inkling 2 Mini on your own Mac asks for more room than there is free memory, the next ones can wait two minutes or longer, or get no answer. A smaller answer limit (`max_tokens`) avoids it.

## How to update

Macs with automatic updates on will install 0.11.3 by themselves. To update now:

```bash
darkbloom update
```

To install DarkBloom for the first time:

```bash
curl -fsSL https://api.darkbloom.dev/install.sh | bash
```

To go back to the previous version:

```bash
darkbloom update --rollback
```

If 0.11.2 had switched your Mac to the older memory mode after crashes, 0.11.3 tries the newer mode again. If you then go back to 0.11.2, it may crash a few times before the protection takes hold again.

To avoid that, set the older mode yourself before you go back: in `~/.config/darkbloom/provider.toml`, for the model that crashed, then run `darkbloom restart`.

```toml
[backend.engine_v2_kv_backend_by_model]
"gemma-4-26b-qat-4bit" = "contiguous"
```

Use the name of the model that crashed; Gemma 4 is only the example. Take these lines out again once you're on a newer version, otherwise that model stays on the older memory mode for good.

## For operators: turning a change off

Set these in the shell that runs `darkbloom start`. They also reach the installed service.

| Change | Setting |
|---|---|
| Most of this version's new speed settings at once | `DARKBLOOM_FASTER_0113=0` |
| New memory check that lets short requests go before a long prompt | `DARKBLOOM_CBV2_ARRIVAL_ORDER_LEDGER_ROOM=0` |
| Drafting beside tool calls and JSON | `DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS=0` |
| Repeated text taken as drafts | `DARKBLOOM_QWEN4_MTP_COPY_STEP=0` |
| Photos prepared side by side | `DARKBLOOM_QWEN4_IMAGE_PIPELINE=0` and `DARKBLOOM_QWEN4_VISION_ROTATED_QKV=0` |
| Inkling 2's kernel for every prompt length | `DARKBLOOM_INKLING2_PREP_ANY_LENGTH=0` |
| Lists of GPU programs | `DARKBLOOM_KERNEL_WARMUP=0` |
| Early test of the GPU kernels | `DARKBLOOM_EARLY_ENGINE_PREPARATION=0` |
| Tool number ranges without the wait | `DARKBLOOM_TOOL_INTEGER_RANGES=0` |
| Repair of a damaged cache folder | `DARKBLOOM_PROGRAM_FOLDER_REPAIR=0` |
| Long thoughts that end at their limit | `DARKBLOOM_CONSTRAINT_SPAN_BUDGET=0` |

The changelog and the configuration reference name the other settings. The fixes for switching models, the possible crash and updates that don't fit have none.
