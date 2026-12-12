### Validate Inkling 2 auto calls after streaming begins

Set `DARKBLOOM_INKLING_VALIDATE_EVERY_AUTO_CALL=1` on a provider receiving original tool declarations to check complete calls even after reasoning or an earlier call leaves. A later violation ends the stream with an error. The existing optional grammar and single pre-output retry can use captured argument types. The new switch defaults off and requires the existing Inkling auto-call check.
