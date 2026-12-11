### Gemma 4 same-Mac retries beside the loop exit

A same-Mac retry of a refused Gemma 4 `auto` call (the grammar retry, the
format resample, the chosen-tool retry) starts only for a request that cannot
take the loop exit, and on default settings every Gemma 4 `auto` tool request
can, so none of them starts and a refused call goes to another Mac. With
`DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT=1`, up to three retries can run: the
grammar retry (on by default) and, each with its own switch on, the format
resample and the chosen-tool retry; this switch alone starts no retry whose
own switch is off. A refused call is retried on this Mac only when the loop
exit has not fired for that request; once it fired, the call comes from the
exit's continuation, and its refusal goes to another Mac as before. The first
attempt is served exactly as without the switch. A resample runs without the
loop exit: a loop in its thought ends as `length`. Off by default.
