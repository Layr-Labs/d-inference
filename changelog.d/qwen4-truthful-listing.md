### Qwen4-35B-A3B is listed only on Macs that can load it

- A Mac now advertises Qwen4-35B-A3B to the network only if it can load the model at that moment, judged at every connection. Before, a Mac with too little free memory (a 64 GB Mac with apps open, for example) still listed it and then refused every Qwen4 request sent its way.
- Each decision, with its memory figures, is written to the provider's log. Other models are listed as before.
- `DARKBLOOM_QWEN4_TRUTHFUL_LISTING=0` restores the previous listing. The LaunchAgent forwards it.
