### A new model version that doesn't fit on the disk waits for free space

- When a new version of a model needed more free disk than the Mac had, the old version kept serving, but every few minutes the next try read and checked tens of gigabytes before it noticed the same thing. Now the app looks at the free space only and tries again when there is enough.
