### Inkling 2 starts from a list of GPU programs on an M5 Ultra

- A load of Inkling 2 Mini on an M5 Ultra now compiles its GPU programs from a
  list inside the app and keeps them ready for the first answers. Of its
  practice texts only the first one with its short answer still runs. On every
  other Mac they all run as before.
- The list was checked in two starts with other texts: 0 programs missing,
  without saved prompts. An answer that saves a prompt or goes on from a saved
  one, and a few rare lengths, can still compile a program once.
- `DARKBLOOM_INKLING2_KERNEL_LIST=0` keeps the practice texts.
