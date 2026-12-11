### Gemma 4 call grammars can write line breaks, tabs and `<` in text

With `DARKBLOOM_GEMMA_GRAMMAR_TEXT=1`, a free string argument in a
grammar-held Gemma 4 call may hold tab, line feed and carriage return, and `<`
wherever it does not spell one of the parser's structural markers, a Gemma 4
added token or the older end-of-turn tag. Before, the grammar could not write
multi-line text, tabbed code or HTML, though the caller's schema allows them.
The same grammar holds every forced Gemma 4 call, the same-Mac grammar retry
and the opt-in `auto` call grammar, so the switch sets all three. A string can
still never close early, open call structure or spell framing from inside its
text, and no special token but the closing quote can be written inside one.
Other control bytes and DEL stay refused. Off by default.
