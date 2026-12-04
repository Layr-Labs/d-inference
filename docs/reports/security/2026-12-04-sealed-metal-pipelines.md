# Sealed Metal pipelines: local check

> Last updated: 2026-12-04

A check of T-068's sealed Metal pipelines on one Mac. It covers MLX's sealed
mode (`Layr-Labs/mlx` 93527621, through `Layr-Labs/mlx-swift` dba2d3fd) with
this change's provider. It used only the benchmark's synthetic prompts and
normal runtime checks: the provider's own counters and the benchmark process's
own launchd pid domain.

## Conclusion

On the recorded `gemma-4-26b-qat-4bit` workloads, `enforce` mode served every
pipeline and generated library from the shipped archive and kernel pack. No
run missed, and none connected to `com.apple.MTLCompilerService`. The `off`
control run did connect to it. An unrecorded model and an unrecorded prompt
length stopped with an MLX error instead of compiling. Release network serving
therefore stays in `report` mode everywhere at this change, because the
recording does not yet hold every shape that production prompts reach.

The sealed modes cost throughput on this GPU. Median prefill fell by 49–84%,
and most of that comes from giving up the NAX kernels, not compile fusion.
Losing fusion alone cost 7–23% of prefill. `report` mode makes the same kernel
choices as `enforce`, so it pays the same cost.

## Setup

| Item | Value |
|---|---|
| Mac | Apple M5 Max (`applegpu_g17s`, 40 GPU cores, 128 GB) |
| macOS | 27.0 (26A428) |
| Xcode and Metal toolchain | Xcode 27.0 (27A266a), Metal toolchain 27.1.266.1 |
| Provider | `swift build -c release` of this change on `dev` 071a7f49d; `darkbloom` SHA-256 `681049dacaef479bd59f2898a75e30db3bde5f8c4318e861a28c22e229aa7d9b` |
| `mlx.metallib` | SHA-256 `98bab9d77dc5078ad8dd8f1fd17e8f3581415193506e4791a3c4f1ebaab614be`, Metal deployment target 26.2 |
| Recording | `provider-swift/sealed-pipelines/recordings/gemma-4-26b-qat-4bit.json`: 180 pipelines, 44 generated libraries, merged from the three runs in `provider-swift/sealed-pipelines/README.md` |
| Archives | `scripts/build-sealed-pipelines.py`: 28 archives (13 for macOS 26, 15 for macOS 27) and the kernel pack, 87 MB, built in 47 s; manifest SHA-256 `ee6c9f733f1dd92f24d5f2b707d8077e479e6f0783cf705833639a94143eab3a` |
| Model | `gemma-4-26b-qat-4bit` on the CBv2 paged backend |

Each run set `DARKBLOOM_MLX_SEALED_PIPELINES` and
`DARKBLOOM_MLX_SEALED_PIPELINES_DIR` on `darkbloom benchmark` with an empty
provider config. While the benchmark ran, a loop ran
`launchctl print pid/<benchmark pid>` once a second and looked for
`com.apple.MTLCompilerService`. At exit the provider printed the sealed-mode
counters.

## Results

| Run | Mode | Workload | Exit | Archive hits / misses | Library hits / misses | Compiler service seen |
|---|---|---|---|---|---|---|
| sweep | `enforce` | `--sweep`, prefill 7–4093 tokens, batch 1–8 | 0 | 160 / 0 | 109 / 0 | no (43 samples) |
| plain | `enforce` | `--iterations 2 --max-tokens 64` | 0 | 91 / 0 | 60 / 0 | no (7 samples) |
| runtime, 3 runs | `enforce` | `--runtime-generation`, concurrency 1, 2, 3, 4, 6, 8 | 0 | 143–145 / 0 | 102–104 / 0 | no (30–32 samples each) |
| control | `off` | `--runtime-generation`, concurrency 1, 2, 4 | 0 | — | — | yes |
| unrecorded model | `enforce` | `mlx-community/Qwen3-8B-4bit`, plain | 133 | stopped at the first attention pipeline | — | no |
| unrecorded shape | `enforce` | sweep, prefill 45, 333, 3000, 6000 | 133 | 45 and 333 passed; 3000 stopped at a GEMM variant | — | no |

The two fail-closed runs stopped with `Sealed pipelines: function … is not in
the shipped GPU code. Runtime Metal compilation is refused.` The benchmark,
like most generation paths, does not catch MLX errors, so the process stopped.

The first recording lacked three pipelines: the Gemma 4 expert-tile descriptor
builders and tile kernel. MLX loads them while it builds its device, and the
provider used to start recording after that. It now starts recording first.
The new recording is the old one plus exactly those three pipelines.

## Throughput

Three alternating rounds of three configurations, all with Metal's shader
cache already warm:

- `off`;
- `off` with `MLX_DISABLE_COMPILE=1`: compile fusion off, NAX kept;
- `enforce`.

Workloads:

- `--sweep --prefill-lengths 128,512,2048,4093 --batch-sizes 1,4,8`;
- `--runtime-generation --runtime-concurrency 1,4,8 --max-tokens 64`.

The table gives medians in tokens per second, with the change from `off`.

| Workload | `off` | No fusion | `enforce` |
|---|---|---|---|
| Prefill, 128 tokens | 1906 | 1467 (−23%) | 965 (−49%) |
| Prefill, 512 tokens | 3838 | 3522 (−8%) | 1245 (−68%) |
| Prefill, 2048 tokens | 3369 | 2996 (−11%) | 545 (−84%) |
| Prefill, 4093 tokens | 1007 | 940 (−7%) | 494 (−51%) |
| Decode, 1 stream | 125 | 108 (−13%) | 95 (−24%) |
| Decode, 4 streams | 91 | 87 (−5%) | 89 (−2%) |
| Decode, 8 streams | 220 | 223 (+1%) | 195 (−11%) |

Other work shared the Mac (load average 8–23):

- Prefill in `enforce` varied by under 5% between runs.
- Decode varied by up to half its value, so the decode rows are indicative
  only.
- The first `off` run per process was also slower while its shader cache warmed.

The NAX kernels exist only on M5-generation GPUs, and `metal-tt` cannot build
them into an archive. On GPUs without NAX, the sealed modes should cost about
the fusion-only column. That was not measured.

## What this does not show

- **Production coverage.** The recording holds the benchmark's shapes. A
  3000-token prompt needed a GEMM variant it lacks. So no coverage entry
  enforces yet, and a release runs `report`: misses are built through the
  compiler service and logged by name.
- **Other GPUs and macOS 26.** The archives for the other 27 targets were
  built, but not loaded on their hardware.
- **Other request paths.** Images, long-context decode, constrained decoding
  and speculative decoding were not exercised.
- **The signed bundle.** The release lane's stamped manifest pin and the
  bundle copy were checked by `scripts/test-build-sealed-pipelines.py` and the
  provider unit tests. This check used the developer variables, not a signed
  bundle.
