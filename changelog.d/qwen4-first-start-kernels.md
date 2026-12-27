### Qwen4-35B-A3B prepares more of its GPU programs while it loads

- On M5 Ultra, the list of GPU programs that a Qwen4-35B-A3B load compiles in parallel while its files are read now also holds the programs for several requests at once and for the first requests, images included. Until now those were compiled one after another when first needed, during the first start after an update.
