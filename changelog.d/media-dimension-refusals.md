### Media a model can never take

- An image, video or audio input that every provider refuses the same way is now the request's `400`, never the retryable `media_preparation_refused`:
  - a Qwen4 (or Prism 9B) image above a 200:1 aspect ratio; 6,400 x 32 still works;
  - a Qwen 3.5 or 3.8 video whose frames do not decode on two reads. A busy decoder keeps the retryable `media_memory_unavailable`;
  - media past GLM's aggregate patch limit, more images than Inkling 2 takes, and a video for a build without video input;
  - on MiMo V2.6, an image the native resize cannot use and an audio clip too short to encode, which were a `500`.
- Gemma 4 serves very thin images (above about 280:1) with their long side held to the model's image budget, as the reference does. The widest ones failed in the vision tower before.
- Gemma 4 counts each video frame's tokens from its own size, so a clip that changes its frame size is served.
- Gemma 4 refuses very wide and very tall images in one request when padding them to one size would take more than 2 GiB. A few such images could ask for tens of GiB.
- MiMo V2.6 refuses audio samples far above full scale, which made the engine fail until the model reloaded, and answers media with an output budget its cache cannot hold as a capacity refusal instead of a `500`.
- A float image with NaN pixels no longer ends the provider on Inkling 2.
- A Nemotron Super request its chat template refuses is a `400` instead of a `500`.
- A decoder out of memory, or one that cannot be created or started, is this Mac's fault and stays retryable. Some of these were answered as invalid media.
- The provider pins the MLX-Swift-LM commit that reports these as input errors.
