<!--
> Last updated: 2026-12-28

The GitHub release notes of provider v0.11.3.
-->

DarkBloom 0.11.3 makes Qwen4 faster on M5 Ultra, should let Inkling 2 Mini load on M1 Macs again, and fixes several problems with switching models, updates, images and tool calls. We had no M1 Mac to try Inkling on.

Unless a sentence says otherwise, the speed gains with a figure were measured with early builds of this release on an M5 Ultra. Everything is compared with 0.11.2, unless another version is named.

## What changes on your Mac

| Your Mac | What you may notice |
|---|---|
| M5 Ultra | Your models are ready sooner after a start or an update. Several Qwen4 requests at once write faster. Short Qwen4 requests no longer wait behind a long prompt. Photos are prepared side by side. Prompts saved on the SSD are back sooner. The first image after an update no longer stops every loaded model. Inkling 2 Mini starts sooner at a new prompt length. |
| M5 Max | A single Inkling 2 Mini request writes faster. |
| M3 Ultra | The first image after an update no longer stops every loaded model. |
| M1 | Inkling 2 Mini should load again, if the Mac has enough memory for it. We had no M1 Mac to try it on. |
| Every Mac | The fixes for switching models, model updates, damaged cache folders, tool calls and long thoughts. |

## Qwen4-35B-A3B

The changes in this section are for the M5 Ultra. Each has a switch; see "Turning a change off".

### Several requests at once write faster

On an M5 Ultra, two or three Qwen4 requests at once write faster. In our test of this release against 0.11.2, two starts each, with this and the drafting beside tool calls and JSON described next, long answers about images wrote about 37% faster with two at once and about 57% faster with three. Texts beside them were finished about 15% sooner with two and 19% with three, measured on the Mac; a few very short ones came later. We didn't measure the speed with four at once.

**Before:** a request that wrote alone got special GPU programs that several requests at once didn't get.

**Now:** requests that are answered together use more of them and share more of each step:

- The search for the next word, the state updates and the choice of drafted words use GPU programs that only a single request got until now.
- The attention of several requests writes its keys and values in one go and reads them straight from the cache.
- With a temperature and a top-k of at most 64, the next word is picked without sorting the whole vocabulary. The candidates and their order stay the same.
- The drafts of several requests are scored together, and less is copied in between.
- Two requests at once may each try a second drafted word where the first ones look safe.

These changes don't change Qwen4's answers.

### Drafting goes on beside tool calls and JSON

Qwen4 drafts a few words ahead and then checks them in one step, which saves time.

**Before:** when three or more requests were answered together and one of them wrote a tool call or a JSON answer, drafting stopped for all of them.

**Now:** with three or more requests at once, Qwen4 also keeps drafting words ahead when one of them writes a tool call or JSON. The rules of the JSON schema are applied to the drafted words within the same step, at any temperature. The answers don't change.

### Short requests no longer wait behind a long prompt

On an M5 Ultra, a short Qwen4 request is read before the rest of a long prompt when there is enough free memory. That goes for prompts of up to 16,384 tokens.

**Before:** the check for free memory asked for far more than a request needs. Beside other models, only very small requests went ahead.

**Now:** the check asks for what the request really needs. The long one then starts later, by up to about 1.5 seconds in our test.

An answer that has just begun also gets up to eight turns to write after each piece of the long prompt, instead of one or two, until it has 64 tokens. Short answers are finished sooner that way. In our tests, the long prompt got its first word up to 2.3% later.

### Text that repeats itself is written faster

An answer can repeat its own earlier text. A JSON answer, for example, often repeats what the model thought before it.

**Now:** a Qwen4 request that writes alone takes up to five words of such a stretch as drafts in one step. The model still checks every word, so the answers stay the same.

In our test with an early build of this release, one request at a time and about a third of the words JSON, the JSON was written about 22% faster and whole answers almost 5% faster. The thinking before it was up to 0.5% slower.

### Long prompts start sooner on a Mac that serves only Qwen4

On an M5 Ultra that serves only Qwen4, a request that arrives alone now reads the last two pieces of its prompt in one step. In our tests, the first word came about 5% sooner for prompts of 2,176 to 4,096 tokens and about 4% sooner up to 6,143 tokens.

