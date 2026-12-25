## Startup: the first model's weights from the read that verifies them

- `DARKBLOOM_STARTUP_WEIGHTS_IN_PLACE=1` (default off): while a start serves
  nobody yet, the read that verifies the files of its first model, if that is a
  Qwen4 model, keeps every tensor the load will take in the memory it hashed. Once the digest is accepted the load takes the weights
  over from there, without a copy, instead of reading the files a second time.
- Nothing can reach that memory before the digest is accepted. A file changed
  since the read, a header in doubt, or too little memory: the load reads the
  files and checks every chunk as before.
- No memory is kept for a tensor the load leaves out, such as n-gram tables that
  stay on disk. Only on Macs with more than 96 GB of memory.
