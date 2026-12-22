### A load prepares its engine while the weights are read

- Two steps of an engine build that need no weights now run while the weights
  load: the text decoder's vocabulary, for every model, and the kernel test in
  a separate process, for Qwen4-35B-A3B. Before, a load waited for them at its
  end.
- `DARKBLOOM_EARLY_ENGINE_PREPARATION=0` runs them at the end again. Installed
  services accept `0` and `1`.
