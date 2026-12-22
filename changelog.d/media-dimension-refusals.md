### Media a model can never take

- An image, video or audio input that every provider refuses the same way is now the request's `400`, never the retryable `media_preparation_refused`:
  - a Qwen4 (or Prism 9B) image above a 200:1 aspect ratio; 6,400 x 32 still works;
  - a Qwen 3.5 or 3.8 video whose frames do not decode on two reads. A busy decoder keeps the retryable `media_memory_unavailable`;
  - media past GLM's aggregate patch limit, more images than Inkling 2 takes, and a video for a build without video input;
  - on MiMo V2.6, an image the native resize cannot use and an audio clip too short to encode, which were a `500`.
- Gemma 4 serves very thin images (above about 280:1) with their long side held to the model's image budget, as the reference does.
- Gemma 4 counts each video frame's tokens from its own size, so a clip that changes its frame size is served.
- Gemma 4 refuses very wide and very tall images in one request when padding them to one size would take more than 2 GiB and more than four times their own size.
- MiMo V2.6 refuses audio samples far above full scale, and answers media with an output budget its cache cannot hold as a capacity refusal, as for text.
- Inkling 2 reads NaN pixels of a float image as 0.
- A Nemotron Super request its chat template refuses is a `400` instead of a `500`.
- A decoder out of memory, or one that cannot be created or started, is this Mac's fault and stays retryable. So are a full disk, too many open files and a media extension that is off.
- A MiMo V2.6 audio clip over this Mac's memory ceiling is the retryable `media_memory_unavailable`; a larger Mac may take it. One over the memory of the largest Mac (512 GiB) is a `400`.
- The provider pins the MLX-Swift-LM commit that reports these as input errors.