It counts for less with longer prompts; we didn't measure prompts above 6,143 tokens. Shorter prompts and Macs that serve other models too are unchanged.

### Images

- **Photos are prepared side by side.** The photos of a request are read and resized side by side while its prompt is built, and the vision model starts on each as soon as it's ready. In tests with an early build of this release, the first word of a request with seven photos came about 60 to 80 ms sooner. With a single photo we saw no clear gain.
- **The end of the prompt in one step.** On an M5 Ultra that serves only Qwen4, image requests now read the last two pieces of their prompt in one step too. So do prompts that arrive while other requests write, if the last piece has at most 640 tokens. The writing requests' longest pause during such a prompt grows a little, in our tests to up to about 0.23 seconds.
- **One image answer alone.** A lone request no longer reads weights ahead in its short steps, because that cost more than it saved. In tests with an early build of this release, one image job alone wrote about 1.5% faster, two and three at once as fast as before, with the same answers.

### Long answers

- **Long requests beside a short one.** Requests over 2,048 tokens now keep their joint attention while a shorter one answers beside them. Before, one short request sent every request of the step through an attention of its own. Answers stay the same.
- **Between 1,024 and 2,048 tokens,** a request now checks its drafted words in one call instead of one after another.
- **Sparse attention** now finds its blocks and their values in less work, for one, two and three requests at once.
- **The recurrence step** now has the distances between its data in its program text instead of looking each one up. In a test with an early build of this release, two and three requests at once wrote about 1% faster, with the same answers. The app compares the new step with the old one while loading and keeps the old one at the slightest difference.

### Fewer GPU programs to build at the first request

While a Qwen4 model loads, DarkBloom builds its GPU programs side by side from a list inside the app. The list now also holds the programs for several requests at once and for the first requests, images included. Before, they were built one after another when first needed, during the first start after an update.

A few are still missing; see "Good to know".

## Gemma 4 26B

### Requests that have to call a tool work with larger tools again

A Gemma 4 request that has to call a tool is no longer refused when its tools are ordinary but larger, such as lists of objects with many text fields. This had happened since 0.11.0.

**Before:** with `tool_choice` set to `required` or to a named function, such a request failed with the error 400 `invalid inference request`. The rules that keep the call valid had become too large.

**Now:** if the rules get too large, DarkBloom first builds lists without a maximum length in a shorter way. Only if that isn't enough do free texts in the call lose line breaks, tabs and `<`. Tools that fit before keep exactly the rules they had, and `tool_choice` `auto` is unchanged.

A call that still doesn't fit is refused with a reason, `unsupported_forced_tool_choice`.

### Gemma 4 and Qwen4 share a Mac better

- **The first image after an update no longer stops every loaded model** (M5 Ultra and M3 Ultra). Before, Gemma's GPU programs for images were built one after another when the first image arrived, and all models stood still. In our tests that took 1.4 to 3 seconds. Now they're built side by side while Gemma loads.
- **Qwen4 leaves Gemma 4 room** when both run on the same M5 Ultra. While Gemma has requests, Qwen4 checks its JSON answers after each step instead of inside it. Qwen4's JSON answers are written more slowly for that time. A Qwen4 prompt also starts no new piece while a Gemma prompt waits for its first word, for at most 0.4 seconds.

### The GPU check runs while Gemma loads

Before Gemma 4 serves requests in the newer memory mode, a separate process tests its GPU programs. That test now starts while the weights load, as it already did for Qwen4, so the load no longer waits for all of it at the end. It's the same test, a failed one is run again, and its result decides as before.

### Several requests at once: a known limit, not new

When Gemma 4 answers several requests at once, some answers are worded differently than in 0.11.0, about as often as in 0.11.2. This release doesn't change that.

## Inkling 2 Mini

It's made for every Mac with Apple silicon that has enough memory for it, whichever chip it has.

### It should load on M1 Macs again

