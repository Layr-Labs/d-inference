### The app contains the license texts of its open-source code

- `Darkbloom.app/Contents/Resources/ThirdPartyNotices` has the license text of every package and every adapted piece of code in the app, Splash among them. `scripts/third-party-notices.py` collects them, and CI fails when one is missing.
