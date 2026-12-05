### Qwen4-35B-A3B renders tool declarations in the client's order

- Qwen4-35B-A3B renders tool declarations close to the order the client sent them, even when the coordinator forwarded the request with every key sorted. Each schema's properties list its required parameters first, in the client's order, and the declaration's fields take their usual order. On the OpenRouter tool fuzz this brought back the targeting lost to sorted declarations and removed a spurious second call. Requests whose order the client set are unchanged.
- `DARKBLOOM_TOOL_ORDER_RESTORE=0` renders the sorted declarations, as before; the LaunchAgent forwards it.