Since 0.11.0 Inkling 2 could not load on a Mac with an M1 chip. It now uses its full output layer there and should load again. We had no M1 Mac to try it on. On an M5 Ultra, the GPU programs for an M1 gave the same answers.

### The first word comes sooner at a new prompt length

**Before:** each time a Mac met a new prompt length, it built a GPU program for exactly that length first. On an M5 Ultra that took about 130 ms before the first word, in a test with an early build of this release.

**Now:** one program serves almost every length, on every chip but an M3 Ultra. Only when the last piece of a prompt has 15 tokens or fewer can a Mac still have to build a small one, once for each such length. The answers are the same.

### Faster on M5 Max with one request

On an M5 Max, a single Inkling 2 Mini request wrote 21 to 23% faster in our test, with the same answers. With two at once we saw no clear result. In Only me mode, the first start after this update takes about 5 to 6 seconds longer there; later starts take as long as before. With prompts of about 1,000 to 2,000 words the first word can come up to 0.05 seconds later.

### A smaller drafter on every Mac that serves it

Inkling 2 Mini has a small helper model that drafts words ahead. New in this version, it runs in fewer bits and drafts each request over its own context. In 0.11.2 neither was on by default. Now both are, on every Mac with enough memory for Inkling 2 Mini.

On an M5 Ultra, an M3 Ultra and an M5 Max, a request also drafts fewer words when its drafts are turned down. Other chips go on measuring how many drafts pay off. The words stay the same. We measured its speed only on an M5 Ultra and an M5 Max.

### Other changes

- **Thinking off (M3 Ultra and M5 Max).** Requests without thinking now check their drafts with the small output head instead of the full one.
- **A safer step in each layer (every chip before the M5).** One step relied on an order of memory accesses that Apple's Metal doesn't promise. These chips now take a way that doesn't need it. We have not seen a wrong answer from the earlier way.
- **GPU programs from a list (M5 Ultra).** A load now builds its GPU programs from a list inside the app and keeps them ready for the first answers. Only the first of its practice texts still runs. Other Macs run all of them as before. An answer that saves a prompt or goes on from a saved one, and a few rare lengths, can still build a program once.
- **GPU check while loading.** The test of its GPU programs now starts while the weights load, as for Qwen4 and Gemma 4.
- **A second draft candidate stays off** on every chip. No released version was affected by it.

## Saved prompts

### Prompts saved on the SSD are back sooner on M5 Ultra

When a request continues a prompt that is saved on the SSD, unpacking it now takes less time on an M5 Ultra. We measured this in tests with an early build of this release, on one Mac with an M5 Ultra that served only its owner, one request at a time. The table shows how long the first word took:

| Qwen4: saved tokens | Old way of unpacking | New way of unpacking |
|---:|---:|---:|
| 4,096 | 129 ms | **99 ms** |
| 12,288 | 196 ms | **137 ms** |
| 45,056 | 471 ms | **309 ms** |
| 155,648 | 1,363 ms | **872 ms** |

It gains less where part of the prompt is new: with 8,192 of 11,926 tokens saved, Qwen4's first word came about 11% sooner (394 instead of 441 ms).

It also gains less with Gemma 4: nothing up to 4,096 saved tokens, at most about 4% up to 45,056, and about 10% with 162,816 (925 instead of 1,028 ms).

The new way gives the same answers and the same files as the old one. Gemma 4 may word an answer differently when it continues a saved prompt, as before.

## Starting and switching models

### An M5 Ultra is ready sooner after a start or an update

This goes for a Mac that serves DarkBloom, alone or beside its owner.

**Before:** DarkBloom read every model twice before it was ready, once to check it and once to load it.

**Now:**

- Nearly every model you chose is read in full only once.
- The first model's GPU programs are prepared while its files are still being checked.
- With several models, the first one loads as soon as it's checked, while the others are still being checked. That doesn't happen if one of them is loaded in its own way, like GLM or Nemotron Super.
- Weights that have just been checked stay in memory, and the load takes them from there. That goes for the first model, if it's a Qwen4 model or Inkling 2 Mini, on Macs with more than 128 GB of memory.
- Inkling 2 Mini's one large file is checked in parts, on several processor cores at once.
- The file that splits text into tokens is read with a faster reader; anything unusual in it goes to the reader used before.

