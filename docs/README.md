# Documentation

Start with the [project README](../README.md) to build the app and connect Pipecat.

| Guide | Use it to… |
|---|---|
| [Install the app](install.md) | Install from a notarized DMG and manage signed in-app updates |
| [Using the toolbar](usage.md) | Manage models, test speech, work with external servers, find caches and logs |
| [Services and models](services.md) | Choose a model and find its port, licence and runtime requirements |
| [Development](development.md) | Build and sign the app, run tests, update constraints, verify fixtures and publish the signed update feed |
| [Architecture](architecture.md) | Understand lifecycle state, supervision, protocols and packaging |
| [Tester install (interim)](tester-install.md) | Install a self-signed build, for known testers who were sent a command by the owner |
| [Migration and compatibility](migration.md) | Preserve an existing installation or move a server pin |
| [Local model API](model-api.md) | Query installed models over the Unix socket and use client tokens for start and stop |
| [Loopback authentication](loopback-auth.md) | Understand local access to the speech servers over loopback |

## Reference and history

- [Supervised contract](supervised-contract.json): JSON events and error codes shared with the servers.
- [Test ownership](test-ownership.json): coverage retained when the toolbar moved into this repository.
- [Release history](../CHANGELOG.md): app releases, independent of server package versions.
- [Development plans](plans/): implementation decisions and verification records. Older plans retain
  their original paths and release numbers, with repository-migration notes.
- The [server-pin layout plan](plans/20261123-refactor-server-pins-layout.md) records the move and the rules for older checkout overrides.
- [App distribution plan](plans/20261117-feature-app-distribution.md): original standalone installation and manual update design, with Homebrew planned around a stable release's notarized archive.
- [Self-signed tester channel plan](plans/20261121-feature-selfsigned-tester-channel.md): interim owner-built, self-signed builds for known testers until the Apple-signed alpha is available; Homebrew stays with the Apple-signed plan.
- [Notarized DMG plan](plans/20261123-feature-notarized-dmg.md): a Developer ID signed, notarized DMG that any maintainer builds locally with `just app-dmg`.
- [In-app software updates](plans/20261221-feature-app-auto-update.md): Sparkle integration and publication of a signed feed for notarized releases.
- [Homebrew cask plan](plans/20261123-feature-homebrew-cask.md): proposed, needs team review; a minimal cask in a project-owned tap that installs the notarized DMG. The lock and installer-interop design stays in the app-distribution plan.
- [App Store decision](plans/20261117-design-app-store-distribution.md): retained decision record explaining why this route is not planned.
