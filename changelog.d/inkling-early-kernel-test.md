### Inkling 2 Mini's kernel test runs while its weights load

- The child process that tests Inkling 2 Mini's GPU kernels now starts while
  the weights load, as Qwen4-35B-A3B's and Gemma 4 26B's do. The test and what
  its result decides are unchanged.
