### One switch turns off the new speed settings

- `DARKBLOOM_FASTER_0113=0` turns off the speed settings this version adds, at once, except two that change no answer: the lists of GPU programs (`DARKBLOOM_KERNEL_WARMUP=0` turns them off) and the early test of the GPU kernels (`DARKBLOOM_EARLY_ENGINE_PREPARATION=0`). It works in an installed service too: set it in the shell that runs `darkbloom start`. Repairs stay on, and so does what this version changed without a setting. Each of the speed settings also keeps a switch of its own, and `0` turns it off.
- `darkbloom start` names every setting it left out because this version does not take the value, and says which values it takes. It used to drop them without a word.
