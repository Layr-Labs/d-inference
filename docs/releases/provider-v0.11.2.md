<!--
> Last updated: 2026-12-22

The GitHub release notes of provider v0.11.2.
-->

DarkBloom 0.11.2 loads Qwen4 much faster, keeps it fast while other models are loaded, and speeds up Gemma 4 on M5 Ultra.

## Highlights

### Qwen4 is ready sooner

| Qwen4-35B-A3B on M5 Ultra, seconds until ready | 0.11.0 | 0.11.2 |
|---|---:|---:|
| First load after an update | 50 | **12** |
| Later loads | 18 | **10** |

On an M5 Max, the first load after an update takes about 16 seconds instead of about 54.

Your Mac still checks every part of a model before using it. It now reads the files once instead of twice, and prepares the GPU while it reads. GLM-5.3-Flash also reads its files only once.

### Long prompts take turns

When several long Qwen4 prompts arrive together on an M5 Ultra that serves only Qwen4, your Mac now reads them one after another instead of all at once. With three 131K prompts, the answers finish after about 16, 29 and 42 seconds. Before, all three finished after about 39. So the last one takes about 7% longer, and the other two are done much sooner.

Taking turns doesn't change the answers.

### Tool calls appear as they're written

Qwen4's tool calls now stream while the model writes them, for tools with simple parameters. Before, a call arrived in one piece at the end. A call is only marked as complete after it passes your schema.

If a response has several calls and a later one breaks your schema, that call is left out and the others stay.

### Qwen4 stays fast beside other models

An M5 Ultra now keeps Qwen4's fast settings while other models, such as Gemma 4, are loaded. Until now it lost them.

| Qwen4-35B-A3B beside Gemma 4, tokens per second* | 0.11.0 | 0.11.2 |
|---|---:|---:|
| One request, 4K prompt | 245 | **265** |
| Three requests at once, 4K prompts | 107 | **122** |

*Speed of the slowest request, with Gemma 4 loaded but idle.*

With three 131K prompts at once, the last answer finishes after about 39 seconds instead of 44.

Selecting Flash-Next, which this version can't load, no longer turns the fast settings off either.

### Images are answered faster

Qwen4 now drafts ahead for requests with images too, and prepares the images faster. Qwen4's answers stay the same.

| Qwen4-35B-A3B on M5 Ultra, whole request | Faster than 0.11.0, typically |
|---|---:|
| One image | 36% |
| Two at once | 28% |
| Three at once | 20% |
| A text beside an image | 22% |

### Qwen4 is faster on M5 Max

An M5 Max now uses the fast settings that pay off on it, whatever else the Mac serves. In our tests, requests with about 2,400 tokens in and 100 out were about 9% faster alone, and 6 to 7% faster with two or three at once.

### Gemma 4 is faster on M5 Ultra

Gemma 4 reads prompts faster. With a single prompt of 800 to 12,000 tokens, the answer starts 7 to 9% sooner, and the whole request takes up to 5% less time.

### Qwen4 answers sooner after a pause

On an M5 Ultra with 256 GB or more that serves several models, a short Qwen4 request that arrives after a second without work now gets its first word after about 0.08 seconds instead of 0.25. Your Mac keeps the models' memory ready for the GPU; see "Good to know".

## Fixes

- **Responses close on time.** A request with a `seed` stayed open for 7 to 13 seconds after its last word when its prompt was very long. It now ends right away.
- **Qwen4 answers past 2,048 tokens.** In versions 0.10.23 to 0.11.1, a Qwen4 answer could sometimes continue differently than it should. This could happen when several requests ran at once and one of them grew past 2,048 tokens, prompt and answer together. Version 0.11.2 contains the fix.
- **Crash fixed.** A request or tool call with a number like `-1e400` could end the provider. Such a request is now refused or passed on unchanged.
- **Saved prompts survive a restart.** With "Only me", your Mac finds the prompts it saved before a restart again, for up to 30 minutes.
- **Pictures are read the same way every time.** After an update, a model could read the first pictures slightly differently than later ones. Your Mac now prepares for that while the model loads.
- **First word without delay.** With "Only me", the first word of a streamed answer could arrive up to a quarter of a second late. It now arrives right away.
- **Fewer refusals.** A GLM-5.3-Flash request sent right after an answer could be refused because the Mac still counted the finished one. It now waits a moment.
- **Gemma 4 no longer stalls on some tool calls.** A forced Gemma tool call with `<` in its text could take 30 seconds or longer in one step. Every other Gemma request on that Mac waited meanwhile, and some could be ended. It now takes about half a second.
- **Clearer Gemma 4 error.** If a tool definition can't be used, the error now says so.
- **Fewer disk writes with Gemma 4.** Version 0.11.0 saved the beginning of many Gemma prompts that almost no later prompt used. Your Mac now skips many of those.
- **Less memory held after loading.** A model's files no longer stay in the file cache once it's loaded.

