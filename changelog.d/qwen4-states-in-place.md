### Decode several Qwen4 requests without copying their state

On M5 Macs, two to four Qwen4-35B requests decoding together now read each
request's recurrent state where it is. Before, every state was copied before
every step. Answers are unchanged.
`DARKBLOOM_QWEN4_GDN_STATES_IN_PLACE=0` brings the copies back.
