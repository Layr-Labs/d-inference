### The first image after an update no longer stops both models

- On M5 Ultra and M3 Ultra, a Gemma 4 load now compiles its GPU programs in parallel while the files are read, from a list inside the app, as Qwen4-35B-A3B already does. The list also holds the image encoder's programs. Until now they were compiled one after another when the first image arrived, and every loaded model stood still, for 1.4 to 3 seconds in our tests. macOS keeps the finished programs, so this only happened where a Mac had not seen them before, as after an update that brings new ones.
- `DARKBLOOM_KERNEL_WARMUP=0` turns both lists off, also in the installed service.
