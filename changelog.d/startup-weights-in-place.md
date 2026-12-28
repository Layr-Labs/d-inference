## Startup: the first model's weights from the read that verifies them

- `DARKBLOOM_STARTUP_WEIGHTS_IN_PLACE=1` (default off): while a start serves
  nobody yet, the read that verifies the files of its first model, if that is a
  Qwen4 model or Inkling 2 Mini with `DARKBLOOM_KNOWN_WEIGHT_FILES=1`, keeps every
  tensor the load will take in the memory it hashed. Once the digest is accepted the load takes the weights over from there,
  without a copy, instead of reading the files a second time.
- A start that serves Darkbloom does the same with the read for its registration
  where `DARKBLOOM_START_READ_ONCE=1` and `DARKBLOOM_START_LIST_WITH_READ=1` are
  set and that model loads right behind its read. Kept weights that leave the load
  or its draft model too little room are freed before the load asks for memory.
- Nothing can reach that memory before the digest is accepted. A file changed
  since the read, a header in doubt, or too little memory: the load reads the
  files and checks every chunk as before.
- No memory is kept for a tensor the load leaves out, such as n-gram tables that
  stay on disk. Only on Macs with more than 128 GB of memory.