Every byte of a model is still checked before it's used. If a file has changed or memory is short, DarkBloom reads the files as before.

We measured the first start after an update with an early build of this release, on one M5 Ultra, three starts each:

| Chosen models | Models ready | Local address opens |
|---|---|---|
| Qwen4 and Gemma 4 | 6 to 7 seconds sooner | about 1.2 seconds **later** (8.7 to 8.8 instead of 7.5 seconds after the start) |
| Inkling 2 Mini alone | 10 seconds sooner | about 3 seconds sooner (5.5 instead of 8.5 seconds) |

**If Autopilot may change the models on your Mac,** the second, third and fourth points don't apply to the models you chose, and the gain is smaller than in this table.

With several models, the local address only opens once all of them are checked, so it can open later than in 0.11.2. A program that connects in those moments is turned away and has to try again.

### Other changes

- **A switch is no longer refused because of memory that was just freed.** macOS can report freed memory up to a second late. A request for another model could be refused with "This Mac is at capacity" right after the loaded model had been unloaded for it. DarkBloom now looks again for up to 2 seconds before it refuses or unloads another model.
- **A switch no longer waits for practice.** The local server doesn't refuse a switch anymore because the loaded model is running its idle warm-up. It ends the warm-up. Requests of users are never ended for a switch.
- **A start with several models reads ahead (M5 Ultra).** While one model checks itself, the next model's files are already read and verified, and weights are put in place with 16 readers instead of 4. Both only happen before anybody is served, and every byte is still checked.
- **The first answer after a start comes sooner.** DarkBloom now reads this Mac's hardware once and remembers it. Before, it asked macOS again during the first answer, and the finished words waited for that report. In our test on an M5 Ultra in Only me mode, the first short answer after a start came 0.10 to 0.18 seconds sooner, depending on the models loaded.
- **A start says what it left out.** `darkbloom start` now names every setting whose value this version doesn't take, and says which values it takes. Before, it dropped them without a word.

## Fixes

### Tool calls and JSON

- **First tool request without the wait.** With Qwen4, the first request with a tool that sets only a minimum or only a maximum for a whole number, such as an `offset` from 0, no longer waits 6 to 14 seconds. Other requests with tools waited with it. The same numbers are allowed as before.
- **Gemma and larger tools.** A Gemma 4 request that has to call a tool is no longer refused when its tools are ordinary but larger; see "Gemma 4".
- **Long thoughts end at their limit.** When a Qwen request with thinking asks for a JSON answer, part of `max_tokens` is kept for the answer. With drafted words, a very long thought could run past that point, depending on how many requests were running, and the answer after it then came out differently. It now ends at the same word every time, whoever writes beside it.

### Images

- **Possible crash fixed.** The app could end when a Mac ran out of memory while Qwen answered about a picture. The request is now read again with what it has written, as other requests are. We know of no case in real use.
- **Damaged cache folder or full disk.** DarkBloom no longer quits at its first start. Text works, and pictures come back once the folder does. Until then, picture requests from the network go to another Mac. One from the Mac itself is refused, unless your `darkbloom route` setting sends it on to other Macs.
- **Repair of a damaged cache folder.** Such a folder also made every start slow, because macOS had to build the GPU programs again each time, and answers about pictures could come out slightly differently. DarkBloom now replaces it with a new one when it starts and keeps the old one beside it. If that isn't possible, for example on a full disk, the log, `darkbloom doctor` and `darkbloom status` say what to do.
- **Images and videos a model can't take are refused at once.** If every Mac would refuse an image or video for the same reason, the request now gets a clear error right away. Before, DarkBloom tried it again on other Macs first. That goes for a Qwen4 or Bonsai 2 9B image more than 200 times as wide as it is high, or the other way round, for a damaged Qwen 3.5 or 3.8 video, for more images than Inkling 2 takes, for media beyond GLM's limit, and for a video sent to a model without video input. If only one Mac has a problem, such as a full disk, the request still goes to another one.
- **Three Gemma 4 answers change.** Very thin images, above about 280:1, are now made smaller to fit her limit; before, parts of them were dropped. She may answer such an image in other words than before, and she can also miss details she used to see: in one of our test images she named four of six colors, before all six. A video that changes its picture size halfway is now served. And if none of a video's pictures can be read, the request is refused, even if it has other images. Before, Gemma 4 answered without that video and didn't say so.

