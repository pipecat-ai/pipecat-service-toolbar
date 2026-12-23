# Pipecat Service Toolbar

Native SwiftUI menu bar app for local TTS/STT. Quickstart: README.md; documentation index: docs/README.md; usage: docs/usage.md;
build and tests: docs/development.md; architecture: docs/architecture.md;
extraction provenance and compatibility: docs/migration.md.

- Work on feature branches. Keep focused commits, stage explicit paths, and use regular merges.
- `uv sync --locked` creates the lean Python environment. Never add model extras to CI's base environment.
- Run `uv run ruff format .`, `uv run ruff check .`, `uv run pytest`, `swift test`, and `just app-build` before a PR.
- Python tests are in `python_tests/`; Swift tests are in `Tests/`. Do not merge these directories.
- Tester drops (self-signed interim channel): `just app-tester-package`; guide `docs/tester-install.md`,
  checklist in `docs/development.md` "Tester drops". A tester drop never touches app-version.json or CHANGELOG.md.
- Notarized DMG: `just app-dmg` (setup check `just app-dmg-doctor`); guide `docs/development.md` "Notarized DMG".
  Releases can be immutable: create the GitHub release as a draft with the `.dmg` and `.sha256` attached, then
  publish. Never publish first (a published release cannot gain assets and its tag name is reserved for good).
  It never touches app-version.json or CHANGELOG.md. This repo is public: team IDs, key IDs and vault names
  live only in the git-ignored `.env` and `.private/`; commit placeholders (`.env.example`) only.
- GitHub release notes: `CHANGELOG.md` is hard-wrapped, but GitHub shows each line break in a release body,
  so join every wrapped bullet onto one line when composing the notes.
- Keep bundle identifier `ai.pipecat.ServiceToolbar`, signing identity continuity,
  preference keys, AppPaths layout, cache precedence, and environment fingerprints compatible.
- App version/build: app-version.json (only there; notes in CHANGELOG.md, which is the app's, not the
  servers'). Build numbers only increase. Only a release PR changes app-version.json, as its last
  commit; feature PRs add notes under `## [Unreleased]`. Build and tag that bump commit, not the
  merge commit (docs/development.md "Release PR").
- Sparkle update metadata: enable release immutability, publish and verify the stable notarized DMG,
  then run `just app-appcast v<version>` with the dedicated signing key in the login Keychain.
  Commit `updates/appcast.xml` with its exact signed bytes. Builds, publication and Pages require
  full Git history and the original committed `updates/public-key.txt`. Key rotation requires a
  reviewed migration. Keep private key material out of Git and the production feed disabled in
  development and tester builds. See docs/development.md "Software updates".
- Server pins: `server-pins/tts/` holds the TTS wheel manifest and shared constraints.
  `server-pins/stt/constraints/` holds the per-engine STT constraints.
  App releases must not implicitly upgrade server packages or force model downloads.
- Moving a server pin: follow "Moving a server pin" in docs/migration.md; test_server_pins.py checks it,
  and CI also runs `just tts-constraints-check <checkout>` and `just tts-fixtures-check <checkout>`
  against the pinned server commit (run both locally after a pin move or a CI uv bump).
- Source overrides are explicit; normal builds must work with no sibling repository.
- Check catalog and supervised-protocol compatibility when changing server pins.
- Tests use temporary app state and preferences. Never reset a real installation,
  remove shared model caches, or replace the installed app as a validation shortcut.
- Retain historical plans and inherited changelog entries as decision/release records.
- Scan staged changes for credentials and private data before committing.
- Keep [model discovery](docs/model-api.md) and the Running panel on one owned-listener sampler.
  For an API stop or repeated start, take a fresh observation and recheck authorization,
  app generation and listener ownership before dispatch or acknowledgement.
- Use `DiscoveryFixture.pythonAsync` for socket tests so waiting for a Python client
  leaves the Swift cooperative executor available to the server.
- To run the Tone receipt test as CI does, stage the pinned artifacts with
  `uv run python scripts/prepare_tools.py --output .build/app-staging/wheels`, then run
  `REQUIRE_TONE_QUALIFICATION_TEST=1 swift test`.
