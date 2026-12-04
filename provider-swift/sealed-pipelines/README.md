# Sealed Metal pipelines: coverage and recordings

> Last updated: 2026-12-04

The input of `scripts/build-sealed-pipelines.py`, which the release build
action runs to build the Metal binary archives and the kernel pack that the
provider bundle ships (threat model T-068,
[`docs/architecture/components/mlx-swift.md`](../../docs/architecture/components/mlx-swift.md#sealed-metal-pipelines)).

`coverage.json` (schema `darkbloom-sealed-coverage/1`):

- `targets`: for each macOS major, the GPU architectures (`metal-tt -arch`)
  to build an archive for. An archive does not load on another macOS major.
  The macOS 26 translator has no `applegpu_g17d` or `applegpu_g18g` target.
- `recordings`: pipeline lists recorded with `DARKBLOOM_MLX_RECORD_PIPELINES`,
  each for one model. The archives hold the union of all recordings.
- `enforce`: the GPU architecture, macOS major and model sets for which a
  check showed no miss. Release network serving enforces only these. Each
  entry needs `evidence`: where the check is recorded. The list is empty:
  the `gemma-4-26b-qat-4bit` recording passes its own workloads in enforce
  mode, but a 3000-token prompt still misses, so it does not yet cover
  production traffic.
- `uncovered`: the mode for every other release network serving, `report`
  (build missing code at run time and log it) or `enforce` (refuse it; the
  provider stops at its first miss).

## Add a model or a GPU

Use synthetic prompts only.

1. Build a release provider and its metallib (`docs/developer/build.md`).
2. Record each workload the model serves, in report mode. For example, the
   `gemma-4-26b-qat-4bit` recording merges these three runs (the provider
   starts the recording before MLX builds its device, which loads some
   pipelines):

   ```bash
   DARKBLOOM_MLX_RECORD_PIPELINES=/tmp/sweep.json \
     .build/release/darkbloom benchmark --model gemma-4-26b-qat-4bit --sweep \
     --prefill-lengths 7,17,32,61,128,257,512,1000,2048,4093 \
     --batch-sizes 1,2,3,4,5,8 --decode-tokens 32 --decode-prompt-tokens 61
   DARKBLOOM_MLX_RECORD_PIPELINES=/tmp/runtime.json \
     .build/release/darkbloom benchmark --model gemma-4-26b-qat-4bit \
     --runtime-generation --runtime-concurrency 1,2,3,4,6,8 --max-tokens 64
   DARKBLOOM_MLX_RECORD_PIPELINES=/tmp/plain.json \
     .build/release/darkbloom benchmark --model gemma-4-26b-qat-4bit \
     --iterations 2 --max-tokens 64
   ```

   Merge the files with
   `libs/mlx-swift/Source/Cmlx/mlx/scripts/sealed_pipelines.py merge` and add
   the result under `recordings/`.
3. Build the archives and check the same workloads in enforce mode on the
   target GPU and macOS:

   ```bash
   python3 scripts/build-sealed-pipelines.py \
     --metallib .build/release/mlx.metallib --out /tmp/sealed
   DARKBLOOM_MLX_SEALED_PIPELINES=enforce DARKBLOOM_MLX_SEALED_PIPELINES_DIR=/tmp/sealed \
     .build/release/darkbloom benchmark --model <id> ...
   ```

   At exit the provider prints the archive and library hits and misses, and
   the names of the first misses. A miss in enforce mode raises an MLX
   error ("Runtime Metal compilation is refused"), which stops the benchmark
   as it stops most generation paths.
4. Add the `enforce` entry with its evidence.

A new kernel, model, shape or MLX bump can add pipelines: record again, or the
covered start stops at its first miss in enforce mode.