## Good to know

Flash-Next is still unavailable in this version.

On an M5 Ultra with 256 GB or more that serves Qwen4 and other models, macOS can't move the models' memory to the disk anymore while Qwen4 is loaded. With Gemma 4 beside it, that's about 55 GB, and more during long conversations. If other programs need that memory, turn it off with the setting below. If another program needs more than about 180 GB of graphics memory at the same time, macOS can refuse its work. Turn the setting off then.

After every update, your Mac saves its prompts anew. The first long prompts then take as long to read as if they had never been saved.

Because Gemma 4 now saves less, the second question of a conversation can get its first word later if the first prompt had up to about 5,000 tokens. In our tests it was 0.1 seconds later after 2,000 to 3,000 tokens, and 0.3 seconds after 5,000.

## How to update

Macs with automatic updates on will install 0.11.2 by themselves. To update now:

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

## For operators: turning a change off

Set these in the shell that runs `darkbloom start`. They also reach the installed service.

| Change | Setting |
|---|---|
| Long prompts take turns | `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL=0` |
| Streamed Qwen4 tool calls | `DARKBLOOM_QWEN4_STREAM_TOOL_CALLS=0` |
| First word right away with "Only me" | `DARKBLOOM_LOCAL_HEAD_HOLD_WAKE=0` |
| Drafting for Qwen4 requests with images | `DARKBLOOM_QWEN4_MTP_IMAGE_REQUESTS=0` |
| The same, but only while such a request runs alone | `DARKBLOOM_QWEN4_MTP_IMAGE_ALONE=1` |
| Gemma 4's faster prompt reading on M5 Ultra | `DARKBLOOM_GEMMA4_NAX_GROUP32=0` |
| Fewer GPU launches for Gemma 4's experts in prompts | `DARKBLOOM_GEMMA4_FUSED_EXPERT_REDUCTION=0` |
| Fewer GPU launches for Gemma 4's long prompts | `DARKBLOOM_GEMMA4_PREFILL_BLOCK_GROUP=0` |
| Images prepared one after another | `DARKBLOOM_IMAGE_PROMPTS_IN_TURN=0` |
| Qwen4's memory kept ready for the GPU | `DARKBLOOM_QWEN4_WIRED_RESIDENCY=0` |
| Seeded responses that close right away | `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION=0` |
| Speed settings for Qwen4 on M5 Ultra, alone or beside other models | `DARKBLOOM_QWEN4_SHIPPING_PROFILE=0` |
| Speed settings for Qwen4 on M5 Max | `DARKBLOOM_QWEN4_M5_MAX_PROFILE=0` |
| Fewer disk writes with Gemma 4 | `DARKBLOOM_PREFIX_CACHE_SSD_COVERED_WRITES=0` |
| Reading files from disk once | `DARKBLOOM_FAST_WEIGHT_READ=0` |
| Checking weights while they load, local-only | `DARKBLOOM_LOCAL_VERIFIED_LOAD=0` |
| Compiling GPU kernels in parallel | `DARKBLOOM_KERNEL_WARMUP=0` |
| Preparing the engine during the load | `DARKBLOOM_EARLY_ENGINE_PREPARATION=0` |
| Preparing picture resizing during the load | `DARKBLOOM_IMAGE_RESIZE_WARMUP=0` |
| Built-in Qwen4 kernel choices | `DARKBLOOM_QWEN4_KERNEL_CHOICE_TABLE=0` |
| Fewer GPU waits in the load checks | `DARKBLOOM_QWEN4_CHECK_BATCH=1` |
| Less last-layer work in long Qwen4 prompts | `DARKBLOOM_QWEN4_LAST_LAYER_HISTORY_TAIL=0` |
| Several Qwen4 requests without copying their state | `DARKBLOOM_QWEN4_GDN_STATES_IN_PLACE=0` |
| One read per file for GLM-5.3-Flash | `DARKBLOOM_GLM_SINGLE_READ_LOAD=0` |
| GLM-5.3-Flash load check on several cores | `DARKBLOOM_GLM5NEXT_PARALLEL_LOAD_CHECKS=0` |
| Saved prompts after a restart | `DARKBLOOM_LOCAL_CACHE_SCOPE=start` |
| Faster forced tool calls with Gemma 4 | `DARKBLOOM_GEMMA_FORCED_CALL_SCAN=0` |
| Gemma 4 tool definition error | `DARKBLOOM_GEMMA_TOOL_SCHEMA_REFUSAL=0` |
| Signed fingerprints of tokenizer files | `DARKBLOOM_MODEL_ARTIFACT_PROTOCOL=0` |

The crash fix has no setting.
