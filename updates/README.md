# Sparkle update feed

`public-key.txt` contains the dedicated update-signing public key. The signing private key belongs in the release maintainer's Keychain with a secure team backup. Release builds, publication and deployment require full Git history and the original first-parent public key. Key rotation requires a reviewed migration.

After publishing and verifying a stable immutable notarized DMG with a higher build number, run `just app-appcast vX.Y.Z` on the release Mac. It writes a signed `appcast.xml` from the published release. Commit that file through a PR, preserving its exact signed bytes. The Pages workflow verifies the feed, release asset and build progression before deploying the file from `main`.

See [software updates](../docs/development.md#software-updates) for key setup and release acceptance checks.
