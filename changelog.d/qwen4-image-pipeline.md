### Qwen4 prepares a request's photos side by side on M5 Ultra

- The photos of a request are read and resized side by side while its prompt is built, and the vision model starts on each as soon as it is ready. The first word of a request with seven photos comes about 80 ms sooner. The answers stay the same. `DARKBLOOM_QWEN4_IMAGE_PIPELINE=0` and `DARKBLOOM_QWEN4_VISION_ROTATED_QKV=0` turn it off.
