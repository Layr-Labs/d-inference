### Macs set to a language other than English serve again

- 0.10.23 read the Secure Boot setting only when macOS reported it in English, so a Mac whose primary language is
  Traditional Chinese, Japanese, German or any other language held serving off as "Secure Boot could not be read".
  The provider now recognizes the setting in every language macOS reports it in, by exact match against Apple's own
  table. A value it doesn't recognize still holds serving off, and a reduced or permissive setting is still refused.
  A held Mac picks up 0.10.24 at its next start (a restart of the Mac or the provider).