### Models and updates

- **Updates that don't fit.** A model update that doesn't fit on the disk now waits for free space instead of reading tens of gigabytes again every few minutes. The old version of the model goes on serving, and the update starts by itself when there is enough room.
- **Inkling 2 Mini on an M1.** It should load again; see "Inkling 2 Mini".

### Exactness

- **Qwen4's output head.** When Qwen4 checks three drafted words in one step, a quick check first leaves out words that can't win. It didn't count one rounding, so with specially constructed inputs it could leave out the right word. Now it counts it. No real answer is known to have been affected: with DarkBloom's settings, this check is never used. The flaw and its fix were found by iwantaname21 in the public mlx.fast project.

### Credits and licenses

- The map on the leaderboard now names the source of its places, "IP Geolocation by DB-IP", with a link.
- The app now contains the license texts of its open-source code, in `Darkbloom.app/Contents/Resources/ThirdPartyNotices`.

## Good to know

**After this update**

- Saved prompts start over once, as after every update.
- If you send the same long prompt again right after its answer, your Mac may have to read it in full once more, because it's still being saved. Since 0.11.2, this also applies to requests with a `seed`.

**On an M5 Ultra**

- A few GPU programs are still missing from Qwen4's list. In our tests, a request that is the first to need some of them waited up to about 0.3 seconds longer. macOS keeps each program afterwards, so this happens only once for each one per Mac and version.

**On an M3 Ultra**

- Inkling 2 Mini still has to prepare briefly for the GPU the first time it meets a new prompt length, short prompts included, as in 0.11.2. We expect about 0.15 seconds, once for each new length. We measured this on an M5 Ultra running the M3 Ultra's GPU programs, not on an M3 Ultra; there it may take longer.

**On an M5 Max**

- In Only me mode, the first start after this update takes about 5 to 6 seconds longer; later starts take as long as before.
- With Inkling 2 Mini and prompts of about 1,000 to 2,000 words, the first word can come up to 0.05 seconds later.

**Inkling 2 Mini on any Mac**

- If a request to Inkling 2 Mini on your own Mac asks for more room than there is free memory, the next ones can wait two minutes or longer, or get no answer. A smaller answer limit (`max_tokens`) avoids it.

**What we didn't measure**

- We didn't test this version on real Macs with M1 to M4, M5 or M5 Pro chips. For Inkling 2 Mini we ran the GPU programs of M1, M2, M4 Pro and M3 Ultra on M5 Ultras, and the words were the same as with the earlier settings. That says nothing about speed there.
- We didn't measure how long loading takes on an M3 Ultra.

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

You don't need any of this for normal use. Set these in the shell that runs `darkbloom start`. They also reach the installed service. Changing one of them can make the prompts saved so far unusable, for every model; they are then read fresh once and saved again.

**Most of it at once:** `DARKBLOOM_FASTER_0113=0` turns off most of this version's new speed settings, on every chip and for every model. A value you set yourself for one of them wins. Not included are the repairs, what changed without a setting, the lists of GPU programs and the early test of the GPU programs.

### Qwen4

