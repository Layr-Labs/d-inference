### Inkling 2 can reserve far less memory per request

- `DARKBLOOM_INKLING2_DSPARK_BOUNDED_ROWS=1`: Inkling 2 Mini's drafter keeps at most 64 rows waiting and a request reserves what the drafter then holds at most. By calculation, a prompt of 5,500 tokens with an answer limit of 65,536 reserves about 4.4 GB instead of 11.2 GB, so a Mac can take a second and third such request. Requests of under about 3,140 tokens, prompt and answer limit together, reserve slightly more. Off by default.
