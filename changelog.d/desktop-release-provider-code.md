### The desktop release refuses provider code

- The desktop release refuses an app that carries a provider executable: the local preview runtime, Mach-O code outside the bundle executable and `Contents/Frameworks`, or a Mach-O file with the provider's module name or application identifier. The release signer gives every Mach-O file in the app Electron's runtime exceptions, so a provider executable there would run with them and without the provider's own entitlements. The check runs on the unsigned app, in the signer before anything is signed, and on the released app.
- The signed local preview now checks that electron-builder left its bundled API without entitlements.
