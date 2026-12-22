### Faster setup for Gemma 4 tool calls

Gemma 4 prepares its tool vocabulary when the model loads and avoids repeated
work when compiling integer ranges. This reduces the delay on the first request
for tools that specify only a minimum or maximum integer value.
