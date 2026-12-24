### Inkling 2 starts from a list of GPU programs on an M5 Ultra or M3 Ultra

- A load of Inkling 2 Mini on an M5 Ultra or M3 Ultra now compiles its GPU
  programs from a list inside the app and keeps them ready for the first
  answers. On an M3 Ultra its practice texts are not needed, on an M5 Ultra
  only the first one with its short answer still runs. On every other Mac they
  all run as before.
- Each list was checked in two starts with other texts: 0 programs missing,
  without saved prompts, on the M3 Ultra apart from those that depend on the
  exact length of a question. An answer that saves a prompt or goes on from a
  saved one, and a few rare lengths, can still compile a program once.
- `DARKBLOOM_INKLING2_KERNEL_LIST=0` keeps the practice texts.