| Change | Setting |
|---|---|
| New memory check that lets short requests go before a long prompt | `DARKBLOOM_CBV2_ARRIVAL_ORDER_LEDGER_ROOM=0` |
| More turns for short answers behind a long prompt | `DARKBLOOM_CBV2_ARRIVAL_ORDER_FIRST_TURNS=0` |
| Drafting beside tool calls and JSON | `DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS=0` |
| JSON rules applied within the step | `DARKBLOOM_QWEN4_MTP_GRAMMAR_STEP_MASKS=0` |
| Repeated text taken as drafts | `DARKBLOOM_QWEN4_MTP_COPY_STEP=0` |
| Last two pieces of a prompt in one step | `DARKBLOOM_QWEN4_PROMPT_PAIR=0` and `DARKBLOOM_QWEN4_PREFILL_SHORT_RANGE_AHEAD=0` |
| The same for images, and beside writing requests | `DARKBLOOM_QWEN4_PROMPT_PAIR_IMAGES=0` and `DARKBLOOM_QWEN4_PROMPT_PAIR_BESIDE=0` |
| Photos prepared side by side | `DARKBLOOM_QWEN4_IMAGE_PIPELINE=0` and `DARKBLOOM_QWEN4_VISION_ROTATED_QKV=0` |
| No weights read ahead in a lone request's short steps | `DARKBLOOM_QWEN4_WEIGHT_WARM_FOUR_ONLY=0` |
| Joint attention for long requests beside a short one | `DARKBLOOM_QWEN4_MIXED_LONG_ROWS=0` |
| Drafts checked in one call from 1,024 tokens | `DARKBLOOM_QWEN4_DENSE_WINDOW_1K=0` |
| Less work in the sparse attention | `DARKBLOOM_QWEN4_ATTENTION_PLACES=0`, `DARKBLOOM_QWEN4_CACHE_ATTENTION_ALONE=0`, `DARKBLOOM_QWEN4_SELECT_TILES=0` and `DARKBLOOM_QWEN4_SHORT_ATTENTION_CODE=0` |
| Distances in the program text | `DARKBLOOM_QWEN4_SPACING_IN_TEXT=0` |
| Room for Gemma 4 on the same Mac | `DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY=0` and `DARKBLOOM_QWEN4_PROMPT_ROOM_MS=0` |

The parts of "Several requests at once" each have their own switch:

