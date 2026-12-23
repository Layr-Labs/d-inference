### Fixes a rare crash with images when a Mac runs out of memory

- If a Mac ran out of memory while Qwen was writing an answer about a picture, the app could end. The request is now read again with what it has written, as other requests are. We know of no case in real use.
