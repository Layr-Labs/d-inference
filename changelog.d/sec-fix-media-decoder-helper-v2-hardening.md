### Media decoder helper hardening

- Sign the isolated media decoder with Enhanced Security V2 and verify the exact entitlements in the released app.
- Require environment scrubbing, disabled core dumps, fatal-signal exit handlers, and debugger attachment denial before the helper decodes media.