| Part | Setting |
|---|---|
| Kernels a single request already had | `DARKBLOOM_QWEN4_COHORT_ONE_WINDOW=0`, `DARKBLOOM_QWEN4_COHORT_WINDOW_ROWS=4`, `DARKBLOOM_QWEN4_COHORT_MIXER_ROWS=0`, `DARKBLOOM_QWEN4_MTP_COHORT_DRAFT_LISTS=0`, `DARKBLOOM_QWEN4_GDN_MULTIROW_DEFERRED=0`, `DARKBLOOM_QWEN4_PLANE_HEAD_COHORT=0`, `DARKBLOOM_QWEN4_QSA_POOLED_KEY_KERNEL=0`, `DARKBLOOM_QWEN4_QSA_ROWS_WIDE_BN=32` and `DARKBLOOM_QWEN4_SPARSE_BATCH_OPT=0` |
| Next word without sorting the vocabulary | `DARKBLOOM_CBV2_TOPK_ROWS=0` |
| Keys and values written in one launch | `DARKBLOOM_QWEN4_JOINT_KV=0`, `DARKBLOOM_QWEN4_SELECTED_KV_VIEWS=0` and `DARKBLOOM_QWEN4_HOST_INDEX_INTEGERS=0` |
| Attention straight from the cache pages | `DARKBLOOM_QWEN4_CACHE_ATTENTION=0`, `DARKBLOOM_QWEN4_JOINT_INDEX=0` and `DARKBLOOM_QWEN4_FINAL_HC_ROWS=0` |
| Second draft with two requests | `DARKBLOOM_QWEN4_MTP_COHORT_SECOND_DRAFT=0` |
| Fewer launches for drawing and drafting | `DARKBLOOM_CBV2_FILTERED_DRAW=0`, `DARKBLOOM_QWEN4_PACKED_HEAD_GROUPS=0`, `DARKBLOOM_QWEN4_MTP_DRAFTS_SUBMITTED_ONCE=0` and `DARKBLOOM_QWEN4_MTP_HISTORY_IN_TURN=0` |
| Draft settings by draft model | `DARKBLOOM_QWEN4_MTP_BY_DRAFTER=0` (changes nothing with today's model) |

### Inkling 2 Mini

| Change | Setting |
|---|---|
| One GPU program for every prompt length | `DARKBLOOM_INKLING2_PREP_ANY_LENGTH=0` |
| Small output head with thinking off | `DARKBLOOM_INKLING2_CERTIFIED_BAN=0` |
| Safer layer step before the M5 | `DARKBLOOM_INKLING2_MIXDOWN_OUTS=0` |
| List of GPU programs on M5 Ultra | `DARKBLOOM_INKLING2_KERNEL_LIST=0` |

`DARKBLOOM_FASTER_0113=0` also turns off everything about the smaller drafter. Its parts have switches of their own in the configuration reference.

### Everything else

| Change | Setting |
|---|---|
| Lists of GPU programs, all models | `DARKBLOOM_KERNEL_WARMUP=0` |
| Early test of the GPU programs | `DARKBLOOM_EARLY_ENGINE_PREPARATION=0` |
| Faster unpacking of saved prompts | `DARKBLOOM_PREFIX_CACHE_SSD_FAST_PLANES=0` |
| Reading ahead at a start with several models | `DARKBLOOM_STARTUP_EARLY_READ=0` and `DARKBLOOM_STARTUP_MANY_READERS=0` |
| Tool number ranges without the wait | `DARKBLOOM_TOOL_INTEGER_RANGES=0` |
| Repair of a damaged cache folder | `DARKBLOOM_PROGRAM_FOLDER_REPAIR=0` |
| Long thoughts that end at their limit | `DARKBLOOM_CONSTRAINT_SPAN_BUDGET=0` |
| Ready sooner after a start (M5 Ultra) | `DARKBLOOM_START_READ_ONCE=0`, `DARKBLOOM_START_LIST_WITH_READ=0`, `DARKBLOOM_START_MODEL_BY_MODEL=0`, `DARKBLOOM_STARTUP_WEIGHTS_IN_PLACE=0`, `DARKBLOOM_KNOWN_WEIGHT_FILES=0`, `DARKBLOOM_FAST_TOKENIZER_JSON=0`. The first one also turns off the next two. |
| Clear error for media no Mac can take | `DARKBLOOM_FINAL_MEDIA_REFUSALS=0` (the three Gemma 4 changes stay) |

The fixes for switching models, the possible crash and updates that don't fit have no switch.

## For operators: new options, all off by default

These come with 0.11.3 but do nothing until you set them. They're for trying out; we make no promise about them.

| Model | Setting | What it does |
|---|---|---|
| All | `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW=1` | On Macs with 96 GB of memory or more that serve the network, new saved prompts wait in memory, still encrypted. They're written to the SSD only if they were read, or belong to a conversation, and have to leave the memory. They are built to give their memory back first when something else needs it; we haven't shown that in a test yet. Smaller Macs and Only me write as before. |
| All | the same | The daily write limit on Macs that serve the network is then a quarter of the disk's size, at most 240 GB, instead of 4,000 GB. Prompts the Mac has seen before and conversations go first when it runs short (`DARKBLOOM_PREFIX_CACHE_SSD_WRITE_ORDER=0` turns the order off). A limit you set yourself stays as it is. `darkbloom cache status` names the one that applies. |
| All | `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_SMALL=1` | Together with the first one: prompts also wait where little memory is left for them. |
| All | `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_MAX_MB` | Changes how much memory waiting prompts may use. |
| Inkling 2 Mini | `DARKBLOOM_INKLING2_DSPARK_BOUNDED_ROWS=1` | A long request reserves less memory for the helper model. Requests under about 3,140 tokens, prompt and answer limit together, reserve slightly more. |
| Inkling 2 Mini | `DARKBLOOM_INKLING_TRUTHFUL_BUDGET=1` | The free room a Mac reports counts the helper model's memory as the Mac itself does. What the Mac reserves and accepts doesn't change. |
| Gemma 4 | `DARKBLOOM_GEMMA_MTP_GROUP_DRAFTS=1` | On an M5 Ultra, Gemma 4 also drafts while up to four requests write. |
| Gemma 4 | `DARKBLOOM_GEMMA_MTP_JSON_DRAFTS=1` | Gemma 4 also drafts JSON answers while several requests write. With `2`, also one that writes alone; that needs `DARKBLOOM_GEMMA4_MTP_EXACT_JSON=1`. |
| Gemma 4 | `DARKBLOOM_GEMMA4_MTP_EXACT_JSON=1` | Checks the drafts of a lone JSON answer with the arithmetic of plain steps, so the answer is the one without drafts. |
| Gemma 4 | `DARKBLOOM_GEMMA4_MTP_DRAFTS_AHEAD=1` | Sends the next round's drafts off behind the running one. The answers are the same. |
| Gemma 4 | `DARKBLOOM_GEMMA4_MTP_ROUND_COSTS=1.60,1.83` | Fixed costs instead of measured time decide when a lone request drafts, so the same request gets the same text. |
| Gemma 4 | `DARKBLOOM_GEMMA4_MTP_ROUND_COST_FACTORS=1.05,1.04` | Multiplies the measured time of a draft round, one factor for each number of drafts. |
| Gemma 4 | `DARKBLOOM_GEMMA4_MTP_WIDE_WINDOWS=1` | Lets very large draft rounds round like small steps. We have only seen this hold on an M5 Ultra; on other chips it may not. No shipped setting has rounds that large yet. |
| Gemma 4 | `DARKBLOOM_GEMMA4_JOINED_READS=1`, `DARKBLOOM_GEMMA4_EXPERT_FRONT=1`, `DARKBLOOM_GEMMA4_EXPERT_DOWN=1` | On an M5 Ultra, run Gemma 4's layers in fewer launches. `DARKBLOOM_GEMMA4_FEWER_LAUNCHES_FROM_ROWS=2` limits them to steps with two or more answers. |

## For developers

### API behavior

- A Gemma 4 request with `tool_choice` `required` or a named function that failed with 400 `invalid inference request` because of larger tools is now served. One that still can't be held is refused as `unsupported_forced_tool_choice`.
- A request for another model right after an unload no longer gets "This Mac is at capacity" only because macOS reports the freed memory late. It may wait up to 2 seconds instead.
- A Qwen request with thinking and a `response_format` ends its thought at the same token whatever runs beside it.
- The messages to the coordinator keep the same fields.
- Media that every provider refuses the same way is answered with `400` and the code `invalid_media`, no longer with a `503` that is tried again.

### Command line and metrics

- `darkbloom benchmark` has a new option, `--runtime-no-thinking`. With `--runtime-concurrency`, every request then asks for an answer without thinking and is prepared as the server prepares it.
- `/metrics` now counts how often each way for several requests was taken, as `cbv2_way_taken_total`.
- `darkbloom start` names every setting it left out because this version doesn't take its value, with the values it does take.
- `darkbloom doctor` and `darkbloom status` can show a note about the folder for compiled GPU programs.
- A model download that lacks disk space now has an error of its own that names the needed and the free space, instead of a general failed download.

### Settings

- There are more than 100 new settings, all in the configuration reference (`docs/reference/configuration.md`).
- `DARKBLOOM_INKLING_MTP_FIXED_DRAFT` sets how many tokens Inkling 2 Mini drafts per round. The default is `7` on an M5 Ultra, an M5 Max and an M3 Ultra, where a request drafts fewer when its drafts are turned down (`DARKBLOOM_INKLING2_ADAPTIVE_DEPTH`). On other chips it's off, and measured time decides.
- `0` now turns each of this version's speed settings off, also where the earlier value is another number.
- `DARKBLOOM_INKLING2_SIBLING_VERIFY` is off by default on every chip. `1` brings it back.

### Dependencies

| Package | 0.11.2 | 0.11.3 |
|---|---|---|
| SwiftNIO | 2.99.0 | 2.100.0 |
| SwiftNIO Extras | 1.34.0 | 1.34.1 |
| SwiftNIO HTTP/2 | 1.43.0 | 1.44.0 |
| MLX Swift LM | `44a9929b` | `39d2da72` |
| MLX Swift | `b44b8989` | `41b34e7b` |
| MLX | `62b02d87` | `b6122e10` |

`scripts/third-party-notices.py` collects the license texts of every package and every adapted piece of code in the app, and the checks on GitHub fail when one is missing.

The full list of changes is in `CHANGELOG.md`.
