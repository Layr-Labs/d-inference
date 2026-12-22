### Several images at once: answers start sooner on M5 Ultra

- When Qwen4-35B-A3B requests with images arrive together, the next one is
  prepared once the image prompt before it has been read. Before, its
  preparation took GPU time from that prompt's first word and from answers being
  written. It waits one second at most, without holding memory, and not for
  prompts of more than 6,144 tokens. Answers are unchanged.
  `DARKBLOOM_IMAGE_PROMPTS_IN_TURN=0` turns it off.
