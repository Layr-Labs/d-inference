### An M5 Ultra is ready sooner after a start or an update

- A start that serves Darkbloom reads nearly every model you chose in full once
  instead of twice before it is ready. `DARKBLOOM_START_READ_ONCE=0` turns this
  off.
- The first model's weights, if it is a Qwen4 model or Inkling 2 Mini, stay in the
  memory they were checked in, and the load takes them over from there instead of
  reading the files a second time. Nothing can reach that memory before the check
  is accepted. After a changed file, with a header in doubt or with too little
  memory the load reads and checks the files as before. Only on Macs with more than
  128 GB of memory, and in a start that serves Darkbloom only for a model whose load
  reads its files itself (`DARKBLOOM_STARTUP_WEIGHTS_IN_PLACE=0`).
- Inkling 2 Mini's one big weight file is checked by the sum over its 1 MiB parts,
  on several cores. A file whose parts do not fit is read in full as before
  (`DARKBLOOM_KNOWN_WEIGHT_FILES=0`, which also ends keeping this model's weights
  in memory).
- A connected provider reads a model's checked `tokenizer.json` with the yyjson
  library; a file that isn't ordinary goes to the ordinary reader whole. The
  tokenizer is the same (`DARKBLOOM_FAST_TOKENIZER_JSON=0`).
- Every byte of the weights is still checked before it is used.
  `DARKBLOOM_FASTER_0113=0` turns all of it off. On other chips it is off by default,
  and `1` turns each part on.
- Off by default everywhere: with `DARKBLOOM_START_LIST_WITH_READ=1` such a start on
  an M5 Ultra prepares its first model's GPU programs while it still checks the model
  files, and with several models it loads the first one as soon as that one is
  checked, unless one of them is loaded in its own way, like GLM or Nemotron Super.
  The local API then opens a little later. It doesn't apply while Autopilot has
  consent, and on other chips it also needs `DARKBLOOM_START_READ_ONCE=1`.
