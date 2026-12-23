### One switch turns off every new speed setting

- `DARKBLOOM_FASTER_0113=0` turns off all the speed settings this version adds, at once. It works in an installed service too: set it in the shell that runs `darkbloom start`. Repairs stay on. Each of these settings also keeps a switch of its own, and `0` turns it off.
- `darkbloom start` names every setting it left out because this version does not take the value, and says which values it takes. It used to drop them without a word.
