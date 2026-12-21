# Sparkle update feed

`public-key.txt` contains the dedicated update-signing public key. The signing private key belongs in the release maintainer's Keychain with a secure team backup.

After publishing and verifying a new stable DMG, run `just app-appcast vX.Y.Z` on the release Mac. It stages a signed `appcast.xml` from the published release. Commit that file through a PR, preserving its exact signed bytes. The Pages workflow deploys only that file from `main`.

See [software updates](../docs/development.md#software-updates) for key setup and release acceptance checks.
