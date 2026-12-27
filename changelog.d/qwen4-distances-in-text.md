### Qwen4 writes two or three answers at once slightly faster

- The recurrence step of Qwen4-35B-A3B now has the distances between its data in its program text instead of looking each one up in a small buffer. In a test with an early build of this release, two and three requests at once wrote about 1% faster, with the same answers. The app compares the new step with the old one while loading and keeps the old one at the slightest difference. `DARKBLOOM_QWEN4_SPACING_IN_TEXT=0` turns it off.
