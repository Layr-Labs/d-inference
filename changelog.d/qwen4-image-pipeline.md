### Qwen4 prepares a request's photos side by side on M5 Ultra

- The photos of a request are read and resized side by side while its prompt is built, and the vision model starts on each as soon as it is ready. In tests with an early build of this release, the first word of a request with seven photos came about 60 to 80 ms sooner. With a single photo we saw no clear gain. The answers stay the same. `DARKBLOOM_QWEN4_IMAGE_PIPELINE=0` and `DARKBLOOM_QWEN4_VISION_ROTATED_QKV=0` turn it off.
